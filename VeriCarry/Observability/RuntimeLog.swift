import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

// The runtime log line itself. `Service.log` is the AppKit shell's door to it;
// the wire layer logs through here, so a portable server target never has to
// name `Service`.

/// Severity of a runtime log line.
public enum LogLevel: Int {
    case debug
    case info
    case warning
    case error
}

private var consoleLoggingEnabled: Bool {
    let value = ProcessInfo.processInfo.environment["VERICARRY_LOG_CONSOLE"]?.lowercased()
    return value == "1" || value == "true" || value == "on"
}

func runtimeLog(_ message: String, level: LogLevel = .info) {
    let icon: String

    switch level {
    case .debug: icon = "🔍"
    case .info: icon = "ℹ️"
    case .warning: icon = "⚠️"
    case .error: icon = "❌"
    }

    let line = "\(icon) \(message)"
    // debug folds into verbose: per-frame polling hints are not logged by default,
    // and `VERICARRY_TRACE_VERBOSE=1` turns them back on.
    if level == .debug {
        RuntimeTraceLogger.shared.traceVerbose(line)
    } else {
        RuntimeTraceLogger.shared.trace(line)
    }

    if consoleLoggingEnabled || level.rawValue >= LogLevel.warning.rawValue {
        print(line)
    }
}
