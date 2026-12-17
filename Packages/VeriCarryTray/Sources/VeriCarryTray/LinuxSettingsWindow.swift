#if os(Linux)
import Foundation
import Glibc

/// A native GTK 3 settings window for the Linux shell, matching the portable
/// host's page on macOS and the Win32 settings window: network, local model +
/// engine, cloud upstreams (credentials in the file store), diagnostics.
///
/// GTK is loaded at runtime (`libgtk-3.so.0`) rather than linked: the package
/// stays one tarball with no dev headers, and a headless host that never opens
/// Settings does not need GTK at all. If the window cannot be created the tray
/// falls back to opening `config.json` in the desktop editor.
///
/// All persistence stays in `ShellSettings` — the same code the Windows window
/// and the tests use.
final class LinuxSettingsWindow {
    typealias Raw = UnsafeMutableRawPointer

    private struct GTK {
        let gtk: Raw
        let gobject: Raw

        let initCheck: @convention(c) (Raw?, Raw?) -> Int32
        let containerAdd: @convention(c) (Raw?, Raw?) -> Void
        let containerSetBorderWidth: @convention(c) (Raw?, UInt32) -> Void
        let windowNew: @convention(c) (Int32) -> Raw?
        let windowSetTitle: @convention(c) (Raw?, UnsafePointer<CChar>?) -> Void
        let windowSetDefaultSize: @convention(c) (Raw?, Int32, Int32) -> Void
        let windowSetPosition: @convention(c) (Raw?, Int32) -> Void
        let boxNew: @convention(c) (Int32, Int32) -> Raw?
        let boxPackStart: @convention(c) (Raw?, Raw?, Int32, Int32, UInt32) -> Void
        let notebookNew: @convention(c) () -> Raw?
        let notebookAppendPage: @convention(c) (Raw?, Raw?, Raw?) -> Int32
        let gridNew: @convention(c) () -> Raw?
        let gridAttach: @convention(c) (Raw?, Raw?, Int32, Int32, Int32, Int32) -> Void
        let gridSetRowSpacing: @convention(c) (Raw?, UInt32) -> Void
        let gridSetColumnSpacing: @convention(c) (Raw?, UInt32) -> Void
        let labelNew: @convention(c) (UnsafePointer<CChar>?) -> Raw?
        let labelSetText: @convention(c) (Raw?, UnsafePointer<CChar>?) -> Void
        let labelSetLineWrap: @convention(c) (Raw?, Int32) -> Void
        let entryNew: @convention(c) () -> Raw?
        let entryGetText: @convention(c) (Raw?) -> UnsafePointer<CChar>?
        let entrySetText: @convention(c) (Raw?, UnsafePointer<CChar>?) -> Void
        let entrySetVisibility: @convention(c) (Raw?, Int32) -> Void
        let entrySetPlaceholderText: @convention(c) (Raw?, UnsafePointer<CChar>?) -> Void
        let comboTextNew: @convention(c) () -> Raw?
        let comboTextAppendText: @convention(c) (Raw?, UnsafePointer<CChar>?) -> Void
        let comboTextRemoveAll: @convention(c) (Raw?) -> Void
        let comboSetActive: @convention(c) (Raw?, Int32) -> Void
        let comboGetActive: @convention(c) (Raw?) -> Int32
        let checkButtonNewWithLabel: @convention(c) (UnsafePointer<CChar>?) -> Raw?
        let toggleButtonGetActive: @convention(c) (Raw?) -> Int32
        let toggleButtonSetActive: @convention(c) (Raw?, Int32) -> Void
        let buttonNewWithLabel: @convention(c) (UnsafePointer<CChar>?) -> Raw?
        let widgetSetSensitive: @convention(c) (Raw?, Int32) -> Void
        let widgetShowAll: @convention(c) (Raw?) -> Void
        let widgetDestroy: @convention(c) (Raw?) -> Void
        let mainRun: @convention(c) () -> Void
        let mainQuit: @convention(c) () -> Void
        let signalConnectData: @convention(c) (
            Raw?, UnsafePointer<CChar>?, Raw?, Raw?, Raw?, Int32
        ) -> UInt
        /// `g_idle_add`, from GLib: the one thread-safe way back onto the GTK
        /// main loop after the engine install finishes on a worker thread.
        let idleAdd: @convention(c) (Raw?, Raw?) -> UInt32

