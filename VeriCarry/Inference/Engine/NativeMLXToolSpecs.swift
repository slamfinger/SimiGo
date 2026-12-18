import Foundation
import MLXLMCommon
import VeriCarryRuntimeContract

/// Tool schema shaping for the model: named-function selection narrows the
/// declarations, and the selected JSON tools are converted to the official
/// `ToolSpec` shape. Pure reads of the request; no model, no state.
///
/// `makeToolSpecs` and `toSendable` were `private` in NativeMLX.swift; they
/// are internal here so this extension can reach them. Their only callers are
/// the `Self.`-qualified call sites in NativeMLX.swift.
extension NativeMLX {

    /// Only named-function selection narrows schemas; none retains declarations and is enforced after generation.
    static nonisolated func toolsForChoice(
        _ tools: [JSONValue]?,
        selection: ToolChoiceSelection
    ) -> [JSONValue]? {
        switch selection.mode {
        case .auto, .none, .required:
            return tools
        case .function:
            guard let requiredName = selection.functionName else { return nil }
            let selected = (tools ?? []).filter { value in
                guard case .object(let object) = value,
                      case .object(let function)? = object["function"],
                      case .string(let name)? = function["name"] else {
                    return false
                }
                return name == requiredName
            }
            return selected.isEmpty ? nil : selected
        }
    }

    static nonisolated func makeToolSpecs(_ tools: [JSONValue]?) -> [ToolSpec]? {
        guard let tools, !tools.isEmpty else { return nil }
        return tools.compactMap { value in
            guard case .object(let object) = value else { return nil }
            var converted: [String: any Sendable] = [:]
            converted.reserveCapacity(object.count)
            for (key, value) in object {
                converted[key] = Self.toSendable(value)
            }
            return converted
        }
    }

    static nonisolated func toSendable(_ value: JSONValue) -> any Sendable {
        switch value {
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .null: return Optional<String>.none
        case .object(let object):
            var converted: [String: any Sendable] = [:]
            converted.reserveCapacity(object.count)
            for (key, value) in object {
                converted[key] = Self.toSendable(value)
            }
            return converted
        case .array(let array):
            return array.map { Self.toSendable($0) }
        }
    }
}
