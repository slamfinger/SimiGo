import Foundation

/// Append-only clarification of a topic scope. Identity lives in `topic_chains`,
/// content-addressed by genesis paragraph; this records the clarified scope, no rewrite.
public struct TopicScopeClarificationRecord: Codable, Sendable, Equatable {
    public let clarificationID: String
    public let topicID: String
    public let clarification: String
    public let sourceRefs: [String]
    public let createdAt: String

    public init(
        clarificationID: String,
        topicID: String,
        clarification: String,
        sourceRefs: [String],
        createdAt: String
    ) throws {
        let clarificationID = clarificationID.trimmingCharacters(in: .whitespacesAndNewlines)
        let topicID = topicID.trimmingCharacters(in: .whitespacesAndNewlines)
        let clarification = clarification.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceRefs = sourceRefs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let createdAt = createdAt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clarificationID.isEmpty else { throw TopicSemanticError.emptyClarificationID }
        guard !topicID.isEmpty else { throw TopicSemanticError.emptyTopicID }
        guard !clarification.isEmpty else { throw TopicSemanticError.emptyClarification }
        guard !sourceRefs.isEmpty else { throw TopicSemanticError.emptySourceRefs }
        guard !createdAt.isEmpty else { throw TopicSemanticError.emptyCreatedAt }
        self.clarificationID = clarificationID
        self.topicID = topicID
        self.clarification = clarification
        self.sourceRefs = sourceRefs
        self.createdAt = createdAt
    }
}

/// Mid-filter tag for a turn. **Not ownership**: ownership is recorded only by
/// mainline `topic_assignments`. `suggestedTopicID` is just the brief's grouping key —
/// consecutive turns on one topic merge into one sub-item, not one per digest row.
public struct TurnSemanticObservation: Codable, Sendable, Equatable {
    public let turnRef: String
    public let approximateSemantics: String
    public let contextRefs: [String]
    public let suggestedTopicID: String?

    public init(
        turnRef: String,
        approximateSemantics: String,
        contextRefs: [String],
        suggestedTopicID: String? = nil
    ) throws {
        let turnRef = turnRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let approximateSemantics = approximateSemantics.trimmingCharacters(in: .whitespacesAndNewlines)
        let contextRefs = contextRefs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let suggestedTopicID = suggestedTopicID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !turnRef.isEmpty else { throw TopicSemanticError.emptyTurnRef }
        guard !approximateSemantics.isEmpty else { throw TopicSemanticError.emptyApproximateSemantics }
        self.turnRef = turnRef
        self.approximateSemantics = approximateSemantics
        self.contextRefs = contextRefs
        self.suggestedTopicID = (suggestedTopicID?.isEmpty ?? true) ? nil : suggestedTopicID
    }
}

/// Routing verdict vocabulary. "Assignment" is absent: a verdict writes no ownership table.
public enum TopicRouteStatus: String, Codable, Sendable, CaseIterable {
    case assigned
    case newTopic = "new-topic"
    case nonTopic = "non-topic"
    case ambiguous
}

/// Effective definition = deterministic fold of genesis paragraph + clarifications.
public struct EffectiveTopicDefinition: Codable, Sendable, Equatable {
    public let topicID: String
    public let title: String
    public let genesisParagraph: String
    public let clarifications: [TopicScopeClarificationRecord]
    public let renderedParagraph: String

    public init(genesis: TopicGenesis, clarifications: [TopicScopeClarificationRecord]) throws {
        guard clarifications.allSatisfy({ $0.topicID == genesis.topicID }) else {
            throw TopicSemanticError.crossTopicClarification
        }
        self.topicID = genesis.topicID
        self.title = genesis.title
        self.genesisParagraph = genesis.definingParagraph
        self.clarifications = clarifications
        self.renderedParagraph = ([genesis.definingParagraph] + clarifications.map(\.clarification)).joined(separator: "\n")
    }
}

/// A publication writes three things: mid-filter tag, optional appended clarification,
/// and the landed topic ID. `beginTopic` already created the topic; no ownership here.
public struct TopicSemanticPublication: Sendable, Equatable {
    public let topicID: String?
    public let clarification: TopicScopeClarificationRecord?
    public let observation: TurnSemanticObservation

    public init(
        topicID: String? = nil,
        clarification: TopicScopeClarificationRecord? = nil,
        observation: TurnSemanticObservation
    ) throws {
        if let clarification {
            guard let topicID, clarification.topicID == topicID else {
                throw TopicSemanticError.publicationTopicMismatch
            }
        }
        if let suggested = observation.suggestedTopicID, let topicID,
           suggested != topicID {
            throw TopicSemanticError.publicationTopicMismatch
        }
        self.topicID = topicID
        self.clarification = clarification
        self.observation = observation
    }
}

public struct TopicSemanticSource: Sendable, Equatable {
    public let sessionID: String
    public let turnIndex: Int
    public let expectedQuestionSHA256: String
    public let expectedAnswerSHA256: String

    public init(
        sessionID: String,
        turnIndex: Int,
        expectedQuestionSHA256: String,
        expectedAnswerSHA256: String
    ) throws {
        let sessionID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedQuestionSHA256 = expectedQuestionSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedAnswerSHA256 = expectedAnswerSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionID.isEmpty, turnIndex > 0,
              !expectedQuestionSHA256.isEmpty, !expectedAnswerSHA256.isEmpty else {
            throw TopicSemanticError.invalidSource
        }
        self.sessionID = sessionID
        self.turnIndex = turnIndex
        self.expectedQuestionSHA256 = expectedQuestionSHA256
        self.expectedAnswerSHA256 = expectedAnswerSHA256
    }

    public var turnRef: String { "\(sessionID)#\(turnIndex)" }
}

public enum TopicSemanticError: Error, Equatable {
    case emptyTopicID
    case emptyClarificationID
    case emptyClarification
    case emptySourceRefs
    case emptyCreatedAt
    case emptyTurnRef
    case emptyApproximateSemantics
    case missingAssignedTopicID
    case crossTopicClarification
    case publicationTopicMismatch
    case invalidSource
}
