import Foundation
import VeriCarryRuntimeContract
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One tray per user session.
///
/// Login-time start makes a second launch likely (the operator clicks the
/// launcher after logging in). Without this gate both trays register an icon
/// and race to spawn the host. The lock is held for the process lifetime; the
/// OS releases it when the process exits, however it exits.
public enum SingleInstance {
    public enum Outcome: Equatable {
        case acquired
        case alreadyRunning
        case failed(String)
    }

    #if os(Windows)
    nonisolated(unsafe) private static var mutexHandle: HANDLE?

    /// A per-session named mutex. `Local\` stays inside the logon session, so
    /// a remote desktop session and the console do not block each other.
    public static func acquire() -> Outcome {
        let name = "Local\\VeriCarryTray"
        SetLastError(0)
        let handle = name.withWide { CreateMutexW(nil, false, $0) }
        let error = GetLastError()
        if error == ERROR_ALREADY_EXISTS {
            if let handle { _ = CloseHandle(handle) }
            return .alreadyRunning
        }
        guard let handle else {
            return .failed("CreateMutexW failed (\(error))")
        }
        mutexHandle = handle
        return .acquired
    }
    #else
    nonisolated(unsafe) private static var lockDescriptor: Int32 = -1

    /// An exclusive non-blocking `flock` on `<managed root>/state/tray.lock`.
    /// The descriptor stays open for the process lifetime.
    public static func acquire(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Outcome {
        let root = ManagedPaths.managedRoot(env: environment)
        let url = root
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("tray.lock")
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
        } catch {
            return .failed("could not create \(url.deletingLastPathComponent().path): "
                + error.localizedDescription)
        }
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else {
            return .failed("could not open \(url.path): \(String(cString: strerror(errno)))")
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            _ = close(descriptor)
            if code == EWOULDBLOCK {
                return .alreadyRunning
            }
            return .failed("could not lock \(url.path): \(String(cString: strerror(code)))")
        }
        lockDescriptor = descriptor
        return .acquired
    }
    #endif
}
