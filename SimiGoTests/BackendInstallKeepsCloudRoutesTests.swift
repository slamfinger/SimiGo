import XCTest
@testable import SimiGo

/// A local engine declares no cloud upstream, so installing it as the answering
/// backend used to drop the host's passthrough wiring with it. Cloud models
/// stayed listed in `/v1/models` and the request was refused as a wrong-wire
/// call. Who answers may change; what the host can reach may not.
final class BackendInstallKeepsCloudRoutesTests: XCTestCase {
    private func server(modelId: String, withCloudRoutes: Bool) -> HTTPServer {
        HTTPServer(
            port: 0,
            modelId: modelId,
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, target in
                SessionCacheMetadata(
                    storageKey: "t/\(target)", modelId: modelId,
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    hadCheckpointFile: false, generation: 1,
                    remainingLiveBranches: [], remainingCheckpointBranches: [])
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true },
            passthroughProfileProvider: withCloudRoutes
                ? { _ in nil }
                : nil,
            unknownModelProbe: withCloudRoutes
                ? { _ in false }
                : nil)
    }

    func testLocalEngineInstallKeepsTheHostsCloudRoutes() {
        let host = server(modelId: "info-space", withCloudRoutes: true)
        let local = server(modelId: "org/local", withCloudRoutes: false)
        XCTAssertNotNil(host.passthroughProfileProvider)
        XCTAssertNil(local.passthroughProfileProvider)

        host.install(local.backendSnapshot)

        XCTAssertNotNil(
            host.passthroughProfileProvider,
            "a local engine must not take the host's cloud passthrough with it")
        XCTAssertNotNil(host.unknownModelProbe)
        XCTAssertEqual(host.modelId, "org/local", "who answers still changed")
    }

    func testBackendThatDeclaresItsOwnRoutesKeepsThem() {
        let host = server(modelId: "info-space", withCloudRoutes: true)
        let other = server(modelId: "org/other", withCloudRoutes: true)
        host.install(other.backendSnapshot)
        XCTAssertNotNil(host.passthroughProfileProvider)
        XCTAssertEqual(host.modelId, "org/other")
    }
}
