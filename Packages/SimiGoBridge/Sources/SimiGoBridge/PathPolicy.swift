import Foundation

public enum PathPolicyError: Error, CustomStringConvertible {
    case refused(String)

    public var description: String {
        switch self {
        case .refused(let reason): return reason
        }
    }
}

public enum Access {
    case read, write, execute
}

/// Path authorization, ported from the Python bridge's security.py: a path is
/// usable only when it resolves inside a grant that carries the access, and
/// never when it looks like a credential store.
public enum PathPolicy {
    static let sensitiveSegments: Set<String> = [
        ".aws", ".azure", ".config/gh", ".docker", ".gnupg", ".kube", ".ssh",
        ".1password", "keychains", "login.keychain-db",
    ]
    static let sensitiveSuffixes: Set<String> = [
        ".pem", ".key", ".p12", ".pfx", ".crt", ".cer",
    ]
    static let sensitiveNames: Set<String> = [
        ".env", ".envrc", ".env.local", ".env.production", ".pypirc", ".netrc",
        ".npmrc", "credentials.json", "pip.conf", "id_rsa", "id_ed25519", "known_hosts",
    ]
    static let sensitiveKeywords: Set<String> = [
        "api_key", "apikey", "auth_token", "credential", "credentials", "oauth",
        "password", "private_key", "secret", "token",
    ]

    public static func expand(_ raw: String) -> URL {
        let expanded = (raw as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(expanded)
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    public static func isSensitive(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let name = resolved.lastPathComponent.lowercased()
        let suffix = resolved.pathExtension.lowercased()
        if sensitiveNames.contains(name) || name.hasPrefix(".env.") {
            return true
        }
        if !suffix.isEmpty, sensitiveSuffixes.contains("." + suffix) {
            return true
        }
        let parts = resolved.pathComponents.map { $0.lowercased() }
        let joined = parts.joined(separator: "/")
        if sensitiveSegments.contains(where: { joined.contains($0) }) {
            return true
        }
        return sensitiveKeywords.contains(where: { name.contains($0) })
    }

    public static func isWithin(_ child: URL, _ parent: URL) -> Bool {
        let childPath = child.resolvingSymlinksInPath().standardizedFileURL.path
        let parentPath = parent.resolvingSymlinksInPath().standardizedFileURL.path
        if childPath == parentPath { return true }
        return childPath.hasPrefix(parentPath.hasSuffix("/") ? parentPath : parentPath + "/")
    }

    public static func grant(for url: URL, in grants: [Grant],
                             access: Access, sensitiveCheck: Bool = true) throws -> Grant {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        if sensitiveCheck, isSensitive(resolved) {
            throw PathPolicyError.refused("path looks like a credential store: \(resolved.path)")
        }
        for grant in grants {
            guard isWithin(resolved, grant.resolved) else { continue }
            switch access {
            case .read where grant.read: return grant
            case .write where grant.write: return grant
            case .execute where grant.execute: return grant
            default: continue
            }
        }
        throw PathPolicyError.refused("path is outside every grant with \(access) access: \(resolved.path)")
    }
}
