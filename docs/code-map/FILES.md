# SimiGo 代码文件说明（FILES）

**性质**：产品源码文件的逐文件说明（每条一行「这是什么」）。只描述当前快照，不含过程记录或变更建议。
**快照**：`refactor/platform-boundary` @ 2026-12-08 现树（按功能拆目录后重算）。
**口径**：产品源码 172 个 Swift 文件 / 100,928 行（排除 `*Tests*` 与 3 个 Package.swift）；行数按 `wc -l` 实测。按模块分节。
**范围**：`SimiGo/` 与 `Packages/*/Sources`；同包独立导出 target 的 `main.swift` 计入采集模块。


## LOCALBCore（6 文件 / 5,469 行）— 局域网信任域（vendored，swift-crypto 跨平台）

- **LOCALBHostBootstrap.swift**（208）— 局域网主机侧引导：配对所需的本机身份与端点装配入口。
- **LOCALBI0Support.swift**（1,099）— I0 冻结支持层：SRS 表示/信封编解码（RFC 8785 JCS numeric-free 闭模型），自 frozen blob verbatim 提取、测试强制字节 parity，禁重构。
- **LOCALBPairingCoordinator.swift**（1,348）— 配对协议状态机：challenge 防重放（ledger）＋Proof V1/V2＋一次性 secret＋字段/事件编解码＋HTTP 请求帧，24 类型。
- **LOCALBProductionSigner.swift**（919）— 生产签名器：请求签名/证明生成，`#if canImport(Security)` 守卫的跨平台密钥访问。
- **LOCALBRegistryStore.swift**（1,089）— append-only 事件日志：hash 链（headHash/sequence/lineage fail-closed）＋durable append＋loadVerified；含 lstat 根身份复核。
- **LOCALBTransportIdentityStore.swift**（806）— 传输身份存取：Keychain 作用域（scoped query/add/delete）＋isolatedDefault 兼容别名。

## SimiGoCollection（22 文件 / 8,035 行）— 会话采集

- **Adapters/AIStudioSource.swift**（305）— AI Studio 会话目录适配器：定位/解析/判卷（TranscriptSource 实现）。
- **Adapters/ChatGPTSource.swift**（226）— ChatGPT 导出目录适配器。
- **Adapters/DeepSeekSource.swift**（343）— DeepSeek 会话目录适配器。
- **Adapters/FlatMessageExportSource.swift**（305）— 扁平消息导出格式适配器。
- **Adapters/MarkdownSessionSource.swift**（326）— Markdown 会话文件适配器。
- **Adapters/OpenCodeSource.swift**（211）— OpenCode SQLite 库适配器（不 conform TranscriptSource，定位符写死 opencode.db）。
- **Adapters/RolloutSource.swift**（162）— rollout JSONL 会话适配器。
- **CandidateInbox.swift**（263）— 候选入库包装：cursor＋legacy 迁移，委托中立存储。
- **CollectionLease.swift**（133）— 采集租约：目录级 lstat 身份＋持有判定（硬化读）。
- **CollectionRunner.swift**（384）— 采集运行器：DispatchSourceTimer 轮询租约、调度各 adapter 扫描。
- **CollectionTypes.swift**（321）— 采集类型与 operationKey（共享 sortedKeys 规范化）。
- **Core/CollectionCandidateInbox.swift**（1,163）— 源中立候选存储：SQLite＋事务＋digest 校验＋quarantine 两阶段（intent→RENAME_EXCL→unlink，全 `*at()` POSIX＋目录 fsync）＋中断恢复。
- **Core/CollectionTurn.swift**（147）— 采集轮次行类型（CollectionTurn/Dependency）。
- **Core/SnapshotReimport.swift**（390）— 快照重导入：基线对账与重扫入口。
- **Core/SnapshotSupport.swift**（222）— 快照支持：定位符/JSON/timestamp 公共管道（adapter 共享）。
- **Core/TranscriptSource.swift**（120）— 采集协议：identity/grading/diagnostic 共享扩展（CO1 收敛点）。
- **RootFileIdentity.swift**（21）— 硬化文件身份共享 helper（privateRegularFileInfo：S_IFREG+uid+nlink，四处调用点）。
- **Transcript.swift**（182）— 会话/轮次/消息解析类型（ContentBlock 等）。
- **TranscriptClassifier.swift**（154）— 转写行分类器（会话边界判定）。
- **TranscriptSourceAdapter.swift**（83）— 适配器统一入口（源类型→adapter 绑定）。
- **TranscriptTailer.swift**（1,850）— 尾随采集机：TranscriptPathAccess 硬化读（O_NOFOLLOW/openat/inode）＋OversizedScan 大文件窗口＋游标 save-verify。
- **TurnAccumulator.swift**（724）— 增量轮重建：6 项 fail-closed RetentionLimits＋compaction 断链降级。
- **同包独立导出 target 的 `main.swift`**（164）— 复用 TurnAccumulator 事件直出（位于 `Packages/SimiGoCollection/Sources/` 下的独立 target）。

