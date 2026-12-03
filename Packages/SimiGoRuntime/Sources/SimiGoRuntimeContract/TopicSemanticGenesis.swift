import Foundation

/// 话题范围的追加澄清。话题身份本身在 `topic_chains`（genesis 段落内容寻址），
/// 这里只记"这个范围后来被澄清成什么"——追加，不重写定义。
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

/// 一轮的中筛标签。**不是归属**：归属只由主线的 `topic_assignments` 记录
/// （owner 2026-12-03）。`suggestedTopicID` 只是 brief 的分段键——连续落在
/// 同一话题的轮次合成一个子项，而不是每个 digest 行各建一条。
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

/// 路由结论的词汇表。名字里不再有 "assignment"：判定结果不写归属表。
public enum TopicRouteStatus: String, Codable, Sendable, CaseIterable {
    case assigned
    case newTopic = "new-topic"
    case nonTopic = "non-topic"
    case ambiguous
}

/// 有效定义 = genesis 段落 + 后续澄清的确定性折叠（ADR 2026-11-28 第 54–59 行）。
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

/// 一次发布只写三样：本轮的中筛标签、可选的追加澄清、本轮落点的话题 ID。
/// 话题本身已由主线 `beginTopic` 建成；归属不在这里发生。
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
