import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum HeadlessError: Error, LocalizedError, Equatable {
    case configuration(String)
    case invalidRequest(String)
    case upstreamStatus(Int, Data)

    var errorDescription: String? {
        switch self {
        case let .configuration(message), let .invalidRequest(message):
            return message
        case let .upstreamStatus(status, _):
            return "upstream returned HTTP \(status)"
        }
    }
}

struct HeadlessConfiguration: Sendable {
    let upstreamBaseURL: URL
    let apiKey: String
    let model: String
    let port: UInt16
    let session: URLSession

    init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let rawURL = environment["VERICARRY_UPSTREAM_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else {
            throw HeadlessError.configuration("VERICARRY_UPSTREAM_BASE_URL must be an HTTP(S) URL")
        }
        if scheme == "http", !["127.0.0.1", "localhost", "::1"].contains(url.host!) {
            throw HeadlessError.configuration("plain HTTP upstream is allowed only on loopback")
        }
        let key = environment["VERICARRY_UPSTREAM_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else {
            throw HeadlessError.configuration("VERICARRY_UPSTREAM_API_KEY is required")
        }
        let rawPort = environment["VERICARRY_HEADLESS_PORT"] ?? "8787"
        guard let port = UInt16(rawPort), port > 0 else {
            throw HeadlessError.configuration("VERICARRY_HEADLESS_PORT must be in 1...65535")
        }
        self.upstreamBaseURL = url
        self.apiKey = key
        self.model = environment["VERICARRY_UPSTREAM_MODEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.port = port
        self.session = URLSession(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 180
            return configuration
        }())
    }
}
