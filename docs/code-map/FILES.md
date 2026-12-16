# SimiGo 代码文件说明（FILES）

**性质**：产品源码文件的逐文件说明（每条一行「这是什么」）。只描述当前快照，不含过程记录或变更建议。

**快照**：`main` @ `e7324080`（2026-12-16 现树）。

**口径**：产品源码 217 个 Swift 文件 / 107,939 行（排除 `*Tests*`、`tools/` 与 4 个 `Package.swift`）；行数按 `wc -l` 实测。按模块分节。

**范围**：`SimiGo/` 与 `Packages/*/Sources`；`Packages/SimiGoCollection/Sources/QoderTurns/main.swift`、`Packages/SimiGoTrayEntry/Sources/SimiGoTrayEntry/main.swift` 各自成节。

## SimiGoRuntimeContract（37 文件 / 30,187 行）— ES/IS 语义核心（MLX-free，SQLite；libc 只经 `LibC.swift`）

- **AsyncLock.swift**（52）— 异步锁：FIFO 交接，允许跨 await 持有。
- **Bootstrap.swift**（205）— 启动预检：fail-closed 报告＋launchedAt 贯通。
- **ChatRoundText.swift**（31）— 会话轮文本小件。
- **ContinuityContract.swift**（165）— 续接契约类型。
- **DeclarativeResult.swift**（752）— 原生结果契约：SettlementAuthority 验证＋NativeSHA256（canImport fallback）。
- **DirectoryManifestExport.swift**（258）— 目录清单导出。
- **ESISDatabase.swift**（12,374）— ES/IS 主库：结算/准入/会话/依赖/摘要/更正/撤销＋迁移 v1-v69（三文件主件）。
- **ESISDatabaseTopicChain.swift**（875）— 主题链存储：topic_chains / genesis / alias / segment / event / delta / assignment 的 append-only 记录与读模型。
- **ESISIndexSearch.swift**（2,153）— 索引与检索扩展：root 扫描/单脊源读（indexOnlySourceData）/searchableFileText/carriedFileContent（D1 片一）。
- **ESISInfoSpace.swift**（4,071）— IS 记录写入扩展：project note/更正回执/撤回/依赖可见性（D1 片二）。
- **ESISTopics.swift**（330）— 主题语义持久化：待打标轮查询、打标前上下文、语义结果发布、有效主题定义读取。
- **EngineRecipe.swift**（241）— 引擎配方描述。
- **ExecStateContract.swift**（72）— 执行状态后端契约。
- **ISAdmission.swift**（259）— IS 准入（读端）：缺记录与空值才硬拒；freshness / payload 漂移以 `SettlementRiskNotice` 附着返回，不再走 Refusal（#529）。
- **ISContextLedger.swift**（314）— IS 上下文台账：冻结渲染块 LRU（仅进程内存）＋已结算摘要内存链（FIFO 64，喂推理不走 IS 读）。
- **InformationLoop.swift**（2,073）— 产品侧闭环：ES 定 demand → IS 对已结算索引与 chat store 解析 → 结算绑定 → 执行状态记账；检索按 digest 验证，不新增第二条校验路径。
- **LibC.swift**（311）— 唯一的平台 C 库门：`open` / `openat` / `close` / `read` / `pread` / `lseek` / `stat` / `lstat` / `fstat` / `realpath` / `dup` 包装＋errno 分类＋`FileStat` 时间戳的 Darwin/Glibc/Windows 分支。
- **ManagedContinuation.swift**（576）— 受管续接：pinAnchor 依赖闭包校验（TOCTOU 收口）＋sourceDependencies 声明。
- **ManagedPaths.swift**（128）— 受管路径（databaseURL 等）。
- **ManagedRefusal.swift**（301）— 失败记录：身份双前缀拒绝分类。
- **MechanicalDigest.swift**（701）— 工具腿的机械摘要（version 3）：工具名决定类别（leg 是操作不是文本），切段/选句/引用坐标渲染；未识别才 head/tail 并显式标注。
- **ModelDiscovery.swift**（206）— 模型目录发现（无缓存，逐次扫）。
- **ModelRouteID.swift**（46）— 模型 id 的路由判据（协议解析、设置面板、引擎选择、IS 归属同读一处）
- **ProjectNoteEpoch.swift**（73）— project_notes.recorded_at 的 epoch 归一（与 ESISDatabase.stamp 同口径）
- **RuntimeBackendContract.swift**（67）— 运行时后端契约。
- **SegmentationTables.swift**（45）— 查询分词读的打包词表（停用词 / 边界字符 / 轮主题 / 轮新近度）；缺表视为打包故障，退化为空表即失败。
- **SettleIDBinding.swift**（133）— 生产者身份绑定（model+tokenizer 内容摘要行）。
- **SettlementAuthority.swift**（98）— 结算权威（payload digest 验证）。
- **SettlementConsumption.swift**（483）— 零模型消费：单事务内重取来源、复用合同、输入摘要、幂等与消费 ES；payload 漂移与 freshness 记通知，不拒绝（R-42）。
- **SettlementRiskNotice.swift**（72）— 风险通知码（payload_digest_mismatch / invalidated / upstream_invalidated / upstream_missing）：只标注、不删不改结果，与结果一起返回。
- **SettlementSummaryPolicy.swift**（100）— 摘要策略。
- **SnapshotContract.swift**（920）— 快照契约：requireCovered 去重校验＋settled 对象契约。
- **TopicSemanticGenesis.swift**（161）— 主题范围的 append-only 澄清：身份在 topic_chains，按 genesis 段内容寻址。
- **TopicSemanticRouter.swift**（165）— 显式主题引用解析；未命中/多命中保持 ambiguous，不臆造相似度。
- **TopicSemanticWire.swift**（133）— 主题语义的模型线格式：prompt 组装＋严格 JSON 解析（malformed / unknown topic 拒绝）
- **TurnDigest.swift**（934）— 轮摘要：prompt/parse/sourceSHA256/staleSource 分类。
- **WindowsFileSystem.swift**（309）— Windows 上的 fd→HANDLE 映射与 POSIX 形状的文件调用（`LibC` 门的非 Apple 实现）。

