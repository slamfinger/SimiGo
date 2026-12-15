#if os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WinSDK
import SimiGoHTTPServer

/// The Windows shell: the tray's shape matches the macOS menu bar app
/// (`ADR_PORTABLE_SHELL_20261215.md`) — a notification-area icon with a menu
/// (address, copy, restart service, settings, quit) and a native settings
/// window over the host's keys in `config.json`. There is no browser page.
///
/// It is a launcher, not a second product: it starts `simigo-server.exe` beside
/// itself only when nothing answers `/health`, writes settings back into the
/// one `config.json` the host reads, and quitting removes the icon and stops
/// the child it started — never a host the operator started.
///
/// The Win32 surface is a hidden tray window, one icon, one popup menu and one
/// plain window for settings. `Shell_NotifyIconW` and `NOTIFYICONDATAW` import
/// from Swift (`PROBE|tray|PASS`, windows-latest run 49488626875), which is why
/// this is an ordinary adapter rather than the hand-written ABI layer SChannel
/// needs.
public enum WindowsTray {
    private static let windowClass = "SimiGoTrayWindow"
    private static let trayCallbackMessage = UINT(WM_APP) + 1
    private static let trayIconID: UINT = 1
    private static let menuCopy: UINT_PTR = 1
    private static let menuRestart: UINT_PTR = 2
    private static let menuSettings: UINT_PTR = 3
    private static let menuQuit: UINT_PTR = 4

    /// `IDI_APPLICATION` / `IDC_ARROW` are `MAKEINTRESOURCEW(32512)`; both are
    /// the same number, and neither is importable as a Swift constant.
    private static let stockResource = UnsafeMutablePointer<WCHAR>(bitPattern: 32512)

    // The window procedure is a C function pointer, so it cannot capture. The
    // plan and the child handle live here instead; there is exactly one tray.
    nonisolated(unsafe) private static var plan = TrayPlan(port: 8000)
    nonisolated(unsafe) private static var child: Process?
    nonisolated(unsafe) private static var launchEnvironment: [String: String] = [:]
    nonisolated(unsafe) private static var trayWindow: HWND?

    public static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        launchEnvironment = environment
        plan = TrayPlan.resolved(environment: environment)

        // The host may already be running (the usual case: the operator started
        // it, or a previous tray did). Only spawn when nothing answers.
        child = HostLauncher.ensureRunning(plan: plan, environment: environment)

        let instance = GetModuleHandleW(nil)

        var classInfo = WNDCLASSW()
        classInfo.style = 0
        classInfo.lpfnWndProc = trayWindowProc
        classInfo.cbClsExtra = 0
        classInfo.cbWndExtra = 0
        classInfo.hInstance = instance
        classInfo.hIcon = loadTrayIcon()
        classInfo.hCursor = LoadCursorW(nil, stockResource)
        classInfo.hbrBackground = nil
        classInfo.lpszMenuName = nil
        classInfo.lpszClassName = nil

        let registered = windowClass.withWide { name -> ATOM in
            classInfo.lpszClassName = name
            return RegisterClassW(&classInfo)
        }
        guard registered != 0 || GetLastError() == ERROR_CLASS_ALREADY_EXISTS else {
            FileHandle.standardError.write(
                Data("simigo-tray: RegisterClassW failed (\(GetLastError()))\n".utf8))
            return 1
        }

        let window: HWND? = windowClass.withWide { name in
            "SimiGo".withWide { title in
                CreateWindowExW(
                    0, name, title, 0, 0, 0, 0, 0,
                    nil, nil, instance, nil)
            }
        }
        guard let window else {
            FileHandle.standardError.write(
                Data("simigo-tray: CreateWindowExW failed (\(GetLastError()))\n".utf8))
            return 1
        }
        trayWindow = window

        guard addTrayIcon(hwnd: window) else {
            FileHandle.standardError.write(
                Data("simigo-tray: Shell_NotifyIconW(NIM_ADD) failed\n".utf8))
            DestroyWindow(window)
            return 1
        }
        print("simigo-tray: \(plan.baseURL)")

        var message = MSG()
        while true {
            // `GetMessageW` answers BOOL, which Swift sees as `Bool`: 0 and -1
            // both arrive as false, and both mean the loop is over.
            if !GetMessageW(&message, nil, 0, 0) { break }
            TranslateMessage(&message)
            DispatchMessageW(&message)
        }

