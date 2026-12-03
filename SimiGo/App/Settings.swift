import SwiftUI
import AppKit
import Combine
import SimiGoRuntimeContract

struct Settings: View {
    @State private var envMessage = ""
    @State private var cloudAPIProfileID = UUID().uuidString.lowercased()
    /// 表单正在编辑哪一条已保存的声明（nil = 正在填一条新的）。
    @State private var cloudAPIEditingID: String?
    @State private var cloudAPIName = "Cloud API"
    @State private var cloudAPIBaseURL = "https://api.openai.com/v1"
    @State private var cloudAPIModel = ""
    /// 引擎参数只在「刚选完本地模型」时展开，保存后收起（owner 2026-12-03）。
    @State private var showEngineParams = false
    /// 面板里选模型只改这份草稿：看参数、改参数、存参数，都不装载。
    /// 装载只由一级列表（菜单「启动 / 切换」）那一下决定。
    @State private var draftConfig = ModelConfig()
    @State private var draftModelPath = ""
    @State private var cloudAPIKey = ""
    @State private var cloudAPIStatus = ""
    @State private var cloudAPICredentialSaved = false
    @EnvironmentObject var svc: Service
    @StateObject private var envMgr = EnvManager.shared
    @State private var collectionReport = ""
    @State private var collectionBusy = false
    /// 采集回执的收尾凭据：每写一次换号重计时，旧的定时器就不再清屏。
    @State private var collectionToken = 0
    @State private var workRoots: [EnvManager.WorkRootEntry] = []
    @State private var workRootPendingRemoval: EnvManager.WorkRootEntry?
    @State private var informationSpaceStatus = ""
    @State private var informationSpaceBusy = false
    @State private var digestProgress = ""
    /// 一次性文本的收尾凭据。每开一轮加一，旧定时器看见号变了就不再清屏，
    /// 否则上一轮 10 秒到点会把这一轮的进度擦掉。
    @State private var transientToken = 0
    /// 缺口：轮账 / 时间 / 摘要 / 关键词各缺多少。界面拿它当入口。
    @State private var gaps: ESISDatabase.TurnGapCounts?
    /// IS 消费契约：全局 owner 规则存于 contract@owner。只读——正文只有一个来源，
    /// 设置页能改的只有下面那格「自定义追加」。
    @State private var contractNote: ESISDatabase.ProjectNote?
    @State private var contractLoaded = false
    /// 读失败与「确实不存在」分开；失败时保留上一次成功读取的正文。
    @State private var contractReadError: String?
    @AppStorage(AppKey.isContractAddendum.rawValue) private var contractAddendum = ""
    @AppStorage(AppKey.traceDiagnostics.rawValue)
    private var traceDiagnostics = RuntimeTraceLogger.diagnosticsDefault
    /// 归属恢复状态：待办队列、已放弃记录与房间缺口共同决定恢复入口。
    @State private var spaceRetry: ESISDatabase.SpaceAssignmentRetryStatus?
    /// 缺口那一行默认不露脸：点过「状态刷新」才出现，出现后右边才长出开始/停止。
    @State private var gapsRevealed = false
    /// 长任务（补摘要）的停止开关。人已经证明会直接杀进程，那就给一个按钮。
    /// 状态与轮询都在 `TurnDigestScheduler.DigestStop` 里（锁保护，且能打断
    /// 正在跑的生成），界面只负责按一下。
    @State private var repairStop = TurnDigestScheduler.DigestStop()
    /// 库内房间。目录房间在上面的工作目录行里已经露过脸，这里只列没有目录的
    /// 内部房间（SimiGo / 信息空间 / 本地推理 / 其他），并把每个目录挂在哪个
    /// 房间记在 `rootRoomTitles` 里贴回目录行。
    @State private var rooms: [RoomSummary] = []
    @State private var rootRoomTitles: [String: String] = [:]
    @State private var roomMessage = ""
    @State private var newRoomTitle = ""
    @State private var showingNewRoom = false
    /// 多选合并用的勾选集合；房间只是名字，勾几个就并几个。
    @State private var selectedRooms: Set<String> = []
    /// 删名字：有接管房间 → `pendingDeletion`；库里只剩它一个 → `roomWithoutHome`。
    @State private var pendingDeletion: DeletionRequest?
    @State private var roomWithoutHome: RoomSummary?
    /// 合并前先确认「保留哪个名字」，确认框里把它写出来。
    @State private var pendingMergeTitle: String?
    @State private var pendingMergeID: String?
    /// 改名保留（删名时没有房间可接管的那条退路）。
    @State private var renameTarget: RoomSummary?
    /// 建新房间是为了接管某个要被删掉的名字。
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

