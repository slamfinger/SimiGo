import SwiftUI
import AppKit
import Combine
import SimiGoRuntimeContract

struct Settings: View {
    @State private var envMessage = ""
    @State private var cloudAPIProfileID = UUID().uuidString.lowercased()
    /// The saved declaration the form is editing; nil when filling in a new one.
    @State private var cloudAPIEditingID: String?
    @State private var cloudAPIName = "Cloud API"
    @State private var cloudAPIBaseURL = "https://api.openai.com/v1"
    @State private var cloudAPIModel = ""
    @State private var cloudAPIWire: CloudAPIProfile.Wire = .chat
    /// Engine parameters expand only after a local model is selected; collapse on save.
    @State private var showEngineParams = false
    /// Panel model selection edits only this draft; view/edit/save do not load it.
    /// Loading is decided only by the primary list (menu “Start / Switch”).
    @State private var draftConfig = ModelConfig()
    @State private var draftModelPath = ""
    @State private var cloudAPIKey = ""
    @State private var cloudAPIStatus = ""
    @State private var cloudAPICredentialSaved = false
    @EnvironmentObject var svc: Service
    @StateObject private var envMgr = EnvManager.shared
    @State private var collectionReport = ""
    @State private var collectionBusy = false
    /// Receipt finalization token; each write bumps it so stale timers cannot clear.
    @State private var collectionToken = 0
    @State private var workRoots: [EnvManager.WorkRootEntry] = []
    @State private var workRootPendingRemoval: EnvManager.WorkRootEntry?
    @State private var informationSpaceStatus = ""
    @State private var informationSpaceBusy = false
    @State private var digestProgress = ""
    /// Finalization token for one-shot text. Each round increments it; a stale timer
    /// that sees the new number does not clear this round’s progress after 10 seconds.
    @State private var transientToken = 0
    /// Missing counts for turn ledger / time / summary / keywords; the UI entry point.
    @State private var gaps: ESISDatabase.TurnGapCounts?
    /// IS consumption contract: global owner rules live in contract@owner. Read-only:
    /// the body has one source; settings can edit only the “Custom append” field below.
    @State private var contractNote: ESISDatabase.ProjectNote?
    @State private var contractLoaded = false
    /// Read failure differs from “does not exist”; on failure, keep the last good body.
    @State private var contractReadError: String?
    @AppStorage(AppKey.isContractAddendum.rawValue) private var contractAddendum = ""
    @AppStorage(AppKey.traceDiagnostics.rawValue)
    private var traceDiagnostics = RuntimeTraceLogger.diagnosticsDefault
    /// Attribution recovery: pending queue, abandoned records, room gaps select entry.
    @State private var spaceRetry: ESISDatabase.SpaceAssignmentRetryStatus?
    /// Gap stays hidden until “Refresh Status”; Start/Stop then appears to its right.
    @State private var gapsRevealed = false
    /// Stop switch for long digest task. Users kill the process, so provide a button.
    /// provide a button. State and polling live in `TurnDigestScheduler.DigestStop`
    /// (lock-protected; can interrupt a running generation); the UI only presses it.
    @State private var repairStop = TurnDigestScheduler.DigestStop()
    /// Library rooms. Directory rooms appear in the working-directory row above, so
    /// list only internal rooms without directories (SimiGo / Information Space / local
    /// inference / other); store each directory’s room in `rootRoomTitles` for its row.
    @State private var rooms: [RoomSummary] = []
    @State private var rootRoomTitles: [String: String] = [:]
    @State private var roomMessage = ""
    @State private var newRoomTitle = ""
    @State private var showingNewRoom = false
    /// Multi-select merge checkboxes; rooms are names, so each check is one merge.
    @State private var selectedRooms: Set<String> = []
    /// Delete name: takeover room → `pendingDeletion`; sole room → `roomWithoutHome`.
    @State private var pendingDeletion: DeletionRequest?
    @State private var roomWithoutHome: RoomSummary?
    /// Before merge, confirm which name to keep and show it in the confirmation dialog.
    @State private var pendingMergeTitle: String?
    @State private var mergeRoomTitle = ""
    @State private var pendingMergeID: String?
    /// Rename-and-keep is the fallback when no room can take over a deleted name.
    @State private var renameTarget: RoomSummary?
    /// A new room provides the takeover target for a name being deleted.
    @State private var pendingHandover: RoomSummary?