## SimiGo2Experimental（17 文件 / 2,704 行）— MLX 载体（执行状态、分段引擎、内存前缀身份）

- **ChatTemplateGeneration.swift**（104）— 用 checkpoint 自带 chat 模板（tokenizer_config / chat_template.jinja）构造生成提示。
- **ContinuityCoordinator.swift**（271）— 续接协调器：E1 生命周期语义＋后端表示绑定。
- **ExecutionBindingRegistry.swift**（158）— 表示绑定登记：Gate A/B 契约的运行时类型（RepresentationRef＋绑定量具，零 MLX）。
- **ExecutionState.swift**（40）— 执行状态的工作负载标签（非 ES handle）。
- **LayerGroup.swift**（85）— 层分组模型。
- **O6OversizedState.swift**（162）— O6 超大模型执行状态后端：releaseRepresentation 即分段释放，逻辑记录存活。
- **OversizedSegmentedEngine.swift**（825）— 面向应用的分段引擎：超大上下文推理（常驻/MLX 缓存双 <16 GiB 预算）。
- **OversizedTokenLedger.swift**（100）— token 台账：逐条核对后端绑定记录与位置序，不存副本。
- **PhysicalUseRegistry.swift**（54）— 在飞物理操作计数＋计数归零时执行延迟删除。
- **PrefixIdentity.swift**（57）— 内存前缀身份：模型/KV 布局命名空间＋token 链哈希与内容摘要（不落盘）。
- **ResidencyController.swift**（228）— 驻留控制器：只依赖 Runtime Contract，经 ResidencyMaterializer 边界，不含 MLX。
- **ResidencyPlanner.swift**（51）— 驻留规划（纯函数层，不加载张量、不触 MLX）。
- **ResidencyStateMachine.swift**（157）— 驻留契约的纯状态/事件模型（仅验证骨架，不执行物化）。
- **SafetensorsInventory.swift**（222）— safetensors 清单与层分组目录。
- **SafetensorsReader.swift**（139）— 逐张量 safetensors 读取：每分片头只索引一次。
- **SegmentMaterializer.swift**（43）— 分段物化器：控制器 groupID ↔ 引擎逐单位 materialize/release。
- **UnsafeSendableBox.swift**（8）— Sendable 装箱小件：MLX 已求值结果一次一个跨边界。

## ExternalBrain（2 文件 / 278 行）— 网关后的可选外部网页来源

- **ExternalBrain.swift**（77）— 外部引用与来源证明的值类型：记录网关「何时打开过该 URL」的声明，不重新抓取或校验页面。
- **GatewayExternalSource.swift**（201）— 网关 `POST /v1/research` 的零依赖客户端（请求固定带 `X-SimiGo-Request-Scope: internal`，外部检索不落成本产品会话轮）。

## SimiGoCollection（22 文件 / 8,734 行）— 会话采集与独立导出 target

