import Foundation
import SimiGoRuntimeContract

/// 摘要落库后跑一次：给这一轮打一个中筛标签，必要时为新的 genesis 段落开一条
/// 话题链。**不写归属**——归属仍只走主线的 `topic_assignments`（owner
/// 2026-12-03：话题链收到 genesis，归属仍只走主线那套）。
enum TopicSemanticCoordinator {
    static var interpreter: TopicSemanticInterpreter = LocalModelTopicSemanticInterpreter()
    static var generate: @Sendable (String) async throws -> String = { prompt in
        try await TurnDigestScheduler.generateTopicSemantic(prompt)
    }

    @discardableResult
    static func processNext(sessionID: String) async throws -> Bool {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        defer { db.close() }
        guard let turn = try db.turnsNeedingTopicSemantics(
            sessionID: sessionID, limit: 1).first else { return false }
        let topics = try db.allEffectiveTopicDefinitions()
        let context = try db.topicSemanticContext(
            sessionID: turn.sessionID, before: turn.turnIndex)
        let hashes = try db.turnSourceHashes(sessionID: turn.sessionID)
        guard let hash = hashes[turn.turnIndex] else {
            throw TopicSemanticPersistenceError.invalidEvidenceReference(
                "\(turn.sessionID)#\(turn.turnIndex)")
        }
        let source = try TopicSemanticSource(
            sessionID: turn.sessionID, turnIndex: turn.turnIndex,
            expectedQuestionSHA256: hash.question,
            expectedAnswerSHA256: hash.answer)
        let request = try TopicSemanticRequest(
            turnRef: source.turnRef,
            currentText: turn.question.isEmpty ? "（空用户消息）" : turn.question,
            context: context,
            topics: topics,
            responseText: turn.answer)
        let result = try await interpreter.interpret(request)
        let now = ISO8601DateFormatter().string(from: Date())
        let route = result.route

        let topicID: String?
        switch route.status {
        case .newTopic:
            guard let definition = result.newTopic else {
                throw TopicSemanticWireError.missingNewTopicDefinition
            }
            topicID = try beginOrReuseTopic(definition, question: turn.question, db: db)
        case .assigned:
            topicID = route.topicID
        case .nonTopic, .ambiguous:
            topicID = nil
        }

        let clarification: TopicScopeClarificationRecord?
        if let text = result.clarification, route.status == .assigned, let topicID {
            clarification = try TopicScopeClarificationRecord(
                clarificationID: "topic-clarification-\(UUID().uuidString.lowercased())",
                topicID: topicID,
                clarification: text,
                sourceRefs: [source.turnRef],
                createdAt: now)
        } else {
            clarification = nil
        }
        let publication = try TopicSemanticPublication(
            topicID: topicID,
            clarification: clarification,
            observation: TurnSemanticObservation(
                turnRef: source.turnRef,
                approximateSemantics: result.approximateSemantics,
                contextRefs: context.map(\.turnRef),
                suggestedTopicID: topicID))
        try db.publishTopicSemantics(publication, source: source)
        RuntimeTraceLogger.shared.trace(
            "[TOPIC_SEMANTICS] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                + "turn=\(turn.turnIndex) status=\(route.status.rawValue) "
                + "topic=\(topicID ?? "-")")
        return true
    }

    /// 同一段定义只开一条话题链：genesisKey 取段落的内容哈希，命中即复用。
    /// 这样"同一话题在不同会话里再次出现"不会长出第二个 genesis。
    private static func beginOrReuseTopic(
        _ definition: TopicSemanticNewTopic,
        question: String,
        db: ESISDatabase
    ) throws -> String {
        let genesisKey = "genesis-" + TurnDigestText.sourceSHA256(definition.definingParagraph)
        let identity = ESISDatabase.ownerNamespace
        if let existing = try db.topicGenesisID(
            scope: identity, clientIdentityID: identity, genesisKey: genesisKey) {
            return existing
        }
        return try db.beginTopic(
            scope: identity,
            clientIdentityID: identity,
            genesisKey: genesisKey,
            title: definition.title,
            definingParagraph: definition.definingParagraph,
            initialQuestion: question.isEmpty ? nil : question,
            reconstructed: false).topicID
    }
}

private struct LocalModelTopicSemanticInterpreter: TopicSemanticInterpreter {
    func interpret(_ request: TopicSemanticRequest) async throws -> TopicSemanticInterpretation {
        let raw = try await TopicSemanticCoordinator.generate(TopicSemanticWire.prompt(request))
        return try TopicSemanticWire.parse(raw, topics: request.topics)
    }
}