    private struct RoomSummary: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let titleSource: String
        let kind: String
        let roots: Int
        let turns: Int
    }

    private struct DeletionRequest: Identifiable, Sendable {
        let id = UUID()
        let room: RoomSummary
        let target: RoomSummary
    }

    /// The version footer reads CFBundleShortVersionString + CFBundleVersion from
    /// the bundle so it tracks each release; a hardcoded version drifts from the app.
    static let versionFooter: String = {
        let info = Bundle.main.infoDictionary
        let marketing = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "SimiGo v\(marketing) (build \(build))"
    }()


    private func refreshWorkRoots() {
        workRoots = EnvManager.shared.listWorkRoots()
    }

    private func addWorkRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let r = EnvManager.shared.registerWorkRoot(url.path)
        let imported = r["name_import"] as? [String: Any]
        let detail = imported.map { import_ in
            "文件 \(import_["files"] ?? 0) · 新增 \(import_["inserted"] ?? 0) · "
                + "刷新 \(import_["refreshed"] ?? 0) · 缺失 \(import_["missing"] ?? 0)"
        } ?? ""
        envMessage = """
        \(url.lastPathComponent): \(r["status"] ?? "?") \(r["root_id"] ?? (r["detail"] ?? ""))
        \(detail)
        """
        refreshWorkRoots()
        refreshRooms()
    }

    private func removeWorkRoot(_ root: EnvManager.WorkRootEntry) {
        let r = EnvManager.shared.removeWorkRoot(rootID: root.rootID)
        envMessage = "\(root.path): \(r["status"] ?? "?")"
        refreshWorkRoots()
        // Directory changes alter room ownership; state and room ledger stay in sync.
        refreshRooms()
    }

    /// Reads the room ledger. Read-only; status refresh reports carriers, this ownership.
    private func refreshRooms() {
        let roots = workRoots
        Task.detached(priority: .utility) {
            var rows: [RoomSummary] = []
            var titles: [String: String] = [:]
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                rows = try db.listSpaces().map { space in
                    let occupancy = try db.spaceOccupancy(space.spaceID)
                    return RoomSummary(
                        id: space.spaceID, title: space.title,
                        titleSource: space.titleSource, kind: space.kind,
                        roots: occupancy.roots, turns: occupancy.turns)
                }
                for root in roots {
                    if let space = try db.space(forRoot: root.rootID) {
                        titles[root.rootID] = space.title
                    }
                }
            } catch {
                let message = "房间读取失败：\(error)"
                await MainActor.run { roomMessage = message }
                return
            }
            let resolvedRows = rows
            let resolvedTitles = titles
            await MainActor.run {
                rooms = resolvedRows
                rootRoomTitles = resolvedTitles
            }
        }
    }

    private func createRoom() {
        let title = newRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let handover = pendingHandover
        pendingHandover = nil
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                let space = try db.createSpace(
                    title: title, kind: "session", titleSource: "human")
                if let handover {
                    let report = try db.mergeSpace(source: handover.id, into: space.spaceID)
                    message = "已建「\(space.title)」接管「\(handover.title)」："
                        + "目录 \(report.movedRoots) · 轮次 \(report.movedTurns)"
                        + " · 会话 \(report.movedSessions)"
                } else {
                    message = "已建房间「\(space.title)」"
                }
            } catch {
                message = "建房间失败：\(error)"
            }
            await MainActor.run {
                roomMessage = message
                refreshRooms()
            }
        }
    }

    /// Delete first asks the library who takes over this name's ownership. No taker means
    /// no delete: names are labels, ownership cannot dangle, so fall back to create or rename.
    private func deleteRoomName(_ room: RoomSummary) {
        Task.detached(priority: .utility) {
            var target: RoomSummary?
            var failure: String?
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                if let row = try db.spaceDeletionTarget(for: room.id) {
                    target = RoomSummary(
                        id: row.spaceID, title: row.title,
                        titleSource: row.titleSource, kind: row.kind, roots: 0, turns: 0)
                }
            } catch {
                failure = "查接管房间失败：\(error)"
            }
            let resolvedFailure = failure
            let resolvedTarget = target
            await MainActor.run {
                if let resolvedFailure {
                    roomMessage = resolvedFailure
                } else if let resolvedTarget {
                    pendingDeletion = DeletionRequest(room: room, target: resolvedTarget)
                } else {
                    roomWithoutHome = room
                }
            }
        }
    }

    /// Delete moves ownership to the takeover room, then removes only the name row.
    private func handOver(_ request: DeletionRequest) {
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                let report = try db.mergeSpace(
                    source: request.room.id, into: request.target.id)
                let pass = try? db.assignTurnSpaces()
                message = "已删名字「\(request.room.title)」，归属交给「\(request.target.title)」："
                    + "目录 \(report.movedRoots) · 轮次 \(report.movedTurns)"
                    + " · 会话 \(report.movedSessions)"
                    + (pass.map { "；重算归属 \($0.rowsWritten) 行" } ?? "")
            } catch {
                message = "删名失败：\(error)"
            }
            await MainActor.run {
                pendingDeletion = nil
                roomMessage = message
                refreshRooms()
            }
        }
    }

    /// Multi-select merge. The kept name is chosen automatically: the one with most
    /// members (ties take the later list entry) — but the name is the human's call, so
    /// the dialog opens with that title prefilled and editable. Merge moves ownership
    /// rows (directory/turn/session); turns and objects themselves stay.
    private func mergeSelectedRooms() {
        let chosen = rooms.filter { selectedRooms.contains($0.id) }
        guard chosen.count >= 2 else { return }
        let kept = chosen.max { lhs, rhs in
            lhs.turns + lhs.roots < rhs.turns + rhs.roots
        } ?? chosen[0]
        mergeRoomTitle = kept.title
        pendingMergeTitle = kept.title
        pendingMergeID = kept.id
    }

    private func commitMerge(keeping title: String) {
        let typed = mergeRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetTitle = typed.isEmpty ? title : typed
        let sources = rooms.filter {
            selectedRooms.contains($0.id) && $0.id != pendingMergeID
        }
        let targetID = pendingMergeID
        pendingMergeTitle = nil
        pendingMergeID = nil
        guard let targetID, !sources.isEmpty else { return }
        Task.detached(priority: .utility) {
            var moved = 0
            var failure: String?
            var attribution = ""
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                // Aliases learn the target's title as it stands at merge time, so the
                // name is settled before the first source is folded in.
                if targetTitle != title {
                    try db.renameSpace(targetID, title: targetTitle)
                }
                for source in sources {
                    let report = try db.mergeSpace(source: source.id, into: targetID)
                    moved += report.movedTurns + report.movedRoots + report.movedSessions
                }
                // The rows just moved were attributed under the rules as they stood
                // before the merge, so re-derive them now that the merged criteria are
                // in the alias table. A failed pass must not read as a failed merge.
                if let pass = try? db.assignTurnSpaces() {
                    let top = pass.byRoom.sorted { $0.value > $1.value }.prefix(2)
                        .map { "\($0.key) \($0.value)" }.joined(separator: " · ")
                    attribution = "；重算归属 \(pass.rowsWritten) 行（\(top)）"
                } else {
                    attribution = "；重算归属未成功，下次刷新状态会补"
                }
            } catch {
                failure = "\(error)"
            }
            let resolvedFailure = failure
            let resolvedMoved = moved
            let resolvedAttribution = attribution
            await MainActor.run {
                roomMessage = resolvedFailure.map { "合并失败：\($0)" }
                    ?? "已合并 \(sources.count) 个名字到「\(targetTitle)」，"
                        + "搬运 \(resolvedMoved) 项归属\(resolvedAttribution)"
                selectedRooms.subtract(sources.map(\.id))
                refreshRooms()
            }
        }
    }

    private func renameRoom(_ room: RoomSummary) {
        let title = newRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        renameTarget = nil
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.renameSpace(room.id, title: title)
                message = "已把「\(room.title)」改名为「\(title)」"
            } catch {
                message = "改名失败：\(error)"
            }
            await MainActor.run {
                roomMessage = message
                refreshRooms()
            }
        }
    }

    /// Information intake: one directory feeds both jobs, which read the same data.
    ///   1 scan its sessions recursively, detect format by structure (Markdown session
    ///     export / Codex log / ChatGPT export / AI Studio / DeepSeek / flat export),
    ///     import into Information Space; 2 record it for time backfill (AI Studio
    ///     session files / DeepSeek conversations.json). Two pickers would diverge.
    /// One-shot, idempotent, not a watcher; cancel changes no state.
    ///
    /// Receipts own their dismissal (success 10s, failure stays): they report what just
    /// happened, not current state—current state is the gap and room rows. Each write
    /// resets the timer; the appended room verdict must not be erased early.
    @MainActor
    private func showCollection(_ text: String, appending: Bool = false, keep: Bool = false) {
        collectionReport = appending ? collectionReport + "\n" + text : text
        collectionToken += 1
        guard !keep else { return }
        let token = collectionToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard collectionToken == token, !collectionBusy else { return }
            collectionReport = ""
        }
    }

    private func collectFromDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择导出目录（会话导出 / 深寻 conversations.json / AI Studio 会话文件）"
        panel.prompt = "采集此目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(
            url.path, forKey: AppKey.sourceTimeExportDirectory.rawValue)
        collectionBusy = true
        showCollection("扫描中… \(url.lastPathComponent)", keep: true)
        Task.detached(priority: .utility) {
            let outcome = Result { try MultiFormatCollection().importDirectory(url) }
            await MainActor.run {
                collectionBusy = false
                switch outcome {
                case .success(let report):
                    showCollection("采集完成（来源 \(url.path)）：\n" + report.summary)
                    // Intake moves material; new turns join a room now, not on click.
                    // Unowned turns are unrecognized; the next retrieval misses them.
                    refreshRooms()
                    refreshGapCounts()
                    assignRoomsAfterCollection()
                case .failure(let error):
                    showCollection("采集失败：\(error)", keep: true)
                }
            }
        }
    }

    /// Intake assigns rooms at once, with the same criteria as backfill completion.
    /// Its result appends under the intake receipt so intake alone is not final.
    private func assignRoomsAfterCollection() {
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                let r = try db.assignTurnSpaces()
                message = "房间：\(r.rowsWritten) 行归属（自动判定）"
            } catch {
                message = "房间归属失败：\(error)"
            }
            await MainActor.run {
                showCollection(message, appending: true)
                refreshRooms()
                refreshGapCounts()
            }
        }
    }

    /// Same `roots` table as the first-run wizard: +/− edits the external working
    /// directories set at install; files on disk are never touched.
    private var workRootsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("外部工作目录").font(.subheadline)
                Spacer()
                Button { addWorkRoot() } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("添加外部工作目录…")
            }
            if workRoots.isEmpty {
                Text("尚未登记工作目录")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(workRoots) { root in
                    HStack(spacing: 6) {
                        Image(systemName: "folder").font(.system(size: 11))
                        Text(root.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let room = rootRoomTitles[root.rootID] {
                            Text(room)
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12))
                                .cornerRadius(4)
                                .help("这个目录落在库内房间「\(room)」下")
                        }
                        Spacer()
                        Button { workRootPendingRemoval = root } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("移除（只移除索引，不删除磁盘文件）")
                    }
                }
            }
            Divider().padding(.vertical, 4)
            roomsSection
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
        .alert(
            "移除工作目录？",
            isPresented: Binding(
                get: { workRootPendingRemoval != nil },
                set: { if !$0 { workRootPendingRemoval = nil } }
            ),
            presenting: workRootPendingRemoval
        ) { root in
            Button("移除", role: .destructive) { removeWorkRoot(root) }
            Button("取消", role: .cancel) { workRootPendingRemoval = nil }
        } message: { root in
            Text("\(root.path)\n只从数据库移除索引，不会删除磁盘上的文件。")
        }
    }

    /// Library rooms: working-directory rows cover directory rooms; this lists only
    /// non-directory rooms. A room is a name: show name, merge, or delete with handoff.
    @ViewBuilder
    private var roomsSection: some View {
        let internalRooms = rooms.filter { $0.roots == 0 }
        let selected = internalRooms.filter { selectedRooms.contains($0.id) }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("库内房间（无外部目录）").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    newRoomTitle = ""
                    showingNewRoom = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("新建空房间")
                .alert("新建房间", isPresented: $showingNewRoom) {
                    TextField("房间标题", text: $newRoomTitle)
                    Button("创建") { createRoom() }
                    Button("取消", role: .cancel) { pendingHandover = nil }
                } message: {
                    Text(pendingHandover == nil
                        ? "只建一个空房间；轮次与目录的归属不会自动搬进去。"
                        : "建一个新房间，接管「\(pendingHandover!.title)」留下的归属。")
                }
                Button("合并所选") {
                    mergeSelectedRooms()
                }
                .buttonStyle(.borderless)
                .disabled(selected.count < 2)
                .help(selected.count < 2 ? "先勾选两个以上房间" : "把这些房间合并成一个名字")
            }

            if internalRooms.isEmpty {
                Text("没有仅存在于库内的房间")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(internalRooms) { room in
                        HStack(spacing: 6) {
                            Toggle("", isOn: Binding(
                                get: { selectedRooms.contains(room.id) },
                                set: { on in
                                    if on { selectedRooms.insert(room.id) }
                                    else { selectedRooms.remove(room.id) }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            Text(room.title).font(.caption)
                            Spacer()
                            Button {
                                deleteRoomName(room)
                            } label: {
                                Text("删除").font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .help("删掉这个房间名：归属交给别的房间，数据与关系不删")
                        }
                    }
                }
                .alert(
                    "删除房间名？",
                    isPresented: Binding(
                        get: { pendingDeletion != nil },
                        set: { if !$0 { pendingDeletion = nil } }
                    ),
                    presenting: pendingDeletion
                ) { request in
                    Button("删除名字", role: .destructive) { handOver(request) }
                    Button("取消", role: .cancel) { pendingDeletion = nil }
                } message: { request in
                    Text("「\(request.room.title)」的归属交给「\(request.target.title)」，"
                        + "只少一个名字；轮次、目录、会话与结算都不动。")
                }
                .alert(
                    "没有可接管的房间",
                    isPresented: Binding(
                        get: { roomWithoutHome != nil },
                        set: { if !$0 { roomWithoutHome = nil } }
                    ),
                    presenting: roomWithoutHome
                ) { room in
                    Button("新建一个接管") {
                        pendingHandover = room
                        roomWithoutHome = nil
                        newRoomTitle = "新房间"
                        showingNewRoom = true
                    }
                    Button("改名保留") {
                        renameTarget = room
                        roomWithoutHome = nil
                        newRoomTitle = room.title
                    }
                    Button("取消", role: .cancel) { roomWithoutHome = nil }
                } message: { room in
                    Text("「\(room.title)」是库里最后一个房间，删掉名字它的归属就没处可去。"
                        + "建一个新房间接管，或者把这个名字留着改一个。")
                }
            }
            if !roomMessage.isEmpty {
                Text(roomMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .alert(
            "合并房间名？",
            isPresented: Binding(
                get: { pendingMergeTitle != nil },
                set: { if !$0 { pendingMergeTitle = nil } }
            ),
            presenting: pendingMergeTitle
        ) { kept in
            TextField("合并后的房间名", text: $mergeRoomTitle)
            Button("合并", role: .destructive) { commitMerge(keeping: kept) }
            Button("取消", role: .cancel) { pendingMergeTitle = nil }
        } message: { _ in
            Text("把勾选的房间并成一个，名字由这里填；其余名字消失。"
                + "轮次、目录、会话与结算都不动。")
        }
        .alert(
            "改房间名",
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            ),
            presenting: renameTarget
        ) { room in
            TextField("房间标题", text: $newRoomTitle)
            Button("改名") { renameRoom(room) }
            Button("取消", role: .cancel) { renameTarget = nil }
        } message: { _ in
            Text("只改这一行名字，归属不动。")
        }
    }

    /// Three pages: local models / database / version. These are separate concerns;
    /// mixing database and model state on one page makes both harder to scan.
    private enum Tab { case settings, informationSpace, version }
    @State private var tab: Tab = .settings

    var body: some View {
        VStack(spacing: 0) {
            // Top tab row: window is 420 wide, non-resizable — a sidebar won't fit.
            Picker("", selection: $tab) {
                Text("设置").tag(Tab.settings)
                Text("信息空间").tag(Tab.informationSpace)
                Text("版本").tag(Tab.version)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.top, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch tab {
                    case .settings: settingsSection
                    case .informationSpace: informationSpaceSection
                    case .version: versionSection
                    }
                }
                .padding()
            }
            .onAppear {
                loadCloudAPISettings()
                refreshWorkRoots()
                refreshRooms()
                refreshGapCounts()
            }
            .onReceive(NotificationCenter.default.publisher(for: EnvManager.workRootsDidChange)) { _ in
                refreshWorkRoots()
            }
        }
    }

    /// First page: local model — backend, params, command line, save/restart/reset.
    @ViewBuilder
    private var settingsSection: some View {
        // Cloud upstreams and local models are two halves of one thing: each is just
        // an id in `/v1/models`. One box, two sections. No explanation under the title.
        sectionBox("模型") {
            VStack(alignment: .leading, spacing: 8) {
                if svc.cloudAPIProfiles.isEmpty {
                    Text("还没有声明云端上游。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(svc.cloudAPIProfiles, id: \.id) { profile in
                        HStack(spacing: 6) {
                            Text(profile.name).font(.caption.weight(.medium))
                            Text(cloudAPIDiscoveredLine(for: profile))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(cloudAPIEditingID == profile.id ? "正在编辑" : "编辑") {
                                beginEditing(profile)
                            }
                            .buttonStyle(.borderless)
                            .disabled(cloudAPIEditingID == profile.id)
                            Button("删除", role: .destructive) {
                                deleteCloudAPIProfile(profile)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Divider().padding(.vertical, 2)
                }

                TextField("配置名称", text: $cloudAPIName)
                    .textFieldStyle(.roundedBorder)
                TextField("API Base URL（包含 /v1）", text: $cloudAPIBaseURL)
                    .textFieldStyle(.roundedBorder)
                Picker("协议", selection: $cloudAPIWire) {
                    ForEach(CloudAPIProfile.Wire.allCases, id: \.self) { wire in
                        Text(wire.label).tag(wire)
                    }
                }
                .pickerStyle(.menu)
                SecureField(
                    cloudAPICredentialSaved ? "已保存 API Key；输入新值可替换" : "API Key",
                    text: $cloudAPIKey)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 8) {
                    Button(cloudAPIEditingID == nil ? "新增并启用" : "保存并启用") {
                        guard saveCloudAPISettings() else { return }
                        Task { @MainActor in await svc.start(.cloudAPI) }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("新建一条") {
                        resetCloudAPIForm()
                    }
                    .buttonStyle(.bordered)

                    Button("重新探测") {
                        svc.reloadCloudProfiles()
                        cloudAPIStatus = "正在用 Keychain 里的 Key 重新探测供应商模型…"
                    }
                    .buttonStyle(.bordered)

                    if cloudAPICredentialSaved {
                        Button("删除 Key", role: .destructive) {
                            deleteCloudAPIKey()
                        }
                        .buttonStyle(.borderless)
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: cloudAPICredentialSaved ? "lock.fill" : "lock")
                        .foregroundColor(.secondary)
                    Text(cloudAPICredentialSaved
                         ? "API Key 已保存在 macOS Keychain"
                         : "API Key 尚未保存")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !cloudAPIStatus.isEmpty {
                    Text(cloudAPIStatus)
                        .font(.caption)
                        .foregroundColor(cloudAPIStatus.contains("失败") ? .red : .secondary)
                        .textSelection(.enabled)
                }
            }

            Divider().padding(.vertical, 6)

            modelCatalogSection
        }

        // MARK: - Unified command console
        sectionBox("统一命令控制台") {
            VStack(alignment: .leading, spacing: 12) {
                TextField("输入命令，例如 hf download ... / llama-server ...", text: $envMgr.commandInput, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    // Disabled during download: no mid-flight edits, focus released —
                    // otherwise the focused NSTextField field editor swallows the
                    // post-completion programmatic reset (commandInput reset lives in
                    // EnvManager: the bound value changes but the ring does not).
                    .disabled(envMgr.isDownloading)
                    .onSubmit {
                        executeCommand()
                    }

                HStack(spacing: 8) {
                    Button("下载") {
                        Task {
                            await envMgr.downloadModel(command: envMgr.commandInput)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(envMgr.isDownloading)

                    Button("升级") {
                        Task {
                            // Explicit upgrade: switch to llama.cpp, then rebuild at
                            // the pinned version; an installed build is no excuse.
                            await envMgr.upgradeLlamaCpp()
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(envMgr.commandStatus == "构建中")

                    Button(envMgr.isRecording ? "停止记录" : "记录") {
                        if envMgr.isRecording {
                            envMgr.stopTraceRecording()
                        } else {
                            envMgr.startTraceRecording()
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("复制") {
                        copyCommandLog()
                    }
                    .buttonStyle(.bordered)

                    Spacer()
                }

                Text("状态：\(envMgr.commandStatus)")
                    .font(.caption)
                    .foregroundColor(envMgr.isRecording ? .orange : .secondary)

                if envMgr.isDownloading || !envMgr.commandLog.isEmpty {
                    commandLogView(log: envMgr.commandLog)
                }
            }
        }

        // MARK: - Actions
        HStack(spacing: 12) {
            Button("保存默认") {
                svc.saveConfigAsModelDefault()
            }

            Button("重启服务") {
                svc.saveConfigAsModelDefault()
                Task {
                    await svc.restartSelected()
                }
            }
            .buttonStyle(.borderedProminent)

            Spacer()

            Button("重置") {
                AppConfig.resetAll()
            }
            .foregroundColor(.red)
        }
        .padding(.horizontal)
    }

    /// Second page: database — external dirs, gaps/backfill, rooms, receipts.
    @ViewBuilder
    private var informationSpaceSection: some View {
        // MARK: - Information Space
        VStack(alignment: .leading, spacing: 16) {
            informationSpaceBox
            contractBox
        }
        .onAppear { loadContract() }
    }

    @ViewBuilder
    private var informationSpaceBox: some View {
        sectionBox("Information Space（数据库）") {
            VStack(alignment: .leading, spacing: 10) {
                workRootsPanel
                if !envMessage.isEmpty {
                    Text(envMessage).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                // Two entry points, two jobs — keep them separate:
                //   Ingestion = entry: person picks a directory, imports sessions,
                //     and records it as the backfill source — one dataset, one pick.
                //   Status refresh = close-out: counts gaps, then reveals the gap row
                //     so 'Start' can act — see the gap, click to fill. Numbers with
                //     no matching action stay out — ask the agent for those counts.
                HStack(spacing: 10) {
                    Button("状态刷新") {
                        gapsRevealed = true
                        refreshGapCounts()
                    }
                    .help("数一遍缺口：轮账、时间、摘要、关键词各缺多少")
                    Button("信息采集…") { collectFromDirectory() }
                        .disabled(collectionBusy || informationSpaceBusy)
                        .help("选一个导出目录：会话搬进来，同时记作时间回填的来源目录")
                    if collectionBusy || informationSpaceBusy {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                // Gaps appear below the button, Start/Stop grows to its right —
                // see the size of the gap first, then decide to act; it retracts
                if gapsRevealed {
                    gapLine
                    spaceRetryLine
                }
                if !digestProgress.isEmpty {
                    Text(digestProgress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !collectionReport.isEmpty {
                    Text(collectionReport)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if !informationSpaceStatus.isEmpty {
                    Text(informationSpaceStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// Contract cell: the body is read-only (sole source: the kind=contract
    /// note). Below it is the human-written custom appendix: it ships with
    /// the contract (MCP appends it) but never writes back — an editable body
    /// is no longer the same agreement; fixed defaults stay display-only.
    @ViewBuilder
    private var contractBox: some View {
        sectionBox("IS 消费契约") {
            VStack(alignment: .leading, spacing: 8) {
                // SimiGo composes the body and delivers it in the MCP handshake, so
                // the panel reports only presence and version, plus a human appendix.
                if let note = contractNote {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption2)
                            .foregroundColor(.green)
                        Text("contract@owner · note \(String(note.noteID.prefix(8))) · "
                            + "记于 \(Self.stampLabel(note.recordedAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("重新读取") { loadContract() }
                            .controlSize(.small)
                    }
                    if let contractReadError {
                        Text("重新读取失败；仍用上次成功读取的契约：\(contractReadError)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else if contractLoaded, let contractReadError {
                    Text("契约读取失败，不能据此判断契约不存在：\(contractReadError)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("重试读取") { loadContract() }
                        .controlSize(.small)
                } else if contractLoaded {
                    Text("全局 contract@owner 当前不存在；Agent 握手会收到缺失警告。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("正在读取全局消费契约…").font(.caption).foregroundStyle(.secondary)
                }

                TextEditor(text: $contractAddendum)
                    .font(.caption)
                    .frame(minHeight: 56, maxHeight: 96)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.secondary.opacity(0.3)))
            }
        }
    }

    /// Recorded at: the note keeps a bit-exact time string; this shows it for humans.
    private static func stampLabel(_ raw: String) -> String {
        guard let seconds = Double(raw) else { return raw }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSinceReferenceDate: seconds))
    }

    private func loadContract() {
        contractLoaded = false
        contractReadError = nil
        Task.detached(priority: .utility) {
            let outcome: Result<ESISDatabase.ProjectNote?, Error>
            do {
                // contract is the global agent rule; contract@owner is the sole copy.
                // Read paths must not create an empty DB, or faults fake 'no contract'.
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: false)
                defer { db.close() }
                let kind = ESISDatabase.scopedKind(
                    "contract", scope: ESISDatabase.ownerNamespace)
                outcome = .success(try db.currentProjectNote(kind: kind))
            } catch {
                Service.log("[contract] 读契约失败：\(error)", level: .error)
                outcome = .failure(error)
            }
            await MainActor.run {
                switch outcome {
                case .success(let note):
                    contractNote = note
                    contractReadError = nil
                case .failure(let error):
                    // Do not map I/O or permission errors to nil; that would erase contract text already displayed.
                    contractReadError = String(describing: error)
                }
                contractLoaded = true
            }
        }
    }

    /// Repository URL. The release page gives identity and destination only; a copied blurb would go stale.
    static let repoURL = URL(string: "https://github.com/slamfinger/SimiGo")!

    /// Page three: version. The version string is read from the bundle (see versionFooter), not hard-coded;
    /// changelog and license are not embedded but linked to the repository — text copied into the app lags behind the repository.
    @ViewBuilder
    private var versionSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            apiAddressBox
            sectionBox("日志") {
                Toggle("诊断日志（协议、digest 管线、提示形状、工具治理）",
                       isOn: $traceDiagnostics)
                    .toggleStyle(.switch)
            }
            // The build footer and the release notes are reference material: the
            // addresses and the switch a reader comes here to use come first.
            SettingsVersionSection()
                // The boxes above carry their own inset; this block is bare
                // text, so add the same inset or it hangs to the left.
                .padding(.horizontal)
        }
    }

    /// Both addresses are always shown, whatever mode the node is in now: the
    /// reader is copying a URL for another tool, so what matters is where that
    /// tool runs, not where this window was last switched.
    private var apiAddressBox: some View {
        sectionBox("API 地址") {
            VStack(alignment: .leading, spacing: 8) {
                apiAddressRow("本机", value: AppConfig.localAPIAddress)
                apiAddressRow("局域网", value: AppConfig.lanAPIAddress)
            }
        }
    }

    private func apiAddressRow(_ label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button("复制") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            .buttonStyle(.borderless)
        }
    }

    /// Gaps fit on one line: sessions to ledger, rounds to time, summaries, keywords; start/stop on the right.
    /// Start appears only while gaps remain; stop appears only while running — when backfill finishes both
    /// disappear, so no one has to watch which step to click.
    private var gapLine: some View {
        SettingsGapLine(
            gaps: gaps, busy: informationSpaceBusy,
            onStart: { runRepair() }, onStop: { repairStop.cancel() })
    }

    /// Count gaps. Four COUNTs, no object bytes touched — fast enough to recount after every backfill.
    private func refreshGapCounts() {
        Task.detached(priority: .utility) {
            var counts: ESISDatabase.TurnGapCounts?
            var retry: ESISDatabase.SpaceAssignmentRetryStatus?
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                counts = try db.turnGapCounts()
                retry = try db.spaceAssignmentRetryStatus()
            } catch {
                Service.log("[gaps] 数缺口失败：\(error)", level: .error)
            }
            let resolvedCounts = counts
            let resolvedRetry = retry
            await MainActor.run {
                if let resolvedCounts { gaps = resolvedCounts }
                spaceRetry = resolvedRetry
            }
        }
    }

    /// Attribution retry queue row: pending, abandoned, and the last failure reason.
    /// Status only, no buttons — replay is part of the Start finalization and of startup replay;
    /// both run automatically, so there is no second action to click.
    private var spaceRetryLine: some View {
        SettingsSpaceRetryLine(spaceRetry: spaceRetry, gaps: gaps)
    }

    /// Backfill runs to completion in four steps plus a finalization, with no next-step clicks:
    ///
    /// 1 ledger (backfill) → 2 time → 3 summary → 4 keywords → finalization: room attribution.
    /// Each step feeds the next (no ledger means no rounds, no summary means no keywords, no keywords means no rooms).
    /// Local model and DB run the steps in order; humans only start and stop.
    ///
    /// Rooms go last rather than counting as a fifth step: they consume no gap (they recompute), and they also
    /// run separately when collection completes — new rounds must be routed on arrival.
    private func runRepair() {
        guard !informationSpaceBusy else { return }
        informationSpaceBusy = true
        // Clear any report still shown from the previous run: once this run starts, the panel shows only its progress.
        transientToken += 1
        informationSpaceStatus = ""
        repairStop.reset()
        let stop = repairStop
        let exportDir = SourceTimeExport.directory
        digestProgress = "1/4：补轮账"

        Task.detached(priority: .utility) {
            var lines: [String] = []
            func act(_ body: (ESISDatabase) throws -> String) {
                do {
                    let db = try ESISDatabase(
                        url: ManagedPaths.databaseURL, createIfNeeded: true)
                    defer { db.close() }
                    try db.runMigrations()
                    lines.append(try body(db))
                } catch {
                    lines.append("中断：\(error)")
                }
            }

            // 1 ledger. If stop is pressed right after start, no further database work begins.
            if !stop.isCancelled {
                act { db in
                    let r = try db.backfillImportedTurnLedger()
                    return "轮账：导入 \(r.importedTurnsTotal) 轮（本次补 \(r.turnsInserted)，"
                        + "保留 \(r.sessionsKept) 个会话原轮号）"
                }
            }

            // 2 time
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "2/4：补时间" }
                act { db in
                    let r = try db.backfillSourceTimes(
                        deepseekJSON: exportDir.flatMap(SourceTimeExport.deepseekFile),
                        aistudioDirectories: exportDir.map(SourceTimeExport.subdirectories) ?? [])
                    var text = "时间：命中 \(r.updated) 轮，缺 \(r.missing) 轮"
                    if r.missing > 0 {
                        let detail = r.missByPrefix
                            .sorted { $0.value > $1.value }
                            .map { "\($0.key) 缺 \($0.value)" }
                            .joined(separator: "、")
                        text += "（\(detail)）"
                        if exportDir == nil {
                            text += "；AI Studio／深寻要给一次导出目录"
                        }
                    }
                    return text
                }
            }

            // 3 summary
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "3/4：补摘要" }
                let result = await TurnDigestScheduler.fillMissing(
                    stop: stop
                ) { done, total in
                    Task { @MainActor in digestProgress = "补摘要 \(done)/\(total)" }
                }
                lines.append(receiptLine(title: "摘要", result: result))
            }

            // 4 keywords
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "4/4：补关键词" }
                let result = await TurnDigestScheduler.repairKeywords(
                    stop: stop
                ) { done, total in
                    Task { @MainActor in digestProgress = "补关键词 \(done)/\(total)" }
                }
                lines.append(receiptLine(title: "关键词", result: result))
            }

            // Finalization: room attribution. Routing is accurate only after keywords are backfilled.
            // Replay is folded in — enqueue first, then re-arm abandoned rounds — so one Start
            // press covers it; there is no separate replay button.
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "收尾：补房间" }
                act { db in
                    let added = try db.enqueueDigestsWithoutRoom()
                    let armed = try db.resetSpaceAssignmentRetries()
                    let retry = try db.retryPendingSpaceAssignments()
                    let r = try db.assignTurnSpaces()
                    return "房间：\(r.rowsWritten) 行归属（关键词命中 \(r.keywordHits) 轮），"
                        + "重放 补入队 \(added)／重新武装 \(armed)／试 \(retry.retried) 成 \(retry.succeeded)"
                }
                await MainActor.run { refreshRooms() }
            }
            await finish(lines, stop: stop.isCancelled)
        }
    }

    /// Backfill receipt line: counts, then failure detail — every failed round is named
    /// (malformed / HTTP / DB write); yielding and stopping are not failures and are
    /// reported separately. Detail caps at 8; the full set stays in the gap ledger.
    nonisolated private func receiptLine(title: String, result: DigestRepairReceipt) -> String {
        var text = "\(title)：成 \(result.done) 轮，败 \(result.failed) 轮"
        if result.yielded > 0 { text += "，让位 \(result.yielded) 次" }
        if let stoppedAt = result.stoppedAt { text += "，停止于 \(stoppedAt)" }
        var lines = [text]
        for failure in result.failures.prefix(8) {
            lines.append("　· \(failure.key)：\(failure.reason)")
        }
        if result.failures.count > 8 {
            lines.append("　· …另有 \(result.failures.count - 8) 条失败明细")
        }
        return lines.joined(separator: "\n")
    }

    /// Exit of one backfill; stopping and completing share it and differ only in the
    /// opening line. The exit recounts gaps: backfilled is process, remaining judgment.
    ///
    /// These two lines report what just happened, not current state — current state is
    /// the gap, room and service lines. So they retract themselves: progress after 3
    /// seconds, report after 10 for a glance; otherwise they hang until window reopen.
    @MainActor
    private func finish(_ lines: [String], stop: Bool) {
        informationSpaceStatus = (stop ? "已停止。这一段留下的是：\n" : "补录完成：\n")
            + (lines.isEmpty ? "没有可补的" : lines.joined(separator: "\n"))
        digestProgress = stop ? "已停止" : "补录完成"
        informationSpaceBusy = false
        refreshRooms()
        refreshGapCounts()
        transientToken += 1
        let token = transientToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard transientToken == token, !informationSpaceBusy else { return }
            digestProgress = ""
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard transientToken == token, !informationSpaceBusy else { return }
            informationSpaceStatus = ""
        }
    }

    private func loadCloudAPISettings() {
        if let profile = AppConfig.cloudAPIProfiles.first {
            beginEditing(profile)
        } else {
            resetCloudAPIForm()
        }
    }

    private func beginEditing(_ profile: CloudAPIProfile) {
        cloudAPIEditingID = profile.id
        cloudAPIProfileID = profile.id
        cloudAPIName = profile.name
        cloudAPIBaseURL = profile.baseURL
        cloudAPIModel = profile.model
        cloudAPIWire = profile.wire
        cloudAPIKey = ""
        cloudAPICredentialSaved = (try? CloudAPIKeychainStore.shared.read(
            credentialID: profile.credentialID)) != nil
    }

    /// Reset the form to a new declaration; ID is fixed now and Key is stored under it.
    private func resetCloudAPIForm() {
        cloudAPIEditingID = nil
        cloudAPIProfileID = UUID().uuidString.lowercased()
        cloudAPIName = "Cloud API"
        cloudAPIBaseURL = "https://api.openai.com/v1"
        cloudAPIModel = ""
        cloudAPIWire = .chat
        cloudAPIKey = ""
        cloudAPICredentialSaved = false
        cloudAPIStatus = ""
    }

    @discardableResult
    private func saveCloudAPISettings() -> Bool {
        let profile = CloudAPIProfile(
            id: cloudAPIProfileID,
            name: cloudAPIName.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: cloudAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: cloudAPIModel.trimmingCharacters(in: .whitespacesAndNewlines),
            wire: cloudAPIWire)
        do {
            try profile.validate()
            let newKey = cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newKey.isEmpty {
                try CloudAPIKeychainStore.shared.save(
                    newKey, credentialID: profile.credentialID)
                cloudAPIKey = ""
            }
            guard try CloudAPIKeychainStore.shared.read(
                credentialID: profile.credentialID) != nil
            else {
                cloudAPIStatus = "请先填写 API Key，再保存配置。"
                cloudAPICredentialSaved = false
                return false
            }
            var list = AppConfig.cloudAPIProfiles
            if let index = list.firstIndex(where: { $0.id == profile.id }) {
                list[index] = profile
            } else {
                list.append(profile)
            }
            AppConfig.cloudAPIProfiles = list
            svc.reloadCloudProfiles()
            cloudAPIEditingID = profile.id
            cloudAPICredentialSaved = true
            cloudAPIStatus = svc.isRunning
                ? "已保存；SimiGo 正在用这把 Key 探测供应商模型，探测结果会出现在模型列表里。"
                : "已保存；启动 SimiGo 服务后 SimiGo 会用这把 Key 探测供应商模型。"
            return true
        } catch {
            cloudAPIStatus = "配置保存失败：\(error.localizedDescription)"
            return false
        }
    }

    /// List row second line: the models actually selectable — the probed list (one Key
    /// may front a whole vendor catalog), or one manual fallback when probing is off.
    private func cloudAPIDiscoveredLine(for profile: CloudAPIProfile) -> String {
        let models = svc.cloudAPIDiscoveredModels[profile.id] ?? []
        let list: String
        if models.isEmpty {
            list = profile.model.isEmpty ? "尚未探测到模型" : "兜底 \(profile.model)"
        } else {
            list = models.joined(separator: "、")
        }
        return "\(list) · \(profile.baseURL)"
    }

    /// Delete a declaration: route, settings, Keychain Key go together; empty list
    /// returns to a blank form, never leaving an old config that looks still there.
    private func deleteCloudAPIProfile(_ profile: CloudAPIProfile) {
        var list = AppConfig.cloudAPIProfiles
        list.removeAll { $0.id == profile.id }
        AppConfig.cloudAPIProfiles = list
        try? CloudAPIKeychainStore.shared.delete(credentialID: profile.id)
        svc.reloadCloudProfiles()
        if cloudAPIEditingID == profile.id {
            if let next = list.first {
                beginEditing(next)
            } else {
                resetCloudAPIForm()
            }
        }
        cloudAPIStatus = "已删除 \(profile.name)（含它的 Keychain 凭据）。"
    }

    private func deleteCloudAPIKey() {
        do {
            try CloudAPIKeychainStore.shared.delete(
                credentialID: cloudAPIProfileID)
            svc.reloadCloudProfiles()
            cloudAPIKey = ""
            cloudAPICredentialSaved = false
            cloudAPIStatus = "Key 已从 macOS Keychain 删除；这条声明的云端路由已下线。"
        } catch {
            cloudAPIStatus = "删除 Key 失败：\(error.localizedDescription)"
        }
    }

    /// Models: one list holds both (cloud is a model name, local is org/name), plus
    /// an alias `local` pointing at the local model serving right now.
    ///
    /// The id selected here only decides whose parameters the editor edits: no load, no
    /// start. Which model starts belongs to the top-level list (menu Start / Switch) —
    /// one start is a 10+ GB cold prefill; nobody should pay it just to browse params.
    private var modelCatalogSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("打开文件夹…") {
                    pickModelRoot()
                }
                Button("重新扫描") {
                    svc.rescanModelRoots()
                }
                Spacer()
                if let loaded = svc.modelChoices.first(where: { $0.state == "loaded" && !$0.engine.isEmpty }) {
                    Text("运行中：\(loaded.id)")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            if !svc.modelRoots.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(svc.modelRoots.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Button("移除") {
                        svc.modelRoots.forEach { svc.removeLocalModelRoot($0) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }

            Picker("模型", selection: $svc.selectedModelChoiceID) {
                Text(svc.selectableModelChoices.isEmpty ? "（未发现模型）" : "（未选择）")
                    .tag("")
                ForEach(svc.selectableModelChoices) { choice in
                    Text(modelChoiceLabel(choice)).tag(choice.id)
                }
            }
            .onChange(of: svc.selectedModelChoiceID) { _, id in
                loadDraftConfig(id)
            }

            if showEngineParams, let engine = selectedLocalEngine {
                engineParams(for: engine)
            }
        }
        .task {
            await svc.refreshModelChoices()
        }
    }

    /// Engine of the selection; cloud or alias returns nil (no engine parameters).
    private var selectedLocalEngine: String? {
        guard let choice = svc.modelChoices.first(where: { $0.id == svc.selectedModelChoiceID }),
              !choice.engine.isEmpty
        else { return nil }
        return choice.engine
    }

    /// Parameter draft for the selection: this model's saved config, else the weight
    /// directory's recommended values. The serving engine is never touched.
    private func loadDraftConfig(_ id: String) {
        guard !id.isEmpty,
              let plan = ModelHubCatalog.plan(for: id)
        else {
            draftModelPath = ""
            showEngineParams = false
            return
        }
        draftModelPath = plan.path
        draftConfig = svc.editableModelConfig(forModelID: id) ?? ModelConfig()
        showEngineParams = true
    }

    /// Parameters appear only after selection and collapse on save: the engine follows
    /// the weights, so they need a human look only at the moment of switching to it.
    @ViewBuilder
    private func engineParams(for engine: String) -> some View {
        Divider().padding(.vertical, 2)
        if engine == "mlx" {
            HStack(spacing: 12) {
                paramRow("Temp", value: $draftConfig.temperature, range: 0...2, step: 0.1)
                paramRow("Top-P", value: $draftConfig.topP, range: 0...1, step: 0.05)
                intRow("Top-K", value: $draftConfig.topK, width: 50)
            }
            HStack(spacing: 12) {
                paramRow("Min-P", value: $draftConfig.minP, range: 0...0.3, step: 0.01)
                intRow("Max Tokens", value: $draftConfig.maxTokens, width: 60)
            }
            HStack(spacing: 12) {
                paramRow("Presence", value: $draftConfig.presencePenalty, range: 0...2, step: 0.1)
                paramRow("Repeat", value: $draftConfig.repeatPenalty, range: 0.8...2, step: 0.05)
            }
            HStack(spacing: 16) {
                Toggle("禁用思考", isOn: $draftConfig.disableThinking)
                Toggle("Trust Remote", isOn: $draftConfig.trustRemoteCode)
            }
            HStack(spacing: 12) {
                intRow("Speculative 草稿数", value: $draftConfig.specDraftNMax, width: 60)
            }
        } else {
            HStack(spacing: 12) {
                intRow("GPU Layers", value: $draftConfig.gpuLayers, width: 60)
                intRow("Context", value: $draftConfig.ctxSize, width: 60)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
                Toggle("Jinja", isOn: $draftConfig.jinja)
                Toggle("FlashAttn", isOn: $draftConfig.flashAttention)
                Toggle("MTP", isOn: $draftConfig.useMTP)
            }
        }
        HStack(spacing: 8) {
            Button("保存参数") {
                if !draftModelPath.isEmpty {
                    svc.saveModelConfig(draftConfig, forModelID: svc.selectedModelChoiceID)
                }
                showEngineParams = false
            }
            .buttonStyle(.borderedProminent)
            Button("收起") {
                showEngineParams = false
            }
            .buttonStyle(.borderless)
            Spacer()
        }
    }

    private func modelChoiceLabel(_ choice: ModelCatalogChoice) -> String {
        var parts: [String] = [choice.id]
        if !choice.engine.isEmpty { parts.append(choice.engine) }
        if choice.state == "loaded" {
            parts.append("运行中")
        } else if choice.state == "loading" {
            parts.append("装载中")
        }
        return parts.joined(separator: " · ")
    }

    private func pickModelRoot() {
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "加入扫描"
        panel.message = "选择存放模型权重的文件夹（可多选）"

        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls {
                svc.addLocalModelRoot(url.path)
            }
        }
    }

    // MARK: - Command Actions
    private func executeCommand() {
        let command = envMgr.commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        Task {
            await envMgr.executeCommand(command)
        }
    }

    private func copyCommandLog() {
        let text = envMgr.commandLog
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Minimal reusable components
    @ViewBuilder
    private func sectionBox<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            content()
        }
        .padding(.horizontal)
        Divider()
    }

    private func paramRow(_ label: String, value: Binding<Float>, range: ClosedRange<Float>, step: Float) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .frame(width: 80, alignment: .leading)
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 50)
            Stepper("", value: value, in: range, step: step)
                .labelsHidden()
        }
    }

    private func intRow(_ label: String, value: Binding<Int>, width: CGFloat) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .frame(width: 80, alignment: .leading)
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
        }
    }

    @ViewBuilder
    private func logPanel(title: String, isBusy: Bool, buttonTitle: String, progress: Double, log: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(isBusy ? .orange : .secondary)
                Spacer()
                Button(buttonTitle, action: action)
                    .disabled(isBusy)
                    .buttonStyle(.borderedProminent)
            }

            if isBusy || !log.isEmpty {
                logView(progress: progress, log: log)
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func logView(progress: Double, log: String) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(log)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(6)
            }

            if progress > 0 && progress < 1 {
                ProgressView(value: progress)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 4)
            }
        }
        .frame(height: 140)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.gray.opacity(0.3))
        )
    }

    @ViewBuilder
    private func commandLogView(log: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(log.isEmpty ? "等待命令输出..." : log)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(log.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
                    .id("COMMAND_LOG_BOTTOM")
            }
            .onChange(of: log) { _, _ in
                proxy.scrollTo("COMMAND_LOG_BOTTOM", anchor: .bottom)
            }
        }
        .frame(minHeight: 180, maxHeight: 300)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.gray.opacity(0.3))
        )
    }
}