- **Adapters/AIStudioSource.swift**（305）— AI Studio 会话目录适配器：定位/解析/判卷（TranscriptSource 实现）。
- **Adapters/ChatGPTSource.swift**（226）— ChatGPT 导出目录适配器。
- **Adapters/DeepSeekSource.swift**（343）— DeepSeek 会话目录适配器。
- **Adapters/FlatMessageExportSource.swift**（305）— 扁平消息导出格式适配器。
- **Adapters/MarkdownSessionSource.swift**（326）— Markdown 会话文件适配器。
- **Adapters/OpenCodeSource.swift**（211）— OpenCode SQLite 库适配器（不 conform TranscriptSource，定位符写死 opencode.db）。
- **Adapters/RolloutSource.swift**（162）— rollout JSONL 会话适配器。
- **CandidateInbox.swift**（263）— 候选入库包装：cursor＋legacy 迁移，委托中立存储。
- **CollectionLease.swift**（151）— 采集租约：目录级 lstat 身份＋持有判定（硬化读）。
- **CollectionRunner.swift**（385）— 采集运行器：DispatchSourceTimer 轮询租约、调度各 adapter 扫描。
- **CollectionTypes.swift**（321）— 采集类型与 operationKey（共享 sortedKeys 规范化）。
- **Core/CollectionCandidateInbox.swift**（1,160）— 源中立候选存储：SQLite＋事务＋digest 校验＋quarantine 两阶段（intent→RENAME_EXCL→unlink，全 `*at()` POSIX＋目录 fsync）＋中断恢复。
- **Core/CollectionTurn.swift**（147）— 采集轮次行类型（CollectionTurn/Dependency）。
- **Core/SnapshotReimport.swift**（390）— 快照重导入：基线对账与重扫入口。
- **Core/SnapshotSupport.swift**（237）— 快照支持：定位符/JSON/timestamp 公共管道（adapter 共享）。
- **Core/TranscriptSource.swift**（120）— 采集协议：identity/grading/diagnostic 共享扩展（CO1 收敛点）。
- **PlatformFile.swift**（682）— 采集模块唯一的文件门：`PlatformFile`（openDirectory/openFile/openSubdirectory/identity/lock/truncate/renameExclusive/sync）＋`FileIdentity`（isRegular/ownerID/mode/linkCount/inode），POSIX 走 `openat`/`O_NOFOLLOW`/`flock`，Windows 走 `CreateFileW`/`LockFileEx`/UTF-16 路径；原先的硬化身份 helper 并入此文件。
- **Transcript.swift**（182）— 会话/轮次/消息解析类型（ContentBlock 等）。
- **TranscriptClassifier.swift**（154）— 转写行分类器（会话边界判定）。
- **TranscriptSourceAdapter.swift**（83）— 适配器统一入口（源类型→adapter 绑定）。
- **TranscriptTailer.swift**（1,857）— 尾随采集机：TranscriptPathAccess 硬化读（O_NOFOLLOW/openat/inode）＋OversizedScan 大文件窗口＋游标 save-verify。
- **TurnAccumulator.swift**（724）— 增量轮重建：6 项 fail-closed RetentionLimits＋compaction 断链降级。

## QoderTurns（1 文件 / 164 行）— 单文件轮次重建工具（`simigo-qoder-turns`）

- **main.swift**（164）— 一次性轮次重建：读单个 Qoder 转写文件到 EOF，flush 未闭合轮并输出采集器会发出的 JSON 事件（含轮内 `simigo_chat_round` 调用的行区间归属）。

## LOCALBCore（9 文件 / 6,441 行）— 局域网信任域（vendored，swift-crypto）

- **LOCALBFileHost.swift**（414）— 唯一的文件门：POSIX `flock` / `openat(O_NOFOLLOW)` / 模式位，Windows `LockFileEx` / `CreateFileW(OPEN_REPARSE_POINT)` / `CREATE_NEW`；所有权在 Windows 上是配置文件 ACL。
- **LOCALBHostBootstrap.swift**（208）— 局域网主机侧引导：配对所需的本机身份与端点装配入口。
- **LOCALBI0Support.swift**（1,094）— I0 冻结支持层：SRS 表示/信封编解码（RFC 8785 JCS numeric-free 闭模型），自 frozen blob verbatim 提取、测试强制字节 parity，禁重构。
- **LOCALBPairingCoordinator.swift**（1,348）— 配对协议状态机：challenge 防重放（ledger）＋Proof V1/V2＋一次性 secret＋字段/事件编解码＋HTTP 请求帧，24 类型。
- **LOCALBProductionSigner.swift**（978）— 生产签名器：请求签名/证明生成；无 `Security` 时密钥存取落在托管根下的私有文件。
- **LOCALBRegistryStore.swift**（1,058）— append-only 事件日志：hash 链（headHash/sequence/lineage fail-closed）＋durable append＋loadVerified；根身份复核经 `LOCALBFileHost`。
- **LOCALBSigningKeyFile.swift**（141）— 无 Keychain 时的记录签名密钥文件：32 字节、单独创建（并发首用只有一个赢家）、每次读复核。
- **LOCALBTransportIdentityFile.swift**（254）— 无 Keychain 时的传输身份文件：托管根 `localb/` 下的自签 P-256 证书＋私钥（与 Keychain 存同样两件），每次读复核、只显式轮换。
- **LOCALBTransportIdentityStore.swift**（946）— 传输身份存取：Keychain 作用域（scoped query/add/delete）＋isolatedDefault 兼容别名。

