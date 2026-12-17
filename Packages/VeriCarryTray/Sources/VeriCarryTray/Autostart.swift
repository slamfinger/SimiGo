import Foundation
#if os(Windows)
import WinSDK
#elseif os(Linux)
import Glibc
#endif

/// Login-time start for the portable shell.
///
/// The operating system's own registration is the source of truth: Windows
/// writes `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, Linux writes
/// an XDG autostart `.desktop` entry. Nothing here goes into `config.json` —
/// that file is the host's settings, not the desktop session's state.
///
/// An entry means "registered for the next login". It does not start a second
/// tray now, and a group policy that ignores `Run` entries is outside what a
/// successful write can promise.
public enum Autostart {
    public static let linuxFileName = "vericarry.desktop"
    public static let windowsValueName = "VeriCarry"
    public static let windowsRunKeyPath =
        #"Software\Microsoft\Windows\CurrentVersion\Run"#

    public enum Failure: Error, LocalizedError, Equatable {
        case missingExecutable
        case registryOpenFailed(Int32)
        case registryWriteFailed(Int32)
        case registryDeleteFailed(Int32)
        case fileOperationFailed(String)

        public var errorDescription: String? {
            switch self {
            case .missingExecutable:
                return "找不到 vericarry-tray 的可执行文件路径，无法登记开机自启"
            case .registryOpenFailed(let code):
                return "无法打开注册表 Run 键（错误代码 \(code)）"
            case .registryWriteFailed(let code):
                return "写入注册表自启项失败（错误代码 \(code)）"
            case .registryDeleteFailed(let code):
                return "删除注册表自启项失败（错误代码 \(code)）"
            case .fileOperationFailed(let detail):
                return "无法写入开机自启文件：\(detail)"
            }
        }
    }

    // MARK: - Public surface