## SimiGoRuntimeContract（36 文件 / 29,728 行）— ES/IS 语义核心（MLX-free，SQLite）

- **LibC.swift**（131）— 唯一的平台 C 库门：10 个系统调用包装＋`stat` 时间戳字段的 Darwin/Glibc 差异。
- **ESISDatabase.swift**（12,691）— ES/IS 主库：结算/准入/会话/依赖/摘要/更正/撤销＋迁移 v1-v51（三文件主件）。
- **ESISInfoSpace.swift**（3,863）— IS 记录写入扩展：project note/更正回执/撤回/依赖可见性（D1 片二）。
- **ESISIndexSearch.swift**（2,154）— 索引与检索扩展：root 扫描/单脊源读（indexOnlySourceData）/searchableFileText/carriedFileContent（D1 片一）。
- **InformationLoop.swift**（1,788）— 检索基座：basis v6 规范化＋流式扫描＋cachedResolution 读端拒绝。
- **SnapshotContract.swift**（920）— 快照契约：requireCovered 去重校验＋settled 对象契约。
- **DeclarativeResult.swift**（714）— 原生结果契约：SettlementAuthority 验证＋NativeSHA256（canImport fallback）。
- **ManagedContinuation.swift**（576）— 受管续接：pinAnchor 依赖闭包校验（TOCTOU 收口）＋sourceDependencies 声明。
- **SettlementConsumption.swift**（560）— 零模型消费：currentDemandID 五查＋ownerScope 基串＋sourceOwnershipMismatch。
- **ManagedRefusal.swift**（301）— 失败记录：身份双前缀拒绝分类。
- **ISAdmission.swift**（306）— IS 准入（读端）：ruling ④ 调用方（freshnessGate→Refusal 映射）。
- **TurnDigest.swift**（931）— 轮摘要：prompt/parse/sourceSHA256/staleSource 分类。
- **Bootstrap.swift**（205）— 启动预检：fail-closed 报告＋launchedAt 贯通。
- **DirectoryManifestExport.swift**（258）— 目录清单导出。
- **EngineRecipe.swift**（241）— 引擎配方描述。
- **ModelDiscovery.swift**（192）— 模型目录发现（无缓存，逐次扫）。
- **SettleIDBinding.swift**（186）— 生产者身份绑定（model+tokenizer 内容摘要行）。
- **ContinuityContract.swift**（165）— 续接契约类型。
- **ISContextLedger.swift**（306）— IS 上下文台账：冻结渲染块 LRU＋渲染快照持久化（warmLoad/writeThrough，跨进程暖加载）＋已结算摘要内存链（FIFO 64，喂推理不走 IS 读）。
- **SettlementKVBinding.swift**（141）— KV 绑定表示：poolKey 单格式（contentDigest 无默认）。
- **SettlementRiskNotice.swift**（78）— 风险通知词汇＋freshness finding（ruling ④）。
- **ManagedPaths.swift**（125）— 受管路径（databaseURL 等）。
- **SettlementSummaryPolicy.swift**（100）— 摘要策略。
- **SettlementAuthority.swift**（89）— 结算权威（payload digest 验证）。
- **ExecStateContract.swift**（72）— 执行状态后端契约。
- **RuntimeBackendContract.swift**（67）— 运行时后端契约。
- **ChatRoundText.swift**（31）— 会话轮文本小件。

