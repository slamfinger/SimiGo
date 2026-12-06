import Foundation

/// One external citation as the gateway reported it. `fetchedAt` is the
/// gateway's claim that it opened the URL at that moment; this module records
/// the claim, it does not re-fetch or re-verify the page.
public struct ExternalCitation: Codable, Equatable, Sendable {
    public let url: String
    public let title: String
    public let fetchedAt: Date

    public init(url: String, title: String, fetchedAt: Date) {
        self.url = url
        self.title = title
        self.fetchedAt = fetchedAt
    }
}

/// Everything a later reader needs to decide how much this material is worth:
/// what was asked, which endpoint answered, when, and under which identity.
public struct ExternalProvenance: Codable, Equatable, Sendable {
    public let query: String
    public let endpoint: String
    public let requestedAt: Date
    public let receivedAt: Date
    public let executionIdentity: String
    public let taskID: String

    public init(query: String, endpoint: String, requestedAt: Date,
                receivedAt: Date, executionIdentity: String, taskID: String) {
        self.query = query
        self.endpoint = endpoint
        self.requestedAt = requestedAt
        self.receivedAt = receivedAt
        self.executionIdentity = executionIdentity
        self.taskID = taskID
    }
}

public struct ExternalMaterial: Codable, Equatable, Sendable {
    public let text: String
    public let citations: [ExternalCitation]
    public let provenance: ExternalProvenance

    public init(text: String, citations: [ExternalCitation],
                provenance: ExternalProvenance) {
        self.text = text
        self.citations = citations
        self.provenance = provenance
    }
}

/// The only surface the app shell uses. Without a configured gateway the tool
/// is not listed; the runtime-contract package does not import this module.
public protocol ExternalSource: Sendable {
    func query(_ question: String) async throws -> ExternalMaterial
    func querySynchronously(_ question: String) throws -> ExternalMaterial
}

public enum ExternalBrainError: Error, Equatable, LocalizedError {
    case emptyQuestion
    case gateway(status: Int, message: String)
    case malformedReply(String)
    case noVerifiableSources

    public var errorDescription: String? {
        switch self {
        case .emptyQuestion:
            return "external research needs a non-empty question"
        case let .gateway(status, message):
            return "gateway answered HTTP \(status): \(message)"
        case let .malformedReply(detail):
            return "gateway reply is malformed: \(detail)"
        case .noVerifiableSources:
            return "gateway returned no verifiable source"
        }
    }
}