    /// 版本脚注从 bundle 实读（CFBundleShortVersionString + CFBundleVersion），
    /// 随发版自动更新——硬编码 "SimiGo v1.3" 曾滞留四个大版本（2026-09-30）。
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
        // 目录增删会改「哪个房间挂着谁」，状态与房间账一起跟上。
        refreshRooms()
    }

    /// 读房间账。只读，和「刷新状态」同一轮动作的两半：一个报载体，一个报归属。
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
            await MainActor.run {
                rooms = rows
                rootRoomTitles = titles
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

    /// 点「删除」先问库里：谁接管这个名称的归属。没有接管者就别删——
    /// 名称是标签，标签没了归属不能悬空，所以退路是新建或改名保留。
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
            await MainActor.run {
                if let failure {
                    roomMessage = failure
                } else if let target {
                    pendingDeletion = DeletionRequest(room: room, target: target)
                } else {
                    roomWithoutHome = room
                }
            }
        }
    }

    /// 真正的删名：归属整体搬给接管房间，然后只删掉这个名字那一行。
    private func handOver(_ request: DeletionRequest) {
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                let report = try db.mergeSpace(
                    source: request.room.id, into: request.target.id)
                message = "已删名字「\(request.room.title)」，归属交给「\(request.target.title)」："
                    + "目录 \(report.movedRoots) · 轮次 \(report.movedTurns)"
                    + " · 会话 \(report.movedSessions)"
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

    /// 多选合并。保留哪个名字不让人再选一次：选成员最多的那个（并列取列表里
    /// 靠前的），确认框把结果写出来。合并搬的是归属行（目录/轮次/会话），
    /// 轮次和对象本身不动。
    private func mergeSelectedRooms() {
        let chosen = rooms.filter { selectedRooms.contains($0.id) }
        guard chosen.count >= 2 else { return }
        let kept = chosen.max { lhs, rhs in
            lhs.turns + lhs.roots < rhs.turns + rhs.roots
        } ?? chosen[0]
        pendingMergeTitle = kept.title
        pendingMergeID = kept.id
    }

    private func commitMerge(keeping title: String) {
        let sources = rooms.filter {
            selectedRooms.contains($0.id) && $0.id != pendingMergeID
        }
        let targetID = pendingMergeID
        pendingMergeTitle = nil
        pendingMergeID = nil
        guard let targetID, !sources.isEmpty else { return }
        let targetTitle = title
        Task.detached(priority: .utility) {
            var moved = 0
            var failure: String?
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                for source in sources {
                    let report = try db.mergeSpace(source: source.id, into: targetID)
                    moved += report.movedTurns + report.movedRoots + report.movedSessions
                }
            } catch {
                failure = "\(error)"
            }
            await MainActor.run {
                roomMessage = failure.map { "合并失败：\($0)" }
                    ?? "已合并 \(sources.count) 个名字到「\(targetTitle)」，搬运 \(moved) 项归属"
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

    /// 信息采集＝「选哪个目录就是哪个目录」，一个按钮管两件事：
    ///   1 把目录里的会话递归扫一遍，按结构识别格式（Markdown 会话导出 / Codex 日志 /
    ///     ChatGPT 导出 / AI Studio / DeepSeek / flat 导出）搬进 Information Space；
    ///   2 把同一个目录记成时间回填的来源（AI Studio 会话文件 / 深寻 conversations.json）。
    /// 两件事本来就吃同一份数据，分开选目录只会让人选两次、还可能选成两个。
    /// 一次性导入、可重复触发（幂等），不是监听器。取消面板不改动任何状态。
    ///
    /// 回执自己收（成功 10 秒、失败留着）：它说的是「刚才发生了什么」，
    /// 不是当前状态——当前状态是缺口、房间那几行。写一次就换号重计时，
    /// 因为房间判定那行是后追加的，不能被前一段的定时器提前擦掉。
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
                    // 采集只把素材搬进来。新轮次必须当场进房间——不归属的轮次
                    // 等于人进来了没人认识，下一次检索找不到它。这条不等按钮。
                    refreshRooms()
                    refreshGapCounts()
                    assignRoomsAfterCollection()
                case .failure(let error):
                    showCollection("采集失败：\(error)", keep: true)
                }
            }
        }
    }

    /// 采集完就归房间。跟「补录」收尾那一步同一套判据，只是不等人按。
    /// 结果追加在采集回执下面，免得人以为采集完就完事了。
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

    /// 与首启向导同一张 `roots` 表：这里的 +/− 增减的就是安装时设定的
    /// 外部工作目录，磁盘文件一律不动。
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

    /// 库内房间：目录房间已经由上面的工作目录行代表，这里只列没有目录的房间。
    /// 房间只是名字：列表只显示名称，多选后合并，或删掉一个名字把归属交给别处。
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
            Button("合并", role: .destructive) { commitMerge(keeping: kept) }
            Button("取消", role: .cancel) { pendingMergeTitle = nil }
        } message: { kept in
            Text("这些房间的归属都挂到名字「\(kept)」下面，其余名字消失；"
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

    /// 三页：本地模型那套 / 数据库里那些东西 / 版本。原来挤在一页里，前半页说库、
    /// 后半页说模型，翻起来像两件事被钉在同一张纸上。
    private enum Tab { case settings, informationSpace, version }
    @State private var tab: Tab = .settings

    var body: some View {
        VStack(spacing: 0) {
            // 标签做成顶上一排：窗口 420 宽、不可缩放，侧边栏塞不下也不好看。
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

    /// 第一页：本地模型那一套——后端、参数、命令行、保存/重启/重置。
    @ViewBuilder
    private var settingsSection: some View {
        // 云端上游与本地模型是同一件事的两半：都只是「/v1/models 里的一个
        // id」。所以一个框，两段。标题下不再堆说明。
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

        // MARK: - 统一命令控制台
        sectionBox("统一命令控制台") {
            VStack(alignment: .leading, spacing: 12) {
                TextField("输入命令，例如 hf download ... / llama-server ...", text: $envMgr.commandInput, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    // 下载期间禁用：防中途改命令；同时释放字段焦点——
                    // 否则聚焦的 NSTextField 字段编辑器会吞掉完成后
                    // 的程序化复位（commandInput 复位代码在 EnvManager，
                    // 绑定值变了但焦点框视觉不变）。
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
                            // 显式升级：先切到 llama.cpp 再按锁定版本重建，
                            // 已安装的构建不构成跳过理由。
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

        // MARK: - 诊断日志
        // 一行开关，不给说明段（owner 2026-12-03：设置里别堆说明）。
        // 拨完立刻生效：RuntimeTraceLogger 每行现读，不缓存。
        sectionBox("日志") {
            Toggle("诊断日志（协议、digest 管线、提示形状、工具治理）",
                   isOn: $traceDiagnostics)
                .toggleStyle(.switch)
        }

        // MARK: - 操作
        HStack(spacing: 12) {
            Button("保存默认") {
                svc.saveCurrentConfigAsModelDefault()
            }

            Button("重启服务") {
                svc.saveCurrentConfigAsModelDefault()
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

    /// 第二页：数据库里那些东西——外部工作目录、缺口与补录、库内房间、采集回执。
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
                // 两个入口两种活，别混：
                //   信息采集 = 入口，人指定一个目录，把里面的会话**搬进来**，
                //     同时把这个目录记成时间回填的源（同一份数据，不选两次）；
                //   状态刷新 = 收口，只数缺口；数完才露缺口那一行，缺的人
                //     才按得动「开始」——这就是「看到缺，点一下补」。
                // 没有对应动作的数字不放这里（对象数、未寻址、损坏数去问代理）。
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
                // 缺口在按钮下面出现，右边接着长开始/停止——顺序是
                // 先看见缺多少，再决定动不动手；补完自己收回去。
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

    /// 契约那一格：正文只读（唯一来源是库里 kind=contract 的 note），下面一格
    /// 是给人补的「自定义追加」。追加跟着契约一起交付（MCP 读契约时附在末尾），
    /// 但不写回 note——正文一旦可编辑，就不再是同一份约定了。默认部分不可调整，
    /// 这也是它只显示不开放编辑的原因。
    @ViewBuilder
    private var contractBox: some View {
        sectionBox("IS 消费契约") {
            VStack(alignment: .leading, spacing: 8) {
                // 正文已经由 SimiGo 自己合成并随 MCP 握手交付，面板不再复述
                // 一遍全文——这里只报「有没有、哪一版」，外加人能追加的一段。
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

    /// 记于：note 里存的是重建用的位精确时间串，这里换算成人看的那一个。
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
                // contract 是全局 Agent 规则；v49 后唯一正本是 contract@owner。
                // 读取面不得创建空库，否则路径/权限故障会伪装成「契约不存在」。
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
                    // 不把 I/O/权限错误转成 nil，避免抹掉已显示的契约正文。
                    contractReadError = String(describing: error)
                }
                contractLoaded = true
            }
        }
    }

    /// 仓库地址。发版页只给身份与去处，不抄一份会过期的说明。
    static let repoURL = URL(string: "https://github.com/slamfinger/SimiGo")!

    /// 第三页：版本。版本号从 bundle 实读（见 versionFooter），不写死；
    /// 变更记录与许可不内嵌，链到仓库——抄进应用里的说明一定会落后于仓库。
    @ViewBuilder
    private var versionSection: some View {
        SettingsVersionSection()
    }

    /// 缺口就一行：轮账几个会话、时间几轮、摘要几轮、关键词几轮；右边是开始/停止。
    /// 开始只在「还有缺口」时露面，停止只在「正跑着」时露面——补完了两个一起消失，
    /// 不用人盯着看哪一步该点了。
    private var gapLine: some View {
        SettingsGapLine(
            gaps: gaps, busy: informationSpaceBusy,
            onStart: { runRepair() }, onStop: { repairStop.cancel() })
    }

    /// 数缺口。四个 COUNT，不碰对象字节——快，所以能在每次补录后重数。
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
            await MainActor.run {
                if let counts { gaps = counts }
                spaceRetry = retry
            }
        }
    }

    /// 归属重试队列那一行（#187 审核 2026-11-13）：待办、已放弃、最近一次为什么
    /// 失败。只报状态，不给按钮——重放已经并进「开始」的收尾（也并进启动重放），
    /// 两处都是自动发生的，人不需要知道有两件事该点。
    private var spaceRetryLine: some View {
        SettingsSpaceRetryLine(spaceRetry: spaceRetry, gaps: gaps)
    }

    /// 补录一次跑完，四步加一个收尾，不让人点下一步：
    ///
    /// 1 轮账（补采）→ 2 时间 → 3 摘要 → 4 关键词 → 收尾：房间归属。
    /// 前三步是后一步的输入（没账就没轮、没摘要就没词、没词就没房间）。
    /// 全部由本机大模型与本地库按序跑完；人只做两件事：开始、停止。
    ///
    /// 房间放最后而不是算第五步：它不吃缺口（是重算），而且采集完成时也要
    /// 单独跑一次——新进来的轮次必须当场认识路。
    private func runRepair() {
        guard !informationSpaceBusy else { return }
        informationSpaceBusy = true
        // 上一轮的报告还挂着就先收掉：这一轮从哪开始，面板上就该只有这一轮的进度。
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

            // 1 轮账。若任务启动后立刻按停止，不再开启数据库工作。
            if !stop.isCancelled {
                act { db in
                    let r = try db.backfillImportedTurnLedger()
                    return "轮账：导入 \(r.importedTurnsTotal) 轮（本次补 \(r.turnsInserted)，"
                        + "保留 \(r.sessionsKept) 个会话原轮号）"
                }
            }

            // 2 时间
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

            // 3 摘要
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "3/4：补摘要" }
                let result = await TurnDigestScheduler.fillMissing(
                    stop: stop
                ) { done, total in
                    Task { @MainActor in digestProgress = "补摘要 \(done)/\(total)" }
                }
                lines.append(receiptLine(title: "摘要", result: result))
            }

            // 4 关键词
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "4/4：补关键词" }
                let result = await TurnDigestScheduler.repairKeywords(
                    stop: stop
                ) { done, total in
                    Task { @MainActor in digestProgress = "补关键词 \(done)/\(total)" }
                }
                lines.append(receiptLine(title: "关键词", result: result))
            }

            // 收尾：房间归属。词补完了才判得准。原来这里之外还有一个「重放」
            // 按钮，做的是同一件事的另一半（先补入队、再重新武装放弃的轮）——
            // 并进来，人只按一个「开始」。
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

    /// 补录回执的一行（#189）：成败数字之后跟失败明细——每轮失败都有名字
    /// （格式不合 / HTTP / 写库），让位与停止不是失败、单独说。明细截前 8 条，
    /// 全量留在缺口账上，回执是给人看的，不是给人翻的。
    private func receiptLine(title: String, result: DigestRepairReceipt) -> String {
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

    /// 一次补录的出口。停止与走完共用：留下的账一样，差别只在开头那句。
    /// 出口处重数缺口——补了多少是过程，还剩多少才是判断。
    ///
    /// 这两行说的是「刚才发生了什么」，不是当前状态——当前状态是缺口、房间、
    /// 服务那几行。所以它们自己会收：进度行 3 秒，报告留 10 秒给人看一眼。
    /// 不自动收的话，它就一直挂到关窗重开。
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
        cloudAPIKey = ""
        cloudAPICredentialSaved = (try? CloudAPIKeychainStore.shared.read(
            credentialID: profile.credentialID)) != nil
    }

    /// 表单清空成一条新声明。ID 现在就定下来，Key 也按它存。
    private func resetCloudAPIForm() {
        cloudAPIEditingID = nil
        cloudAPIProfileID = UUID().uuidString.lowercased()
        cloudAPIName = "Cloud API"
        cloudAPIBaseURL = "https://api.openai.com/v1"
        cloudAPIModel = ""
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
            model: cloudAPIModel.trimmingCharacters(in: .whitespacesAndNewlines))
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

    /// 列表行第二行：这条声明实际可选的模型——探测到的清单（一条 Key 后面
    /// 可能是一整个供应商目录），或者探测不可用时的那一个手工兜底。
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

    /// 删一条声明：路由、设置、Keychain 里那把 Key 一起走。列表空了就回到
    /// 空白表单，不留下一个"看起来还在"的旧配置。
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

    /// 模型：一个列表装两边（云端是模型名，本地是 org/name），另有一条
    /// 代称 `local` 指向此刻在服务的本地模型。
    ///
    /// 这里选中的 id 只决定「参数区编辑谁」：不装载、不启动。点哪个启动哪个
    /// 是一级列表（菜单「启动 / 切换」）的事——启动一次是十几 GB 的冷
    /// prefill，不能让人翻看参数就付这笔账。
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

    /// 当前选中项的引擎；云端/代称返回 nil（没有引擎参数可调）。
    private var selectedLocalEngine: String? {
        guard let choice = svc.modelChoices.first(where: { $0.id == svc.selectedModelChoiceID }),
              !choice.engine.isEmpty
        else { return nil }
        return choice.engine
    }

    /// 选中项的参数草稿：读这个模型自己的已存配置，读不到就按权重目录的
    /// 推荐值。全程不碰正在服务的引擎。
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

    /// 参数只在刚选完模型时出现，保存后收起：引擎跟着权重走，参数也就只在
    /// 「换到它」这一刻需要人看一眼。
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

    // MARK: - 极简复用组件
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
