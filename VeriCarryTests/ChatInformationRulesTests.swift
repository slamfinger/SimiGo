import XCTest
import VeriCarryRuntimeContract
@testable import VeriCarry

/// Pure Chat-information rules, exercised without an HTTPServer or database.
final class ChatInformationRulesTests: XCTestCase {
    private func msg(_ role: String, _ content: String) -> JSONValue {
        .object(["role": .string(role), "content": .string(content)])
    }

    func testEchoesToolCallMatchesJSONSemantically() {
        let args = ["{\"b\": 2, \"a\": 1}"]
        XCTAssertTrue(ChatInformationRules.echoesToolCall("{\"a\":1,\"b\":2}", args))
        XCTAssertTrue(ChatInformationRules.echoesToolCall("  {\"b\":2,\"a\":1}\n", args))
        XCTAssertFalse(ChatInformationRules.echoesToolCall("done", args))
        XCTAssertFalse(ChatInformationRules.echoesToolCall("", args))
        XCTAssertFalse(ChatInformationRules.echoesToolCall("[1]", args))
    }

    func testEmbeddedPrimaryQuestionExtractsUntilAssistant() {
        let text = "User: first\ncontinued\nAssistant: reply\nUser: second"
        XCTAssertEqual(
            ChatInformationRules.embeddedPrimaryQuestion(text),
            "first\ncontinued")
        XCTAssertNil(ChatInformationRules.embeddedPrimaryQuestion("Assistant: hello"))
        XCTAssertNil(ChatInformationRules.embeddedPrimaryQuestion("User:"))
    }

    func testConversationTranscriptRequiresBothSidesOfEnvelope() {
        XCTAssertTrue(ChatInformationRules.textHasTranscript(
            "User: hi\nAssistant: there"))
        XCTAssertFalse(ChatInformationRules.textHasTranscript("User: hi"))
        XCTAssertTrue(ChatInformationRules.textHasTranscript(
            "<conversation><user>x</user><assistant>y</assistant></conversation>"))
        XCTAssertFalse(ChatInformationRules.textHasTranscript(
            "<conversation><user>x</user></conversation>"))
    }

    func testSettlementDeclarationPrefersMetadataThenClientMetadataThenHeader() {
        let metadata: [String: Any] = [
            "vericarry_source_type": " meta-type ",
            "vericarry_source_message_id": NSNumber(value: 42),
        ]
        let clientMetadata: [String: Any] = [
            "vericarry_source_type": "client-type",
            "vericarry_source_session_id": "client-session",
        ]
        let (identity, key) = ChatInformationRules.settlementDeclaration(
            from: ["metadata": metadata, "client_metadata": clientMetadata],
            headers: [
                "x-vericarry-source-type": "header-type",
                "x-vericarry-source-turn-id": "header-turn",
                "x-vericarry-idempotency-key": "idem-1",
            ])
        XCTAssertEqual(identity.sourceType, "meta-type")
        XCTAssertEqual(identity.sourceSessionID, "client-session")
        XCTAssertEqual(identity.sourceTurnID, "header-turn")
        XCTAssertEqual(identity.sourceMessageID, "42")
        XCTAssertEqual(key, "idem-1")
    }

    func testTurnEligibilityUsesExplicitInternalScopeOnly() {
        XCTAssertEqual(
            ChatInformationRules.turnEligibility(
                from: ["metadata": ["vericarry_request_scope": "internal"]],
                headers: [:]),
            .internalOperation)
        XCTAssertEqual(
            ChatInformationRules.turnEligibility(
                from: ["client_metadata": ["vericarry_request_scope": " internal-op "]],
                headers: [:]),
            .internalOperation)
        XCTAssertEqual(
            ChatInformationRules.turnEligibility(
                from: [:], headers: ["x-vericarry-request-scope": "internal_operation"]),
            .internalOperation)
        // Metadata is the first non-empty declaration, so an ordinary scope
        // there is not overridden by a lower-priority header.
        XCTAssertEqual(
            ChatInformationRules.turnEligibility(
                from: ["metadata": ["vericarry_request_scope": "ordinary"]],
                headers: ["x-vericarry-request-scope": "internal"]),
            .ordinary)
        XCTAssertEqual(
            ChatInformationRules.turnEligibility(from: [:], headers: [:]),
            .ordinary)
    }

    func testToolContinuationFallsBackToWireAndPrefersIngress() throws {
        let wireToolTail = [msg("user", "read"), msg("tool", "result")]
        XCTAssertTrue(ChatInformationRules.toolCont(wireToolTail, ingress: nil))

        let wireTextTail = [msg("user", "hi"), msg("assistant", "hello")]
        XCTAssertFalse(ChatInformationRules.toolCont(wireTextTail, ingress: nil))

        let toolCall = JSONValue.object([
            "role": .string("user"), "content": .string("read"),
        ])
        let assistantCall = JSONValue.object([
            "role": .string("assistant"),
            "content": .null,
            "tool_calls": .array([.object([
                "id": .string("c1"),
                "type": .string("function"),
                "function": .object([
                    "name": .string("read_file"),
                    "arguments": .string("{}"),
                ]),
            ])]),
        ])
        let ingress = try XCTUnwrap(IRNormalization.chat(
            messages: [toolCall, assistantCall], tools: nil))
        XCTAssertTrue(ChatInformationRules.toolCont(
            wireTextTail, ingress: ingress))
    }

