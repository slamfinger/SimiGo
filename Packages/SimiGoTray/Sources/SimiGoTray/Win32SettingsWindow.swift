#if os(Windows)
import Foundation
import WinSDK

/// The shell's settings window: a native Win32 window over the portable host's
/// keys in `config.json`.
///
/// Not a second configuration surface (ADR 2026-12-15): Save writes the same
/// `~/.simigo/config.json` the host reads, preserving `models`, `tuning` and
/// every other key, and the tray restarts the host it started so the new
/// values take effect. A file that does not parse is reported, never replaced.
enum Win32SettingsWindow {
    private static let windowClass = "SimiGoSettingsWindow"
    private static let windowTitle = "SimiGo 设置"

    private static let idPortEdit: Int32 = 101
    private static let idModelEdit: Int32 = 102
    private static let idEngineEdit: Int32 = 103
    private static let idPathLabel: Int32 = 104
    private static let idSaveButton: Int32 = 201
    private static let idCancelButton: Int32 = 202

    /// `IDC_ARROW` is `MAKEINTRESOURCEW(32512)`.
    private static let arrowCursor = UnsafeMutablePointer<WCHAR>(bitPattern: 32512)

    // The window procedure is a C function pointer, so it cannot capture. There
    // is at most one settings window; its handle lives here instead.
    nonisolated(unsafe) private static var window: HWND?
    nonisolated(unsafe) private static var classRegistered = false

    static func show(instance: HINSTANCE?) {
        if let existing = window {
            _ = ShowWindow(existing, Int32(SW_SHOWNORMAL))
            _ = SetForegroundWindow(existing)
            return
        }
        guard registerClass(instance: instance) else { return }

        let style = DWORD(WS_OVERLAPPED) | DWORD(WS_CAPTION)
            | DWORD(WS_SYSMENU) | DWORD(WS_VISIBLE)
        let width: Int32 = 560
        let height: Int32 = 340
        let x = (GetSystemMetrics(Int32(SM_CXSCREEN)) - width) / 2
        let y = (GetSystemMetrics(Int32(SM_CYSCREEN)) - height) / 2
        let created: HWND? = windowClass.withWide { name in
            windowTitle.withWide { title in
                CreateWindowExW(
                    DWORD(0), name, title, style,
                    x, y, width, height,
                    nil, nil, instance, nil)
            }
        }
        guard let created else { return }
        window = created
        buildControls(in: created, instance: instance)
        populate(in: created)
        _ = ShowWindow(created, Int32(SW_SHOWNORMAL))
    }

    // MARK: - Window class

    private static func registerClass(instance: HINSTANCE?) -> Bool {
        if classRegistered { return true }
        var info = WNDCLASSW()
        info.style = UINT(CS_HREDRAW) | UINT(CS_VREDRAW)
        info.lpfnWndProc = settingsWindowProc
        info.hInstance = instance
        info.hCursor = LoadCursorW(nil, arrowCursor)
        info.hbrBackground = GetSysColorBrush(Int32(COLOR_BTNFACE))
        let registered = windowClass.withWide { name -> ATOM in
            info.lpszClassName = name
            return RegisterClassW(&info)
        }
        guard registered != 0 || GetLastError() == ERROR_CLASS_ALREADY_EXISTS else {
            return false
        }
        classRegistered = true
        return true
    }

    // MARK: - Controls

