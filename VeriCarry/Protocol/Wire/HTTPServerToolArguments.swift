import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Transport argument parsing

    static func informationSearchArguments(
        body: Data, requestTarget: String
    ) throws -> [String: Any] {
        var arguments: [String: Any] = [:]
        if !body.isEmpty {
            let decoded: Any
            do {
                decoded = try JSONSerialization.jsonObject(with: body)
            } catch {
                throw InformationToolError.invalidArguments("request body must be valid JSON")
            }
            guard let object = decoded as? [String: Any] else {
                throw InformationToolError.invalidArguments("request body must be a JSON object")
            }
            arguments = object
        }

        // Form/URL encoding writes spaces as `+` (curl --data-urlencode, browser
        // forms) but URLComponents decodes only %20: unhandled, `?query=007+segment`
        // yields a bogus token containing `+`. `%2B` stays a literal plus.
        let normalizedTarget = requestTarget.replacingOccurrences(of: "+", with: "%20")
        let queryItems = URL(string: "http://x" + normalizedTarget)
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []

        func scalarQueryValue(_ name: String) throws -> String? {
            let matches = queryItems.filter { $0.name == name }
            guard matches.count <= 1 else {
                throw InformationToolError.invalidArguments("\(name) may appear only once")
            }
            guard let item = matches.first else { return nil }
            guard let value = item.value, !value.isEmpty else {
                throw InformationToolError.invalidArguments("\(name) must have a value")
            }
            return value
        }
        func queryValue(_ names: [String]) throws -> String? {
            for name in names {
                if let value = try scalarQueryValue(name) { return value }
            }
            return nil
        }
        func queryBoolean(_ value: String, key: String) throws -> Bool {
            switch value.lowercased() {
            case "1", "true", "yes", "on": return true
            case "0", "false", "no", "off": return false
            default: throw InformationToolError.invalidArguments("\(key) must be a boolean")
            }
        }

        if arguments["query"] == nil {
            if arguments.keys.contains("q") {
                guard let bodyQuery = arguments["q"] as? String else {
                    throw InformationToolError.invalidArguments("q must be a string")
                }
                arguments["query"] = bodyQuery
            } else if let query = try queryValue(["q", "query"]) {
                arguments["query"] = query
            }
        }
        for key in ["session_id", "request_id", "root_id"] where arguments[key] == nil {
            if let value = try queryValue([key]) { arguments[key] = value }
        }
        if arguments["root_ids"] == nil && arguments["root_id"] == nil {
            let matches = queryItems.filter { $0.name == "root_ids" }
            if !matches.isEmpty {
                let values = try matches.map { item -> String in
                    guard let value = item.value, !value.isEmpty else {
                        throw InformationToolError.invalidArguments("root_ids values must be non-empty")
                    }
                    return value
                }
                arguments["root_ids"] = values
            }
        }
        if arguments["session_ids"] == nil {
            let matches = queryItems.filter { $0.name == "session_ids" }
            if !matches.isEmpty {
                let values = try matches.map { item -> String in
                    guard let value = item.value, !value.isEmpty else {
                        throw InformationToolError.invalidArguments("session_ids values must be non-empty")
                    }
                    return value
                }
                arguments["session_ids"] = values
            }
        }
        for key in ["include_chat", "include_brief"] where arguments[key] == nil {
            if let raw = try queryValue([key]) {
                arguments[key] = try queryBoolean(raw, key: key)
            }
        }
        if arguments["limit"] == nil, let raw = try queryValue(["limit"]) {
            guard let limit = Int(raw) else {
                throw InformationToolError.invalidArguments("limit must be an integer")
            }
            arguments["limit"] = limit
        }
        return arguments
    }

    /// Parse the HTTP status query without silently turning malformed deep flags off.
    static func informationStatusArguments(requestTarget: String) throws -> [String: Any] {
        let queryItems = URL(string: "http://x" + requestTarget)
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let matches = queryItems.filter { $0.name == "deep" }
        guard matches.count <= 1 else {
            throw InformationToolError.invalidArguments("deep may appear only once")
        }
        guard let item = matches.first else { return [:] }
        guard let value = item.value, !value.isEmpty else {
            throw InformationToolError.invalidArguments("deep must have a value")
        }
        let deep: Bool
        switch value.lowercased() {
        case "1", "true", "yes", "on": deep = true
        case "0", "false", "no", "off": deep = false
        default: throw InformationToolError.invalidArguments("deep must be a boolean")
        }
        return ["deep": deep]
    }

    // MARK: - Strict tool argument validation

    static func mcpJSONObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(value)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InformationToolError.invalidArguments("topic response is not a JSON object")
        }
        return object
    }

    static func topicSourceReferences(
        _ arguments: [String: Any]
    ) throws -> [TopicSourceReference] {
        guard let raw = arguments["source_references"] else { return [] }
        guard let values = raw as? [Any] else {
            throw InformationToolError.invalidArguments("source_references must be an array of objects")
        }
        return try values.enumerated().map { index, value in
            guard let object = value as? [String: Any],
                  let kind = object["kind"] as? String, !kind.isEmpty,
                  let identifier = object["identifier"] as? String, !identifier.isEmpty else {
                throw InformationToolError.invalidArguments(
                    "source_references[\(index)] requires kind and identifier")
            }
            let sha256 = object["sha256"] as? String
            if object["sha256"] != nil && sha256 == nil {
                throw InformationToolError.invalidArguments(
                    "source_references[\(index)].sha256 must be a string")
            }
            return TopicSourceReference(kind: kind, identifier: identifier, sha256: sha256)
        }
    }

    static func requiredString(
        _ arguments: [String: Any], _ key: String
    ) throws -> String {
        guard let value = arguments[key] as? String,
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw InformationToolError.invalidArguments("\(key) is required")
        }
        return value
    }

    static func strictOptionalString(
        _ arguments: [String: Any], _ key: String
    ) throws -> String? {
        guard let raw = arguments[key] else { return nil }
        guard let value = raw as? String else {
            throw InformationToolError.invalidArguments("\(key) must be a string")
        }
        return value.isEmpty ? nil : value
    }

    static func strictOptionalStringArray(
        _ arguments: [String: Any], _ key: String
    ) throws -> [String]? {
        guard let raw = arguments[key] else { return nil }
        guard let values = raw as? [Any] else {
            throw InformationToolError.invalidArguments("\(key) must be an array of strings")
        }
        var result: [String] = []
        result.reserveCapacity(values.count)
        for (index, value) in values.enumerated() {
            guard let text = value as? String else {
                throw InformationToolError.invalidArguments(
                    "\(key)[\(index)] must be a string")
            }
            result.append(text)
        }
        return result
    }

    static func strictOptionalBoolean(
        _ arguments: [String: Any], _ key: String
    ) throws -> Bool? {
        guard let raw = arguments[key] else { return nil }
        guard let number = raw as? NSNumber,
              JSONValue.isBoolean(number) else {
            throw InformationToolError.invalidArguments("\(key) must be a boolean")
        }
        return number.boolValue
    }

    static func strictOptionalInteger(
        _ arguments: [String: Any], _ key: String
    ) throws -> Int? {
        guard let raw = arguments[key] else { return nil }
        guard let number = raw as? NSNumber,
              !JSONValue.isBoolean(number) else {
            throw InformationToolError.invalidArguments("\(key) must be an integer")
        }
        if let exactInteger = Int(number.stringValue) {
            return exactInteger
        }
        var decimal = number.decimalValue
        var integral = Decimal()
        NSDecimalRound(&integral, &decimal, 0, .plain)
        guard integral == decimal,
              let value = Int(NSDecimalNumber(decimal: integral).stringValue) else {
            throw InformationToolError.invalidArguments("\(key) must be an integer")
        }
        return value
    }

    static func strictOptionalJSONObject(
        _ arguments: [String: Any], _ key: String
    ) throws -> [String: Any]? {
        guard let raw = arguments[key] else { return nil }
        guard let object = raw as? [String: Any] else {
            throw InformationToolError.invalidArguments("\(key) must be an object")
        }
        return object
    }

    static func strictOptionalJSONObjectArray(
        _ arguments: [String: Any], _ key: String
    ) throws -> [[String: Any]]? {
        guard let raw = arguments[key] else { return nil }
        guard let values = raw as? [Any] else {
            throw InformationToolError.invalidArguments("\(key) must be an array of objects")
        }
        var result: [[String: Any]] = []
        result.reserveCapacity(values.count)
        for (index, value) in values.enumerated() {
            guard let object = value as? [String: Any] else {
                throw InformationToolError.invalidArguments(
                    "\(key)[\(index)] must be an object")
            }
            result.append(object)
        }
        return result
    }

    static func strictDeclaredSourceIdentity(
        from arguments: [String: Any]
    ) throws -> ESISDatabase.DeclaredSourceIdentity {
        for key in ["source_type", "source_session_id", "source_turn_id", "source_message_id"] {
            if let raw = arguments[key] {
                guard let value = raw as? String,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw InformationToolError.invalidArguments("\(key) must be a non-empty string")
                }
            }
        }
        let sourceType = try strictOptionalString(arguments, "source_type")
        let sourceSessionID = try strictOptionalString(arguments, "source_session_id")
        let sourceTurnID = try strictOptionalString(arguments, "source_turn_id")
        let sourceMessageID = try strictOptionalString(arguments, "source_message_id")
        let revision = try strictOptionalInteger(arguments, "source_revision")
        if let revision, revision < 1 {
            throw InformationToolError.invalidArguments("source_revision must be a positive integer")
        }
        return .init(
            sourceType: sourceType,
            sourceSessionID: sourceSessionID,
            sourceTurnID: sourceTurnID,
            sourceMessageID: sourceMessageID,
            sourceRevision: revision.map(String.init))
    }
}