- **ESISDatabaseTopicChain.swift**（875）主题链存储：topic_chains / genesis / alias / segment / event / delta / assignment 的 append-only 记录与读模型
- **ESISTopics.swift**（330）主题语义持久化：待打标轮查询、打标前上下文、语义结果发布、有效主题定义读取
- **MechanicalDigest.swift**（602）工具段的机械摘要：切段、分类、选句、带引用坐标渲染
- **ModelRouteID.swift**（46）模型 id 的路由判据（协议解析、设置面板、引擎选择、IS 归属同读一处）
- **ProjectNoteEpoch.swift**（73）project_notes.recorded_at 的 epoch 归一（与 ESISDatabase.stamp 同口径）
- **TopicSemanticGenesis.swift**（161）主题范围的 append-only 澄清：身份在 topic_chains，按 genesis 段内容寻址
- **TopicSemanticRouter.swift**（165）显式主题引用解析；未命中/多命中保持 ambiguous，不臆造相似度
- **TopicSemanticWire.swift**（133）主题语义的模型线格式：prompt 组装＋严格 JSON 解析（malformed / unknown topic 拒绝）

## SimiGo2Experimental（19 文件 / 3,944 行）— MLX 载体（执行状态／分段引擎／前缀池）

- **PrefixSnapshotStore.swift**（752）— 磁盘前缀快照存储：sidecar v4 不可变代次＋rescan 自愈＋单脊源读（production 域）。
- **ExecutionStatePrefixPool.swift**（493）— 前缀池：内容级 ==＋registrationID 登记级双层、performIfCurrent 原子租约、onReplace/onEvict 退休回调。
- **OversizedSegmentedEngine.swift**（825）— 面向应用的分段引擎：超大上下文推理（常驻/MLX 缓存双 <16 GiB 预算）。
- **O6OversizedState.swift**（162）— O6 超大模型执行状态后端：releaseRepresentation 即分段释放，逻辑记录存活。
- **ContinuityCoordinator.swift**（271）— 续接协调器：E1 生命周期语义＋后端表示绑定。
- **ExecutionBindingRegistry.swift**（158）— 表示绑定登记：Gate A/B 契约的运行时类型（RepresentationRef＋绑定量具，零 MLX）。
- **ResidencyPlanner.swift**（51）— 驻留规划（纯函数层，不加载张量、不触 MLX）。
- **ExecutionState.swift**（40）— 执行状态的工作负载标签（非 ES handle）。
- **LayerGroup.swift**（85）— 层分组模型。
- **ResidencyController.swift**（228）— 驻留控制器：只依赖 Runtime Contract，经 ResidencyMaterializer 边界，不含 MLX。
- **ResidencyStateMachine.swift**（157）— 驻留契约的纯状态/事件模型（仅验证骨架，不执行物化）。
- **SegmentMaterializer.swift**（43）— 分段物化器：控制器 groupID ↔ 引擎逐单位 materialize/release。
- **OversizedTokenLedger.swift**（100）— token 台账：逐条核对后端绑定记录与位置序，不存副本。
- **SafetensorsReader.swift**（139）— 逐张量 safetensors 读取：每分片头只索引一次。
- **SafetensorsInventory.swift**（222）— safetensors 清单与层分组目录。
- **PhysicalUseRegistry.swift**（54）— 在飞物理操作计数＋计数归零时执行延迟删除。
- **AsyncLock.swift**（52）— 异步锁：FIFO 交接，允许跨 await 持有。
- **ChatTemplateGeneration.swift**（104）— 用 checkpoint 自带 chat 模板（tokenizer_config / chat_template.jinja）构造生成提示。
- **UnsafeSendableBox.swift**（8）— Sendable 装箱小件：MLX 已求值结果一次一个跨边界。
## SimiGo/App（15 文件 / 7,064 行）— macOS UI 壳

