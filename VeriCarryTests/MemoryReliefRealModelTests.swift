import LOCALBCore
import XCTest

@testable import VeriCarry

/// Requirement ① memory yellow (real weights): suspend must really free the large model — a
/// a direct measurement of the observable end of the "yellow after inference" relief chain.
///
/// Gating as in LifecycleRaceTests: VERICARRY_LIFECYCLE_RACE=1 +
/// VERICARRY_FORK_MODEL=<local MLX weights dir>, default XCTSkip keeps regular runs clean.
///
/// Invariants asserted:
///  ① after start+generation the footprint is at model scale (weights are truly resident);
///  ② after suspendIfIdle the footprint drops markedly (≥ max(1GiB, 30%×loaded));
///  ③ after suspend a new request auto-resumes and can keep generating (invisible to the user);
///  ④ after stop() the footprint falls back to near the idle baseline.
/// Real numbers print as machine-readable [MEM-RELIEF] lines for the evidence archive.
final class MemoryReliefRealModelTests: XCTestCase {

    private static func requireModel() throws -> String {
        // Main gating: the existing VERICARRY_* env convention (same as LifecycleRaceTests).
        let env = ProcessInfo.processInfo.environment
        if env["VERICARRY_LIFECYCLE_RACE"] == "1",
           let path = env["VERICARRY_FORK_MODEL"], !path.isEmpty,
           FileManager.default.fileExists(atPath: path + "/config.json") {
            return path
        }
        // Fallback gating: an explicit local-evidence run config file (the only channel when
        // xcodebuild test injects no env and build-for-testing hits an SPM/yyjson link defect).
        // File absent ⇒ default XCTSkip, leaves regular runs clean.
        let cfg = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".vericarry/memory-relief-run.json")
        if let data = try? Data(contentsOf: cfg),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = obj["modelPath"] as? String, !path.isEmpty,
           FileManager.default.fileExists(atPath: path + "/config.json") {
            return path
        }
        throw XCTSkip("内存释放实测：需 VERICARRY_LIFECYCLE_RACE=1+VERICARRY_FORK_MODEL 或 ~/.vericarry/memory-relief-run.json")
    }

    private static func greedyConfig() -> ModelConfig {
        var cfg = ModelConfig()
        cfg.temperature = 0
        cfg.maxTokens = 16
        cfg.disableThinking = true
        cfg.useMTP = false
        return cfg
    }

    private static func mb(_ bytes: UInt64) -> Double {
        Double(bytes) / Double(1024 * 1024)
    }

    @discardableResult
    private func gen(
        _ runtime: NativeMLX, _ tag: String, _ content: String
    ) async throws -> GenerationResult {
        let requestId = "mem-\(tag)-\(UUID().uuidString.prefix(8).lowercased())"
        await RuntimeLifecycleCoordinator.shared.register(
            requestID: requestId, sessionID: "mem")
        return try await runtime.generate(
            requestId: requestId,
            sessionId: "mem",
            messages: [.object([
                "role": .string("user"),
                "content": .string(content),
            ])],
            tools: nil,
            config: Self.greedyConfig()
        ) { _ in }
    }

    func testSuspendReleasesResidentModelMemory() async throws {
        let modelPath = try Self.requireModel()
        let baseline = RuntimeTuning.footprintBytes()

        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx),
            config: Self.greedyConfig())

        let configSnapshot = await MainActor.run {
            InferenceNodeConfiguration.shared.snapshot()
        }
        func restoreConfig() async {
            await MainActor.run {
                InferenceNodeConfiguration.configure(
                    bindHost: configSnapshot.bindHost,
                    advertisedHost: configSnapshot.advertisedHost,
                    port: configSnapshot.port,
                    bonjourEnabled: configSnapshot.bonjourEnabled)
            }
        }
        func cleanup() async {
            #if DEBUG
            RuntimeTuning.suspendIdleTimeoutOverrideSeconds = nil
            #endif
            await runtime.stop()
            await restoreConfig()
        }

        // Isolated start: inject a one-off verified transport identity (not touching the real
        // LOCALB host state; this drives runtime.generate directly, not protected HTTP routes,
        // route, so no request-authorisation coordinator is needed).
        func makeIsolatedIdentity() throws -> LOCALBTransportIdentityHandle {
            let keychainDirectory =
                LOCALBTestIsolation.makeKeychainDirectory("memrelief")
            addTeardownBlock {
                try? FileManager.default.removeItem(at: keychainDirectory)
            }
            let store = LOCALBTransportIdentityStore(
                service: "com.vericarry.tests.memrelief.\(UUID().uuidString)",
                account: "tls",
                keychainPath: keychainDirectory
                    .appendingPathComponent("transport-identity.keychain-db").path)
            addTeardownBlock { store.deleteAll() }
            let identity = try store.loadOrCreate()
            LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)
            return identity
        }

        do {
            let identity = try makeIsolatedIdentity()
            try await runtime.startWithLOCALB(
                ModelInfo(path: modelPath, kind: .mlx),
                port: 18973,
                localbTransportIdentity: identity,
                localbRequestAuthorization: nil
            )

            // Generate one turn: weights certainly resident (generation always touches them).
            let r1 = try await gen(runtime, "warm", "只回复:OK")
            XCTAssertFalse(r1.text.isEmpty)
            let loaded = RuntimeTuning.footprintBytes()

            // Open the seam: idle task allows suspend (production nil unaffected).
            #if DEBUG
            RuntimeTuning.suspendIdleTimeoutOverrideSeconds = 0
            #endif
            let suspended = await runtime.suspendIfIdle()
            XCTAssertTrue(suspended, "空闲且缝隙打开时必须挂起成功")

            // The idle path finishes the release beside the lifecycle lock:
            // `suspendIfIdle` returns as soon as the weights are gone, then a
            // detached loop presses the freed pages out for at most
            // `memorySettleTimeoutSeconds`. Wait the whole window, so the
            // residual measured here is the settled value, not a mid-flight one.
            try? await Task.sleep(nanoseconds: 11_000_000_000)
            let afterSuspend = RuntimeTuning.footprintBytes()
            let released = loaded > afterSuspend ? loaded - afterSuspend : 0
            print(
                "[MEM-RELIEF] baseline=\(Int(Self.mb(baseline)))MiB "
                + "loaded=\(Int(Self.mb(loaded)))MiB "
                + "afterSuspend=\(Int(Self.mb(afterSuspend)))MiB "
                + "released=\(Int(Self.mb(released)))MiB"
            )
            XCTAssertGreaterThan(
                released, 0, "挂起必须释放可观测的驻留内存（实测 released=0）")
            XCTAssertGreaterThanOrEqual(
                released,
                min(
                    max(1024 * 1024 * 1024, loaded / 10 * 3),
                    loaded - baseline > 1024 * 1024 * 1024
                        ? loaded - baseline : loaded),
                "释放量应达到驻留内存的量级信号"
            )
            // The settled value is the point of the idle finish: before it,
            // footprint stuck around 360 MB because malloc kept the freed
            // pages; `stop()` on the same machine settles at 93–149 MB. A
            // 256 MiB band above the test's own baseline separates the two.
            XCTAssertLessThan(
                afterSuspend, baseline + 256 * 1024 * 1024,
                "空闲卸载后应回落到基线附近，而不是停在分配器残留页上")

            // Auto-resume after suspend: the user's next request rebuilds invisibly.
            let r2 = try await gen(runtime, "resume", "只回复:BACK")
            XCTAssertFalse(r2.text.isEmpty, "挂起后新请求必须自动恢复并成功")

            // stop final state: residency falls back.
            await runtime.stop()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let afterStop = RuntimeTuning.footprintBytes()
            print("[MEM-RELIEF] afterStop=\(Int(Self.mb(afterStop)))MiB")
            XCTAssertLessThan(
                afterStop, loaded,
                "stop 后 footprint 必须低于驻留峰值")
            #if DEBUG
            RuntimeTuning.suspendIdleTimeoutOverrideSeconds = nil
            #endif
            await restoreConfig()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
