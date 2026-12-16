import Foundation
import XCTest

@testable import VeriCarry

final class CloudAPIRuntimeTests: XCTestCase {
    /// A cloud route id is the vendor's model name (owner 2026-12-02 removed the `cloud:` prefix).
    /// Local ids avoid collision by shape: always HF `org/name`, always with a `/`.
    func testCloudRouteRegistryPublishesAndRemovesBareModelName() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        let provider = try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        let routes = CloudAPIRouteRegistry()

        XCTAssertTrue(routes.modelEntries.isEmpty)
        XCTAssertFalse(routes.contains(modelID: "reasoning-model"))

        routes.install(provider)
        XCTAssertEqual(routes.modelIDs, ["reasoning-model"])
        XCTAssertEqual(routes.defaultModelID, "reasoning-model")
        XCTAssertTrue(routes.contains(modelID: "reasoning-model"))
        let entry = try XCTUnwrap(routes.modelEntries.first)
        XCTAssertEqual(entry["id"] as? String, "reasoning-model")
        let vericarry = try XCTUnwrap(entry["vericarry"] as? [String: Any])
        XCTAssertEqual(vericarry["runtime"] as? String, "cloud_api")
        XCTAssertEqual(vericarry["kv_representation"] as? String, "unsupported")
        XCTAssertEqual(vericarry["local_kv_continuation"] as? Bool, false)

        routes.install(nil)
        XCTAssertTrue(routes.modelEntries.isEmpty)
        XCTAssertFalse(routes.contains(modelID: "reasoning-model"))
    }

    func testCloudCancellationDoesNotFallThroughForLocalRequestIDs() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        let provider = try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        let routes = CloudAPIRouteRegistry()
        routes.install(provider)

        XCTAssertFalse(routes.cancel(requestId: "local-runtime-request"))
        XCTAssertEqual(routes.activeRequestCount, 0)
        XCTAssertEqual(provider.activeRequestCount, 0)
    }

    func testProfileAppendsChatCompletionsToConfiguredPrefix() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/provider/v1/",
            model: "reasoning-model")

        XCTAssertEqual(
            try profile.chatCompletionsURL().absoluteString,
            "https://api.example.com/provider/v1/chat/completions")
        XCTAssertNoThrow(try profile.validate())
    }

    func testProfileRejectsInsecureRemoteHTTPButAllowsLoopbackDevelopmentEndpoint() throws {
        let remote = CloudAPIProfile(
            baseURL: "http://api.example.com/v1",
            model: "test-model")
        XCTAssertThrowsError(try remote.chatCompletionsURL()) { error in
            XCTAssertEqual(error as? CloudAPIProfileError, .insecureBaseURL)
        }

        let local = CloudAPIProfile(
            baseURL: "http://127.0.0.1:8080/v1",
            model: "test-model")
        XCTAssertEqual(
            try local.chatCompletionsURL().absoluteString,
            "http://127.0.0.1:8080/v1/chat/completions")
    }
}