- **MenuApp.swift**（366）— 菜单栏 App 入口（NSApplication 装配）。
- **Config.swift**（467）— 配置读写（端口派生、时间导出目录 SourceTimeExport）。
- **Settings.swift**（1,616）— 设置界面（~29 @State；contractBox/informationSpaceBox 分节）。
- **SettingsStatusViews.swift**（111）— 只读状态视图（D7：版本脚注/缺口计数/ownership-retry 三段逐字提取）。
- **StatusBarCoordinator.swift**（367）— 状态栏协调（菜单装配、processLaunchStartedAt 采样）。
- **ExecutionStateGraph.swift**（1,370）— 执行状态图（单 SQLite 权威＋JSON 迁移/投影；fork 经 mutate 权威面）。
- **TurnDigestScheduler.swift**（1,315）— 摘要调度器：repairLoop 共享骨架＋DigestGenerationGate(limit:1)＋durable ledger refill＋重试分类（有界 badFormat 重试×3＋repeat_penalty）。
- **BootstrapRunner.swift**（70）— 启动引导跑器（loadLegacyGraph 用 lstat 区分 ENOENT 与 I/O 错）。
- **CollectionLifecycle.swift**（198）— 采集生命周期装配。
- **MultiFormatCollection.swift**（295）— 多格式采集入口（codex- 前缀剥离等）。
- **FirstRunWizard.swift**（479）— 首启向导（不自动弹面板、alreadyInstalled 自动收尾）。
- **ExternalTurnSink.swift**（106）— 外部轮次汇入。
- **BackendSelection.swift**（17）— 后端选择小件。

- **TopicSemanticCoordinator.swift**（110）摘要落库后给这一轮打标、必要时开新 genesis 段；不写归属

## SimiGo/Headless（2 文件 / 829 行）— 无头入口（产品引导与 LOCALB 管理）

- **EnvBootstrapEntry.swift**（143）— 环境引导无头入口。
- **LocalBManagementEntry.swift**（686）— LOCALB 管理无头入口。

## SimiGo/Inference（26 文件 / 12,295 行）— 推理编排

### Engine（8 文件 / 7,113 行）— 载体

- **NativeMLX.swift**（4,569）— MLX 运行时主件（generate 流/池 admit/export/capture；加载期身份种子教义所在；quiescence/lease 消费方）。
- **MLXSessionOps.swift**（890）— 会话操作扩展（D5：会话持久化/ES 投影/分支 fork）。
- **NativeMLXResidency.swift**（332）— MLX 驻留（驻留后端实现）。
- **ManagedGGUFRuntime.swift**（329）— GGUF 运行时（settlementConsumption 接线；SlotActivity 扩展）。
- **ManagedGGUF+Slot.swift**（182）— GGUF 槽位活动扩展。
- **GGUFEngineClient.swift**（279）— GGUF 引擎客户端（llama-server 交互）。
- **OversizedRuntime.swift**（398）— 超大上下文运行时（stopGeneration 单调意图＋双 stall 重检）。
- **CloudAPIRuntime.swift**（441）云端 /models 目录与云路由运行时；缺失即未知，不补默认上下文长度

### Memory（5 文件 / 1,369 行）— 前缀与检查点

- **NativeMLXPrefixPool.swift**（640）— 前缀池门（admit/bindVerdict/representationRef 单源；namespace 派生）。
- **PrefixMemoryPool.swift**（460）— 内存前缀池（boundaryHash 快查＋contentDigest 全验双层）。
- **CheckpointRetention.swift**（136）— 分支 checkpoint 留存。
- **ISKVBindAuthority.swift**（108）— KV 绑定权威（register/consume 一次性）。
- **RuntimeCachePaths.swift**（25）— KV 载体在磁盘上的根。

