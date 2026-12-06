import XCTest
@testable import SimiGo

/// Gap measured 2026-11-10: after llama.cpp fails to start (`❌ llama.cpp 异常退出 (Exit Code: 6)`
/// → `❌ 启动失败: 服务启动超时`) there is no listener on port 8000 any more — `/mcp` disappears
/// entirely until the app restarts.
///
/// The cause is not "the model did not start": `internalStart` calls `stop()` on the information
/// space host on entry (the model wants that port), and the failure path never puts it back.
/// With no model, `/mcp` and IS read/write should stay available — as `stopModelService()` does.
final class ServiceHostFallbackTests: XCTestCase {

    /// Covers "the first failing leg hit" (path missing). The engine-start catch leg uses the
    /// same fallback, but making the engine fail really needs a runnable engine or a broken model —
    /// for the regular suite; that leg's evidence is the 15:28 field log, not this test.
    @MainActor
    func testFailedModelStartLeavesTheInformationSpaceHostServing() async throws {
        let service = Service.shared
        let port = Int(try GGUFRestFixture.freePort())
        service.configureLocalNode(port: port)
        addTeardownBlock { @MainActor in await service.stop() }

        await service.startInformationSpaceService()
        XCTAssertEqual(
            service.hostMode, .informationSpace,
            "precondition: the information-space host owns the port")
        try GGUFRestFixture.waitUntilListening(port: port)

        await service.start(path: "/tmp/absent-\(UUID().uuidString).gguf")

        XCTAssertEqual(
            service.hostMode, .informationSpace,
            "a failed model start must leave the host on port \(port), not an empty port")
        XCTAssertNoThrow(
            try GGUFRestFixture.waitUntilListening(port: port),
            "the MCP/IS surface must survive a failed model load")
        XCTAssertTrue(
            service.status.contains("信息空间"),
            "status must still name what is actually serving; got: \(service.status)")
        XCTAssertTrue(
            service.status.contains("模型启动失败"),
            "status must keep the failure reason instead of hiding it; got: \(service.status)")
    }
}
