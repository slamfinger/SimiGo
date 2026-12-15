import Foundation
import SimiGoHTTPServer

/// What the tray is allowed to offer, as data rather than as a menu built in
/// place.
///
/// The verbs are fixed (owner 2026-12-15): open the page, copy its address,
/// quit. Nothing else — a tray with its own settings becomes a second
/// configuration surface, and a second configuration surface is exactly the
/// drift `config.json` exists to prevent.
///
/// This type carries no platform code, so the same plan is what macOS and Linux
/// tests pin today and what a Windows adapter consumes tomorrow.
public struct TrayPlan: Equatable, Sendable {
    public enum Verb: String, CaseIterable, Sendable {
        case openPage
        case copyAddress
        case quit
    }

    public let port: Int

    public init(port: Int) {
        self.port = port
    }

    /// The page is loopback + plaintext only (`HTTPServer.localbRoutePolicy`
    /// refuses every other peer), so the address the tray opens or copies is
    /// always this one — never the LAN bind the host may also have.
    public var pageURL: String {
        "http://127.0.0.1:\(port)/ui"
    }

    public var healthURL: String {
        "http://127.0.0.1:\(port)/health"
    }

    /// One process, one port: the tray opens whatever the host resolved, not a
    /// second guess at the default.
    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TrayPlan {
        TrayPlan(port: PortableHost.resolvedPort(environment: environment))
    }
}
