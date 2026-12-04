import Foundation
import Security

/// Non-secret Cloud API configuration. The actual provider credential is stored
/// separately in macOS Keychain and addressed by `credentialID`.
/// Persisted through `AppConfig.cloudAPIProfile`, whose property is public —
/// the type itself must therefore be public (same convention as
/// `ModelReference`); its members stay module-internal.
nonisolated public struct CloudAPIProfile: Codable, Equatable, Sendable {
    /// Which wire the upstream actually speaks. Declared by the operator, never
    /// probed: a provider that answers `/responses` natively must not be re-encoded
    /// through `/chat/completions` first. Absent or unknown means `chat`, which is
    /// what every profile written before this table existed used.
    enum Wire: String, Codable, Sendable, CaseIterable {
        case chat
        case responses
        case anthropic

        var label: String {
            switch self {
            case .chat: return "Chat Completions"
            case .responses: return "Responses"
            case .anthropic: return "Anthropic Messages"
            }
        }
    }

    var id: String
    var name: String
    var baseURL: String
    var model: String
    var wire: Wire

    var credentialID: String { id }

    init(
        id: String = UUID().uuidString.lowercased(),
        name: String = "Cloud API",
        baseURL: String = "https://api.openai.com/v1",
        model: String = "",
        wire: Wire = .chat
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.wire = wire
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, wire
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        model = try container.decode(String.self, forKey: .model)
        let declared = (try? container.decodeIfPresent(Wire.self, forKey: .wire)) ?? nil
        wire = declared ?? .chat
    }

    /// Validates the operator-supplied base URL and returns the Chat Completions
    /// endpoint. The base URL is expected to include the provider's API prefix
    /// (commonly `/v1`); SimiGo appends only `/chat/completions`.
    func chatCompletionsURL() throws -> URL {
        try endpoint(appending: "/chat/completions")
    }

    /// Responses endpoint under the same prefix. The base URL is the compatible-mode
    /// prefix (for example `https://host/compatible-mode/v1`).
    func responsesURL() throws -> URL {
        try endpoint(appending: "/responses")
    }

    /// Anthropic Messages endpoint. The base URL is the app root (for example
    /// `https://host/apps/anthropic`), so `/v1/messages` is appended here.
    func anthropicMessagesURL() throws -> URL {
        try endpoint(appending: "/v1/messages")
    }

    /// The single endpoint this profile's declared wire uses. One lookup, no probing.
    func wireURL() throws -> URL {
        switch wire {
        case .chat: return try chatCompletionsURL()
        case .responses: return try responsesURL()
        case .anthropic: return try anthropicMessagesURL()
        }
    }

    /// The other endpoint under the same prefix. Both the probe and inference addresses
    /// come from one validated segment; hand concatenation yields `/v1/chat/models`.
    private func endpoint(appending suffix: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw CloudAPIProfileError.invalidBaseURL
        }

        let isLoopback = host == "localhost" || host == "127.0.0.1"
            || host == "::1" || host == "[::1]"
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            throw CloudAPIProfileError.insecureBaseURL
        }

        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + suffix
        guard let endpoint = components.url else {
            throw CloudAPIProfileError.invalidBaseURL
        }
        return endpoint
    }

    func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw CloudAPIProfileError.missingRequiredField
        }
        _ = try wireURL()
    }

    /// Probe catalog address: `<base>/models`. The model name is not decided here; the
    /// provider's own list, and `model` is only a fallback when probing is unavailable.
    func modelsURL() throws -> URL {
        try endpoint(appending: "/models")
    }
}

nonisolated enum CloudAPIProfileError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case insecureBaseURL
    case missingRequiredField

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "API Base URL 无效；请输入完整的 HTTPS API 前缀（例如 https://api.example.com/v1）"
        case .insecureBaseURL:
            return "云端 API 必须使用 HTTPS；仅 localhost / 127.0.0.1 / ::1 允许 HTTP"
        case .missingRequiredField:
            return "请填写配置名称（模型名可留空，由探测决定；探测不可用时才需要手工兜底）"
        }
    }
}

/// Provider API keys are independent of LOCALB signing and transport identities.
/// Secrets never enter UserDefaults, profile JSON, request logs, or trace data.
nonisolated final class CloudAPIKeychainStore: @unchecked Sendable {
    static let shared = CloudAPIKeychainStore()

    private let service = "com.simigo.cloud-api"

    enum StoreError: LocalizedError, Sendable {
        case keychainStatus(OSStatus)
        case invalidCredentialData

        var errorDescription: String? {
            switch self {
            case .keychainStatus(let status):
                return "macOS Keychain 操作失败（OSStatus \(status)）"
            case .invalidCredentialData:
                return "Keychain 中的 API Key 不是有效 UTF-8 文本"
            }
        }
    }

    func save(_ apiKey: String, credentialID: String) throws {
        let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              !credentialID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = value.data(using: .utf8)
        else {
            throw CloudAPIProfileError.missingRequiredField
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: credentialID,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw StoreError.keychainStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw StoreError.keychainStatus(updateStatus)
        }
    }

    func read(credentialID: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: credentialID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw StoreError.keychainStatus(status)
        }
        guard let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else {
            throw StoreError.invalidCredentialData
        }
        return value
    }

    func delete(credentialID: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: credentialID,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.keychainStatus(status)
        }
    }
}
