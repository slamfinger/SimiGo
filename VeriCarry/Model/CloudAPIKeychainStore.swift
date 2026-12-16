import Foundation
#if canImport(Security)
import Security
#endif

// The credential store behind `CloudAPIProfile.credentialID`. It is the only
// part of the profile that touches the macOS Keychain, so it lives apart from
// `CloudAPIProfile.swift`, which a portable server target takes as is.

#if canImport(Security)

/// Provider API keys are independent of LOCALB signing and transport identities.
/// Secrets never enter UserDefaults, profile JSON, request logs, or trace data.
nonisolated final class CloudAPIKeychainStore: Sendable {
    static let shared = CloudAPIKeychainStore()

    /// The current service name. The pre-rename name is only ever READ from,
    /// by the one-time adoption below.
    private static let serviceName = "com.vericarry.cloud-api"

    private let service = CloudAPIKeychainStore.serviceName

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

    /// Names only, sorted. `vericarry-server --list-credentials` prints these; a
    /// diagnostic that could print a stored key would be its own leak.
    func credentialNames() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else {
            throw StoreError.keychainStatus(status)
        }
        let items = result as? [[String: Any]] ?? []
        return items
            .compactMap { $0[kSecAttrAccount as String] as? String }
            .sorted()
    }

    /// One-time adoption of credentials saved under the pre-rename service
    /// name.
    ///
    /// The credential is copied under the current service name, so a key
    /// entered before the rename keeps working afterwards. The legacy item is
    /// left in place, and the current one always wins: an operator who
    /// already re-entered the key under the new name keeps that one.
    ///
    /// Returns the credential ids that were adopted.
    @discardableResult
    static func adoptLegacyCredentials(
        fromLegacyService legacyService: String
    ) -> [String] {
        guard legacyService != serviceName else { return [] }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        var adopted: [String] = []
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data
            else { continue }
            let currentQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account
            ]
            var existing: CFTypeRef?
            let existingStatus = SecItemCopyMatching(currentQuery as CFDictionary, &existing)
            if existingStatus == errSecSuccess { continue }
            guard existingStatus == errSecItemNotFound else { continue }
            var addItem = currentQuery
            addItem[kSecValueData as String] = data
            if SecItemAdd(addItem as CFDictionary, nil) == errSecSuccess {
                adopted.append(account)
            }
        }
        return adopted
    }
}

#else

/// Off Apple there is no Keychain, so the same three calls go to
/// `FileSecretStore`: one file per `credentialID` under `<managed root>/secrets`,
/// mode `0600` where modes exist, never cached in memory. The boundary is the
/// one the LOCALB record-signing key already uses on these platforms.
///
/// This store is reachable without the app, which is the point: a Windows or
/// Linux box has no settings window, so `vericarry-server --set-credential <id>`
/// (value on stdin) is the way a key gets in.
///
/// The upgrade path is a different backend, not a different caller: DPAPI on
/// Windows / libsecret on Linux would sit behind these same methods.
nonisolated final class CloudAPIKeychainStore: Sendable {
    static let shared = CloudAPIKeychainStore()

    enum StoreError: LocalizedError, Sendable {
        case invalidCredentialData

        var errorDescription: String? {
            "凭据文件不是有效的 UTF-8 文本"
        }
    }

    private let store: FileSecretStore

    init(store: FileSecretStore = .defaultStore()) {
        self.store = store
    }

    func save(_ apiKey: String, credentialID: String) throws {
        let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              !credentialID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw CloudAPIProfileError.missingRequiredField
        }
        try store.save(value, as: credentialID)
    }

    func read(credentialID: String) throws -> String? {
        try store.read(credentialID)
    }

    func delete(credentialID: String) throws {
        try store.delete(credentialID)
    }

    func credentialNames() throws -> [String] {
        try store.names()
    }

    /// Off Apple the credential store is one file per credential id under the
    /// managed root, so it travels with the root adoption: there is no
    /// service name to re-point.
    @discardableResult
    static func adoptLegacyCredentials(
        fromLegacyService legacyService: String
    ) -> [String] { [] }
}

#endif

/// The store as the portable host's command line sees it. The platform split
/// (Keychain on macOS, `FileSecretStore` elsewhere) stays inside
/// `CloudAPIKeychainStore`; this is only the public face, because
/// `vericarry-server` is a separate module.
public enum HostCredentialAdmin {
    public static func save(_ apiKey: String, credentialID: String) throws {
        try CloudAPIKeychainStore.shared.save(apiKey, credentialID: credentialID)
    }

    public static func delete(credentialID: String) throws {
        try CloudAPIKeychainStore.shared.delete(credentialID: credentialID)
    }

    /// Names only. Never values.
    public static func names() throws -> [String] {
        try CloudAPIKeychainStore.shared.credentialNames()
    }

    /// Read a credential with an explicit managed root. The portable host
    /// resolves its own `config.json` from an injected environment, so the
    /// file-backed store must use that root rather than the process's.
    static func read(
        credentialID: String,
        environment: [String: String]
    ) throws -> String? {
        #if canImport(Security)
        if let key = try CloudAPIKeychainStore.shared.read(credentialID: credentialID) {
            return key
        }
        // A host-driven or test-managed root has no Keychain entry for this
        // id; the file store is the same fallback the off-Apple host uses.
        return try FileSecretStore.defaultStore(environment: environment)
            .read(credentialID)
        #else
        return try FileSecretStore.defaultStore(environment: environment)
            .read(credentialID)
        #endif
    }
}
