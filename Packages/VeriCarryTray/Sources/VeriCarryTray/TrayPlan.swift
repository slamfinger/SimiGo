import Foundation
import VeriCarryHTTPServer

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
    public let listenMode: ShellSettings.ListenMode

    public init(port: Int, listenMode: ShellSettings.ListenMode = .localhost) {
        self.port = port
        self.listenMode = listenMode
    }

    /// A LAN bind terminates TLS in-process on every interface, loopback
    /// included — there is no plaintext port left to hand out.
    public var scheme: String { listenMode == .lan ? "https" : "http" }

    /// The address the operator hands to an agent: the loopback root the host
    /// serves. Never the LAN bind address — that one is for peers that can do
    /// the LOCALB handshake, not for a menu item.
    public var baseURL: String {
        "\(scheme)://127.0.0.1:\(port)"
    }

    public var healthURL: String {
        "\(baseURL)/health"
    }

    /// One process, one port: the tray copies whatever the host resolved, not a
    /// second guess at the default.
    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TrayPlan {
        TrayPlan(
            port: PortableHost.resolvedPort(environment: environment),
            listenMode: ShellSettings.load(environment: environment).listenMode)
    }
}
