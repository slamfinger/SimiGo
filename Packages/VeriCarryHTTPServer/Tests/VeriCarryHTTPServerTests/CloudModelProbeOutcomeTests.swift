import Foundation
import XCTest

@testable import VeriCarryHTTPServer

/// On-demand cloud model probing: a provider that could not be asked must not
/// turn into a cached 404, while a completed list that omits the id may.
final class CloudModelProbeOutcomeTests: XCTestCase {
    /// A probe that never got a list is not evidence about the model name. It
    /// must not be negative-cached: the next request retries and can succeed.
    func testTransientProbeFailureIsNotCachedAndNextRequestAdmits() async {
        let target = "deepseek-v4.1-flash-1214"
        let routes = CloudAPIRouteRegistry()
        let profile = CloudAPIProfile(
            id: "provider-a", name: "Provider A",
            baseURL: "https://api.example.com/v1", model: "fallback-model")
        routes.configuredProfiles = { [profile] }
        routes.credentialReader = { _ in "test-key" }
        let script = ProbeScript(responses: [
            .failure(ProbeScriptError.offline),
            .success([ProbedCloudModel(id: target, contextWindow: nil)]),
        ])
        routes.profileModelLoader = { _, _ in try await script.next() }

        let first = await routes.probe(modelID: target)
        XCTAssertEqual(first, .unavailable(reason: "Provider A: offline"))
        XCTAssertFalse(routes.contains(modelID: target))

        let second = await routes.probe(modelID: target)
        XCTAssertEqual(second, .listed)
        XCTAssertTrue(routes.contains(modelID: target))
        let calls = await script.calls
        XCTAssertEqual(calls, 2, "a failed probe must be retried on the next request")
    }

    /// A completed list that omits the id is definitive and stays cached for the
    /// refusal window: retrying a typo does not hit the provider every turn.
    func testCompletedListWithoutModelIsNegativeCached() async {
        let target = "deepseek-v4.1-flash-1214"
        let routes = CloudAPIRouteRegistry()
        let profile = CloudAPIProfile(
            id: "provider-a", name: "Provider A",
            baseURL: "https://api.example.com/v1", model: "fallback-model")
        routes.configuredProfiles = { [profile] }
        routes.credentialReader = { _ in "test-key" }
        let script = ProbeScript(responses: [
            .success([ProbedCloudModel(id: "other-model", contextWindow: nil)]),
        ])
        routes.profileModelLoader = { _, _ in try await script.next() }

        let first = await routes.probe(modelID: target)
        XCTAssertEqual(first, .notListed)
        let second = await routes.probe(modelID: target)
        XCTAssertEqual(second, .notListed)
        let calls = await script.calls
        XCTAssertEqual(calls, 1, "a completed list's miss is cached")
    }

    /// When one configured provider could not be asked and another list omits
    /// the id, the aggregate is unavailable rather than a false "not listed".
    func testPartialProviderFailureIsUnavailableNotNotListed() async {
        let target = "deepseek-v4.1-flash-1214"
        let routes = CloudAPIRouteRegistry()
        let failing = CloudAPIProfile(
            id: "provider-a", name: "Provider A",
            baseURL: "https://api.example.com/v1", model: "fallback-a")
        let listing = CloudAPIProfile(
            id: "provider-b", name: "Provider B",
            baseURL: "https://api.other.example.com/v1", model: "fallback-b")
        routes.configuredProfiles = { [failing, listing] }
        routes.credentialReader = { _ in "test-key" }
        routes.profileModelLoader = { profile, _ in
            if profile.id == failing.id {
                throw ProbeScriptError.offline
            }
            return [ProbedCloudModel(id: "other-model", contextWindow: nil)]
        }

        let outcome = await routes.probe(modelID: target)
        guard case .unavailable(let reason) = outcome else {
            return XCTFail("expected unavailable, got \(outcome)")
        }
        XCTAssertTrue(reason.contains("Provider A"))
        XCTAssertFalse(routes.contains(modelID: target))
    }

    /// A refresh installs a new table; an earlier negative observation must not
    /// survive it and suppress a model the new table knows about.
    func testInstallClearsNegativeCache() async throws {
        let target = "deepseek-v4.1-flash-1214"
        let routes = CloudAPIRouteRegistry()
        let profile = CloudAPIProfile(
            id: "provider-a", name: "Provider A",
            baseURL: "https://api.example.com/v1", model: "fallback-model")
        routes.configuredProfiles = { [profile] }
        routes.credentialReader = { _ in "test-key" }
        let script = ProbeScript(responses: [
            .success([ProbedCloudModel(id: "other-model", contextWindow: nil)]),
            .success([ProbedCloudModel(id: target, contextWindow: nil)]),
        ])
        routes.profileModelLoader = { _, _ in try await script.next() }

        let miss = await routes.probe(modelID: target)
        XCTAssertEqual(miss, .notListed)

        routes.install([
            try CloudAPIGenerationProvider(
                profile: profile, apiKey: "test-key", model: "other-model"),
        ])
        let afterRefresh = await routes.probe(modelID: target)
        XCTAssertEqual(afterRefresh, .listed)
        let calls = await script.calls
        XCTAssertEqual(calls, 2)
    }
}

private enum ProbeScriptError: LocalizedError {
    case offline

    var errorDescription: String? { "offline" }
}

/// Hands out scripted provider lists in order and counts how many times the
/// registry asked. Actor-confined so the `@Sendable` loader closure is safe.
private actor ProbeScript {
    private var responses: [Result<[ProbedCloudModel], ProbeScriptError>]
    private(set) var calls = 0

    init(responses: [Result<[ProbedCloudModel], ProbeScriptError>]) {
        self.responses = responses
    }

    func next() throws -> [ProbedCloudModel] {
        calls += 1
        guard !responses.isEmpty else { return [] }
        return try responses.removeFirst().get()
    }
}