## SimiGoHeadless（4 文件 / 400 行）— 无头 OpenAI 兼容中继（loopback，零第三方依赖）

- **HeadlessConfiguration.swift**（61）— `simigo-headless` 的环境配置解析（上游 base URL / key / model / 端口）与错误类型。
- **HeadlessRunner.swift**（20）— 中继主体：装配配置与 loopback 服务器并运行；可执行 target 只留 `main`。
- **LoopbackHTTPServer.swift**（188）— 无平台依赖的 loopback HTTP/1.1 服务器：手写请求解析与响应写出，socket 只经 `PlatformSockets`。
- **OpenAIRelay.swift**（131）— `/v1/models`、`chat/completions`、`responses`、`messages` 到上游的 OpenAI 兼容转发。

## SimiGoHeadlessEntry（1 文件 / 12 行）— `simigo-headless` 入口

- **SimiGoHeadlessMain.swift**（12）— `simigo-headless` 的 @main 入口。

## SimiGoServerEntry（1 文件 / 134 行）— `simigo-server` 入口

- **SimiGoServerMain.swift**（134）— `simigo-server` 的 @main 入口：解析 `--install-engine` / `--install-model <url>` / `--collect <dir>` 等显式子命令，其余参数交给 `PortableHost.run`。

## SimiGoTray（16 文件 / 4,651 行）— 非 Apple 的托盘壳（Win32 / StatusNotifierItem）与两平台原生设置窗

- **CollectionBootstrap.swift**（54）— 设置窗的「采集」按钮：跑宿主自己的 `simigo-server --collect <dir>`，格式与去重规则不复制进壳。
- **DBusConnection.swift**（420）— 单线程 D-Bus 连接：按 `DBUS_SESSION_BUS_ADDRESS` 解析（含 systemd 运行目录回退）＋SASL EXTERNAL＋消息流；不认识托盘，只收发。
- **DBusWire.swift**（677）— Linux 壳需要的那片 D-Bus 线格式：hello、占用名字、应答 `org.freedesktop.DBus.Properties`、供 `com.canonical.dbusmenu` 布局；纯 `[UInt8]` 编解码，无 socket。
- **EngineBootstrap.swift**（72）— 设置窗的「安装引擎」：跑 `simigo-server --install-engine`，pin 与摘要校验留在 `EngineInstaller`。
- **HostCommand.swift**（46）— 跑同目录的 `simigo-server` 并取合并输出：引擎安装与导出导入都走宿主自己的 CLI，壳不留第二份规则。
- **HostLauncher.swift**（156）— 托盘旁边的宿主启动器：只在 `/health` 无人应答时拉起 `simigo-server`，且从不杀不是自己启动的宿主。
- **LinuxSettingsWindow.swift**（801）— Linux 原生 GTK3 设置窗（运行时加载 `libgtk-3.so.0`，不链接）：网络/本地模型与引擎/云端上游（凭据进文件存储）/诊断；持久化仍走 `ShellSettings`，建不出窗就退回打开 `config.json`。
- **LinuxTray.swift**（251）— Linux 壳：会话总线上的 StatusNotifierItem＋DBusMenu，与 macOS 菜单栏同形状；启动器而非第二个产品。
- **ModelBootstrap.swift**（58）— 设置窗的「下载模型」：跑 `simigo-server --install-model <url>`，`.gguf` 名规则、partial 与 magic 校验留在 `ModelInstaller`。
- **ShellSettings.swift**（342）— 壳编辑的宿主设置：只读写 `~/.simigo/config.json` 里与 macOS 壳共有的键（端口/监听模式/模型/引擎/云 profile/诊断），其余键原样带过；解析失败只报不覆盖。
- **StatusNotifier.swift**（424）— 托盘菜单动作与 D-Bus 属性值的纯数据形状（`TrayAction`/`Pixmap`/`PropertyValue`），每个 case 自带 D-Bus 签名。
- **TrayPlan.swift**（54）— 托盘提供什么，作为数据：端口、监听模式、`baseURL`/`healthURL`；LAN 一律 `https`，LAN 绑定地址不进菜单（那是给能做 LOCALB 握手的对端）。
- **TrayResponder.swift**（275）— 以数据应答 StatusNotifier 宿主的方法调用：属性、菜单布局、点击语义全由单测钉住，socket 适配层只负责发出去。
- **Win32SettingsWindow.swift**（712）— Win32 原生设置窗：Save 只写宿主读的那份 `config.json`（保留 `models`/`tuning` 等键），托盘重启自己启动的宿主让新值生效；坏文件只报不替换。
- **Win32Support.swift**（16）— Windows 小件：`String` 到 NUL 结尾 UTF-16 的作用域缓冲（Win32 会自己复制收到的字符串）。
- **Win32Tray.swift**（293）— Windows 壳：通知区图标＋菜单（地址/复制/重启服务/设置/退出）与原生设置窗；只是启动器，退出时摘图标并停自己启动的宿主。

