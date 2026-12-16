import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct OpenAIRelay: Sendable {
    let configuration: HeadlessConfiguration
    let session: URLSession

    func handle(_ request: HTTPRequest, writer: HTTPResponseWriter) async {
        do {
            switch (request.method, request.path) {
            case ("GET", "/v1/models"):
                try await models(writer: writer)
            case ("POST", "/v1/chat/completions"):
                try await completion(request, writer: writer, upstreamPath: "chat/completions")
            case ("POST", "/v1/responses"):
                try await completion(request, writer: writer, upstreamPath: "responses")
            case ("POST", "/v1/messages"):
                try await completion(request, writer: writer, upstreamPath: "messages")
            default:
                writer.respond(status: 404, body: Data(#"{"error":"not_found"}"#.utf8))
            }
        } catch let error as HeadlessError {
            switch error {
            case let .upstreamStatus(status, body):
                writer.respond(status: status, body: body)
            default:
                writer.respond(status: 502, body: Data(#"{"error":"upstream_unavailable"}"#.utf8))
            }
        } catch {
            writer.respond(status: 502, body: Data(#"{"error":"upstream_unavailable"}"#.utf8))
        }
    }

    private func models(writer: HTTPResponseWriter) async throws {
        var request = URLRequest(url: configuration.upstreamBaseURL.appendingPathComponent("models"))
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        writer.respond(status: status, contentType: "application/json", body: data)
    }

    private func completion(
        _ request: HTTPRequest, writer: HTTPResponseWriter, upstreamPath: String
    ) async throws {
        let body = try requestBody(request.body)
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let streaming = object.flatMap { $0["stream"] as? Bool } ?? false
        var upstream = URLRequest(url: configuration.upstreamBaseURL.appendingPathComponent(upstreamPath))
        upstream.httpMethod = "POST"
        upstream.httpBody = body
        upstream.setValue(requestHeader(request.headers, "content-type") ?? "application/json",
                          forHTTPHeaderField: "Content-Type")
        upstream.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")

        if streaming {
            try await stream(upstream, writer: writer)
        } else {
            let (data, response) = try await session.data(for: upstream)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 502
            writer.respond(status: status, contentType: "application/json", body: data)
        }
    }

    private func stream(_ request: URLRequest, writer: HTTPResponseWriter) async throws {
        #if canImport(FoundationNetworking)
        // shortcut: corelibs Foundation has no `URLSession.bytes`. Buffer the
        // upstream body and relay it as one chunk: the wire bytes are identical,
        // only the first-token latency differs. Replace when async bytes land.
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HeadlessError.upstreamStatus(502, Data())
        }
        guard http.statusCode == 200 else {
            throw HeadlessError.upstreamStatus(http.statusCode, data.prefix(64 * 1024))
        }
        writer.begin(status: 200, headers: [
            "Content-Type": http.value(forHTTPHeaderField: "Content-Type") ?? "text/event-stream",
            "Cache-Control": "no-cache",
            "Transfer-Encoding": "chunked",
        ])
        if !data.isEmpty { writer.chunk(data) }
        writer.finish()
        #else
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HeadlessError.upstreamStatus(502, Data())
        }
        guard http.statusCode == 200 else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 64 * 1024 { break }
            }
            throw HeadlessError.upstreamStatus(http.statusCode, body)
        }
        writer.begin(status: 200, headers: [
            "Content-Type": http.value(forHTTPHeaderField: "Content-Type") ?? "text/event-stream",
            "Cache-Control": "no-cache",
            "Transfer-Encoding": "chunked",
        ])
        var pending = Data()
        pending.reserveCapacity(16 * 1024)
        for try await byte in bytes {
            pending.append(byte)
            if pending.count >= 16 * 1024 {
                writer.chunk(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        if !pending.isEmpty { writer.chunk(pending) }
        writer.finish()
        #endif
    }

    private func requestBody(_ body: Data) throws -> Data {
        guard !configuration.model.isEmpty else { return body }
        guard var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw HeadlessError.invalidRequest("request body must be a JSON object")
        }
        object["model"] = configuration.model
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func requestHeader(_ headers: [String: String], _ name: String) -> String? {
        headers.first { $0.key.lowercased() == name }?.value
    }
}
