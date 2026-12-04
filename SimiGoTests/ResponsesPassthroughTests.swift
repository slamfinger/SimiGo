import Foundation
import XCTest

@testable import SimiGo

/// The relay must hand back the upstream's own bytes and read only the events the
/// ledger needs. These tests pin both halves.
final class ResponsesPassthroughTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PassthroughStubURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        PassthroughStubURLProtocol.responder = nil
        session = nil
        super.tearDown()
    }

    func testForwardsBytesVerbatimAndAccumulatesText() async throws {
        let body = """
            event:response.created
            data:{"type":"response.created","response":{"id":"resp_1"}}

            event:response.output_text.delta
            data:{"type":"response.output_text.delta","delta":"hello"}

            event:response.output_text.delta
            data:{"type":"response.output_text.delta","delta":" world"}

            event:response.completed
            data:{"type":"response.completed","response":{"id":"resp_1"}}

            """
        PassthroughStubURLProtocol.responder = { _ in
            (200, Data(body.utf8))
        }

        let forwarded = Locked<Data>(Data())
        let deltas = Locked<[String]>([])
        let summary = try await ResponsesPassthrough.relay(
            request: request(),
            session: session,
            forward: { chunk in forwarded.mutate { $0.append(chunk) } },
            onTextDelta: { delta in deltas.mutate { $0.append(delta) } })

        XCTAssertEqual(summary.text, "hello world")
        XCTAssertTrue(summary.finished)
        XCTAssertTrue(summary.toolCalls.isEmpty)
        XCTAssertEqual(String(decoding: forwarded.value, as: UTF8.self), body)
        XCTAssertEqual(deltas.value, ["hello", " world"])
    }

    func testCustomToolCallBecomesOneLedgerRow() async throws {
        let body = """
            data:{"type":"response.output_item.done","item":{"type":"custom_tool_call","call_id":"call_1","name":"apply_patch","input":"*** Begin Patch"}}

            data:{"type":"response.completed","response":{"id":"resp_2"}}

            """
        PassthroughStubURLProtocol.responder = { _ in
            (200, Data(body.utf8))
        }

        var seen: ParsedToolCall?
        let summary = try await ResponsesPassthrough.relay(
            request: request(),
            session: session,
            forward: { _ in },
            onToolCall: { seen = $0 })

        XCTAssertEqual(summary.toolCalls.count, 1)
        let call = try XCTUnwrap(summary.toolCalls.first)
        XCTAssertEqual(call.id, "call_1")
        XCTAssertEqual(call.name, "apply_patch")
        XCTAssertEqual(call.arguments["input"], .string("*** Begin Patch"))
        XCTAssertEqual(seen?.name, "apply_patch")
        XCTAssertTrue(summary.finished)
    }

    func testUpstreamErrorIsReportedNotSwallowed() async {
        PassthroughStubURLProtocol.responder = { _ in (503, Data()) }
        do {
            _ = try await ResponsesPassthrough.relay(
                request: request(), session: session, forward: { _ in })
            XCTFail("a 503 must surface, not read as an empty answer")
        } catch {
            XCTAssertEqual(error as? ResponsesPassthrough.Failure, .upstreamStatus(503))
        }
    }

    private func request() -> URLRequest {
        var request = URLRequest(url: URL(string: "https://example.test/v1/responses")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"m","input":"hi"}"#.utf8)
        return request
    }
}

final class PassthroughStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let responder = Self.responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, body) = responder(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