## SimiGoTrayEntry（1 文件 / 27 行）— `simigo-tray` 入口

- **main.swift**（27）— `simigo-tray` 入口：Windows 跑 `WindowsTray.run()`、Linux 跑 `LinuxTray.run()`（各自持有消息/连接循环），macOS 打印「菜单栏 App 才是壳」后退出 0。

## SimiGo/Protocol/Transport（6 文件 / 5,429 行）— 传输接缝：socket 唯一持有层

- **HTTPServer.swift**（4,207）— HTTP 服务器主件（双监听器/就绪门/SSE 单发送器/enqueueSend/LOCALB 路由表）；只听 `WireListener` / `WireConnection`，不 import Network。
- **HTTPServerWireRelay.swift**（237）— 同线格式转发：WireTurn 描述一轮，上游字节原样回写。
- **NetworkTransport.swift**（210）— Network 适配：`NWConnection` / `NWListener` 适配器与 `NetworkTransport.makeListener(Configuration)`；`NW*` 与 `sec_identity_create` 只在这里，`WireConnection` / `WireListener` 协议在 `WireTransport`。
- **PlatformTLS.swift**（435）— socket 监听器的 TLS 终止：Linux 用系统 OpenSSL（`COpenSSL`），Windows 用进程内 SChannel（`CSChannel`），macOS 不编此文件（走 `NetworkTransport`）；一个证书、TLS 1.2+、无客户端证书（身份留给 LOCALB challenge）、不可调。
- **SocketTransport.swift**（281）— 无 Network 的第二传输：`SocketWireListener` / `SocketWireConnection`；无 TLS 上下文的构造只收 loopback，带 `PlatformTLSContext` 的构造可绑任意地址（LAN 加密由 `PlatformTLS` 终止）。
- **WireTransport.swift**（59）— `WireConnection` / `WireListener` 协议与状态枚举：传输层对 `HTTPServer` 暴露的唯一接缝。

## SimiGo/Protocol/Wire（10 文件 / 15,728 行）— 四个 wire 面＋管理面

- **AnthropicMessagesStream.swift**（190）— 把本地答案写成 Anthropic Messages SSE 词表。
- **ExternalResearch.swift**（121）— 外部信息来源（#389）的产品接线：没有网关配置就不列这个工具。
- **HTTPServerAnthropic.swift**（352）— Anthropic Messages 入口面（/v1/messages）。
- **HTTPServerChat.swift**（5,175）— Chat 端点（recordReusedAnswer commit-first 四路＋摘要前缀替换门：rendered ruler / 覆盖 / 连续性 / 轮账校验，一轮滞后容忍，bounded fail-open）。
- **HTTPServerCompletions.swift**（792）— Completions 端点（复用共享 SSE 发送器）。
- **HTTPServerManagement.swift**（1,854）— 管理端点扩展（D4：env/engine_ledger 等）。
- **HTTPServerResponses.swift**（4,167）— Responses 端点（流式/非流式/预检/risk notices）。
- **HTTPServerTools.swift**（2,317）— IS/ES 工具层（search / status / roots / settlement / reuse / chat / note / brief 分页＋runInformationTool）；MCP 门 2026-12-12 关闭后不再含 JSON-RPC。
- **ResponsesPassthrough.swift**（553）— 同 wire 上游透传：只读不重编码。
- **StreamTokenFilter.swift**（207）— 流式 token 过滤（`NativeSHA256.hexDigest` 指纹，单流单任务）。

