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

#else

/// ponytail: off Apple there is no Keychain, so a provider API key cannot be
/// stored or read and every operation fails closed — a non-Apple host has no
/// cloud credential to send, and no secret is ever written anywhere else.
/// Stage 4 gives this a real secret store (DPAPI on Windows, libsecret on
/// Linux).
nonisolated final class CloudAPIKeychainStore: Sendable {
    static let shared = CloudAPIKeychainStore()

    enum StoreError: LocalizedError, Sendable {
        case keychainUnavailable

        var errorDescription: String? {
            "当前平台没有可用的凭据存储（Stage 4 提供）"
        }
    }

    func save(_ apiKey: String, credentialID: String) throws {
        throw StoreError.keychainUnavailable
    }

    func read(credentialID: String) throws -> String? {
        throw StoreError.keychainUnavailable
    }

    func delete(credentialID: String) throws {
        throw StoreError.keychainUnavailable
    }
}

#endif
