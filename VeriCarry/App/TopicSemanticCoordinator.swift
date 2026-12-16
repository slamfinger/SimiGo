import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Runs once after the summary is persisted: tags this turn for mid-filter and opens a
/// topic chain for a new genesis segment when needed. **Writes no attribution** —
/// attribution only flows through the mainline `topic_assignments`.
enum TopicSemanticCoordinator {
    static var interpreter: TopicSemanticInterpreter = LocalModelTopicSemanticInterpreter()
    static var generate: @Sendable (String, String?) async throws -> String = { prompt, model in
        try await TurnDigestScheduler.generateTopicSemantic(prompt, model: model)
    }
    /// What the host knows about the turn's answering route. Injected so a test
    /// does not need a live `/v1/models`.
    static var routeAvailability: @Sendable (String?) async -> TurnDigestScheduler.RouteAvailability = {
        await TurnDigestScheduler.routeAvailability(for: $0)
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
        // The answering route is the only model this turn may name. When the
        // host serves no such id — codex CLI's review models (gpt-5.6-terra and
        // friends) never enter `/v1/models`, an external round records no model,
        // and a local id the operator has replaced is gone — no call can
        // succeed. Writing the mechanical non-topic verdict once is the honest
        // end of the gap; retrying the same refused call forever only leaves
        // noise (34 of 51 warnings on 2026-12-11 were one such turn).
        let answeredRoute: String?
        do {
            answeredRoute = try TurnDigestScheduler.sourceRoute(turnRef: source.turnRef)
        } catch {
            // A failed ledger read is not a verdict: leave the turn queued for a
            // later pass instead of writing a non-topic row it cannot retract.
            RuntimeTraceLogger.shared.trace(
                "[TOPIC_SEMANTICS] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "turn=\(turn.turnIndex) status=deferred reason=route_read_failed")
            return false
        }
        if case .unlisted = await routeAvailability(answeredRoute) {
            try recordMechanicalNonTopic(source: source, context: context, db: db)
            RuntimeTraceLogger.shared.trace(
                "[TOPIC_SEMANTICS] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "turn=\(turn.turnIndex) status=non-topic basis=route_not_served "
                    + "route=\(answeredRoute ?? "none")")
            return true
        }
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

    /// A turn whose answering route is not served by this host gets a
    /// mechanical non-topic row: it stops `turnsNeedingTopicSemantics` from
    /// re-issuing the turn, and it writes no attribution.
    private static func recordMechanicalNonTopic(
        source: TopicSemanticSource,
        context: [TopicSemanticContext],
        db: ESISDatabase
    ) throws {
        let observation = try TurnSemanticObservation(
            turnRef: source.turnRef,
            approximateSemantics: "未做话题语义：该轮的回答模型不在本机 /v1/models 里，无法点名调用",
            contextRefs: context.map(\.turnRef))
        let publication = try TopicSemanticPublication(observation: observation)
        try db.publishTopicSemantics(publication, source: source)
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
    func interpret(_ request: TopicSemanticRequest) async throws -> TopicSemanticInterpretation {
        // The route comes from the turn this prompt is about: naming it is the only
        // non-guessing choice, since the host serves no model of its own.
        let raw = try await TopicSemanticCoordinator.generate(
            TopicSemanticWire.prompt(request),
            TurnDigestScheduler.sourceRoute(turnRef: request.turnRef))
        return try TopicSemanticWire.parse(raw, topics: request.topics)
    }
}