        static func load() -> GTK? {
            guard let gtk = dlopen("libgtk-3.so.0", RTLD_NOW),
                  let gobject = dlopen("libgobject-2.0.so.0", RTLD_NOW),
                  let glib = dlopen("libglib-2.0.so.0", RTLD_NOW)
            else { return nil }

            func symbol<T>(_ handle: Raw, _ name: String, as type: T.Type) -> T? {
                guard let pointer = dlsym(handle, name) else { return nil }
                return unsafeBitCast(pointer, to: T.self)
            }

            guard
                let initCheck = symbol(gtk, "gtk_init_check", as: (@convention(c) (Raw?, Raw?) -> Int32).self),
                let containerAdd = symbol(gtk, "gtk_container_add", as: (@convention(c) (Raw?, Raw?) -> Void).self),
                let containerSetBorderWidth = symbol(gtk, "gtk_container_set_border_width", as: (@convention(c) (Raw?, UInt32) -> Void).self),
                let windowNew = symbol(gtk, "gtk_window_new", as: (@convention(c) (Int32) -> Raw?).self),
                let windowSetTitle = symbol(gtk, "gtk_window_set_title", as: (@convention(c) (Raw?, UnsafePointer<CChar>?) -> Void).self),
                let windowSetDefaultSize = symbol(gtk, "gtk_window_set_default_size", as: (@convention(c) (Raw?, Int32, Int32) -> Void).self),
                let windowSetPosition = symbol(gtk, "gtk_window_set_position", as: (@convention(c) (Raw?, Int32) -> Void).self),
                let boxNew = symbol(gtk, "gtk_box_new", as: (@convention(c) (Int32, Int32) -> Raw?).self),
                let boxPackStart = symbol(gtk, "gtk_box_pack_start", as: (@convention(c) (Raw?, Raw?, Int32, Int32, UInt32) -> Void).self),
                let notebookNew = symbol(gtk, "gtk_notebook_new", as: (@convention(c) () -> Raw?).self),
                let notebookAppendPage = symbol(gtk, "gtk_notebook_append_page", as: (@convention(c) (Raw?, Raw?, Raw?) -> Int32).self),
                let gridNew = symbol(gtk, "gtk_grid_new", as: (@convention(c) () -> Raw?).self),
                let gridAttach = symbol(gtk, "gtk_grid_attach", as: (@convention(c) (Raw?, Raw?, Int32, Int32, Int32, Int32) -> Void).self),
                let gridSetRowSpacing = symbol(gtk, "gtk_grid_set_row_spacing", as: (@convention(c) (Raw?, UInt32) -> Void).self),
                let gridSetColumnSpacing = symbol(gtk, "gtk_grid_set_column_spacing", as: (@convention(c) (Raw?, UInt32) -> Void).self),
                let labelNew = symbol(gtk, "gtk_label_new", as: (@convention(c) (UnsafePointer<CChar>?) -> Raw?).self),
                let labelSetText = symbol(gtk, "gtk_label_set_text", as: (@convention(c) (Raw?, UnsafePointer<CChar>?) -> Void).self),
                let labelSetLineWrap = symbol(gtk, "gtk_label_set_line_wrap", as: (@convention(c) (Raw?, Int32) -> Void).self),
                let entryNew = symbol(gtk, "gtk_entry_new", as: (@convention(c) () -> Raw?).self),
                let entryGetText = symbol(gtk, "gtk_entry_get_text", as: (@convention(c) (Raw?) -> UnsafePointer<CChar>?).self),
                let entrySetText = symbol(gtk, "gtk_entry_set_text", as: (@convention(c) (Raw?, UnsafePointer<CChar>?) -> Void).self),
                let entrySetVisibility = symbol(gtk, "gtk_entry_set_visibility", as: (@convention(c) (Raw?, Int32) -> Void).self),
                let entrySetPlaceholderText = symbol(gtk, "gtk_entry_set_placeholder_text", as: (@convention(c) (Raw?, UnsafePointer<CChar>?) -> Void).self),
                let comboTextNew = symbol(gtk, "gtk_combo_box_text_new", as: (@convention(c) () -> Raw?).self),
                let comboTextAppendText = symbol(gtk, "gtk_combo_box_text_append_text", as: (@convention(c) (Raw?, UnsafePointer<CChar>?) -> Void).self),
                let comboTextRemoveAll = symbol(gtk, "gtk_combo_box_text_remove_all", as: (@convention(c) (Raw?) -> Void).self),
                let comboSetActive = symbol(gtk, "gtk_combo_box_set_active", as: (@convention(c) (Raw?, Int32) -> Void).self),
                let comboGetActive = symbol(gtk, "gtk_combo_box_get_active", as: (@convention(c) (Raw?) -> Int32).self),
                let checkButtonNewWithLabel = symbol(gtk, "gtk_check_button_new_with_label", as: (@convention(c) (UnsafePointer<CChar>?) -> Raw?).self),
                let toggleButtonGetActive = symbol(gtk, "gtk_toggle_button_get_active", as: (@convention(c) (Raw?) -> Int32).self),
                let toggleButtonSetActive = symbol(gtk, "gtk_toggle_button_set_active", as: (@convention(c) (Raw?, Int32) -> Void).self),
                let buttonNewWithLabel = symbol(gtk, "gtk_button_new_with_label", as: (@convention(c) (UnsafePointer<CChar>?) -> Raw?).self),
                let widgetSetSensitive = symbol(gtk, "gtk_widget_set_sensitive", as: (@convention(c) (Raw?, Int32) -> Void).self),
                let widgetShowAll = symbol(gtk, "gtk_widget_show_all", as: (@convention(c) (Raw?) -> Void).self),
                let widgetDestroy = symbol(gtk, "gtk_widget_destroy", as: (@convention(c) (Raw?) -> Void).self),
                let mainRun = symbol(gtk, "gtk_main", as: (@convention(c) () -> Void).self),
                let mainQuit = symbol(gtk, "gtk_main_quit", as: (@convention(c) () -> Void).self),
                let signalConnectData = symbol(gobject, "g_signal_connect_data", as: (@convention(c) (
                    Raw?, UnsafePointer<CChar>?, Raw?, Raw?, Raw?, Int32) -> UInt).self),
                let idleAdd = symbol(glib, "g_idle_add", as: (@convention(c) (Raw?, Raw?) -> UInt32).self)
            else { return nil }

            return GTK(
                gtk: gtk, gobject: gobject,
                initCheck: initCheck, containerAdd: containerAdd,
                containerSetBorderWidth: containerSetBorderWidth,
                windowNew: windowNew, windowSetTitle: windowSetTitle,
                windowSetDefaultSize: windowSetDefaultSize,
                windowSetPosition: windowSetPosition,
                boxNew: boxNew, boxPackStart: boxPackStart,
                notebookNew: notebookNew, notebookAppendPage: notebookAppendPage,
                gridNew: gridNew, gridAttach: gridAttach,
                gridSetRowSpacing: gridSetRowSpacing,
                gridSetColumnSpacing: gridSetColumnSpacing,
                labelNew: labelNew, labelSetText: labelSetText,
                labelSetLineWrap: labelSetLineWrap,
                entryNew: entryNew, entryGetText: entryGetText,
                entrySetText: entrySetText, entrySetVisibility: entrySetVisibility,
                entrySetPlaceholderText: entrySetPlaceholderText,
                comboTextNew: comboTextNew, comboTextAppendText: comboTextAppendText,
                comboTextRemoveAll: comboTextRemoveAll,
                comboSetActive: comboSetActive, comboGetActive: comboGetActive,
                checkButtonNewWithLabel: checkButtonNewWithLabel,
                toggleButtonGetActive: toggleButtonGetActive,
                toggleButtonSetActive: toggleButtonSetActive,
                buttonNewWithLabel: buttonNewWithLabel,
                widgetSetSensitive: widgetSetSensitive,
                widgetShowAll: widgetShowAll, widgetDestroy: widgetDestroy,
                mainRun: mainRun, mainQuit: mainQuit,
                signalConnectData: signalConnectData,
                idleAdd: idleAdd)
        }
    }

