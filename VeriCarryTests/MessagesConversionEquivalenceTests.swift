import XCTest
@testable import VeriCarry

/// #8 audit regression: JSONValue.any element-wise conversion must match the old "data →
/// JSONDecoder" path value by value across the **wide JSON type space** — production requests
/// span more types than a handwritten matrix: run both paths per corpus and diff the trees.
///
/// The two paths differ mechanically, and that is exactly the risk:
///   old: re-serialise → JSONDecoder (Bool judged by CFBoolean identity, numbers via Double)
///   new: NSNumber conditional cast (`as? Bool` by objCType, then NSNumber→Double)
final class MessagesConversionEquivalenceTests: XCTestCase {
    /// Corpus covering the type space's edges. Each entry is the JSON text of a messages array.
    static let corpus: [String] = [
        // Booleans in every position (object value / array element / deep nesting)
        #"[{"role":"user","flag":true},{"role":"user","flag":false},{"role":"user","nested":{"deep":[true,false,{"x":true}]}}]"#,
        // Integer size ladder (Int32 edges, 2^53±1 precision edge, Int64 max)
        #"[{"n":0},{"n":1},{"n":-1},{"n":2147483647},{"n":2147483648},{"n":9007199254740991},{"n":9007199254740993},{"n":9223372036854775807}]"#,
        // Floats and exponents
        #"[{"f":1.5},{"f":-0.25},{"f":1e10},{"f":1.5e-10},{"f":0.1}]"#,
        // Strings and numbers that look boolean (must stay string/number, no collapsing)
        #"[{"s1":"true","s2":"false","s3":"0","s4":"1","n1":true,"n2":0}]"#,
        // null in every position
        #"[{"a":null,"b":{"c":null},"d":[null,null]},{"role":null,"content":null}]"#,
        // Empty containers and deep nesting (10 levels)
        #"[{"e1":{},"e2":[]},{"l":{"l":{"l":{"l":{"l":{"l":{"l":{"l":{"l":{"l":{"bottom":1}}}}}}}}}}}]"#,
        // Mixed-type arrays
        #"[{"mix":[1,"a",true,null,{},[],2.5,false]}]"#,
        // Unicode / escapes / emoji / escaped key names
        #"[{"中文键":"值🎉","esc":"引号\"反斜杠\\换行\n制表\t","key\\path":"v"}]"#,
        // tool arguments in numeric-string form (OpenAI wire shape)
        #"[{"role":"assistant","tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":"{\"x\":true,\"k\":[1,2]}"}}]}]"#,
        // Non-object elements (the old path accepted them and produced scalar JSONValues)
        #"["plain",7,false,null,{"role":"user"}]"#,
        // Large arrays
        "[" + (0..<64).map { #"{"i":\#($0),"pad":"x\#($0)"}"# }.joined(separator: ",") + "]",
    ]

    /// Old-path replica (mechanism-identical to HTTPServerChat before the change):
    /// JSONSerialization.data(withJSONObject:) → JSONDecoder().decode([JSONValue])
    private func oldPath(_ rawMessages: [Any]) throws -> [JSONValue] {
        let messageData = try JSONSerialization.data(withJSONObject: rawMessages)
        return try JSONDecoder().decode([JSONValue].self, from: messageData)
    }

    /// New-path replica (mechanism-identical after the change):
    /// json["messages"] as? [Any] → JSONValue.any element by element
    private func newPath(_ rawMessages: [Any]) -> [JSONValue] {
        rawMessages.map { JSONValue.any($0) }
    }

    func testAnyConversionMatchesDecoderPathAcrossTypeCorpus() throws {
        for (index, corpusJSON) in Self.corpus.enumerated() {
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(corpusJSON.utf8)),
                "corpus[\(index)] 本身必须可解析"
            )
            let rawMessages = try XCTUnwrap(body as? [Any], "corpus[\(index)] 须为 JSON 数组")

            let old = try oldPath(rawMessages)
            let new = newPath(rawMessages)

            XCTAssertEqual(new, old, "corpus[\(index)] 两路径不等价\nold=\(old)\nnew=\(new)")
        }
    }

    /// Explicitly cross-check the NSNumber subclass space (bool/int/double) that
    /// JSONSerialization emits, rather than relying on the JSON text corpus to cover it.
    func testAnyConversionHandlesNSNumberVariants() {
        let direct: [Any] = [
            NSNumber(value: true), NSNumber(value: false),
            NSNumber(value: Int32.max), NSNumber(value: Int64.max),
            NSNumber(value: Double.pi), NSNumber(value: 0),
            NSNull(),
        ]
        let converted = direct.map { JSONValue.any($0) }

        guard case .bool(true) = converted[0] else {
            return XCTFail("boolean NSNumber 必须转 .bool(true)，得 \(converted[0])")
        }
        guard case .bool(false) = converted[1] else {
            return XCTFail("boolean NSNumber 必须转 .bool(false)，得 \(converted[1])")
        }
        // Numeric NSNumbers (including 0) must take the .number branch, never be swallowed by Bool
        for value in converted.dropFirst(2).dropLast() {
            guard case .number = value else { return XCTFail("数值 NSNumber 必须转 .number，得 \(value)") }
        }
        guard case .null = converted[6] else { return XCTFail("NSNull 必须转 .null") }
    }
}
