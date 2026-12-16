import Foundation
import XCTest

@testable import VeriCarry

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
        let refusal = Data(#"{"error":{"message":"model_not_found"}}"#.utf8)
        PassthroughStubURLProtocol.responder = { _ in (503, refusal) }
        do {
            _ = try await ResponsesPassthrough.relay(
                request: request(), session: session, forward: { _ in })
            XCTFail("a 503 must surface, not read as an empty answer")
        } catch {
            // The provider's own body travels with the status: a rewritten error
            // hides the reason the provider named.
            XCTAssertEqual(
                error as? ResponsesPassthrough.Failure,
                .upstreamStatus(503, refusal))
        }
    }

    /// The whole-body relay reads the same facts the event tap reads: text,
    /// one row per call, and a terminal status.
    func testWholeResponsesBodyReadsTextAndCalls() {
        let body = Data("""
            {"id":"resp_1","status":"completed","output":[
              {"type":"message","role":"assistant","content":[
                {"type":"output_text","text":"hello "},
                {"type":"output_text","text":"world"}]},
              {"type":"function_call","call_id":"call_1","name":"read_file",
               "arguments":"{\\"path\\":\\"a.swift\\"}"},
              {"type":"custom_tool_call","call_id":"call_2","name":"apply_patch",
               "input":"*** Begin Patch"}]}
            """.utf8)

        let summary = ResponsesPassthrough.summarizeResponsesBody(body)

        XCTAssertEqual(summary.text, "hello world")
        XCTAssertTrue(summary.finished)
        XCTAssertEqual(summary.toolCalls.map(\.name), ["read_file", "apply_patch"])
        XCTAssertEqual(summary.toolCalls.first?.arguments["path"], .string("a.swift"))
        XCTAssertEqual(
            summary.toolCalls.last?.arguments["input"], .string("*** Begin Patch"))
    }

    /// An unfinished body must settle as unconfirmed, not as a complete answer.
    func testWholeResponsesBodyWithoutStatusIsUnfinished() {
        let body = Data(#"{"id":"resp_1","output":[]}"#.utf8)
        XCTAssertFalse(ResponsesPassthrough.summarizeResponsesBody(body).finished)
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