    private final class Controller {
        let gtk: GTK
        var settings: ShellSettings
        let environment: [String: String]
        let onSaved: () -> Void

        var window: Raw?
        var portEntry: Raw?
        var listenCombo: Raw?
        var modelEntry: Raw?
        var modelURLEntry: Raw?
        var modelStatus: Raw?
        var engineEntry: Raw?
        var engineStatus: Raw?
        var collectEntry: Raw?
        var collectStatus: Raw?
        var autostartCheck: Raw?
        var diagnosticsCheck: Raw?
        var addressLabel: Raw?
        var profileCombo: Raw?
        var profileName: Raw?
        var profileBaseURL: Raw?
        var profileModel: Raw?
        var profileWire: Raw?
        var profileKey: Raw?
        var profileStatus: Raw?
        var editingID: String?
        var downloadingModel = false
        var installingEngine = false
        var collecting = false

        init(gtk: GTK, settings: ShellSettings, environment: [String: String],
             onSaved: @escaping () -> Void) {
            self.gtk = gtk
            self.settings = settings
            self.environment = environment
            self.onSaved = onSaved
        }

        // MARK: Text helpers

        func setText(_ widget: Raw?, _ text: String) {
            guard let widget else { return }
            text.withCString { gtk.entrySetText(widget, $0) }
        }

