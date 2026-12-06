import Foundation
import SimiGoRuntimeContract

/// Runs once after the summary is persisted: tags this turn for mid-filter and opens a
/// topic chain for a new genesis segment when needed. **Writes no attribution** —
/// attribution only flows through the mainline `topic_assignments`.
enum TopicSemanticCoordinator {
    static var interpreter: TopicSemanticInterpreter = LocalModelTopicSemanticInterpreter()
    static var generate: @Sendable (String, String?) async throws -> String = { prompt, model in
        try await TurnDigestScheduler.generateTopicSemantic(prompt, model: model)
    }

    /// `model` overrides the route for this pass. The historical sweep names the
    /// local model: those turns are already settled, and a sweep is not worth a
    /// cloud call per turn.
    @discardableResult
    static func processNext(sessionID: String, model: String? = nil) async throws -> Bool {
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
        let chosen: TopicSemanticInterpreter = model.map(
            LocalModelTopicSemanticInterpreter.init(model:)) ?? interpreter
        let result = try await chosen.interpret(request)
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

    /// One chain per segment: genesisKey is the segment content hash; a hit reuses it.
    /// So the same topic reappearing in another session never grows a second genesis.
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
    /// Nil means "the model that answered this turn", which is the only route that
    /// needs no guessing on the live path.
    var model: String?

    func interpret(_ request: TopicSemanticRequest) async throws -> TopicSemanticInterpretation {
        // The route comes from the turn this prompt is about: naming it is the only
        // non-guessing choice, since the host serves no model of its own.
        let raw = try await TopicSemanticCoordinator.generate(
            TopicSemanticWire.prompt(request),
            model ?? TurnDigestScheduler.sourceRoute(turnRef: request.turnRef))
        return try TopicSemanticWire.parse(raw, topics: request.topics)
    }
}
