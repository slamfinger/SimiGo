import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

@testable import ExternalBrain

final class GatewayExternalSourceTests: XCTestCase {
    private final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var handler:
            ((URLRequest) throws -> (Int, [String: String], Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(
                    self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (status, headers, data) = try handler(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: status,
                    httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(
                    self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private var source: GatewayExternalSource!
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: configuration)
        source = GatewayExternalSource(
            configuration: .init(
                baseURL: URL(string: "http://127.0.0.1:8787")!,
                token: "test-token",
                maxSources: 3, timeoutSeconds: 30),
            session: session)
    }

    override func tearDown() {
        StubProtocol.handler = nil
        session.invalidateAndCancel()
        super.tearDown()
    }

    private let reply = Data("""
    {"answer": "It shipped: https://example.com/a",
     "sources": [{"url": "https://example.com/a", "title": "A",
                  "fetched_at": "2026-12-06T06:30:00.123456+00:00"}],
     "model": "codex", "task_id": "thread-9"}
    """.utf8)

    func testSendsTheInternalScopeAndDecodesTheMaterial() async throws {
        var seen: URLRequest?
        StubProtocol.handler = { request in
            seen = request
            return (200, ["Content-Type": "application/json"], self.reply)
        }

        let material = try await source.query("  what shipped?  ")

        XCTAssertEqual(seen?.httpMethod, "POST")
        XCTAssertEqual(
            seen?.url?.absoluteString, "http://127.0.0.1:8787/v1/research")
        XCTAssertEqual(
            seen?.value(forHTTPHeaderField: "X-VeriCarry-Request-Scope"), "internal")
        XCTAssertEqual(
            seen?.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertEqual(material.text, "It shipped: https://example.com/a")
        XCTAssertEqual(material.citations.count, 1)
        XCTAssertEqual(material.citations[0].title, "A")
        XCTAssertEqual(material.provenance.query, "what shipped?")
        XCTAssertEqual(material.provenance.taskID, "thread-9")
        XCTAssertEqual(material.provenance.executionIdentity, "codex")
        XCTAssertEqual(
            material.provenance.endpoint,
            "http://127.0.0.1:8787/v1/research")
    }

    func testAnEmptyAnswerIsAMalformedReply() async {
        StubProtocol.handler = { _ in
            (200, [:], Data("""
            {"answer": " ", "sources": [
              {"url": "https://example.com/a", "title": "A",
               "fetched_at": "2026-12-06T06:30:00+00:00"}],
             "model": "codex", "task_id": ""}
            """.utf8))
        }
        do {
            _ = try await source.query("q")
            XCTFail("expected a malformed reply")
        } catch let error as ExternalBrainError {
            XCTAssertEqual(error, .malformedReply("empty answer"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testOnlyHttpSourcesWithAFetchTimeSurvive() async throws {
        StubProtocol.handler = { _ in
            (200, [:], Data("""
            {"answer": "see ftp://example.com/a and https://example.com/b",
             "sources": [
               {"url": "ftp://example.com/a", "title": "A",
                "fetched_at": "2026-12-06T06:30:00+00:00"},
               {"url": "https://example.com/b", "title": "",
                "fetched_at": "2026-12-06T06:30:00+00:00"}],
             "model": "codex", "task_id": "t"}
            """.utf8))
        }
        let material = try await source.query("q")
        XCTAssertEqual(material.citations.map(\.url), ["https://example.com/b"])
        XCTAssertEqual(material.citations[0].title, "example.com")
    }

    func testAGatewayErrorCarriesItsMessage() async {
        StubProtocol.handler = { _ in
            (502, [:], Data(#"{"error":"no source could be verified"}"#.utf8))
        }
        do {
            _ = try await source.query("q")
            XCTFail("expected a gateway error")
        } catch let error as ExternalBrainError {
            XCTAssertEqual(
                error, .gateway(status: 502, message: "no source could be verified"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testAURLWithoutAHostIsNotACitation() async {
        StubProtocol.handler = { _ in
            (200, [:], Data("""
            {"answer": "see https:example.com/x",
             "sources": [{"url": "https:example.com/x", "title": "X",
                          "fetched_at": "2026-12-06T06:30:00+00:00"}],
             "model": "codex", "task_id": "t"}
            """.utf8))
        }
        do {
            _ = try await source.query("q")
            XCTFail("expected no verifiable source")
        } catch let error as ExternalBrainError {
            XCTAssertEqual(error, .noVerifiableSources)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testCitationsAreBoundedByMaxSources() async throws {
        let sources = (1...5).map {
            "{\"url\": \"https://example.com/\($0)\", \"title\": \"S\($0)\", "
                + "\"fetched_at\": \"2026-12-06T06:30:00+00:00\"}"
        }.joined(separator: ",")
        StubProtocol.handler = { _ in
            (200, [:], Data("""
            {"answer": "five sources", "sources": [\(sources)],
             "model": "codex", "task_id": "t"}
            """.utf8))
        }
        let material = try await source.query("q")
        XCTAssertEqual(material.citations.count, 3)
    }

    func testTheSynchronousPathDecodesTheSameMaterial() throws {
        StubProtocol.handler = { _ in
            (200, ["Content-Type": "application/json"], self.reply)
        }
        let material = try source.querySynchronously("what shipped?")
        XCTAssertEqual(material.text, "It shipped: https://example.com/a")
        XCTAssertEqual(material.citations.map(\.url), ["https://example.com/a"])
        XCTAssertEqual(material.provenance.taskID, "thread-9")
    }

    func testDateParserAcceptsBothGatewayForms() {
        XCTAssertNotNil(GatewayExternalSource.parseDate(
            "2026-12-06T06:30:00.123456+00:00"))
        XCTAssertNotNil(GatewayExternalSource.parseDate(
            "2026-12-06T06:30:00+00:00"))
    }
}
