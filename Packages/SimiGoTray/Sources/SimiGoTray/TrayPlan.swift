import Foundation
import SimiGoHTTPServer

/// What the tray is allowed to offer, as data rather than as a menu built in
/// place.
///
/// The verbs are fixed (owner 2026-12-15, revised the same day): copy the
/// address, quit. The shell has no window and no page — the product is the
/// package, and the address is what an agent is pointed at. Nothing else: a
/// tray with its own settings becomes a second configuration surface, and a
/// second configuration surface is exactly the drift `config.json` exists to
/// prevent.
///
/// This type carries no platform code, so the same plan is what macOS and Linux
/// tests pin today and what a Windows adapter consumes tomorrow.
public struct TrayPlan: Equatable, Sendable {
    public enum Verb: String, CaseIterable, Sendable {
        case copyAddress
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
