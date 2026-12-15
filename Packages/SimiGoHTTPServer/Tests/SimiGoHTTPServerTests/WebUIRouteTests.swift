import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import SimiGoInferenceHost
import SimiGoPlatformSockets
import LOCALBCore
@testable import SimiGoHTTPServer

/// The portable shell's page: `/ui` plus its two assets.
///
/// The claim under test is not "there is HTML". It is that the page is served
/// from the same listener the operator is already running, that it is exactly
/// the bytes in the repository, and that it does not exist anywhere a browser
/// could reach it without being the operator.
final class WebUIRouteTests: XCTestCase {
    // MARK: - The table

    /// `/ui` is its own policy, not `open` and not `protected`: it has no
    /// permission bit because no Agent may read it, and it is not open because
    /// `open` means "served to anyone who can reach the port".
    func testThePageIsItsOwnPolicyAndOnlyOverGetOrHead() {
        for path in ["/ui", "/ui/", "/ui/app.js", "/ui/app.css"] {
            for method in ["GET", "HEAD"] {
                XCTAssertEqual(
                    HTTPServer.localbRoutePolicy(forMethod: method, routePath: path),
                    .operatorSurface(reason: "UI_LOOPBACK_PLAINTEXT_ONLY"),
                    "\(method) \(path) must be the operator surface")
            }
        }
        // A page request that could mutate is refused by the table, not by an
        // `if` inside a handler: the guard against browser-origin requests
        // already blocks same-origin POST, so nothing here may be POSTable.
        for method in ["POST", "PUT", "DELETE", "PATCH"] {
            guard case .denied = HTTPServer.localbRoutePolicy(
                forMethod: method, routePath: "/ui")
            else {
                return XCTFail("\(method) /ui must be denied")
            }
        }
    }

    /// The unknown-asset answer is a 404 from the handler, and the table still
    /// names it: an asset name is not a filesystem path.
    func testAnUnknownAssetUnderThePrefixIsNotAFileLookup() {
        XCTAssertNil(WebUIAssets.asset(forPath: "/ui/../config.json"))
        XCTAssertNil(WebUIAssets.asset(forPath: "/ui/nope.js"))
        XCTAssertNotNil(WebUIAssets.asset(forPath: "/ui"))
        XCTAssertNotNil(WebUIAssets.asset(forPath: "/ui/app.js"))
        XCTAssertNotNil(WebUIAssets.asset(forPath: "/ui/app.css"))
    }

    /// A search hit carries `item_id = object:<sha256>`, and the contract tells an
    /// Agent to read it back with `?id=<item_id>`. The object table is keyed by the
    /// bare digest, so the door has to accept the spelling the Agent was handed —
    /// otherwise every "read the whole object" step in the protocol 404s.
    func testTheObjectDoorAcceptsTheItemIDTheContractHandsOut() {
        let digest = "13d92c7c3c2a805297b487289d55830e046179cb547077bae398532540fa6922"
        XCTAssertEqual(
            HTTPServer.objectIDArgument("object:\(digest)"), digest)
        // The bare digest an operator reads off a log still works.
        XCTAssertEqual(HTTPServer.objectIDArgument(digest), digest)
        // Only that prefix is stripped: a turn item has no object of its own.
        XCTAssertEqual(
            HTTPServer.objectIDArgument("turn:abc"), "turn:abc")
    }

    // MARK: - The bytes

    func testLoopbackPlaintextServesThePageAndItsAssets() async throws {
        let port = try reservePort()
        let server = try makeServer(port: port)
        try server.start()
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!

        let (page, pageResponse) = try await URLSession.shared.data(
            from: base.appendingPathComponent("ui"))
        let http = try XCTUnwrap(pageResponse as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        // The served page is the repository's page, byte for byte.
        XCTAssertEqual(String(decoding: page, as: UTF8.self), WebUIAssets.index)
        XCTAssertEqual(
            http.value(forHTTPHeaderField: "Content-Type"),
            "text/html; charset=utf-8")
        let csp = http.value(forHTTPHeaderField: "Content-Security-Policy") ?? ""
        XCTAssertTrue(csp.contains("default-src 'none'"), csp)
        XCTAssertFalse(csp.contains("unsafe-inline"), csp)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(
            http.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")

        let (script, scriptResponse) = try await URLSession.shared.data(
            from: base.appendingPathComponent("ui/app.js"))
        XCTAssertEqual((scriptResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: script, as: UTF8.self), WebUIAssets.script)
        XCTAssertEqual(
            (scriptResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"),
            "text/javascript; charset=utf-8")

        let (style, styleResponse) = try await URLSession.shared.data(
            from: base.appendingPathComponent("ui/app.css"))
        XCTAssertEqual(styleResponse.statusCodeOrZero, 200)
        XCTAssertEqual(String(decoding: style, as: UTF8.self), WebUIAssets.stylesheet)

        let (missing, missingResponse) = try await URLSession.shared.data(
            from: base.appendingPathComponent("ui/absent.js"))
        XCTAssertEqual(missingResponse.statusCodeOrZero, 404)
        XCTAssertTrue(
            String(decoding: missing, as: UTF8.self).contains("UI_ASSET_NOT_FOUND"))
    }

    /// `HEAD` answers the head of the same document and no body — a browser
    /// uses it to decide whether the page changed.
    func testHeadAnswersTheSameLengthWithNoBody() async throws {
        let port = try reservePort()
        let server = try makeServer(port: port)
        try server.start()
        defer { server.stop() }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/ui")!)
        request.httpMethod = "HEAD"
        let (body, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(body.count, 0)
        XCTAssertEqual(
            http.value(forHTTPHeaderField: "Content-Length"),
            "\(WebUIAssets.index.utf8.count)")
    }

    // MARK: - Where it does not exist

    /// The page is refused on a TLS listener, in words: a browser cannot run
    /// the challenge → proof → consume ceremony, so a page whose fetches all
    /// fail would be worse than a named refusal.
    func testASecureListenerDoesNotServeThePage() throws {
        #if canImport(COpenSSL)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ui-tls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let identity = try LOCALBTransportIdentityStore(rootDirectory: root).loadOrCreate()

        let port = try reservePort()
        let server = try makeServer(port: port)
        server.configureLOCALBSecurityMode(.secure)
        server.configureLOCALBTransport(identity: identity)
        try server.start()
        defer { server.stop() }

        let answer = try TLSTestClient.httpGet(port: UInt16(port), path: "/ui")
        XCTAssertTrue(answer.response.hasPrefix("HTTP/1.1 403"), answer.response)
        XCTAssertTrue(
            answer.body.contains("UI_LOOPBACK_PLAINTEXT_ONLY"),
            answer.body)
        #else
        throw XCTSkip("the socket listener terminates TLS only where OpenSSL is importable")
        #endif
    }

    // MARK: - Scaffold

    private func makeServer(port: Int) throws -> HTTPServer {
        let server = HTTPServer(
            port: port,
            modelId: "web-ui-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("unused")
                return GenerationResult(text: "unused", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        return server
    }

    private func reservePort() throws -> Int {
        let reservation = try PlatformSockets.listen(port: 0)
        guard let port = PlatformSockets.port(of: reservation) else {
            PlatformSockets.close(reservation)
            throw XCTSkip("could not reserve a local port")
        }
        PlatformSockets.close(reservation)
        return Int(port)
    }
}

private extension URLResponse {
    var statusCodeOrZero: Int { (self as? HTTPURLResponse)?.statusCode ?? 0 }
}