    private static func buildControls(in parent: HWND, instance: HINSTANCE?) {
        let labelStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE)
        let editStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE) | DWORD(WS_BORDER)
            | DWORD(WS_TABSTOP) | DWORD(ES_AUTOHSCROLL)
        let buttonStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE) | DWORD(WS_TABSTOP)
            | DWORD(BS_PUSHBUTTON)

        _ = control("STATIC", "端口 (APIPort)", style: labelStyle,
                    x: 16, y: 20, w: 150, h: 20,
                    parent: parent, id: 0, instance: instance)
        _ = control("EDIT", "", style: editStyle,
                    x: 180, y: 16, w: 350, h: 24,
                    parent: parent, id: idPortEdit, instance: instance)
        _ = control("STATIC", "本地模型 (GGUF)", style: labelStyle,
                    x: 16, y: 60, w: 150, h: 20,
                    parent: parent, id: 0, instance: instance)
        _ = control("EDIT", "", style: editStyle,
                    x: 180, y: 56, w: 350, h: 24,
                    parent: parent, id: idModelEdit, instance: instance)
        _ = control("STATIC", "引擎 (LlamaServerBin)", style: labelStyle,
                    x: 16, y: 100, w: 150, h: 20,
                    parent: parent, id: 0, instance: instance)
        _ = control("EDIT", "", style: editStyle,
                    x: 180, y: 96, w: 350, h: 24,
                    parent: parent, id: idEngineEdit, instance: instance)
        _ = control("STATIC", "", style: labelStyle,
                    x: 16, y: 140, w: 514, h: 60,
                    parent: parent, id: idPathLabel, instance: instance)
        _ = control("BUTTON", "保存", style: buttonStyle,
                    x: 340, y: 250, w: 90, h: 28,
                    parent: parent, id: idSaveButton, instance: instance)
        _ = control("BUTTON", "取消", style: buttonStyle,
                    x: 440, y: 250, w: 90, h: 28,
                    parent: parent, id: idCancelButton, instance: instance)
    }

    private static func control(
        _ className: String, _ text: String, style: DWORD,
        x: Int32, y: Int32, w: Int32, h: Int32,
        parent: HWND, id: Int32, instance: HINSTANCE?
    ) -> HWND? {
        className.withWide { cls in
            text.withWide { label in
                CreateWindowExW(
                    DWORD(0), cls, label, style, x, y, w, h,
                    parent, HMENU(bitPattern: Int(id)), instance, nil)
            }
        }
    }

    private static func populate(in window: HWND) {
        let settings = ShellSettings.load()
        setText(String(settings.port), on: GetDlgItem(window, idPortEdit))
        setText(settings.modelPath, on: GetDlgItem(window, idModelEdit))
        setText(settings.engineBinary, on: GetDlgItem(window, idEngineEdit))
        setText(
            "配置文件：\(ShellSettings.configURL().path)",
            on: GetDlgItem(window, idPathLabel))
    }

    // MARK: - Window procedure

    private static let settingsWindowProc: WNDPROC = { hwnd, message, wParam, lParam in
        switch message {
        case UINT(WM_CLOSE):
            if let hwnd { _ = DestroyWindow(hwnd) }
            return 0
        case UINT(WM_DESTROY):
            window = nil
            return 0
        case UINT(WM_COMMAND):
            guard let hwnd else { return 0 }
            let id = Int32(wParam & 0xFFFF)
            let notification = Int32((wParam >> 16) & 0xFFFF)
            if notification == Int32(BN_CLICKED) {
                switch id {
                case idSaveButton:
                    save(in: hwnd)
                case idCancelButton:
                    _ = PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0)
                default:
                    break
                }
            }
            return 0
        default:
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
    }

    private static func save(in window: HWND) {
        let portText = text(of: GetDlgItem(window, idPortEdit))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(portText), (1...65535).contains(port) else {
            showError("端口必须是 1...65535 之间的整数。", in: window)
            return
        }
        let settings = ShellSettings(
            port: port,
            modelPath: text(of: GetDlgItem(window, idModelEdit)),
            engineBinary: text(of: GetDlgItem(window, idEngineEdit)))
        do {
            try settings.save()
        } catch {
            showError(error.localizedDescription, in: window)
            return
        }
        _ = PostMessageW(window, UINT(WM_CLOSE), 0, 0)
        WindowsTray.settingsDidChange()
    }

    // MARK: - Text plumbing

    private static func text(of hwnd: HWND?) -> String {
        guard let hwnd else { return "" }
        let length = Int(GetWindowTextLengthW(hwnd))
        guard length > 0 else { return "" }
        var buffer = [WCHAR](repeating: 0, count: length + 1)
        let copied = Int(GetWindowTextW(hwnd, &buffer, Int32(buffer.count)))
        guard copied > 0 else { return "" }
        return String(decoding: buffer[0..<copied], as: UTF16.self)
    }

    private static func setText(_ text: String, on hwnd: HWND?) {
        guard let hwnd else { return }
        _ = text.withWide { SetWindowTextW(hwnd, $0) }
    }

    private static func showError(_ message: String, in window: HWND) {
        message.withWide { body in
            windowTitle.withWide { caption in
                _ = MessageBoxW(
                    window, body, caption,
                    UINT(MB_OK) | UINT(MB_ICONERROR))
            }
        }
    }
}
#endif