## SimiGo/Protocol/Context（7 文件 / 1,796 行）— 规范消息层与摘要前缀压实

- **AgentShapeProfile.swift**（59）— 不是提问的开场白：按来源分类，供替换门判断。
- **DigestPrefixCompaction.swift**（334）— 形态②压实生产者（纯函数）：按渲染后轮大小累计触发检查点＋关键锚（数字/单位）＋有界 brief，与渲染门/引擎/KV 解耦。
- **IRAdapters.swift**（729）— 三入口到 canonical IR 的适配；越界形状显式拒绝（fail-closed）。
- **IRCanonical.swift**（175）— canonical context IR 的最小消息层。
- **IRNormalization.swift**（218）— 三入口唯一的归一化入口。
- **TurnLifecycle.swift**（164）— 一轮生成给线适配器的接口：轮记录、字节出口、结算方式。
- **VolatileElementSessions.swift**（117）— 易失元素会话记忆：首用户指纹＋元素键。

## SimiGo/Protocol/Continuation（9 文件 / 1,583 行）— 准入、结算与分支

- **BranchLifecycle.swift**（50）— 分支生命周期小件。
- **ContinuationAdmission.swift**（73）— 续接准入小件。
- **ContinuationSettlement.swift**（279）— 续接结算（contract 流程）。
- **ContinuationSettlementAdapter.swift**（103）— 生产结算适配器：把 `ContinuationSettlement` 契约绑到 ES 权威库与原生前缀池；仅 Apple 侧，core 包留空槽 fail-closed。
- **InformationTurnProducer.swift**（17）— 信息轮生产者小件。
- **ManagedContinuationAdapter.swift**（457）— 受管续接的生产接线：源捕获、模型调用与生产者身份绑定；handler 与值类型留在 `ManagedContinuationEntry`。
- **ManagedContinuationEntry.swift**（266）— 受管续接入口（handler 与值类型；生产接线在 `ManagedContinuationAdapter`）。
- **SettlementEntry.swift**（319）— 结算消费入口（handler 与值类型；生产接线在 `SettlementEntryAdapter`；allow_recompute 严格 CFBoolean）。
- **SettlementEntryAdapter.swift**（19）— 结算消费的生产适配器：唯一原生消费事务（`ProducerIdentity.consumeSettlement`），载体中立。

## SimiGo/Inference/Engine（8 文件 / 6,194 行）— 推理载体（MLX / llama.cpp / 云端）

- **CloudAPIRuntime.swift**（437）— 云端 /models 目录与云路由运行时；缺失即未知，不补默认上下文长度。
- **GGUFEngineClient.swift**（292）— GGUF 引擎客户端（llama-server 交互）。
- **MLXSessionOps.swift**（459）— 会话操作扩展（ES 投影/内存分支 fork）。
- **ManagedGGUF+Slot.swift**（182）— GGUF 槽位活动扩展。
- **ManagedGGUFRuntime.swift**（315）— GGUF 运行时（settlementConsumption 接线；SlotActivity 扩展）。
- **NativeMLX.swift**（3,799）— MLX 运行时主件（generate 流/内存池 capture/purge；加载期身份种子教义所在；quiescence/lease 消费方）。
- **NativeMLXResidency.swift**（311）— MLX 驻留（驻留后端实现）。
- **OversizedRuntime.swift**（399）— 超大上下文运行时（stopGeneration 单调意图＋双 stall 重检）。

## SimiGo/Inference/Memory（3 文件 / 486 行）— 进程内前缀池与会话缓存元数据

- **NativeMLXPrefixPool.swift**（124）— 内存前缀池协调（进程内捕获；不落盘）。
- **PrefixMemoryPool.swift**（329）— 内存前缀池（boundaryHash 快查＋contentDigest 全验双层）。
- **SessionCacheMetadata.swift**（33）— 会话 KV 指纹的转写元数据（进程内，跨 wire 边界传值）。

## SimiGo/Inference/Policy（9 文件 / 2,855 行）— 门、预算、治理与宿主接缝

- **ExecutionControlling.swift**（100）— 执行控制面。
- **ExecutionLineage.swift**（84）— 执行谱系。
- **ExecutionPolicy.swift**（25）— 执行策略（进程内容量仲裁）。
- **LOCALBHostRuntime.swift**（225）— LOCALB 宿主运行时（双监听器装配）。
- **LOCALBTransportPolicy.swift**（95）— 传输策略（loopback 明文/LAN TLS 判定）。
- **LifecycleGates.swift**（676）— 生命周期门（quiescence/operation gate/drain 纯函数＋计数）。
- **RequestBudget.swift**（759）— 请求预算（只读读数，不做准入）。
- **RuntimeHost.swift**（450）— 宿主接缝：`ServiceError` ＋ `protocol Runtime` ＋ `ProcessRuntime` ＋ 五个子进程 helper；不 import AppKit。
- **ToolGovernance.swift**（441）— 工具调用治理（状态机＋retention/hard cap＋事件发射）。

