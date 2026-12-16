import Foundation
import XCTest
@testable import VeriCarryInferenceHost

/// The wire layer reads every request through `JSONValue`, and tells a JSON
/// boolean from the numbers 0 and 1 by the CoreFoundation type of the
/// `NSNumber` `JSONSerialization` hands back. These pin that on every lane,
/// not only on Darwin, where the distinction was first verified.
final class JSONValueTests: XCTestCase {
    private static let document = Data(
        #"{"on":true,"off":false,"one":1,"zero":0,"ratio":1.5,"text":"1","none":null}"#.utf8)

    private static let expected: [String: JSONValue] = [
        "on": .bool(true), "off": .bool(false),
        "one": .number(1), "zero": .number(0), "ratio": .number(1.5),
        "text": .string("1"), "none": .null,
    ]

    func testAnyKeepsBooleansApartFromNumbers() throws {
        let object = JSONValue.any(
            try JSONSerialization.jsonObject(with: Self.document)).object
        XCTAssertEqual(object, Self.expected)
    }

    func testDecoderKeepsBooleansApartFromNumbers() throws {
        let object = try JSONDecoder().decode([String: JSONValue].self, from: Self.document)
        XCTAssertEqual(object, Self.expected)
    }

    func testAnyRoundTripsThroughSerialization() throws {
        let value = JSONValue.object(Self.expected)
        let data = try JSONSerialization.data(withJSONObject: value.toAny())
        XCTAssertEqual(
            JSONValue.any(try JSONSerialization.jsonObject(with: data)), value)
    }

    func testToolCallKeepsBooleanArguments() throws {
        let arguments: [String: JSONValue] = ["dryRun": .bool(true), "count": .number(1)]
        let call = ParsedToolCall(id: "call_1", name: "bash", arguments: arguments)
        let decoded = try JSONDecoder().decode(
            ParsedToolCall.self, from: JSONEncoder().encode(call))
        XCTAssertEqual(decoded.id, call.id)
        XCTAssertEqual(decoded.name, call.name)
        XCTAssertEqual(decoded.arguments, arguments)
        // `argumentsJSON` is a rendering of the same arguments, not a canonical
        // one: its key order follows the dictionary, so it is read back rather
        // than compared as text.
        for rendered in [call.argumentsJSON, decoded.argumentsJSON] {
            let object = try JSONSerialization.jsonObject(with: Data(rendered.utf8))
            XCTAssertEqual(JSONValue.any(object), .object(arguments))
        }
    }
}