    func testIsCurrentToolContinuationIgnoresToolBeforeLastUser() {
        XCTAssertTrue(ChatInformationRules.isCurrentToolCont([
            msg("user", "read"), msg("tool", "result"),
        ]))
        XCTAssertFalse(ChatInformationRules.isCurrentToolCont([
            msg("user", "read"), msg("tool", "result"), msg("user", "next"),
            msg("assistant", "ok"),
        ]))
        let assistantCall = JSONValue.object([
            "role": .string("assistant"),
            "tool_calls": .array([.object(["id": .string("c1")])]),
        ])
        XCTAssertTrue(ChatInformationRules.isCurrentToolCont([assistantCall]))
        let emptyCall = JSONValue.object([
            "role": .string("assistant"),
            "tool_calls": .array([]),
        ])
        XCTAssertFalse(ChatInformationRules.isCurrentToolCont([
            msg("user", "hi"), emptyCall,
        ]))
    }

    func testCarriesConversationRequiresAssistantOrToolText() {
        XCTAssertFalse(ChatInformationRules.carriesConversation([msg("user", "hi")]))
        XCTAssertFalse(ChatInformationRules.carriesConversation([
            msg("user", "hi"), msg("assistant", ""),
        ]))
        XCTAssertTrue(ChatInformationRules.carriesConversation([
            msg("user", "hi"), msg("assistant", "answer"),
        ]))
        XCTAssertTrue(ChatInformationRules.carriesConversation([msg("tool", "result")]))
        let multipart = JSONValue.object([
            "role": .string("assistant"),
            "content": .array([.object(["type": .string("text"), "text": .string("x")])]),
        ])
        XCTAssertTrue(ChatInformationRules.carriesConversation([multipart]))
    }

    func testRequestedRootIDsValidatesOwnerScopeAndShape() throws {
        let owner = ESISDatabase.ownerNamespace
        XCTAssertEqual(
            try ChatInformationRules.requestedRootIDs(
                from: [:], clientIdentityID: owner),
            [])
        XCTAssertEqual(
            try ChatInformationRules.requestedRootIDs(
                from: ["root_id": "r1"], clientIdentityID: owner),
            ["r1"])
        XCTAssertEqual(
            try ChatInformationRules.requestedRootIDs(
                from: ["root_ids": ["r1", "r2"]], clientIdentityID: owner),
            ["r1", "r2"])
        XCTAssertEqual(
            try ChatInformationRules.requestedRootIDs(
                from: ["root_ids": [String]()], clientIdentityID: owner),
            [])
        for json: [String: Any] in [
            ["root_ids": ["r1", "r1"]],
            ["root_ids": [1]],
            ["root_ids": [""]],
            ["root_id": ""],
            ["root_id": 7],
        ] {
            XCTAssertThrowsError(try ChatInformationRules.requestedRootIDs(
                from: json, clientIdentityID: owner))
        }
        XCTAssertThrowsError(try ChatInformationRules.requestedRootIDs(
            from: ["root_id": "r1"], clientIdentityID: "client-other"))
        XCTAssertEqual(
            try ChatInformationRules.requestedRootIDs(
                from: [:], clientIdentityID: "client-other"),
            [])
    }

    func testSideCallStructuralReadingsDecide() {
        let question = [msg("user", "hi")]
        XCTAssertTrue(ChatInformationRules.isSideCall(
            messages: question, tools: [], surfaceMatches: false))
        XCTAssertFalse(ChatInformationRules.isSideCall(
            messages: question, tools: [msg("tool", "x")], surfaceMatches: false))
        XCTAssertFalse(ChatInformationRules.isSideCall(
            messages: [msg("user", "hi"), msg("assistant", "answer")],
            tools: [], surfaceMatches: false))
        XCTAssertFalse(ChatInformationRules.isSideCall(
            messages: question, tools: nil, surfaceMatches: true))
        XCTAssertFalse(ChatInformationRules.isSideCall(
            messages: question, tools: nil, surfaceMatches: true,
            firstSighting: false, carriesTranscript: true))
        XCTAssertTrue(ChatInformationRules.isSideCall(
            messages: question, tools: nil, surfaceMatches: true,
            firstSighting: true, carriesTranscript: true))
        XCTAssertTrue(ChatInformationRules.isSideCall(
            messages: question, tools: nil, surfaceMatches: true,
            firstSighting: true, repeatsStoredQuestion: true))
    }
}
