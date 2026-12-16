import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VeriCarryPlatformSockets
import XCTest

@testable import VeriCarryHeadless

final class VeriCarryHeadlessTests: XCTestCase {
    private let environment = [
        "VERICARRY_UPSTREAM_BASE_URL": "https://api.example.com/v1",
        "VERICARRY_UPSTREAM_API_KEY": "secret",
    ]

    func testConfigurationRequiresKeyAndSafeUpstream() {
        var missingKey = environment
        missingKey.removeValue(forKey: "VERICARRY_UPSTREAM_API_KEY")
        XCTAssertThrowsError(try HeadlessConfiguration(environment: missingKey))
        var insecure = environment
        insecure["VERICARRY_UPSTREAM_BASE_URL"] = "http://api.example.com/v1"
        XCTAssertThrowsError(try HeadlessConfiguration(environment: insecure))
        insecure["VERICARRY_UPSTREAM_BASE_URL"] = "http://127.0.0.1:8787/v1"
        XCTAssertNoThrow(try HeadlessConfiguration(environment: insecure))
    }

    func testHealthAndModelListOnLoopback() async throws {
        try await withConfiguredServer(environment: environment) { port, session in
            StubProtocol.handler = { request in
                XCTAssertEqual(request.url?.path, "/v1/models")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
                return (200, ["Content-Type": "application/json"],
                        Data(#"{"data":[{"id":"m"}]}"#.utf8))
            }
            let health = try await self.get("http://127.0.0.1:\(port)/health", session: session)
            XCTAssertEqual(health.0, 200)
            XCTAssertEqual(health.1, Data(#"{"status":"ok"}"#.utf8))
            let models = try await self.get("http://127.0.0.1:\(port)/v1/models", session: session)
            XCTAssertEqual(models.0, 200)
            XCTAssertEqual(models.1, Data(#"{"data":[{"id":"m"}]}"#.utf8))
        }
    }

    func testChatRelayOverridesModelAndPreservesUpstreamErrors() async throws {
        var environment = self.environment
        environment["VERICARRY_UPSTREAM_MODEL"] = "forced"
        try await withConfiguredServer(environment: environment) { port, session in
            StubProtocol.handler = { request in
                XCTAssertEqual(request.url?.path, "/v1/chat/completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
                let body = try JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Any]
                XCTAssertEqual(body?["model"] as? String, "forced")
                return (200, [:], Data(#"{"id":"reply","choices":[]}"#.utf8))
            }
            let result = try await self.post(
                "http://127.0.0.1:\(port)/v1/chat/completions", session: session,
                body: Data(#"{"model":"m","messages":[]}"#.utf8))
            XCTAssertEqual(result.0, 200)
        }
    }

    func testStreamingResponsesAreForwarded() async throws {
        let stream = Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\ndata: [DONE]\n\n".utf8)
        let upstream = try PlatformSockets.listen(port: 0)
        defer { PlatformSockets.close(upstream) }
        let upstreamTask = Task {
            guard let connection = await Task.detached(operation: { PlatformSockets.accept(upstream) }).value else {
                return
            }
            defer { PlatformSockets.close(connection) }
            _ = await Task.detached(operation: { receiveRequest(connection: connection) }).value
            let header = Data(("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                + "Content-Length: \(stream.count)\r\nConnection: close\r\n\r\n").utf8)
            var response = header
            response.append(stream)
            response.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let pointer = buffer.baseAddress!.advanced(by: offset)
                    let sent = PlatformSockets.send(connection, bytes: pointer, count: buffer.count - offset)
                    guard sent > 0 else { return }
                    offset += sent
                }
            }
        }
        var environment = self.environment
        environment["VERICARRY_UPSTREAM_BASE_URL"] = "http://127.0.0.1:\(PlatformSockets.port(of: upstream)!)/v1"
        try await withConfiguredServer(environment: environment) { port, session in
            let result = try await post(
                "http://127.0.0.1:\(port)/v1/responses", session: session,
                body: Data(#"{"model":"m","stream":true}"#.utf8))
            XCTAssertEqual(result.0, 200)
            XCTAssertEqual(result.1, stream)
        }
        await upstreamTask.value
    }

    func testMessagesEndpointAndErrorStatusArePreserved() async throws {
        try await withConfiguredServer(environment: environment) { port, session in
            StubProtocol.handler = { request in
                XCTAssertEqual(request.url?.path, "/v1/messages")
                return (429, [:], Data(#"{"error":"quota"}"#.utf8))
            }
            let result = try await post(
                "http://127.0.0.1:\(port)/v1/messages", session: session,
                body: Data(#"{"model":"m","max_tokens":10}"#.utf8))
            XCTAssertEqual(result.0, 429)
            XCTAssertEqual(result.1, Data(#"{"error":"quota"}"#.utf8))
        }
    }

    func testRequestParserRejectsAmbiguousFramingAndOversizedBodies() throws {
        let invalidRequests = [
            "POST /v1/responses HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
            "POST /v1/responses HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
            "POST /v1/responses HTTP/1.1\r\nContent-Length: 1048577\r\n\r\n",
            "GET /health HTTP/1.1\r\nHost: localhost",
        ]
        for text in invalidRequests {
            XCTAssertThrowsError(try parseRequest(Data(text.utf8)))
        }
        let valid = try parseRequest(Data("GET /health?probe=1 HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        XCTAssertEqual(valid.path, "/health")
        XCTAssertTrue(valid.body.isEmpty)
    }

    private func withConfiguredServer(
        environment: [String: String], body: (UInt16, URLSession) async throws -> Void
    ) async throws {
        var environment = environment
        environment["VERICARRY_HEADLESS_PORT"] = String(freePort())
        let configuration = try HeadlessConfiguration(environment: environment)
        let session = URLSession(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubProtocol.self]
            return configuration
        }())
        let server = LoopbackHTTPServer(configuration: configuration, session: session)
        let task = Task { try await server.run() }
        defer { task.cancel() }
        try await body(configuration.port, session)
    }

    private func freePort() -> UInt16 {
        let descriptor = try! PlatformSockets.listen(port: 0)
        defer { PlatformSockets.close(descriptor) }
        return PlatformSockets.port(of: descriptor)!
    }

    private func get(_ url: String, session: URLSession) async throws -> (Int, Data) {
        try await request(url, session: session, method: "GET", body: nil)
    }

    private func post(_ url: String, session: URLSession, body: Data) async throws -> (Int, Data) {
        try await request(url, session: session, method: "POST", body: body)
    }

    private func request(
        _ url: String, session: URLSession, method: String, body: Data?
    ) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

private func requestBody(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    while true {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    return data
}

private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.example.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else { return }
        do {
            let (status, headers, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