## SimiGo/Inference/Host（1 文件 / 220 行）— 无模型的 ES/IS 宿主

- **InformationSpaceRuntime.swift**（220）— IS 运行时装配。

## SimiGo/Inference/Observe（3 文件 / 845 行）— 执行状态投影与进度观测

- **ExecutionStateProjection.swift**（84）— 执行状态投影。
- **NativeMLXObservation.swift**（193）— MLX 观测（observation 结构）。
- **SlotProgressMonitor.swift**（568）— 槽位进度监视。

## SimiGo/App（15 文件 / 7,525 行）— macOS UI 壳

- **BackendSelection.swift**（17）— 后端选择小件。
- **BootstrapRunner.swift**（70）— 启动引导跑器（loadLegacyGraph 用 lstat 区分 ENOENT 与 I/O 错）。
- **CollectionLifecycle.swift**（178）— 采集生命周期装配。
- **Config.swift**（911）— 配置读写与 `ConfigStore`（文件/戳/迁移）＋`Tuning` 校准值＋`APIListenMode` 与 `SourceTimeExport`。
- **ExecutionStateGraph.swift**（1,367）— 执行状态图（单 SQLite 权威＋JSON 迁移/投影；fork 经 mutate 权威面）。
- **ExternalTurnSink.swift**（106）— 外部轮次汇入。
- **FirstRunWizard.swift**（479）— 首启向导（不自动弹面板、alreadyInstalled 自动收尾）。
- **MenuApp.swift**（344）— 菜单栏 App 入口（NSApplication 装配）。
- **MultiFormatCollection.swift**（295）— 多格式采集入口（codex- 前缀剥离等）。
- **Settings.swift**（1,629）— 设置界面（~29 @State；contractBox/informationSpaceBox 分节）。
- **SettingsStatusViews.swift**（111）— 只读状态视图（D7：版本脚注/缺口计数/ownership-retry 三段逐字提取）。
- **StatusBarCoordinator.swift**（310）— 状态栏协调（菜单装配、processLaunchStartedAt 采样）。
- **TopicSemanticCoordinator.swift**（164）— 摘要落库后给这一轮打标、必要时开新 genesis 段；不写归属。
- **TopicSemanticsBackfill.swift**（42）— `--backfill-topic-semantics` 一次性回放：给已有摘要但无语义的历史轮补打标；新轮由 `TopicSemanticCoordinator` 在摘要时写。
- **TurnDigestScheduler.swift**（1,502）— 摘要调度器：repairLoop 共享骨架＋DigestGenerationGate(limit:1)＋durable ledger refill＋重试分类（有界 badFormat 重试×3＋repeat_penalty）。

## SimiGo/Headless（7 文件 / 1,888 行）— 无头入口（产品引导、LOCALB 管理、非 Apple 宿主与安装器）

- **EngineInstaller.swift**（266）— 非 Apple 的固定 llama.cpp 安装：一个 URL、一个 SHA-256，pin 写在代码里；解包到 staging，只把含 `llama-server` 的目录摊进 `bin/`，摘要不符即拒。
- **EnvBootstrapEntry.swift**（144）— 环境引导无头入口。
- **LocalBManagementEntry.swift**（686）— LOCALB 管理无头入口。
- **ModelInstaller.swift**（226）— GGUF 下载：URL 必须是 `.gguf`，先写隐藏的 `.partial`、`curl` 退出零才改名（服务器不认 `Range` 就从头重下一次），首四字节校验 GGUF magic；完整文件默认复用。
- **PortableCollection.swift**（25）— 无 AppKit 选择器的采集入口：`simigo-server --collect <dir>` 与两个设置窗的采集按钮共用；格式识别、去重与写入规则仍在 `MultiFormatCollection`。
- **PortableHost.swift**（469）— 非 Apple 宿主：读一次 `config.json`，wire 层跑在 socket 监听上（局域网绑定即 TLS），可选 llama.cpp 子进程与云端上游；清掉无主 `llama-server` 后才建自己的引擎，无路由或无引擎即拒绝，不冒名降级。
- **PortableLocalEngine.swift**（72）— 无头宿主的 llama.cpp 子进程：loopback、单模型单槽；不做孤进程清扫与健康重启（归 App 壳）。

