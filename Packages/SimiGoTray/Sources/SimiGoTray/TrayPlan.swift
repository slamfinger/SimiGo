import Foundation
import SimiGoHTTPServer

/// What the tray offers, as data rather than as a menu built in place.
///
/// The shape matches the macOS shell (owner 2026-12-15): a tray icon with a
/// menu (status, copy address, restart service, settings, quit) and a native
/// settings window. There is no browser page: the settings window edits the
/// host's keys in the one `config.json`, which stays the only configuration
/// store.
///
/// This type carries no platform code, so the same plan is what the package
/// tests pin and what the Windows adapter consumes.
public struct TrayPlan: Equatable, Sendable {
    public enum Verb: String, CaseIterable, Sendable {
        case copyAddress
        case restartService
        case settings
        case quit
    }

    public let port: Int

    public init(port: Int) {
        self.port = port
    }

    /// The address the operator hands to an agent: loopback, plaintext, the
    /// OpenAI-compatible root. Never the LAN bind the host may also have — that
    /// one is for peers that can do the LOCALB handshake, not for a menu item.
    public var baseURL: String {
        "http://127.0.0.1:\(port)"
    }

    public var healthURL: String {
        "http://127.0.0.1:\(port)/health"
    }

    /// One process, one port: the tray copies whatever the host resolved, not a
    /// second guess at the default.
    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TrayPlan {
        TrayPlan(port: PortableHost.resolvedPort(environment: environment))
    }
}