### Policy（9 文件 / 3,158 行）— 门、预算、治理与宿主接缝

- **RuntimeHost.swift**（423）— 宿主接缝：`ServiceError` ＋ `protocol Runtime` ＋ `ProcessRuntime` ＋ 五个子进程 helper；不 import AppKit。
- **LifecycleGates.swift**（673）— 生命周期门（quiescence/operation gate/drain 纯函数＋计数）。
- **RequestBudget.swift**（756）— 请求预算（预算门）。
- **ToolGovernance.swift**（442）— 工具调用治理（状态机＋retention/hard cap＋事件发射）。
- **ExecutionPolicy.swift**（314）— 执行策略。
- **LOCALBHostRuntime.swift**（222）— LOCALB 宿主运行时（双监听器装配）。
- **ExecutionControlling.swift**（142）— 执行控制面。
- **ExecutionLineage.swift**（94）— 执行谱系。
- **LOCALBTransportPolicy.swift**（92）— 传输策略（loopback 明文/LAN TLS 判定）。

### Host / Observe（4 文件 / 1,078 行）

- **InformationSpaceRuntime.swift**（210）— IS 运行时装配。
- **SlotProgressMonitor.swift**（568）— 槽位进度监视。
- **NativeMLXObservation.swift**（215）— MLX 观测（observation 结构）。
- **ExecutionStateProjection.swift**（88）— 执行状态投影。

## SimiGo/Lifecycle（2 文件 / 1,370 行）— 生命周期

- **RuntimeLifecycle.swift**（517）— 运行时生命周期。
- **RuntimeTuning.swift**（902）— 运行时调参常量（含 DEBUG override 门）。

## SimiGo/Model（8 文件 / 2,767 行）— 模型身份/类型

- **GGUFModelIdentity.swift**（512）— GGUF 身份：resolve（stamp 缓存）＋streamingSHA256＋FileIdentityParts。
- **ProducerIdentity.swift**（424）— 生产者身份（weights/tokenizer identity；digest 与 byteCount 同描述符版本）。
- **InferenceNodeCfg.swift**（287）— 节点配置（单端口：listenerPort/apiPort/localCompatibilityPort 恒 nil；isLoopbackBindHost inet_pton）。
- **ModelTypes.swift**（527）— 模型类型（tool-choice schema 校验类型）。
- **TypesBridge.swift**（212）— 类型桥（JSONValue.messageText/argumentsJSON/CFBoolean 守卫）。

- **CloudAPIProfile.swift**（242）非机密云 API 配置；凭据在 Keychain，按 credentialID 引用
- **ModelHubCatalog.swift**（511）本地 checkpoint 发现目录（只读）
- **ModelContextWindow.swift**（60）模型上下文窗口的已知事实（云端 200K 基准；本地按实际加载值）

## SimiGo/Observability（2 文件 / 439 行）— 观测

- **RuntimeStateReporter.swift**（176）— 运行时状态报告（可判定快照，日志-状态分离）。
- **TraceLogger.swift**（263）— trace 日志（8MB×5 代轮转＋verbose 分档）。

## SimiGo/Protocol（26 文件 / 24,448 行）— 传输壳＋wire 面＋摘要前缀压实

### Transport（3 文件 / 4,586 行）— 唯一持有 socket 的层

- **HTTPServer.swift**（4,113）— HTTP 服务器主件（双监听器/就绪门/SSE 单发送器/enqueueSend/LOCALB 路由表）；只听 `WireListener` / `WireConnection`，不 import Network。
- **NetworkTransport.swift**（242）— Network 适配：`WireConnection` / `WireListener` 两个协议、`NWConnection` / `NWListener` 适配器、`NetworkTransport.makeListener(Configuration)`；`NW*` 与 `sec_identity_create` 只在这里。
- **HTTPServerWireRelay.swift**（231）同线格式转发：WireTurn 描述一轮，上游字节原样回写