        removeTrayIcon(hwnd: window)
        trayWindow = nil
        child?.terminate()
        return 0
    }

    // MARK: - Tray icon

    private static func addTrayIcon(hwnd: HWND) -> Bool {
        var data = NOTIFYICONDATAW()
        data.cbSize = UINT(MemoryLayout<NOTIFYICONDATAW>.size)
        data.hWnd = hwnd
        data.uID = trayIconID
        data.uFlags = UINT(NIF_MESSAGE) | UINT(NIF_ICON) | UINT(NIF_TIP)
        data.uCallbackMessage = trayCallbackMessage
        data.hIcon = loadTrayIcon()
        let tip = Array("SimiGo — \(plan.baseURL)".utf16)
        withUnsafeMutableBytes(of: &data.szTip) { raw in
            let buffer = raw.bindMemory(to: WCHAR.self)
            let limit = min(tip.count, buffer.count - 1)
            for index in 0..<limit { buffer[index] = tip[index] }
            buffer[limit] = 0
        }
        return Shell_NotifyIconW(UINT(NIM_ADD), &data)
    }

    private static func removeTrayIcon(hwnd: HWND) {
        var data = NOTIFYICONDATAW()
        data.cbSize = UINT(MemoryLayout<NOTIFYICONDATAW>.size)
        data.hWnd = hwnd
        data.uID = trayIconID
        _ = Shell_NotifyIconW(UINT(NIM_DELETE), &data)
    }

    /// The executable's own icon when it carries one, the stock information
    /// icon otherwise — a tray with no icon shows a blank cell.
    private static func loadTrayIcon() -> HICON? {
        if let path = Bundle.main.executableURL?.path {
            var small: HICON?
            var large: HICON?
            let count = path.withWide { ExtractIconExW($0, 0, &large, &small, 1) }
            if count > 0 { return small ?? large }
        }
        return LoadIconW(nil, stockResource)
    }

    // MARK: - Menu

    private static func showMenu(hwnd: HWND) {
        guard let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        let status = "SimiGo — \(plan.baseURL)"
        status.withWide {
            AppendMenuW(
                menu,
                UINT(MF_STRING) | UINT(MF_DISABLED) | UINT(MF_GRAYED),
                0, $0)
        }
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        "复制地址".withWide { AppendMenuW(menu, UINT(MF_STRING), menuCopy, $0) }
        "重启服务".withWide { AppendMenuW(menu, UINT(MF_STRING), menuRestart, $0) }
        "设置…".withWide { AppendMenuW(menu, UINT(MF_STRING), menuSettings, $0) }
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        "退出".withWide { AppendMenuW(menu, UINT(MF_STRING), menuQuit, $0) }

        var point = POINT()
        _ = GetCursorPos(&point)
        // Documented tray-menu workaround: without foreground ownership the
        // menu can stay on screen after the click.
        _ = SetForegroundWindow(hwnd)
        // The menu items report through `WM_COMMAND`; the return value of
        // `TrackPopupMenu` without `TPM_RETURNCMD` only says whether the call
        // succeeded, so it is not a command id.
        _ = TrackPopupMenu(
            menu,
            UINT(TPM_RIGHTBUTTON) | UINT(TPM_BOTTOMALIGN),
            point.x, point.y, 0, hwnd, nil)
    }

    private static func handleCommand(_ command: UINT_PTR, hwnd: HWND) {
        switch command {
        case menuCopy:
            copyToClipboard(plan.baseURL)
        case menuRestart:
            restartHost()
        case menuSettings:
            Win32SettingsWindow.show(instance: GetModuleHandleW(nil))
        case menuQuit:
            _ = PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0)
        default:
            break
        }
    }

    /// Called by the settings window after `config.json` was written: the tray
    /// resolves the address again (the port may have changed) and restarts the
    /// host only when this tray owns it — an operator-started host is not ours
    /// to kill.
    static func settingsDidChange() {
        plan = TrayPlan.resolved(environment: launchEnvironment)
        if let running = child {
            running.terminate()
            running.waitUntilExit()
            child = nil
            child = HostLauncher.ensureRunning(plan: plan, environment: launchEnvironment)
            showMessage("设置已保存，服务已重启。")
        } else {
            showMessage("设置已保存。宿主若由其他进程启动，请自行重启后生效。")
        }
    }

    private static func restartHost() {
        plan = TrayPlan.resolved(environment: launchEnvironment)
        if let running = child {
            running.terminate()
            running.waitUntilExit()
            child = nil
            child = HostLauncher.ensureRunning(plan: plan, environment: launchEnvironment)
            return
        }
        child = HostLauncher.ensureRunning(plan: plan, environment: launchEnvironment)
        if child == nil {
            showMessage("宿主由其他进程启动，无法从这里重启。")
        }
    }

    private static func showMessage(_ text: String) {
        text.withWide { body in
            "SimiGo".withWide { caption in
                _ = MessageBoxW(
                    nil, body, caption,
                    UINT(MB_OK) | UINT(MB_ICONINFORMATION))
            }
        }
    }

    private static func copyToClipboard(_ text: String) {
        guard OpenClipboard(nil) else { return }
        defer { CloseClipboard() }
        EmptyClipboard()
        let units = Array(text.utf16) + [0]
        let bytes = units.count * MemoryLayout<WCHAR>.size
        guard let memory = GlobalAlloc(UINT(GMEM_MOVEABLE), SIZE_T(bytes)) else { return }
        guard let target = GlobalLock(memory) else {
            GlobalFree(memory)
            return
        }
        units.withUnsafeBufferPointer { source in
            target.copyMemory(from: source.baseAddress!, byteCount: bytes)
        }
        GlobalUnlock(memory)
        // The clipboard owns the block now; freeing it would leave a dangling
        // allocation behind the text.
        _ = SetClipboardData(UINT(CF_UNICODETEXT), memory)
    }

    // MARK: - Window procedure

    private static let trayWindowProc: WNDPROC = { hwnd, message, wParam, lParam in
        switch message {
        case UINT(WM_CLOSE):
            DestroyWindow(hwnd)
            return 0
        case UINT(WM_DESTROY):
            if let hwnd { removeTrayIcon(hwnd: hwnd) }
            PostQuitMessage(0)
            return 0
        case UINT(WM_COMMAND):
            if let hwnd {
                handleCommand(UINT_PTR(wParam & 0xFFFF), hwnd: hwnd)
            }
            return 0
        case trayCallbackMessage:
            if let hwnd,
               UINT(lParam) == UINT(WM_RBUTTONUP) || UINT(lParam) == UINT(WM_LBUTTONUP) {
                showMenu(hwnd: hwnd)
            }
            return 0
        default:
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
    }
}

