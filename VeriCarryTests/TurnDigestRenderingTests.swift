import Foundation
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// The pure element-level digest rules live in `TurnDigestRendering` so they can
/// be exercised without building an HTTPServer or touching a database.
final class TurnDigestRenderingTests: XCTestCase {
    private func message(_ role: String, _ text: String) -> JSONValue {
        .object(["role": .string(role), "content": .string(text)])
    }

    func testElementKeyIsStableAndRoleSensitive() {
        let sha = TurnDigestText.sourceSHA256("answer")
        let key = TurnDigestRendering.elementKey(role: "assistant", textSHA256: sha)
        XCTAssertEqual(key, TurnDigestRendering.elementKey(role: "assistant", textSHA256: sha))
        XCTAssertNotEqual(key, TurnDigestRendering.elementKey(role: "tool", textSHA256: sha))
        XCTAssertNotEqual(
            key,
            TurnDigestRendering.elementKey(
                role: "assistant", textSHA256: TurnDigestText.sourceSHA256("other")))
    }

    func testElementKeysCoverOnlyAssistantAndToolWithText() {
        let keys = TurnDigestRendering.elementKeys(in: [
            message("system", "trunk"),
            message("user", "question"),
            message("assistant", "answer"),
            message("assistant", ""),
            message("tool", "tool-output"),
        ])
        XCTAssertEqual(keys, [
            TurnDigestRendering.elementKey(
                role: "assistant", textSHA256: TurnDigestText.sourceSHA256("answer")),
            TurnDigestRendering.elementKey(
                role: "tool", textSHA256: TurnDigestText.sourceSHA256("tool-output")),
        ])
    }

    func testSubstitutingElementTextReplacesStringAndMergesTextParts() {
        let replaced = TurnDigestRendering.substitutingElementText(
            message("assistant", "raw answer"), with: "[digest]")
        XCTAssertEqual(replaced, message("assistant", "[digest]"))

        let parts: JSONValue = .object([
            "role": .string("assistant"),
            "content": .array([
                .object(["type": .string("text"), "text": .string("a")]),
                .object(["type": .string("text"), "text": .string("b")]),
            ]),
        ])
        XCTAssertEqual(
            TurnDigestRendering.substitutingElementText(parts, with: "[digest]"),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("[digest]")]),
                ]),
            ]))

        let image: JSONValue = .object([
            "role": .string("user"),
            "content": .array([
                .object(["type": .string("image_url"), "text": .string("x")]),
            ]),
        ])
        XCTAssertNil(TurnDigestRendering.substitutingElementText(image, with: "[digest]"))
    }

    func testSubstitutingToolCallArgumentsShrinksOnlyArguments() {
        let call: JSONValue = .object([
            "role": .string("assistant"),
            "content": .string(""),
            "tool_calls": .array([
                .object([
                    "id": .string("call-1"),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string("lookup"),
                        "arguments": .string(#"{"q":"long"}"#),
                    ]),
                ]),
            ]),
        ])
        let replaced = TurnDigestRendering.substitutingToolCallArguments(
            call, digests: ["[digest]"])
        let callObject = replaced?.object?["tool_calls"]?.array?.first?.object
        XCTAssertEqual(callObject?["id"]?.string, "call-1")
        XCTAssertEqual(callObject?["function"]?.object?["name"]?.string, "lookup")
        XCTAssertEqual(callObject?["function"]?.object?["arguments"]?.string, "[digest]")
        XCTAssertNil(TurnDigestRendering.substitutingToolCallArguments(
            call, digests: ["[digest]", "[extra]"]))
    }

    func testCarriesDigestRecognisesKnownHeaders() {
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[Earlier turn 3]"))
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[Compacted turns 3-5]"))
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[元素摘要 v1]"))
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[leg v1]"))
        XCTAssertFalse(TurnDigestRendering.carriesDigest("raw answer"))
    }

    func testRenderedShapeDistinguishesAppendFromRewrite() {
        XCTAssertEqual(
            TurnDigestRendering.renderedShape(previous: nil, current: ["aa"]).action, "first")
        XCTAssertEqual(
            TurnDigestRendering.renderedShape(
                previous: ["aa", "bb"], current: ["aa", "bb", "cc"]).action, "append")
        let rewritten = TurnDigestRendering.renderedShape(
            previous: ["aa", "bb"], current: ["aa", "xx"])
        XCTAssertEqual(rewritten.lcp, 1)
        XCTAssertEqual(rewritten.action, "diverged")
    }

    func testIsStaleEnvironmentGapOnlyMatchesEnvelopeOnlyUserMessages() {
        let messages = [
            message("developer", "trunk"),
            message("user", "<environment_context>\n<cwd>/tmp/w</cwd>\n</environment_context>"),
            message("user", "Q1"),
        ]
        XCTAssertTrue(TurnDigestRendering.isStaleEnvironmentGap(messages, from: 1, to: 2))
        XCTAssertFalse(TurnDigestRendering.isStaleEnvironmentGap(messages, from: 1, to: 3))
        XCTAssertFalse(TurnDigestRendering.isStaleEnvironmentGap(messages, from: 0, to: 1))
    }
}
