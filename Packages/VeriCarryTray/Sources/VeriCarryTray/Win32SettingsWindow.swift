#if os(Windows)
import Foundation
import WinSDK

/// The shell's settings window: a native Win32 window over the portable host's
/// keys in `config.json`, matching the macOS settings page for the portable
/// host (network port, local GGUF model + engine, cloud upstreams, diagnostics).
///
/// Not a second configuration surface (ADR 2026-12-15): Save writes the same
/// `~/.vericarry/config.json` the host reads, preserving `models`, `tuning` and
/// every other key, and the tray restarts the host it started so the new
/// values take effect. A file that does not parse is reported, never replaced.
enum Win32SettingsWindow {
    private static let windowClass = "VeriCarrySettingsWindow"
    private static let windowTitle = "VeriCarry 设置"

    private static let idPortEdit: Int32 = 101
    private static let idModelEdit: Int32 = 102
    private static let idEngineEdit: Int32 = 103
    private static let idConfigPathLabel: Int32 = 104
    private static let idDiagnosticsCheck: Int32 = 105
    private static let idAddressLabel: Int32 = 106
    private static let idListenMode: Int32 = 107
    private static let idCollectEdit: Int32 = 108
    private static let idModelURLEdit: Int32 = 109
    private static let idAutostartCheck: Int32 = 124

    private static let idProfileList: Int32 = 110
    private static let idProfileName: Int32 = 111
    private static let idProfileBaseURL: Int32 = 112
    private static let idProfileModel: Int32 = 113
    private static let idProfileWire: Int32 = 114
    private static let idProfileKey: Int32 = 115
    private static let idProfileStatus: Int32 = 116

    private static let idProfileSave: Int32 = 120
    private static let idProfileNew: Int32 = 121
    private static let idProfileDeleteKey: Int32 = 122
    private static let idProfileDelete: Int32 = 123

    private static let idSaveButton: Int32 = 201
    private static let idCancelButton: Int32 = 202
    private static let idEngineInstallButton: Int32 = 203
    private static let idCollectButton: Int32 = 204
    private static let idDownloadModelButton: Int32 = 205

    /// `WM_APP + 1`: posted by the engine-install worker thread when it is done.
    private static let wmEngineInstallDone: UINT = UINT(0x8000) + 1
    /// `WM_APP + 2`: posted by the export-collection worker thread when it is done.
    private static let wmCollectionDone: UINT = UINT(0x8000) + 2
    /// `WM_APP + 3`: posted by the model-download worker thread when it is done.
    private static let wmModelDownloadDone: UINT = UINT(0x8000) + 3

    /// `IDC_ARROW` is `MAKEINTRESOURCEW(32512)`.
    private static let arrowCursor = UnsafeMutablePointer<WCHAR>(bitPattern: 32512)

    private final class FormState {
        var settings: ShellSettings
        var editingID: String?

        init(settings: ShellSettings) {
            self.settings = settings
        }
    }

    // The window procedure is a C function pointer, so it cannot capture. There
    // is at most one settings window; its handle and form live here instead.
    nonisolated(unsafe) private static var window: HWND?
    nonisolated(unsafe) private static var form: FormState?
    nonisolated(unsafe) private static var classRegistered = false
    nonisolated(unsafe) private static var engineInstallInFlight = false
    nonisolated(unsafe) private static var engineInstallResult: EngineInstallResult?
    private static let engineResultLock = NSLock()
    nonisolated(unsafe) private static var collectionInFlight = false
    nonisolated(unsafe) private static var collectionResult: String?
    private static let collectionResultLock = NSLock()
    nonisolated(unsafe) private static var modelDownloadInFlight = false
    nonisolated(unsafe) private static var modelDownloadResult: ModelDownloadResult?
    private static let modelDownloadResultLock = NSLock()

    private final class EngineInstallResult {
        let message: String
        let binary: String?