    /// True when the login entry exists. On Windows that is the `Run` value;
    /// elsewhere it is the XDG autostart file. A moved executable still counts
    /// as registered — enabling again rewrites it with this executable.
    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        windowsKeyPath: String = windowsRunKeyPath
    ) -> Bool {
        #if os(Windows)
        return windowsRegisteredValue(keyPath: windowsKeyPath) != nil
        #else
        return FileManager.default.fileExists(
            atPath: linuxAutostartURL(environment: environment).path)
        #endif
    }

    /// Registers or removes the login entry. `executable` exists for tests; a
    /// normal caller leaves it nil and gets the running tray binary.
    public static func setEnabled(
        _ enabled: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executable: String? = nil,
        windowsKeyPath: String = windowsRunKeyPath
    ) throws {
        #if os(Windows)
        if enabled {
            guard let path = executable ?? windowsCurrentExecutablePath(),
                  !path.isEmpty else {
                throw Failure.missingExecutable
            }
            // The Run value is a command line, not a bare path: quotes keep a
            // directory with spaces one argument.
            try windowsWrite("\"\(path)\"", keyPath: windowsKeyPath)
        } else {
            try windowsWrite(nil, keyPath: windowsKeyPath)
        }
        #else
        let url = linuxAutostartURL(environment: environment)
        if enabled {
            guard let path = executable ?? currentExecutablePath(),
                  !path.isEmpty else {
                throw Failure.missingExecutable
            }
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try Data(desktopEntry(executable: path).utf8)
                    .write(to: url, options: [.atomic])
            } catch {
                throw Failure.fileOperationFailed(error.localizedDescription)
            }
        } else {
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                throw Failure.fileOperationFailed(error.localizedDescription)
            }
        }
        #endif
    }

    // MARK: - Linux XDG autostart

    /// `$XDG_CONFIG_HOME/autostart/vericarry.desktop`, falling back to
    /// `$HOME/.config` when the variable is unset or not absolute.
    static func linuxAutostartURL(environment: [String: String]) -> URL {
        let configHome: String
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            configHome = xdg
        } else if let home = environment["HOME"], home.hasPrefix("/") {
            configHome = home + "/.config"
        } else {
            configHome = FileManager.default.homeDirectoryForCurrentUser.path
                + "/.config"
        }
        return URL(fileURLWithPath: configHome, isDirectory: true)
            .appendingPathComponent("autostart", isDirectory: true)
            .appendingPathComponent(linuxFileName)
    }

    static func desktopEntry(executable: String) -> String {
        """
        [Desktop Entry]
        Type=Application
        Name=VeriCarry
        Comment=VeriCarry tray and local host
        Exec=\(desktopExecArgument(executable))
        Terminal=false
        X-GNOME-Autostart-enabled=true

        """
    }

    /// One argument for a Desktop Entry `Exec` key: always quoted, with the
    /// spec's reserved characters escaped and `%` doubled so it is not read
    /// as a field code.
    static func desktopExecArgument(_ path: String) -> String {
        var escaped = ""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "%": escaped += "%%"
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "`": escaped += "\\`"
            case "$": escaped += "\\$"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }

    private static func currentExecutablePath() -> String? {
        #if os(Linux)
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlink("/proc/self/exe", &buffer, buffer.count - 1)
        if count > 0 {
            return String(cString: buffer)
        }
        #endif
        if let path = Bundle.main.executableURL?.path, !path.isEmpty { return path }
        return CommandLine.arguments.first
    }

    // MARK: - Windows Run key

    #if os(Windows)
    // winnt.h's composite access macros do not import into Swift.
    private static let keyReadAccess: REGSAM = 0x20019
    private static let keyWriteAccess: REGSAM = 0x20006

    private static func windowsCurrentExecutablePath() -> String? {
        var buffer = [WCHAR](repeating: 0, count: 1024)
        let length = GetModuleFileNameW(nil, &buffer, DWORD(buffer.count))
        guard length > 0, length < DWORD(buffer.count) else { return nil }
        return String(decoding: buffer[0..<Int(length)], as: UTF16.self)
    }

    static func windowsRegisteredValue(keyPath: String) -> String? {
        var key: HKEY?
        let path = Array(keyPath.utf16) + [0]
        let opened = path.withUnsafeBufferPointer {
            RegOpenKeyExW(HKEY_CURRENT_USER, $0.baseAddress, 0, keyReadAccess, &key)
        }
        guard opened == ERROR_SUCCESS, let key else { return nil }
        defer { RegCloseKey(key) }
        let name = Array(windowsValueName.utf16) + [0]
        var type: DWORD = 0
        var size: DWORD = 0
        let queried = name.withUnsafeBufferPointer {
            RegQueryValueExW(key, $0.baseAddress, nil, &type, nil, &size)
        }
        guard queried == ERROR_SUCCESS, type == DWORD(REG_SZ), size > 0 else {
            return nil
        }
        let count = Int(size) / MemoryLayout<WCHAR>.size
        var buffer = [WCHAR](repeating: 0, count: count)
        let status = name.withUnsafeBufferPointer { namePtr in
            buffer.withUnsafeMutableBufferPointer { buf in
                buf.baseAddress!.withMemoryRebound(
                    to: UInt8.self, capacity: Int(size)
                ) { bytes in
                    RegQueryValueExW(key, namePtr.baseAddress, nil, &type, bytes, &size)
                }
            }
        }
        guard status == ERROR_SUCCESS else { return nil }
        while buffer.last == 0 { buffer.removeLast() }
        return String(decoding: buffer, as: UTF16.self)
    }

    private static func windowsWrite(_ value: String?, keyPath: String) throws {
        var key: HKEY?
        let path = Array(keyPath.utf16) + [0]
        let opened = path.withUnsafeBufferPointer {
            RegCreateKeyExW(
                HKEY_CURRENT_USER, $0.baseAddress, 0, nil, 0,
                keyWriteAccess, nil, &key, nil)
        }
        guard opened == ERROR_SUCCESS, let key else {
            throw Failure.registryOpenFailed(Int32(opened))
        }
        defer { RegCloseKey(key) }
        let name = Array(windowsValueName.utf16) + [0]
        if let value {
            var units = Array(value.utf16)
            units.append(0)
            let bytes = DWORD(units.count * MemoryLayout<WCHAR>.size)
            let status = name.withUnsafeBufferPointer { namePtr in
                units.withUnsafeBufferPointer { valuePtr in
                    valuePtr.baseAddress!.withMemoryRebound(
                        to: UInt8.self, capacity: Int(bytes)
                    ) { data in
                        RegSetValueExW(
                            key, namePtr.baseAddress, 0, DWORD(REG_SZ),
                            data, bytes)
                    }
                }
            }
            guard status == ERROR_SUCCESS else {
                throw Failure.registryWriteFailed(Int32(status))
            }
        } else {
            let status = name.withUnsafeBufferPointer {
                RegDeleteValueW(key, $0.baseAddress)
            }
            if status != ERROR_SUCCESS && status != ERROR_FILE_NOT_FOUND {
                throw Failure.registryDeleteFailed(Int32(status))
            }
        }
    }
    #endif
}
