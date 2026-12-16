import Foundation
import Synchronization
import XCTest
@testable import VeriCarryInferenceHost

@available(macOS 15, *)
final class ProcessRuntimeTests: XCTestCase {
    private let unusedPort = 61234

    func testMissingEngineIsReportedAndTheLaunchIsRecorded() async throws {
        let recorded = Mutex<[String]>([])
        let runtime = ProcessRuntime(
            config: engineConfig(executable: "/nonexistent/vericarry-test-engine"),
            launchArgs: ["--model", "no.gguf"],
            log: { _, _ in },
            recordLaunch: { path, resolver, _ in
                recorded.withLock { $0 = [path, resolver] }
            })

        do {
            try await runtime.start(ModelInfo(path: "no.gguf", kind: .gguf), port: unusedPort)
            XCTFail("a missing executable must not start")
        } catch ServiceError.backendNotAvailable {
            // expected: the process could not be created
        }

        XCTAssertEqual(recorded.withLock { $0 }, ["/nonexistent/vericarry-test-engine", "custom"])
        XCTAssertFalse(runtime.isRunning)
    }

    func testLaunchArgumentsAreNotRegenerated() {
        let config = engineConfig(executable: "/tmp/engine")
        XCTAssertEqual(config.executable, "/tmp/engine")
        XCTAssertEqual(config.executableResolution.resolver, "custom")

        let resident = BackendConfig(
            name: "mlx", args: { _, _, _ in [] },
            healthEndpoint: "/health", startupTimeout: 1, kind: .mlx)
        XCTAssertEqual(resident.executableResolution.path, "")
        XCTAssertEqual(resident.executableResolution.resolver, "not-gguf")
    }

    func testStopWithoutStartIsSafe() async {
        let runtime = ProcessRuntime(
            config: engineConfig(executable: "/tmp/engine"),
            launchArgs: [])
        await runtime.stop()
        XCTAssertFalse(runtime.isRunning)
    }

    private func engineConfig(executable: String) -> BackendConfig {
        BackendConfig(
            name: "test-engine",
            customExecutable: executable,
            args: { _, _, _ in [] },
            healthEndpoint: "/health",
            startupTimeout: 1,
            kind: .gguf)
    }
}