        init(message: String, binary: String?) {
            self.message = message
            self.binary = binary
        }
    }

    private final class ModelDownloadResult {
        let message: String
        let path: String?

        init(message: String, path: String?) {
            self.message = message
            self.path = path
        }
    }

    static func show(instance: HINSTANCE?) {
        if let existing = window {
            _ = ShowWindow(existing, Int32(SW_SHOWNORMAL))
            _ = SetForegroundWindow(existing)
            return
        }
        guard registerClass(instance: instance) else { return }

        let style = DWORD(WS_OVERLAPPED) | DWORD(WS_CAPTION)
            | DWORD(WS_SYSMENU) | DWORD(WS_VISIBLE)
        let width: Int32 = 720
        let height: Int32 = 670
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
        form = FormState(settings: ShellSettings.load())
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
        let passwordStyle = editStyle | DWORD(ES_PASSWORD)
        let buttonStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE) | DWORD(WS_TABSTOP)
            | DWORD(BS_PUSHBUTTON)
        let checkStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE) | DWORD(WS_TABSTOP)
            | DWORD(BS_AUTOCHECKBOX)
        let listStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE) | DWORD(WS_BORDER)
            | DWORD(WS_TABSTOP) | DWORD(WS_VSCROLL) | DWORD(LBS_NOTIFY)
        let comboStyle = DWORD(WS_CHILD) | DWORD(WS_VISIBLE) | DWORD(WS_TABSTOP)
            | DWORD(CBS_DROPDOWNLIST) | DWORD(WS_VSCROLL)

        // Network and local engine.
        label("端口 (APIPort)", x: 16, y: 20, w: 150, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 180, y: 16, w: 120, parent: parent, instance: instance,
             id: idPortEdit, style: editStyle)
        label("网络模式", x: 320, y: 20, w: 70, parent: parent, instance: instance,
              style: labelStyle)
        control("COMBOBOX", "", style: comboStyle, x: 396, y: 16, w: 160, h: 120,
                parent: parent, id: idListenMode, instance: instance)
        label("本地模型 (GGUF)", x: 16, y: 60, w: 150, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 180, y: 56, w: 514, parent: parent, instance: instance,
             id: idModelEdit, style: editStyle)
        label("引擎 (LlamaServerBin)", x: 16, y: 100, w: 150, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 180, y: 96, w: 380, parent: parent, instance: instance,
             id: idEngineEdit, style: editStyle)
        control("BUTTON", "安装引擎", style: buttonStyle, x: 568, y: 96, w: 120, h: 26,
                parent: parent, id: idEngineInstallButton, instance: instance)
        label("模型 URL (GGUF)", x: 16, y: 140, w: 150, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 180, y: 136, w: 380, parent: parent, instance: instance,
             id: idModelURLEdit, style: editStyle)
        control("BUTTON", "下载模型", style: buttonStyle, x: 568, y: 136, w: 120, h: 26,
                parent: parent, id: idDownloadModelButton, instance: instance)

        control("BUTTON", "诊断日志（协议、digest 管线、提示形状、工具治理）",
                style: checkStyle, x: 16, y: 176, w: 470, h: 24,
                parent: parent, id: idDiagnosticsCheck, instance: instance)
        control("BUTTON", "开机自启（下次登录）",
                style: checkStyle, x: 500, y: 176, w: 180, h: 24,
                parent: parent, id: idAutostartCheck, instance: instance)
        label("", x: 16, y: 206, w: 678, h: 20, parent: parent, instance: instance,
              id: idAddressLabel, style: labelStyle)
        label("", x: 16, y: 228, w: 678, h: 20, parent: parent, instance: instance,
              id: idConfigPathLabel, style: labelStyle)

        // Cloud upstreams: list on the left, editor on the right.
        label("云端上游（CloudAPIProfiles）", x: 16, y: 264, w: 300,
              parent: parent, instance: instance, style: labelStyle)
        control("LISTBOX", "", style: listStyle, x: 16, y: 290, w: 230, h: 244,
                parent: parent, id: idProfileList, instance: instance)
        control("BUTTON", "删除", style: buttonStyle, x: 16, y: 544, w: 100, h: 28,
                parent: parent, id: idProfileDelete, instance: instance)
        control("BUTTON", "新建一条", style: buttonStyle, x: 126, y: 544, w: 100, h: 28,
                parent: parent, id: idProfileNew, instance: instance)

        label("配置名称", x: 270, y: 294, w: 110, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 390, y: 290, w: 304, parent: parent, instance: instance,
             id: idProfileName, style: editStyle)
        label("API Base URL", x: 270, y: 326, w: 110, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 390, y: 322, w: 304, parent: parent, instance: instance,
             id: idProfileBaseURL, style: editStyle)
        label("模型", x: 270, y: 358, w: 110, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 390, y: 354, w: 304, parent: parent, instance: instance,
             id: idProfileModel, style: editStyle)
        label("协议", x: 270, y: 390, w: 110, parent: parent, instance: instance,
              style: labelStyle)
        control("COMBOBOX", "", style: comboStyle, x: 390, y: 386, w: 304, h: 120,
                parent: parent, id: idProfileWire, instance: instance)
        label("API Key", x: 270, y: 422, w: 110, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 390, y: 418, w: 304, parent: parent, instance: instance,
             id: idProfileKey, style: passwordStyle)
        label("", x: 270, y: 452, w: 424, h: 40, parent: parent, instance: instance,
              id: idProfileStatus, style: labelStyle)
        control("BUTTON", "保存云端配置", style: buttonStyle, x: 270, y: 496, w: 120, h: 28,
                parent: parent, id: idProfileSave, instance: instance)
        control("BUTTON", "删除 Key", style: buttonStyle, x: 400, y: 496, w: 100, h: 28,
                parent: parent, id: idProfileDeleteKey, instance: instance)

        // Export collection: one directory, imported by the host's own rules.
        label("采集目录（导出）", x: 16, y: 584, w: 134, parent: parent, instance: instance,
              style: labelStyle)
        edit("", x: 152, y: 580, w: 378, parent: parent, instance: instance,
             id: idCollectEdit, style: editStyle)
        control("BUTTON", "采集", style: buttonStyle, x: 540, y: 580, w: 120, h: 26,
                parent: parent, id: idCollectButton, instance: instance)

        // Window actions.
        control("BUTTON", "保存", style: buttonStyle, x: 490, y: 614, w: 100, h: 30,
                parent: parent, id: idSaveButton, instance: instance)
        control("BUTTON", "取消", style: buttonStyle, x: 600, y: 614, w: 100, h: 30,
                parent: parent, id: idCancelButton, instance: instance)
    }

    private static func label(
        _ text: String, x: Int32, y: Int32, w: Int32, h: Int32 = 20,
        parent: HWND, instance: HINSTANCE?, id: Int32 = 0, style: DWORD
    ) {
        _ = control("STATIC", text, style: style, x: x, y: y, w: w, h: h,
                    parent: parent, id: id, instance: instance)
    }

    private static func edit(
        _ text: String, x: Int32, y: Int32, w: Int32, h: Int32 = 24,
        parent: HWND, instance: HINSTANCE?, id: Int32, style: DWORD
    ) {
        _ = control("EDIT", text, style: style, x: x, y: y, w: w, h: h,
                    parent: parent, id: id, instance: instance)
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
        guard let form else { return }
        let settings = form.settings
        setText(String(settings.port), on: GetDlgItem(window, idPortEdit))
        let listenMode = GetDlgItem(window, idListenMode)
        for mode in ShellSettings.ListenMode.allCases {
            sendText(listenMode, UINT(CB_ADDSTRING), 0, mode.label)
        }
        let modeIndex = ShellSettings.ListenMode.allCases.firstIndex(
            of: settings.listenMode) ?? 0
        send(listenMode, UINT(CB_SETCURSEL), WPARAM(modeIndex), 0)
        setText(settings.modelPath, on: GetDlgItem(window, idModelEdit))
        setText(settings.engineBinary, on: GetDlgItem(window, idEngineEdit))
        send(
            GetDlgItem(window, idDiagnosticsCheck),
            UINT(BM_SETCHECK),
            WPARAM(settings.diagnostics == true ? BST_CHECKED : BST_UNCHECKED),
            0)
        send(
            GetDlgItem(window, idAutostartCheck),
            UINT(BM_SETCHECK),
            WPARAM(Autostart.isEnabled() ? BST_CHECKED : BST_UNCHECKED),
            0)
        setText(
            "本机地址：\(settings.localAPIAddress)    局域网地址：\(settings.lanAPIAddress)",
            on: GetDlgItem(window, idAddressLabel))
        setText(
            "配置文件：\(ShellSettings.configURL().path)",
            on: GetDlgItem(window, idConfigPathLabel))

        let combo = GetDlgItem(window, idProfileWire)
        for wire in ShellSettings.CloudProfile.Wire.allCases {
            sendText(combo, UINT(CB_ADDSTRING), 0, wire.label)
        }
        refreshProfileList(in: window)
    }

    private static func refreshProfileList(in window: HWND) {
        guard let form else { return }
        let list = GetDlgItem(window, idProfileList)
        send(list, UINT(LB_RESETCONTENT), 0, 0)
        for profile in form.settings.cloudProfiles {
            let line = "\(profile.name) — \(profile.model) (\(profile.wire.label))"
            sendText(list, UINT(LB_ADDSTRING), 0, line)
        }
        if let editingID = form.editingID,
           let index = form.settings.cloudProfiles.firstIndex(where: { $0.id == editingID }) {
            send(list, UINT(LB_SETCURSEL), WPARAM(index), 0)
            fillEditor(from: form.settings.cloudProfiles[index], in: window)
        } else {
            send(list, UINT(LB_SETCURSEL), WPARAM.max, 0)
            beginNewProfile(in: window)
        }
    }

    private static func fillEditor(from profile: ShellSettings.CloudProfile, in window: HWND) {
        guard let form else { return }
        form.editingID = profile.id
        setText(profile.name, on: GetDlgItem(window, idProfileName))
        setText(profile.baseURL, on: GetDlgItem(window, idProfileBaseURL))
        setText(profile.model, on: GetDlgItem(window, idProfileModel))
        let wireIndex = ShellSettings.CloudProfile.Wire.allCases.firstIndex(of: profile.wire) ?? 0
        send(GetDlgItem(window, idProfileWire), UINT(CB_SETCURSEL), WPARAM(wireIndex), 0)
        setText("", on: GetDlgItem(window, idProfileKey))
        let hasKey = ShellSettings.hasAPIKey(forProfileID: profile.id)
        setText(
            hasKey ? "API Key 已保存在凭据文件；输入新值可替换。" : "尚未保存 API Key。",
            on: GetDlgItem(window, idProfileStatus))
    }

    private static func beginNewProfile(in window: HWND) {
        guard let form else { return }
        form.editingID = nil
        setText("", on: GetDlgItem(window, idProfileName))
        setText("https://api.openai.com/v1", on: GetDlgItem(window, idProfileBaseURL))
        setText("", on: GetDlgItem(window, idProfileModel))
        send(GetDlgItem(window, idProfileWire), UINT(CB_SETCURSEL), 0, 0)
        setText("", on: GetDlgItem(window, idProfileKey))
        setText("填写后点「保存云端配置」，再点窗口底部「保存」。",
                on: GetDlgItem(window, idProfileStatus))
    }

    // MARK: - Window procedure

    private static let settingsWindowProc: WNDPROC = { hwnd, message, wParam, lParam in
        switch message {
        case UINT(WM_CLOSE):
            if let hwnd { _ = DestroyWindow(hwnd) }
            return 0
        case UINT(WM_DESTROY):
            window = nil
            form = nil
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
                case idProfileSave:
                    saveProfile(from: hwnd)
                case idProfileNew:
                    beginNewProfile(in: hwnd)
                case idProfileDelete:
                    deleteProfile(in: hwnd)
                case idProfileDeleteKey:
                    deleteProfileKey(in: hwnd)
                case idEngineInstallButton:
                    startEngineInstall(in: hwnd)
                case idDownloadModelButton:
                    startModelDownload(in: hwnd)
                case idCollectButton:
                    startCollection(in: hwnd)
                default:
                    break
                }
            } else if id == idProfileList, notification == Int32(LBN_SELCHANGE) {
                guard let form else { return 0 }
                let index = Int(SendMessageW(GetDlgItem(hwnd, idProfileList),
                                             UINT(LB_GETCURSEL), 0, 0))
                if index >= 0, form.settings.cloudProfiles.indices.contains(index) {
                    fillEditor(from: form.settings.cloudProfiles[index], in: hwnd)
                }
            }
            return 0
        default:
            if message == wmEngineInstallDone, let hwnd {
                finishEngineInstall(in: hwnd)
                return 0
            }
            if message == wmCollectionDone, let hwnd {
                finishCollection(in: hwnd)
                return 0
            }
            if message == wmModelDownloadDone, let hwnd {
                finishModelDownload(in: hwnd)
                return 0
            }
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
    }

    // MARK: - Engine install

    private static func startEngineInstall(in window: HWND) {
        guard !engineInstallInFlight else { return }
        guard let server = HostLauncher.serverExecutable() else {
            showError("找不到同目录的 vericarry-server，无法安装引擎。", in: window)
            return
        }
        engineInstallInFlight = true
        setText("安装中…", on: GetDlgItem(window, idEngineInstallButton))
        let target = window
        Thread {
            let result: EngineInstallResult
            do {
                let binary = try EngineBootstrap.install(serverExecutable: server)
                result = EngineInstallResult(
                    message: "引擎已安装：\n\(binary)", binary: binary)
            } catch {
                result = EngineInstallResult(
                    message: "引擎安装失败：\n\(error.localizedDescription)", binary: nil)
            }
            engineResultLock.lock()
            engineInstallResult = result
            engineResultLock.unlock()
            _ = PostMessageW(target, wmEngineInstallDone, 0, 0)
        }.start()
    }

    private static func finishEngineInstall(in window: HWND) {
        engineInstallInFlight = false
        setText("安装引擎", on: GetDlgItem(window, idEngineInstallButton))
        engineResultLock.lock()
        let result = engineInstallResult
        engineInstallResult = nil
        engineResultLock.unlock()
        guard let result else { return }
        if let binary = result.binary {
            setText(binary, on: GetDlgItem(window, idEngineEdit))
        }
        result.message.withWide { body in
            windowTitle.withWide { caption in
                _ = MessageBoxW(window, body, caption, UINT(MB_OK))
            }
        }
    }

    // MARK: - Model download

    private static func startModelDownload(in window: HWND) {
        guard !modelDownloadInFlight else { return }
        let url = text(of: GetDlgItem(window, idModelURLEdit))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            showError("请先填写 GGUF 模型 URL。", in: window)
            return
        }
        guard let server = HostLauncher.serverExecutable() else {
            showError("找不到同目录的 vericarry-server，无法下载模型。", in: window)
            return
        }
        modelDownloadInFlight = true
        setText("下载中…", on: GetDlgItem(window, idDownloadModelButton))
        let target = window
        Thread {
            let result: ModelDownloadResult
            do {
                let path = try ModelBootstrap.download(
                    url: url, serverExecutable: server)
                result = ModelDownloadResult(message: "模型已下载：\n\(path)", path: path)
            } catch {
                result = ModelDownloadResult(
                    message: "模型下载失败：\n\(error.localizedDescription)", path: nil)
            }
            modelDownloadResultLock.lock()
            modelDownloadResult = result
            modelDownloadResultLock.unlock()
            _ = PostMessageW(target, wmModelDownloadDone, 0, 0)
        }.start()
    }

    private static func finishModelDownload(in window: HWND) {
        modelDownloadInFlight = false
        setText("下载模型", on: GetDlgItem(window, idDownloadModelButton))
        modelDownloadResultLock.lock()
        let result = modelDownloadResult
        modelDownloadResult = nil
        modelDownloadResultLock.unlock()
        guard let result else { return }
        if let path = result.path {
            setText(path, on: GetDlgItem(window, idModelEdit))
        }
        result.message.withWide { body in
            windowTitle.withWide { caption in
                _ = MessageBoxW(window, body, caption, UINT(MB_OK))
            }
        }
    }

    // MARK: - Export collection

    private static func startCollection(in window: HWND) {
        guard !collectionInFlight else { return }
        let directory = text(of: GetDlgItem(window, idCollectEdit))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !directory.isEmpty else {
            showError("请先填写要采集的导出目录。", in: window)
            return
        }
        guard let server = HostLauncher.serverExecutable() else {
            showError("找不到同目录的 vericarry-server，无法采集。", in: window)
            return
        }
        collectionInFlight = true
        setText("采集中…", on: GetDlgItem(window, idCollectButton))
        let target = window
        Thread {
            let message: String
            do {
                let report = try CollectionBootstrap.collect(
                    directory: directory, serverExecutable: server)
                message = report.isEmpty ? "采集完成（无输出）" : report
            } catch {
                message = "采集失败：\n\(error.localizedDescription)"
            }
            collectionResultLock.lock()
            collectionResult = message
            collectionResultLock.unlock()
            _ = PostMessageW(target, wmCollectionDone, 0, 0)
        }.start()
    }

    private static func finishCollection(in window: HWND) {
        collectionInFlight = false
        setText("采集", on: GetDlgItem(window, idCollectButton))
        collectionResultLock.lock()
        let message = collectionResult
        collectionResult = nil
        collectionResultLock.unlock()
        guard let message else { return }
        message.withWide { body in
            windowTitle.withWide { caption in
                _ = MessageBoxW(window, body, caption, UINT(MB_OK))
            }
        }
    }

    // MARK: - Cloud profile editing

    private static func readProfile(from window: HWND) -> ShellSettings.CloudProfile? {
        let name = text(of: GetDlgItem(window, idProfileName))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseURL = text(of: GetDlgItem(window, idProfileBaseURL))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let model = text(of: GetDlgItem(window, idProfileModel))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let wireIndex = Int(SendMessageW(GetDlgItem(window, idProfileWire),
                                         UINT(CB_GETCURSEL), 0, 0))
        let wires = ShellSettings.CloudProfile.Wire.allCases
        let wire = wires.indices.contains(wireIndex) ? wires[wireIndex] : .chat
        return ShellSettings.CloudProfile(
            id: form?.editingID ?? UUID().uuidString.lowercased(),
            name: name, baseURL: baseURL, model: model, wire: wire)
    }

    private static func saveProfile(from window: HWND) {
        guard let form, let profile = readProfile(from: window) else { return }
        do {
            try profile.validate()
            let newKey = text(of: GetDlgItem(window, idProfileKey))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !newKey.isEmpty {
                try ShellSettings.saveAPIKey(newKey, forProfileID: profile.id)
                setText("", on: GetDlgItem(window, idProfileKey))
            }
            guard ShellSettings.hasAPIKey(forProfileID: profile.id) else {
                setText("请先填写 API Key 再保存云端配置。",
                        on: GetDlgItem(window, idProfileStatus))
                return
            }
            if let index = form.settings.cloudProfiles.firstIndex(where: { $0.id == profile.id }) {
                form.settings.cloudProfiles[index] = profile
            } else {
                form.settings.cloudProfiles.append(profile)
            }
            form.editingID = profile.id
            refreshProfileList(in: window)
            setText("已加入表单；点窗口底部「保存」写入 config.json 并重启宿主。",
                    on: GetDlgItem(window, idProfileStatus))
        } catch {
            setText("配置无效：\(error.localizedDescription)",
                    on: GetDlgItem(window, idProfileStatus))
        }
    }

    private static func deleteProfile(in window: HWND) {
        guard let form else { return }
        let index = Int(SendMessageW(GetDlgItem(window, idProfileList),
                                     UINT(LB_GETCURSEL), 0, 0))
        guard form.settings.cloudProfiles.indices.contains(index) else { return }
        let removed = form.settings.cloudProfiles.remove(at: index)
        try? ShellSettings.deleteAPIKey(forProfileID: removed.id)
        form.editingID = form.settings.cloudProfiles.indices.contains(index)
            ? form.settings.cloudProfiles[index].id
            : form.settings.cloudProfiles.first?.id
        refreshProfileList(in: window)
        setText("已删除 \(removed.name)（连同它的 Key）；保存设置后生效。",
                on: GetDlgItem(window, idProfileStatus))
    }

    private static func deleteProfileKey(in window: HWND) {
        guard let form, let id = form.editingID else { return }
        try? ShellSettings.deleteAPIKey(forProfileID: id)
        setText("Key 已删除；保存设置后这条云端路由下线。",
                on: GetDlgItem(window, idProfileStatus))
    }

    // MARK: - Save

    private static func save(in window: HWND) {
        guard let form else { return }
        let portText = text(of: GetDlgItem(window, idPortEdit))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(portText), (1...65535).contains(port) else {
            showError("端口必须是 1...65535 之间的整数。", in: window)
            return
        }
        let diagnosticsChecked =
            SendMessageW(GetDlgItem(window, idDiagnosticsCheck), UINT(BM_GETCHECK), 0, 0)
                == LRESULT(BST_CHECKED)
        let autostartChecked =
            SendMessageW(GetDlgItem(window, idAutostartCheck), UINT(BM_GETCHECK), 0, 0)
                == LRESULT(BST_CHECKED)
        var settings = form.settings
        settings.port = port
        let modes = ShellSettings.ListenMode.allCases
        let modeIndex = Int(SendMessageW(
            GetDlgItem(window, idListenMode), UINT(CB_GETCURSEL), 0, 0))
        settings.listenMode = modes.indices.contains(modeIndex)
            ? modes[modeIndex] : .localhost
        settings.modelPath = text(of: GetDlgItem(window, idModelEdit))
        settings.engineBinary = text(of: GetDlgItem(window, idEngineEdit))
        settings.diagnostics = diagnosticsChecked
        let autostartWas = Autostart.isEnabled()
        do {
            if autostartChecked != autostartWas {
                try Autostart.setEnabled(autostartChecked)
            }
            do {
                try settings.save()
            } catch {
                // Two stores, not one transaction: undo the login entry if
                // the config write failed so a reported failure leaves neither
                // change behind when the undo itself succeeds.
                if autostartChecked != autostartWas {
                    do {
                        try Autostart.setEnabled(autostartWas)
                    } catch let undoError {
                        showError(
                            "保存失败：\(error.localizedDescription)；"
                                + "开机自启回滚失败：\(undoError.localizedDescription)",
                            in: window)
                        return
                    }
                }
                throw error
            }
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

    private static func send(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) {
        guard let hwnd else { return }
        _ = SendMessageW(hwnd, message, wParam, lParam)
    }

    private static func sendText(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ text: String) {
        guard let hwnd else { return }
        text.withWide { ptr in
            _ = SendMessageW(hwnd, message, wParam, LPARAM(Int(bitPattern: ptr)))
        }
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