        func text(of widget: Raw?) -> String {
            guard let widget, let pointer = gtk.entryGetText(widget) else { return "" }
            return String(cString: pointer)
        }

        func setLabel(_ widget: Raw?, _ text: String) {
            guard let widget else { return }
            text.withCString { gtk.labelSetText(widget, $0) }
        }

        // MARK: Signals

        func connect(_ widget: Raw?, _ signal: String,
                     _ callback: @convention(c) (Raw?, Raw?) -> Void) {
            guard let widget else { return }
            let data = Unmanaged.passUnretained(self).toOpaque()
            let rawCallback = unsafeBitCast(callback, to: Raw.self)
            signal.withCString { name in
                _ = gtk.signalConnectData(widget, name, rawCallback, data, nil, 0)
            }
        }

        // MARK: Build

        func build() -> Raw? {
            guard let window = gtk.windowNew(0) else { return nil }
            self.window = window
            "VeriCarry 设置".withCString { gtk.windowSetTitle(window, $0) }
            gtk.windowSetDefaultSize(window, 760, 780)
            gtk.windowSetPosition(window, 1)
            gtk.containerSetBorderWidth(window, 12)
            connect(window, "destroy") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.windowDestroyed()
                controller.gtk.mainQuit()
            }

            guard let root = gtk.boxNew(1, 10) else { return nil }
            gtk.containerAdd(window, root)

            guard let notebook = gtk.notebookNew() else { return nil }
            gtk.boxPackStart(root, notebook, 1, 1, 0)
            buildSettingsPage(notebook)
            buildVersionPage(notebook)

            guard let actions = gtk.boxNew(0, 8) else { return nil }
            gtk.boxPackStart(root, actions, 0, 0, 0)
            let cancel = button("取消")
            let save = button("保存")
            gtk.boxPackStart(actions, spacer(), 1, 1, 0)
            gtk.boxPackStart(actions, cancel, 0, 0, 0)
            gtk.boxPackStart(actions, save, 0, 0, 0)
            connect(cancel, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                if let window = controller.window { controller.gtk.widgetDestroy(window) }
            }
            connect(save, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.saveAll()
            }

            populate()
            gtk.widgetShowAll(window)
            return window
        }

        private func buildSettingsPage(_ notebook: Raw) {
            guard let grid = gtk.gridNew() else { return }
            gtk.gridSetRowSpacing(grid, 8)
            gtk.gridSetColumnSpacing(grid, 12)
            gtk.containerSetBorderWidth(grid, 12)

            var row: Int32 = 0
            func addRow(_ title: String, _ widget: Raw?) {
                let label = gtk.labelNew(title)
                gtk.gridAttach(grid, label, 0, row, 1, 1)
                gtk.gridAttach(grid, widget, 1, row, 1, 1)
                row += 1
            }

            portEntry = gtk.entryNew()
            addRow("端口 (APIPort)", portEntry)

            listenCombo = gtk.comboTextNew()
            for mode in ShellSettings.ListenMode.allCases {
                mode.label.withCString { gtk.comboTextAppendText(listenCombo, $0) }
            }
            addRow("网络模式", listenCombo)

            modelEntry = gtk.entryNew()
            addRow("本地模型 (GGUF)", modelEntry)

            let engineRow = gtk.boxNew(0, 8)
            engineEntry = gtk.entryNew()
            gtk.boxPackStart(engineRow, engineEntry, 1, 1, 0)
            let installEngineButton = button("安装引擎")
            gtk.boxPackStart(engineRow, installEngineButton, 0, 0, 0)
            addRow("引擎 (LlamaServerBin)", engineRow)
            connect(installEngineButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.installEngine()
            }

            engineStatus = gtk.labelNew("")
            engineStatus.map { gtk.labelSetLineWrap($0, 1) }
            gtk.gridAttach(grid, engineStatus, 0, row, 2, 1)
            row += 1

            let modelDownloadRow = gtk.boxNew(0, 8)
            modelURLEntry = gtk.entryNew()
            "https://…/model.gguf".withCString { gtk.entrySetPlaceholderText(modelURLEntry, $0) }
            gtk.boxPackStart(modelDownloadRow, modelURLEntry, 1, 1, 0)
            let downloadModelButton = button("下载模型")
            gtk.boxPackStart(modelDownloadRow, downloadModelButton, 0, 0, 0)
            addRow("模型 URL (GGUF)", modelDownloadRow)
            connect(downloadModelButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.downloadModel()
            }

            modelStatus = gtk.labelNew("")
            modelStatus.map { gtk.labelSetLineWrap($0, 1) }
            gtk.gridAttach(grid, modelStatus, 0, row, 2, 1)
            row += 1

            let collectRow = gtk.boxNew(0, 8)
            collectEntry = gtk.entryNew()
            gtk.boxPackStart(collectRow, collectEntry, 1, 1, 0)
            let collectButton = button("采集")
            gtk.boxPackStart(collectRow, collectButton, 0, 0, 0)
            addRow("采集目录（导出）", collectRow)
            connect(collectButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.collectExports()
            }

            collectStatus = gtk.labelNew("")
            collectStatus.map { gtk.labelSetLineWrap($0, 1) }
            gtk.gridAttach(grid, collectStatus, 0, row, 2, 1)
            row += 1

            let autostart = gtk.checkButtonNewWithLabel("开机自启（下次登录）")
            autostartCheck = autostart
            gtk.gridAttach(grid, autostart, 0, row, 1, 1)
            row += 1

            addressLabel = gtk.labelNew("")
            gtk.gridAttach(grid, addressLabel, 0, row, 2, 1)
            row += 1
            let path = ShellSettings.configURL(environment: environment).path
            let pathLabel = gtk.labelNew("配置文件：\(path)")
            gtk.gridAttach(grid, pathLabel, 0, row, 2, 1)
            row += 1

            let divider = gtk.labelNew("云端上游（CloudAPIProfiles）")
            gtk.gridAttach(grid, divider, 0, row, 2, 1)
            row += 1

            let profileRow = gtk.boxNew(0, 8)
            profileCombo = gtk.comboTextNew()
            gtk.boxPackStart(profileRow, profileCombo, 1, 1, 0)
            let newButton = button("新建一条")
            let deleteButton = button("删除")
            gtk.boxPackStart(profileRow, newButton, 0, 0, 0)
            gtk.boxPackStart(profileRow, deleteButton, 0, 0, 0)
            gtk.gridAttach(grid, profileRow, 0, row, 2, 1)
            row += 1

            connect(newButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.beginNewProfile()
            }
            connect(deleteButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.deleteProfile()
            }
            connect(profileCombo, "changed") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.loadSelectedProfile()
            }