// MARK: - Starting the host

private enum HostLauncher {
    /// Returns the child this tray started, or nil when a host was already
    /// answering. A host that misses the deadline is reported and the tray still
    /// appears — the page may come up later, and a tray that refuses to exist
    /// until a model is loaded would be unusable on a fresh machine.
    static func ensureRunning(
        plan: TrayPlan, environment: [String: String]
    ) -> Process? {
        if isHealthy(plan.healthURL) { return nil }
        guard let executable = serverExecutable() else {
            FileHandle.standardError.write(
                Data("simigo-tray: simigo-server.exe is not beside this executable\n".utf8))
            return nil
        }
        let process = Process()
        process.executableURL = executable
        var childEnvironment = environment
        childEnvironment["SIMIGO_HTTP_PORT"] = String(plan.port)
        process.environment = childEnvironment
        do {
            try process.run()
        } catch {
            FileHandle.standardError.write(
                Data("simigo-tray: could not start the host: \(error)\n".utf8))
            return nil
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if isHealthy(plan.healthURL) { return process }
            if !process.isRunning { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        FileHandle.standardError.write(
            Data("simigo-tray: host did not answer \(plan.healthURL) within 30s\n".utf8))
        return process.isRunning ? process : nil
    }

    private static func serverExecutable() -> URL? {
        guard let directory = Bundle.main.executableURL?
            .deletingLastPathComponent() else { return nil }
        let candidate = directory.appendingPathComponent("simigo-server.exe")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private static func isHealthy(_ url: String) -> Bool {
        guard let target = URL(string: url) else { return false }
        var request = URLRequest(url: target)
        request.timeoutInterval = 0.75
        let semaphore = DispatchSemaphore(value: 0)
        // A class, not a captured `var`: the completion runs on another thread
        // and a captured var there is an error in the Swift 6 language mode.
        final class Answer { var healthy = false }
        let answer = Answer()
        let task = URLSession.shared.dataTask(with: request) { _, response, _ in
            answer.healthy = (response as? HTTPURLResponse)?.statusCode == 200
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 1.5)
        return answer.healthy
    }
}

#endif