## SimiGo/System（12 文件 / 4,652 行）— 系统集成、进程与端口共用层

- **BackendConfig.swift**（60）— 本地引擎启动配置（可移植）：可执行文件四级解析（custom/shell/managed bin）＋解析来源，供 `ProcessRuntime` 与引擎身份账本使用。
- **Detector.swift**（340）— 探测器。
- **EngineIdentityLedger.swift**（295）— 引擎身份账本（只记不判；probeVersion 单探测；append 无 O_APPEND 为已知 P3）。
- **EngineOrphanSweep.swift**（111）— 引擎孤进程清扫（llama-server 是普通子进程，不随 App 退出）。
- **EnvManager.swift**（1,901）— 环境管理（runProcess 单流式核/bootstrap/安装校验/probeLlamaServerVersion 单探测）。
- **EnvPathHelpers.swift**（30）— HTTP 层从 `EnvManager` 取用的两件路径 helper：稳定 root id（FNV-1a）与已安装工具定位。
- **FileSHA256.swift**（30）— 流式 SHA-256 文件摘要 helper。
- **PlatformSockets.swift**（315）— Windows Winsock / POSIX 的 socket 共用层：listen/accept/connect/read/write/close、启动与错误映射。
- **ProcessInspection.swift**（174）— 进程表读取（`ps` / Windows 快照）与端口归属查询。
- **ProcessRunner.swift**（78）— 进程小件（仅 env/hfEndpoint 存活）。
- **ProcessTermination.swift**（126）— 单进程与进程树终止共用层（含 Linux 僵尸态判定）。
- **Service.swift**（1,192）— macOS 装配壳（启动路径/端口/清理）；宿主接缝已移到 RuntimeHost.swift。

## SimiGo/Model（11 文件 / 3,246 行）— 模型身份、目录发现、配置与类型

- **CloudAPIKeychainStore.swift**（214）— 云 API 凭据存储面：macOS 走 Keychain（`Security`），其余平台由同一类型的 `#else` 分支接 `FileSecretStore`；对外只经 `HostCredentialAdmin`（`simigo-server --set-credential` 用）。secret 不进 UserDefaults、profile JSON 与日志。
- **CloudAPIProfile.swift**（154）— 非机密云 API 配置；凭据在 Keychain，按 credentialID 引用。
- **FileSecretStore.swift**（274）— 非 Apple 的单文件密钥后端（托管根下 `<root>/secrets`、`0600`、每次重读不缓存）：拒链接/非本人所有/组或其他可读/硬链接，拒越界或设备名；Windows/Linux 的云凭据与设置窗都落在这里。
- **GGUFModelIdentity.swift**（516）— GGUF 身份：resolve（stamp 缓存）＋streamingSHA256＋FileIdentityParts。
- **InferenceNodeCfg.swift**（229）— 节点配置（单端口：listenerPort/apiPort/localCompatibilityPort 恒 nil；isLoopbackBindHost inet_pton）。
- **InferenceNodeCore.swift**（96）— 跨平台节点常量与纯主机名规则（apiPort / 绑定地址 / mDNS 名）；Bonjour 与 LAN 检测留在 `InferenceNodeCfg`。
- **ModelContextWindow.swift**（60）— 模型上下文窗口的已知事实（云端 200K 基准；本地按实际加载值）
- **ModelHubCatalog.swift**（518）— 本地 checkpoint 发现目录（只读）
- **ModelTypes.swift**（527）— 模型类型（tool-choice schema 校验类型）。
- **ProducerIdentity.swift**（421）— 生产者身份（weights/tokenizer identity；digest 与 byteCount 同描述符版本）。
- **TypesBridge.swift**（237）— 类型桥（JSONValue.messageText/argumentsJSON/CFBoolean 守卫）。

## SimiGo/Lifecycle（2 文件 / 1,276 行）— 运行时生命周期

- **RuntimeLifecycle.swift**（520）— 运行时生命周期。
- **RuntimeTuning.swift**（756）— 运行时调参门（配置读取＋DEBUG override）。

## SimiGo/Observability（3 文件 / 484 行）— 运行状态与 trace

- **RuntimeLog.swift**（45）— 运行时日志行与级别；wire 层经此记录，不必命名 AppKit 的 `Service`。
- **RuntimeStateReporter.swift**（172）— 运行时状态报告（可判定快照，日志-状态分离）。
- **TraceLogger.swift**（267）— trace 日志（8MB×5 代轮转＋verbose 分档）。
