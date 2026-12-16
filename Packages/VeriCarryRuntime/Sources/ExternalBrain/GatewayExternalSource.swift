import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// HTTP client for the gateway's bounded `POST /v1/research` endpoint.
///
/// Zero third-party dependencies: Foundation + URLSession only. The request
/// always carries `X-VeriCarry-Request-Scope: internal`, so the gateway-side model
/// call never lands as a chat turn in this product's information space.
public struct GatewayExternalSource: ExternalSource {
    public struct Configuration: Equatable, Sendable {
        public let baseURL: URL
        public let token: String
        public let maxSources: Int
        public let timeoutSeconds: Int

        public init(baseURL: URL, token: String,
                    maxSources: Int = 5, timeoutSeconds: Int = 90) {
            self.baseURL = baseURL
            self.token = token
            self.maxSources = maxSources
            self.timeoutSeconds = timeoutSeconds
        }
    }

    private struct RequestBody: Encodable {
        let query: String
        let max_sources: Int
        let timeout_s: Int
    }

    private struct Reply: Decodable {
        struct Source: Decodable {
            let url: String
            let title: String
            let fetched_at: String
        }
        let answer: String
        let sources: [Source]
        let model: String
        let task_id: String
    }

    private struct ErrorReply: Decodable {
        let error: String
    }

    public let configuration: Configuration
    private let session: URLSession

    public init(configuration: Configuration,
                session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    public func query(_ question: String) async throws -> ExternalMaterial {
        let trimmed = try normalizedQuestion(question)
        let (request, endpoint) = try makeRequest(for: trimmed)
        let requestedAt = Date()
        let (data, response) = try await session.data(for: request)
        return try material(
            from: data, response: response, question: trimmed,
            endpoint: endpoint, requestedAt: requestedAt, receivedAt: Date())
    }

    /// Synchronous twin of `query` for the MCP tool path, which is a plain
    /// function called from the async MCP route. `URLSession.dataTask` delivers
    /// on its own queue, so waiting here blocks only this request, never a Swift
    /// cooperative-pool thread that another task needs in order to finish.
    public func querySynchronously(_ question: String) throws -> ExternalMaterial {
        let trimmed = try normalizedQuestion(question)
        let (request, endpoint) = try makeRequest(for: trimmed)
        let requestedAt = Date()
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResponseBox()
        session.dataTask(with: request) { data, response, error in
            box.store(data: data, response: response, error: error)
            semaphore.signal()
        }.resume()
        semaphore.wait()
        guard let (data, response, error) = box.take() else {
            throw ExternalBrainError.malformedReply("no HTTP response")
        }
        if let error { throw error }
        guard let response else {
            throw ExternalBrainError.malformedReply("no HTTP response")
        }
        return try material(
            from: data, response: response, question: trimmed,
            endpoint: endpoint, requestedAt: requestedAt, receivedAt: Date())
    }

    private func normalizedQuestion(_ question: String) throws -> String {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ExternalBrainError.emptyQuestion }
        return trimmed
    }

    private func makeRequest(for question: String) throws -> (URLRequest, URL) {
        let endpoint = configuration.baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("research")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(configuration.timeoutSeconds + 15)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(configuration.token)",
                         forHTTPHeaderField: "Authorization")
        request.setValue("internal", forHTTPHeaderField: "X-VeriCarry-Request-Scope")
        request.httpBody = try JSONEncoder().encode(RequestBody(
            query: question,
            max_sources: configuration.maxSources,
            timeout_s: configuration.timeoutSeconds))
        return (request, endpoint)
    }

    /// The gateway is trusted to have opened every URL it reports; this client
    /// does not re-verify that claim, it only refuses what it can see is not a
    /// fetchable citation (non-http scheme, missing host, missing fetch time).
    private func material(
        from data: Data, response: URLResponse, question: String,
        endpoint: URL, requestedAt: Date, receivedAt: Date
    ) throws -> ExternalMaterial {
        guard let http = response as? HTTPURLResponse else {
            throw ExternalBrainError.malformedReply("no HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.error
                ?? String(decoding: data.prefix(400), as: UTF8.self)
            throw ExternalBrainError.gateway(status: http.statusCode, message: message)
        }

        let reply: Reply
        do {
            reply = try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw ExternalBrainError.malformedReply(String(describing: error))
        }
        let answer = reply.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else {
            throw ExternalBrainError.malformedReply("empty answer")
        }
        var citations: [ExternalCitation] = []
        for source in reply.sources.prefix(configuration.maxSources) {
            guard let url = URL(string: source.url),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty,
                  let fetchedAt = Self.parseDate(source.fetched_at)
            else { continue }
            citations.append(ExternalCitation(
                url: source.url,
                title: source.title.isEmpty ? host : source.title,
                fetchedAt: fetchedAt))
        }
        guard !citations.isEmpty else {
            throw ExternalBrainError.noVerifiableSources
        }
        return ExternalMaterial(
            text: answer,
            citations: citations,
            provenance: ExternalProvenance(
                query: question,
                endpoint: endpoint.absoluteString,
                requestedAt: requestedAt,
                receivedAt: receivedAt,
                executionIdentity: reply.model,
                taskID: reply.task_id))
    }

    /// One-shot carrier across `dataTask`'s callback queue and the waiting caller.
    private final class ResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (Data, URLResponse?, Error?)?

        func store(data: Data?, response: URLResponse?, error: Error?) {
            lock.lock()
            value = (data ?? Data(), response, error)
            lock.unlock()
        }

        func take() -> (Data, URLResponse?, Error?)? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// The gateway stamps `fetched_at` with fractional seconds and a `+00:00`
    /// offset; accept both that and the plain form.
    static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}
