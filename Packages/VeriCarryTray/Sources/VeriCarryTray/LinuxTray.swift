#if os(Linux)
import Foundation
import Glibc

/// The Linux shell: a StatusNotifierItem on the session bus with a DBusMenu
/// carrying the same items as the macOS menu bar app and the Windows tray.
///
/// It is a launcher, not a second product: it starts `vericarry-server` beside
/// itself only when nothing answers `/health`, opens the one `config.json`
/// from the settings item, and stops the child it started on quit. A host the
/// operator started is never ours to kill.
public enum LinuxTray {
    nonisolated(unsafe) private static var stopRequested = false

    public static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        // A login-time start plus a hand launch would otherwise stack two
        // icons and race to spawn the host.
        switch SingleInstance.acquire(environment: environment) {
        case .acquired:
            break
        case .alreadyRunning:
            writeStderr("vericarry-tray: another tray is already running\n")
            return 0
        case .failed(let reason):
            writeStderr("vericarry-tray: single-instance lock failed: \(reason)\n")
            return 1
        }
        guard let address = DBusConnection.sessionAddress(environment: environment) else {
            writeStderr(
                "vericarry-tray: no D-Bus session bus (DBUS_SESSION_BUS_ADDRESS is unset); "
                + "run vericarry-server directly and point agents at http://127.0.0.1:<port>\n")
            return 0
        }

        let connection: DBusConnection
        do {
            connection = try DBusConnection(address: address)
            try connection.authenticate()
            _ = try connection.hello()
        } catch {
            writeStderr("vericarry-tray: cannot reach the D-Bus session bus: \(error)\n")
            return 0
        }

        let serviceName = StatusNotifier.serviceName(pid: getpid())
        do {
            let result = try connection.requestName(serviceName)
            guard result == 1 || result == 4 else {
                writeStderr(
                    "vericarry-tray: could not own \(serviceName) (RequestName returned \(result))\n")
                connection.closeConnection()
                return 1
            }
        } catch {
            writeStderr("vericarry-tray: could not own \(serviceName): \(error)\n")
            connection.closeConnection()
            return 1
        }

        var plan = TrayPlan.resolved(environment: environment)
        guard registerWithWatcher(connection, serviceName: serviceName, plan: plan) else {
            writeStderr(
                "vericarry-tray: no StatusNotifierWatcher on this session bus; "
                + "run vericarry-server directly and point agents at http://127.0.0.1:<port>\n")
            connection.closeConnection()
            return 0
        }

        var child = HostLauncher.ensureRunning(plan: plan, environment: environment)
        print("vericarry-tray: \(plan.baseURL)")

        stopRequested = false
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        let signalSources: [DispatchSourceSignal] = [SIGINT, SIGTERM].map { signalNumber in
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber, queue: .global())
            source.setEventHandler {
                stopRequested = true
                connection.shutdownConnection()
            }
            source.resume()
            return source
        }

        withExtendedLifetime(signalSources) {
            while !stopRequested {
                let message: DBusWire.Message
                do {
                    message = try connection.readMessage()
                } catch {
                    if stopRequested { break }
                    writeStderr("vericarry-tray: D-Bus connection closed: \(error)\n")
                    break
                }
                if message.type == .methodCall {
                    do {
                        try answer(message, on: connection, plan: plan)
                    } catch {
                        writeStderr("vericarry-tray: could not answer D-Bus call: \(error)\n")
                        break
                    }
                }
                if let action = TrayResponder.action(for: message) {
                    switch action {
                    case .copyAddress:
                        copyToClipboard(plan.baseURL)
                    case .restartService:
                        plan = TrayPlan.resolved(environment: environment)
                        child = restartHost(
                            child: child, plan: plan, environment: environment)
                    case .settings:
                        let opened = LinuxSettingsWindow.run(environment: environment) {
                            plan = TrayPlan.resolved(environment: environment)
                            child = restartHost(
                                child: child, plan: plan, environment: environment)
                        }
                        if !opened {
                            openConfigInEditor(environment: environment)
                        }
                    case .quit:
                        stopRequested = true
                    }
                }
            }
        }

        child?.terminate()
        connection.closeConnection()
        return 0
    }

    // MARK: - Registration

    private static func registerWithWatcher(
        _ connection: DBusConnection, serviceName: String, plan: TrayPlan
    ) -> Bool {
        for watcher in [StatusNotifier.watcherName, StatusNotifier.legacyWatcherName] {
            do {
                _ = try connection.call(
                    destination: watcher,
                    path: StatusNotifier.watcherPath,
                    interfaceName: watcher,
                    member: "RegisterStatusNotifierItem",
                    signature: "s"
                ) { encoder in
                    encoder.writeString(serviceName)
                } whileWaiting: { message in
                    try answer(message, on: connection, plan: plan)
                }
                return true
            } catch {
                continue
            }
        }
        return false
    }

    private static func answer(
        _ message: DBusWire.Message, on connection: DBusConnection, plan: TrayPlan
    ) throws {
        switch TrayResponder.respond(to: message, plan: plan) {
        case .reply(let signature, let body):
            try connection.sendReply(to: message, signature: signature, body: body)
        case .error(let name, let text):
            try connection.sendError(to: message, name: name, text: text)
        }
    }

    // MARK: - Menu actions

    private static func restartHost(
        child: Process?, plan: TrayPlan, environment: [String: String]
    ) -> Process? {
        if let running = child {
            running.terminate()
            running.waitUntilExit()
            return HostLauncher.ensureRunning(plan: plan, environment: environment)
        }
        let started = HostLauncher.ensureRunning(plan: plan, environment: environment)
        if started == nil {
            notify("宿主由其他进程启动，无法从这里重启。")
        }
        return started
    }

    private static func copyToClipboard(_ text: String) {
        let candidates: [([String], String)] = [
            (["wl-copy"], "wl-copy"),
            (["xclip", "-selection", "clipboard"], "xclip"),
            (["xsel", "--clipboard", "--input"], "xsel"),
        ]
        for (arguments, name) in candidates {
            guard let executable = executableInPath(name) else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = Array(arguments.dropFirst())
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardInput = pipe
            do {
                try process.run()
                pipe.fileHandleForWriting.write(Data(text.utf8))
                try? pipe.fileHandleForWriting.close()
                process.waitUntilExit()
                if process.terminationStatus == 0 { return }
            } catch {
                continue
            }
        }
        notify(text)
    }

    /// Fallback when GTK (or a display) is unavailable: open the one
    /// `config.json` in the desktop's default editor. The settings window is
    /// the normal path and writes through the same `ShellSettings`.
    private static func openConfigInEditor(environment: [String: String]) {
        let url = ShellSettings.configURL(environment: environment)
        if let opener = executableInPath("xdg-open") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: opener)
            process.arguments = [url.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil { return }
        }
        notify("配置文件：\(url.path)")
    }

    private static func executableInPath(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in path.split(separator: ":") {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func notify(_ text: String) {
        guard let executable = executableInPath("notify-send") else {
            writeStderr("vericarry-tray: \(text)\n")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["VeriCarry", text]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
#endif