            profileName = gtk.entryNew()
            addRow("配置名称", profileName)
            profileBaseURL = gtk.entryNew()
            addRow("API Base URL", profileBaseURL)
            profileModel = gtk.entryNew()
            addRow("模型", profileModel)
            profileWire = gtk.comboTextNew()
            for wire in ShellSettings.CloudProfile.Wire.allCases {
                wire.label.withCString { gtk.comboTextAppendText(profileWire, $0) }
            }
            addRow("协议", profileWire)
            profileKey = gtk.entryNew()
            profileKey.map { gtk.entrySetVisibility($0, 0) }
            profileKey.map { entry in
                "已保存则留空".withCString { gtk.entrySetPlaceholderText(entry, $0) }
            }
            addRow("API Key", profileKey)

            let cloudActions = gtk.boxNew(0, 8)
            let saveProfileButton = button("保存云端配置")
            let deleteKeyButton = button("删除 Key")
            gtk.boxPackStart(cloudActions, saveProfileButton, 0, 0, 0)
            gtk.boxPackStart(cloudActions, deleteKeyButton, 0, 0, 0)
            gtk.gridAttach(grid, cloudActions, 0, row, 2, 1)
            row += 1
            connect(saveProfileButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.saveProfile()
            }
            connect(deleteKeyButton, "clicked") { _, data in
                guard let data else { return }
                let controller = Unmanaged<Controller>.fromOpaque(data).takeUnretainedValue()
                controller.deleteProfileKey()
            }

            profileStatus = gtk.labelNew("")
            profileStatus.map { gtk.labelSetLineWrap($0, 1) }
            gtk.gridAttach(grid, profileStatus, 0, row, 2, 1)