### Wire（11 文件 / 16,772 行）— 四个 wire 面＋MCP＋管理面

- **HTTPServerChat.swift**（4,904）— Chat 端点（recordReusedAnswer commit-first 四路＋摘要前缀替换门：覆盖/连续性/轮账校验，一轮滞后容忍，bounded fail-open）。
- **HTTPServerResponses.swift**（4,338）— Responses 端点（流式/非流式/预检/risk 门）。
- **HTTPServerTools.swift**（2,323）— IS/ES 工具层（search / status / roots / settlement / reuse / chat / note / brief 分页＋runInformationTool）；MCP 门 2026-12-12 关闭后不再含 JSON-RPC。
- **HTTPServerManagement.swift**（1,780）— 管理端点扩展（D4：env/engine_ledger 等）。
- **HTTPServerCompletions.swift**（794）— Completions 端点（复用共享 SSE 发送器）。
- **HTTPServerAnthropic.swift**（348）Anthropic Messages 入口面（/v1/messages）
- **ResponsesPassthrough.swift**（387）同 wire 上游透传：只读不重编码
- **AnthropicMessagesStream.swift**（187）把本地答案写成 Anthropic Messages SSE 词表
- **StreamTokenFilter.swift**（209）— 流式 token 过滤（CryptoKit 指纹）。
- **ExternalResearch.swift**（121）— 外部信息来源（#389）的产品接线：没有网关配置就不列这个工具。

### Context（7 文件 / 1,768 行）— 规范消息层与摘要前缀

- **IRAdapters.swift**（727）三入口到 canonical IR 的适配；越界形状显式拒绝（fail-closed）
- **DigestPrefixCompaction.swift**（331）— 形态②压实生产者（纯函数）：检查点边界（累计字符/轮数触发）＋有界 brief，与渲染门/引擎/KV 解耦。
- **IRNormalization.swift**（215）三入口唯一的归一化入口
- **IRCanonical.swift**（175）canonical context IR 的最小消息层
- **TurnLifecycle.swift**（163）一轮生成给线适配器的接口：轮记录、字节出口、结算方式
- **VolatileElementSessions.swift**（118）易失元素会话记忆：首用户指纹＋元素键
- **AgentShapeProfile.swift**（41）不是提问的开场白：按来源分类，供替换门判断。

### Continuation（6 文件 / 1,592 行）— 准入、结算与分支

- **ManagedContinuationEntry.swift**（680）— 受管续接入口。
- **ContinuationSettlement.swift**（405）— 续接结算（contract 流程）。
- **SettlementEntry.swift**（391）— 结算消费入口（allow_recompute 严格 CFBoolean）。
- **ContinuationAdmission.swift**（81）— 续接准入小件。
- **BranchLifecycle.swift**（56）— 分支生命周期小件。
- **InformationTurnProducer.swift**（17）— 信息轮生产者小件。

## SimiGo/System（6 文件 / 3,696 行）— 系统集成

- **Service.swift**（1,233）— macOS 装配壳（启动路径/端口/清理）；宿主接缝已移到 RuntimeHost.swift。
- **EnvManager.swift**（1,705）— 环境管理（runProcess 单流式核/bootstrap/安装校验/probeLlamaServerVersion 单探测）。
- **Detector.swift**（340）— 探测器。
- **ProcessRunner.swift**（31）— 进程小件（仅 env/hfEndpoint 存活）。
- **EngineIdentityLedger.swift**（282）— 引擎身份账本（只记不判；probeVersion 单探测；append 无 O_APPEND 为已知 P3）。
- **EngineOrphanSweep.swift**（105）— 引擎孤进程清扫（llama-server 是普通子进程，不随 App 退出）

