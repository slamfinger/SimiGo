import Foundation

public struct HTTPResponse: Sendable {
    public let status: Int
    public let body: Data
    public let contentType: String

    public init(status: Int, body: Data = Data(), contentType: String = "application/json; charset=utf-8") {
        self.status = status
        self.body = body
        self.contentType = contentType
    }
}

/// Loopback MCP endpoint that lets a cloud ChatGPT session read approved local
/// files and, when enabled, hand one concrete task to the local Codex.
public final class Bridge {
    public static let version = "0.1.0"

    public let config: BridgeConfig
    private let toolbox: Toolbox

    public init(config: BridgeConfig) {
        self.config = config
        self.toolbox = Toolbox(config: config)
    }

    public func handle(method: String, path: String,
                       headers: [String: String], body: Data) -> HTTPResponse {
        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path

        if method == "GET", cleanPath == "/healthz" {
            return json(200, ["status": "ok", "server": "simigo-bridge", "version": Self.version])
        }

        guard method == "POST" else {
            return json(404, ["error": "route not found"])
        }

        let authorized: Bool
        if cleanPath == "/mcp" {
            authorized = Self.bearer(headers["authorization"], matches: config.authToken)
        } else if cleanPath.hasPrefix("/mcp/") {
            let supplied = String(cleanPath.dropFirst("/mcp/".count))
            authorized = !config.connectorSecret.isEmpty && constantTimeEqual(supplied, config.connectorSecret)
        } else {
            return json(404, ["error": "route not found"])
        }
        guard authorized else {
            return json(401, ["error": "unauthorized"])
        }

        guard let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return jsonrpcError(id: NSNull(), code: -32700, message: "parse error")
        }
        return mcp(request)
    }

    private func mcp(_ request: [String: Any]) -> HTTPResponse {
        let method = request["method"] as? String ?? ""
        let id: Any = request["id"] ?? NSNull()
        let params = request["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let version = params["protocolVersion"] as? String ?? "2024-11-05"
            return jsonrpcResult(id: id, result: [
                "protocolVersion": version,
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "simigo-bridge", "version": Self.version],
            ])
        case "notifications/initialized", "notifications/cancelled":
            return HTTPResponse(status: 202, body: Data())
        case "ping":
            return jsonrpcResult(id: id, result: [:])
        case "tools/list":
            return jsonrpcResult(id: id, result: ["tools": toolbox.definitions()])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return jsonrpcError(id: id, code: -32602, message: "params.name is required")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let text = try toolbox.call(name: name, arguments: arguments)
                return jsonrpcResult(id: id, result: [
                    "content": [["type": "text", "text": text]],
                    "isError": false,
                ])
            } catch {
                return jsonrpcResult(id: id, result: [
                    "content": [["type": "text", "text": "\(error)"]],
                    "isError": true,
                ])
            }
        default:
            return jsonrpcError(id: id, code: -32601, message: "method not found: \(method)")
        }
    }

    private func jsonrpcResult(id: Any, result: [String: Any]) -> HTTPResponse {
        var payload: [String: Any] = ["jsonrpc": "2.0", "result": result]
        payload["id"] = id
        return json(200, payload)
    }

    private func jsonrpcError(id: Any, code: Int, message: String) -> HTTPResponse {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message],
        ]
        payload["id"] = id
        return json(200, payload)
    }

    private func json(_ status: Int, _ value: Any) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, body: data)
    }

    static func bearer(_ header: String?, matches token: String) -> Bool {
        guard let header, header.hasPrefix("Bearer "), !token.isEmpty else { return false }
        return constantTimeEqual(String(header.dropFirst("Bearer ".count)), token)
    }

    private func constantTimeEqual(_ left: String, _ right: String) -> Bool {
        Self.constantTimeEqual(left, right)
    }

    static func constantTimeEqual(_ left: String, _ right: String) -> Bool {
        let lhs = Array(left.utf8), rhs = Array(right.utf8)
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }
}