            let tabLabel = gtk.labelNew("设置")
            _ = gtk.notebookAppendPage(notebook, grid, tabLabel)
        }

        private func buildVersionPage(_ notebook: Raw) {
            guard let grid = gtk.gridNew() else { return }
            gtk.gridSetRowSpacing(grid, 10)
            gtk.containerSetBorderWidth(grid, 12)
            diagnosticsCheck = gtk.checkButtonNewWithLabel(
                "诊断日志（协议、digest 管线、提示形状、工具治理）")
            gtk.gridAttach(grid, diagnosticsCheck, 0, 0, 1, 1)
            let info = gtk.labelNew("VeriCarry 便携宿主（Windows / Linux）")
            gtk.gridAttach(grid, info, 0, 1, 1, 1)
            let tabLabel = gtk.labelNew("版本")
            _ = gtk.notebookAppendPage(notebook, grid, tabLabel)
        }

        private func button(_ title: String) -> Raw? {
            title.withCString { gtk.buttonNewWithLabel($0) }
        }

        private func spacer() -> Raw? {
            gtk.boxNew(0, 0)
        }

        // MARK: Populate

        private func populate() {
            setText(portEntry, String(settings.port))
            let modeIndex = ShellSettings.ListenMode.allCases.firstIndex(of: settings.listenMode) ?? 0
            gtk.comboSetActive(listenCombo, Int32(modeIndex))
            setText(modelEntry, settings.modelPath)
            setText(engineEntry, settings.engineBinary)
            gtk.toggleButtonSetActive(
                diagnosticsCheck, settings.diagnostics == true ? 1 : 0)
            gtk.toggleButtonSetActive(
                autostartCheck,
                Autostart.isEnabled(environment: environment) ? 1 : 0)
            setLabel(addressLabel,
                     "本机地址：\(settings.localAPIAddress)    局域网地址：\(settings.lanAPIAddress)")
            refreshProfileCombo(selectID: settings.cloudProfiles.first?.id)
        }

        private func refreshProfileCombo(selectID: String?) {
            gtk.comboTextRemoveAll(profileCombo)
            for profile in settings.cloudProfiles {
                let line = "\(profile.name) — \(profile.model) (\(profile.wire.label))"
                line.withCString { gtk.comboTextAppendText(profileCombo, $0) }
            }
            if let selectID,
               let index = settings.cloudProfiles.firstIndex(where: { $0.id == selectID }) {
                gtk.comboSetActive(profileCombo, Int32(index))
                fillEditor(settings.cloudProfiles[index])
            } else if let first = settings.cloudProfiles.first {
                gtk.comboSetActive(profileCombo, 0)
                fillEditor(first)
            } else {
                beginNewProfile()
            }
        }

        private func loadSelectedProfile() {
            let index = Int(gtk.comboGetActive(profileCombo))
            guard settings.cloudProfiles.indices.contains(index) else { return }
            fillEditor(settings.cloudProfiles[index])
        }

        private func fillEditor(_ profile: ShellSettings.CloudProfile) {
            editingID = profile.id
            setText(profileName, profile.name)
            setText(profileBaseURL, profile.baseURL)
            setText(profileModel, profile.model)
            let wireIndex = ShellSettings.CloudProfile.Wire.allCases.firstIndex(of: profile.wire) ?? 0
            gtk.comboSetActive(profileWire, Int32(wireIndex))
            setText(profileKey, "")
            let hasKey = ShellSettings.hasAPIKey(
                forProfileID: profile.id, environment: environment)
            setLabel(profileStatus,
                     hasKey ? "API Key 已保存；输入新值可替换。" : "尚未保存 API Key。")
        }

        private func beginNewProfile() {
            editingID = nil
            gtk.comboSetActive(profileCombo, -1)
            setText(profileName, "")
            setText(profileBaseURL, "https://api.openai.com/v1")
            setText(profileModel, "")
            gtk.comboSetActive(profileWire, 0)
            setText(profileKey, "")
            setLabel(profileStatus, "填写后点「保存云端配置」。")
        }

        private func saveProfile() {
            let profile = ShellSettings.CloudProfile(
                id: editingID ?? UUID().uuidString.lowercased(),
                name: text(of: profileName),
                baseURL: text(of: profileBaseURL),
                model: text(of: profileModel),
                wire: {
                    let index = Int(gtk.comboGetActive(profileWire))
                    let wires = ShellSettings.CloudProfile.Wire.allCases
                    return wires.indices.contains(index) ? wires[index] : .chat
                }())
            do {
                try profile.validate()
                let key = text(of: profileKey).trimmingCharacters(in: .whitespacesAndNewlines)
                if !key.isEmpty {
                    try ShellSettings.saveAPIKey(
                        key, forProfileID: profile.id, environment: environment)
                    setText(profileKey, "")
                }
                guard ShellSettings.hasAPIKey(
                    forProfileID: profile.id, environment: environment) else {
                    setLabel(profileStatus, "请先填写 API Key 再保存云端配置。")
                    return
                }
                if let index = settings.cloudProfiles.firstIndex(where: { $0.id == profile.id }) {
                    settings.cloudProfiles[index] = profile
                } else {
                    settings.cloudProfiles.append(profile)
                }
                editingID = profile.id
                refreshProfileCombo(selectID: profile.id)
                setLabel(profileStatus, "已加入表单；点底部「保存」写入 config.json 并重启宿主。")
            } catch {
                setLabel(profileStatus, "配置无效：\(error.localizedDescription)")
            }
        }

        private func deleteProfile() {
            let index = Int(gtk.comboGetActive(profileCombo))
            guard settings.cloudProfiles.indices.contains(index) else { return }
            let removed = settings.cloudProfiles.remove(at: index)
            try? ShellSettings.deleteAPIKey(
                forProfileID: removed.id, environment: environment)
            refreshProfileCombo(selectID: settings.cloudProfiles.first?.id)
            setLabel(profileStatus, "已删除 \(removed.name)（连同它的 Key）；保存设置后生效。")
        }

        private func deleteProfileKey() {
            guard let editingID else { return }
            try? ShellSettings.deleteAPIKey(
                forProfileID: editingID, environment: environment)
            setLabel(profileStatus, "Key 已删除；保存设置后这条云端路由下线。")
        }

        // MARK: Engine

        private func windowDestroyed() {
            window = nil
            modelURLEntry = nil
            modelStatus = nil
            engineEntry = nil
            engineStatus = nil
            collectEntry = nil
            collectStatus = nil
        }

        func installEngine() {
            guard !installingEngine else { return }
            guard let server = HostLauncher.serverExecutable() else {
                setLabel(engineStatus, "找不到同目录的 vericarry-server，无法安装引擎。")
                return
            }
            installingEngine = true
            setLabel(engineStatus, "正在安装引擎（下载钉住的 llama.cpp）…")
            let environment = self.environment
            let gtk = self.gtk
            Thread {
                let outcome: EngineInstallOutcome
                do {
                    let binary = try EngineBootstrap.install(
                        serverExecutable: server, environment: environment)
                    outcome = EngineInstallOutcome(
                        controller: self, message: "引擎已安装：\(binary)", binary: binary)
                } catch {
                    outcome = EngineInstallOutcome(
                        controller: self,
                        message: "安装失败：\(error.localizedDescription)", binary: nil)
                }
                let raw = Unmanaged.passRetained(outcome).toOpaque()
                let callback = unsafeBitCast(Controller.engineInstallIdle, to: Raw.self)
                _ = gtk.idleAdd(callback, raw)
            }.start()
        }

        func applyEngineInstall(message: String, binary: String?) {
            installingEngine = false
            setLabel(engineStatus, message)
            if let binary, text(of: engineEntry).isEmpty {
                setText(engineEntry, binary)
            }
        }

        private static let engineInstallIdle: @convention(c) (Raw?) -> Int32 = { raw in
            guard let raw else { return 0 }
            let outcome = Unmanaged<EngineInstallOutcome>.fromOpaque(raw).takeRetainedValue()
            outcome.controller.applyEngineInstall(
                message: outcome.message, binary: outcome.binary)
            return 0
        }

        // MARK: Model download

        func downloadModel() {
            guard !downloadingModel else { return }
            let url = text(of: modelURLEntry)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else {
                setLabel(modelStatus, "请先填写 GGUF 模型 URL。")
                return
            }
            guard let server = HostLauncher.serverExecutable() else {
                setLabel(modelStatus, "找不到同目录的 vericarry-server，无法下载模型。")
                return
            }
            downloadingModel = true
            setLabel(modelStatus, "正在下载模型（支持断点续传）…")
            let environment = self.environment
            let gtk = self.gtk
            Thread {
                let outcome: ModelDownloadOutcome
                do {
                    let path = try ModelBootstrap.download(
                        url: url, serverExecutable: server, environment: environment)
                    outcome = ModelDownloadOutcome(
                        controller: self, message: "模型已下载：\(path)", path: path)
                } catch {
                    outcome = ModelDownloadOutcome(
                        controller: self,
                        message: "下载失败：\(error.localizedDescription)", path: nil)
                }
                let raw = Unmanaged.passRetained(outcome).toOpaque()
                let callback = unsafeBitCast(Controller.modelDownloadIdle, to: Raw.self)
                _ = gtk.idleAdd(callback, raw)
            }.start()
        }

        func applyModelDownload(message: String, path: String?) {
            downloadingModel = false
            setLabel(modelStatus, message)
            if let path { setText(modelEntry, path) }
        }

        private static let modelDownloadIdle: @convention(c) (Raw?) -> Int32 = { raw in
            guard let raw else { return 0 }
            let outcome = Unmanaged<ModelDownloadOutcome>.fromOpaque(raw).takeRetainedValue()
            outcome.controller.applyModelDownload(message: outcome.message, path: outcome.path)
            return 0
        }

        // MARK: Collection

        func collectExports() {
            guard !collecting else { return }
            let directory = text(of: collectEntry)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !directory.isEmpty else {
                setLabel(collectStatus, "请先填写要采集的导出目录。")
                return
            }
            guard let server = HostLauncher.serverExecutable() else {
                setLabel(collectStatus, "找不到同目录的 vericarry-server，无法采集。")
                return
            }
            collecting = true
            setLabel(collectStatus, "正在采集（扫描导出目录）…")
            let environment = self.environment
            let gtk = self.gtk
            Thread {
                let outcome: CollectionOutcome
                do {
                    let report = try CollectionBootstrap.collect(
                        directory: directory, serverExecutable: server, environment: environment)
                    outcome = CollectionOutcome(
                        controller: self, message: report.isEmpty ? "采集完成（无输出）" : report)
                } catch {
                    outcome = CollectionOutcome(
                        controller: self, message: "采集失败：\(error.localizedDescription)")
                }
                let raw = Unmanaged.passRetained(outcome).toOpaque()
                let callback = unsafeBitCast(Controller.collectionIdle, to: Raw.self)
                _ = gtk.idleAdd(callback, raw)
            }.start()
        }

        func applyCollection(message: String) {
            collecting = false
            setLabel(collectStatus, message)
        }

        private static let collectionIdle: @convention(c) (Raw?) -> Int32 = { raw in
            guard let raw else { return 0 }
            let outcome = Unmanaged<CollectionOutcome>.fromOpaque(raw).takeRetainedValue()
            outcome.controller.applyCollection(message: outcome.message)
            return 0
        }

        // MARK: Save

        private func saveAll() {
            let portText = text(of: portEntry).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let port = Int(portText), (1...65535).contains(port) else {
                setLabel(profileStatus, "端口必须是 1...65535 之间的整数。")
                return
            }
            let modes = ShellSettings.ListenMode.allCases
            let modeIndex = Int(gtk.comboGetActive(listenCombo))
            var updated = settings
            updated.port = port
            updated.listenMode = modes.indices.contains(modeIndex) ? modes[modeIndex] : .localhost
            updated.modelPath = text(of: modelEntry)
            updated.engineBinary = text(of: engineEntry)
            updated.diagnostics = gtk.toggleButtonGetActive(diagnosticsCheck) != 0
            let autostartWanted = gtk.toggleButtonGetActive(autostartCheck) != 0
            let autostartWas = Autostart.isEnabled(environment: environment)
            do {
                if autostartWanted != autostartWas {
                    try Autostart.setEnabled(autostartWanted, environment: environment)
                }
                do {
                    try updated.save(environment: environment)
                } catch {
                    // Two stores, not one transaction: undo the login entry if
                    // the config write failed so a reported failure leaves
                    // neither change behind when the undo itself succeeds.
                    if autostartWanted != autostartWas {
                        do {
                            try Autostart.setEnabled(autostartWas, environment: environment)
                        } catch let undoError {
                            setLabel(
                                profileStatus,
                                "保存失败：\(error.localizedDescription)；"
                                    + "开机自启回滚失败：\(undoError.localizedDescription)")
                            return
                        }
                    }
                    throw error
                }
            } catch {
                setLabel(profileStatus, "保存失败：\(error.localizedDescription)")
                return
            }
            settings = updated
            onSaved()
            if let window { gtk.widgetDestroy(window) }
        }
    }

    /// Carried from the engine-install worker thread onto the GTK main loop
    /// by `g_idle_add`; retains the controller until the idle callback runs.
    private final class EngineInstallOutcome {
        let controller: Controller
        let message: String
        let binary: String?

        init(controller: Controller, message: String, binary: String?) {
            self.controller = controller
            self.message = message
            self.binary = binary
        }
    }

    /// Carried from the model-download worker thread onto the GTK main loop.
    private final class ModelDownloadOutcome {
        let controller: Controller
        let message: String
        let path: String?

        init(controller: Controller, message: String, path: String?) {
            self.controller = controller
            self.message = message
            self.path = path
        }
    }

    /// Carried from the export-collection worker thread onto the GTK main loop
    /// by `g_idle_add`; retains the controller until the idle callback runs.
    private final class CollectionOutcome {
        let controller: Controller
        let message: String

        init(controller: Controller, message: String) {
            self.controller = controller
            self.message = message
        }
    }

    /// Show the window and block in GTK's main loop until it closes. Returns
    /// false when GTK/display is unavailable so the tray can fall back to the
    /// desktop editor.
    static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onSaved: @escaping () -> Void
    ) -> Bool {
        guard let gtk = GTK.load(), gtk.initCheck(nil, nil) != 0 else { return false }
        let controller = Controller(
            gtk: gtk, settings: ShellSettings.load(environment: environment),
            environment: environment, onSaved: onSaved)
        guard controller.build() != nil else { return false }
        gtk.mainRun()
        return true
    }
}
#endif
