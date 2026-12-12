# SimiGo 代码骨架入口（CODE_MAP）

**快照**：`main` @ a18f04e1，2026-12-12 现树（origin/main 为 4c916a16，a18f04e1 是本地领先提交）。
**范围**：产品源码 197 个 Swift 文件 / 103,595 行（排除测试、`tools/` 与 4 个 `Package.swift`）。
**用法**：先读本页建立模块与入口地图，再按任务进入 [逐文件字典](FILES.md)。
**边界**：本页是导航，不替代源码与测试；行为以当前源码为准。
**移植**：Windows / Linux 的目标与缺口见 [PORTABILITY.md](PORTABILITY.md)。

## 1. 模块规模

| 模块 | 文件 | 行数 | 角色 |
|---|---:|---:|---|
| SimiGoRuntimeContract | 38 | 30,381 | ES/IS 语义核心（MLX-free，SQLite；libc 只经 `LibC.swift`） |
| SimiGo2Experimental | 18 | 3,892 | MLX 载体（执行状态、分段引擎、前缀池） |
| ExternalBrain | 2 | 278 | 网关后的可选外部网页来源 |
| SimiGoCollection | 22 | 8,035 | 会话采集与独立导出 target |
| QoderTurns | 1 | 164 | 单文件轮次重建工具（`simigo-qoder-turns`） |
| LOCALBCore | 6 | 5,636 | 局域网信任域（vendored，swift-crypto） |
| SimiGoHeadless | 4 | 400 | 无头 OpenAI 兼容中继（loopback，零第三方依赖） |
| SimiGoHeadlessEntry | 1 | 12 | `simigo-headless` 入口 |
| SimiGoServerEntry | 1 | 17 | `simigo-server` 入口 |
| SimiGo/Protocol/Transport | 5 | 4,832 | 传输接缝：socket 唯一持有层 |
| SimiGo/Protocol/Wire | 10 | 15,818 | 四个 wire 面＋管理面 |
| SimiGo/Protocol/Context | 7 | 1,796 | 规范消息层与摘要前缀压实 |
| SimiGo/Protocol/Continuation | 9 | 1,610 | 准入、结算与分支 |
| SimiGo/Inference/Engine | 8 | 7,093 | 推理载体（MLX / llama.cpp / 云端） |
| SimiGo/Inference/Memory | 6 | 1,447 | 前缀池、检查点、KV 绑定 |
| SimiGo/Inference/Policy | 9 | 3,182 | 门、预算、治理与宿主接缝 |
| SimiGo/Inference/Host | 1 | 220 | 无模型的 ES/IS 宿主 |
| SimiGo/Inference/Observe | 3 | 868 | 执行状态投影与进度观测 |
| SimiGo/App | 15 | 7,467 | macOS UI 壳 |
| SimiGo/Headless | 4 | 1,176 | Apple 侧无头入口（产品引导与 LOCALB 管理） |
| SimiGo/System | 12 | 4,532 | 系统集成、进程与端口共用层 |
| SimiGo/Model | 10 | 2,889 | 模型身份、目录发现、配置与类型 |
| SimiGo/Lifecycle | 2 | 1,371 | 运行时生命周期 |
| SimiGo/Observability | 3 | 479 | 运行状态与 trace |
| **合计** | **197** | **103,595** | |

## 2. 模块依赖

`SimiGoRuntimeContract` 被 67 个产品文件 import，覆盖除 QoderTurns 与两个入口 target 外的每个模块：

- App 13 · Wire 6 · Continuation 8 · Context 4 · System 6 · Engine 5 · Model 4 ·
  Memory 3 · Policy 3 · Headless 3 · Observability 2 · Transport 2 · Host 1 · Lifecycle 1 ·
  SimiGo2Experimental 6。

其余跨模块 import（按被 import 的目标计）：

```text
SimiGoRuntimeContract ← 67（上列）
SimiGoInferenceHost   ← 33（根包 target：Contract 之外的宿主接缝、策略与类型）
LOCALBCore            ← 11（Engine · Wire · Transport · Headless · Policy · Host）
SimiGo2Experimental   ← 7（Engine 4 · Memory 2 · Host 1）
SimiGoCollection      ← 4（App 3 · QoderTurns 1）
ExternalBrain         ← 1（Wire/ExternalResearch）
SimiGoHTTPServer      ← 1（SimiGoServerEntry）
SimiGoHeadless        ← 1（SimiGoHeadlessEntry）
```

App 只 import Contract / Collection / Policy，不 import Wire、Transport 与任何推理载体；
`SimiGo2Experimental` 只被推理层（Engine / Memory / Host）import。

## 3. 入口索引

ES/IS 核心文件公共前缀：`Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract/`。
采集文件公共前缀：`Packages/SimiGoCollection/Sources/SimiGoCollection/`。

| 任务 | 入口 | 继续读 |
|---|---|---|
| App 启动 | `SimiGo/App/MenuApp.swift`（344） | `StatusBarCoordinator.swift`（285）→ `SimiGo/System/Service.swift`（1,192） |
| 服务宿主 | `SimiGo/System/Service.swift`（1,192） | `SimiGo/Inference/Host/InformationSpaceRuntime.swift`（220，无模型）或 `Engine/NativeMLX.swift`（4,259）/ `ManagedGGUFRuntime.swift`（323） |
| HTTP | `SimiGo/Protocol/Transport/HTTPServer.swift`（4,160） | `Wire/HTTPServerTools.swift`（2,317）/ `HTTPServerChat.swift`（5,253）/ `HTTPServerCompletions.swift`（792）/ `HTTPServerResponses.swift`（4,184）/ `HTTPServerManagement.swift`（1,846） |
| off-Apple 宿主 | `Packages/SimiGoServerEntry/Sources/SimiGoServerEntry/SimiGoServerMain.swift`（17） | `SimiGo/Headless/PortableHost.swift`（277）→ `PortableLocalEngine.swift`（69）/ `SocketTransport.swift`（168） |
| 无头中继 | `Packages/SimiGoHeadless/Sources/SimiGoHeadless/HeadlessRunner.swift`（20） | `LoopbackHTTPServer.swift`（188）→ `OpenAIRelay.swift`（131） |
| ES/IS 启动 | `Bootstrap.swift`（205） | `ESISDatabase.swift`（12,388）＋ `ESISInfoSpace.swift`（4,071）＋ `ESISIndexSearch.swift`（2,153） |
| 结算 / 消费 | `SettlementConsumption.swift`（483） | `DeclarativeResult.swift`（752）/ `SnapshotContract.swift`（920）/ `ManagedContinuation.swift`（576）/ `ISAdmission.swift`（272） |
| 检索 | `InformationLoop.swift`（2,073） | `ESISIndexSearch.swift`（2,153）/ `SegmentationTables.swift`（45） |
| 摘要前缀替换 / 压实 | `SimiGo/Protocol/Context/DigestPrefixCompaction.swift`（334） | `ISContextLedger.swift`（382，内存摘要链＋渲染快照持久化）/ `HTTPServerChat.swift`（5,193，替换门）/ `SimiGo/App/TurnDigestScheduler.swift`（1,502） |
| 推理 | `SimiGo/Inference/Engine/NativeMLX.swift`（4,258） | `MLXSessionOps.swift`（890）/ `NativeMLXPrefixPool.swift`（649）/ `PrefixMemoryPool.swift`（460）/ `LifecycleGates.swift`（676） |
| GGUF | `ManagedGGUFRuntime.swift`（324） | `GGUFEngineClient.swift`（292） |
| 采集 | `CollectionRunner.swift`（384） | `TranscriptSourceAdapter.swift`（83）→ `Adapters/*` → `TranscriptTailer.swift`（1,850）/ `TurnAccumulator.swift`（724）→ `CandidateInbox.swift`（263）/ `Core/CollectionCandidateInbox.swift`（1,163） |
| Apple 侧无头 | `SimiGo/Headless/EnvBootstrapEntry.swift`（144） | `LocalBManagementEntry.swift`（686） |

## 4. 按任务阅读路径

- **协议 / API**：`MenuApp` → `Service` → `InformationSpaceRuntime` 或模型宿主 → `HTTPServer` → `HTTPServerTools` / Chat / Responses → continuation / settlement 入口 → 核心。
- **结算 / IS**：`Bootstrap` → `ESISDatabase` → `SettlementConsumption` → `DeclarativeResult` / `SnapshotContract` / `ManagedContinuation`。
- **采集**：`CollectionRunner` → `TranscriptSourceAdapter` → 各 adapter → `TranscriptTailer` / `TurnAccumulator` → `CandidateInbox`。
- **推理 / KV**：`NativeMLX` → `NativeMLXPrefixPool` / `PrefixMemoryPool` → `MLXSessionOps`；GGUF 走 `ManagedGGUFRuntime` → `GGUFEngineClient`。
- **摘要 / 前缀替换**：`TurnDigestScheduler`（生成＋有界重试）→ `ISContextLedger`（内存摘要链 / 渲染快照暖加载）→ `DigestPrefixCompaction`（检查点边界＋有界 brief）→ `HTTPServerChat` 替换门（覆盖/连续性/轮账校验，bounded fail-open）；阈值与开关在 `SimiGo/Lifecycle/RuntimeTuning.swift`。
- **off-Apple 宿主**：`SimiGoServerMain` → `PortableHost`（socket 监听＋可选 llama.cpp 子进程＋云端上游）→ `HTTPServer` / Wire；拒绝无法服务的模型，不冒名降级。
- **无头中继**：`SimiGoHeadlessMain` → `HeadlessRunner` → `LoopbackHTTPServer` → `OpenAIRelay`（只转发到上游，不含 ES/IS）。
- **UI**：`MenuApp` / `StatusBarCoordinator` → `Settings` / `ExecutionStateGraph` / `TurnDigestScheduler`。

## 5. 平台边界

- `SimiGoRuntimeContract/LibC.swift` 是核心唯一的 C 库门；非 Apple 的文件调用由 `WindowsFileSystem.swift` 把合成 fd 映射到 `HANDLE`。
- `Network` 只出现在 `Protocol/Transport/NetworkTransport.swift`；`HTTPServer` 只认 `WireListener` / `WireConnection`（`WireTransport.swift`），由 `NetworkTransport` 或 `SocketTransport` 提供实现。
- `SocketTransport` 只收 loopback，`secure` 模式直接抛 `tlsUnsupported`；非 Apple 默认走 socket。
- `Security` 出现在 5 个文件：`NetworkTransport`（仅 Apple 编译）、`HTTPServerTools`（`canImport` 守卫）、`CloudAPIKeychainStore` 与 LOCALB 两件（`canImport` 守卫）。
- `CoreFoundation` 只在 `TypesBridge.swift`（`canImport` 守卫）与 `ManagedGGUF+Slot.swift`（App 目标）导入；`CFGetTypeID` 判断共 6 处（4 个文件：另含 `SlotProgressMonitor`、`SnapshotSupport`）。
- `CryptoKit` 仍写在 3 个产品文件：`InformationLoop` / `DeclarativeResult`（`canImport` 守卫）与 Apple-only 的 `SimiGo2Experimental/ExecutionStatePrefixPool`；其余加密走 swift-crypto 的 `Crypto`（13 个文件）。
- `SimiGo2Experimental` 是 MLX 载体；Protocol 与 App 不 import 该载体。

## 6. 更新

本页与 [逐文件字典](FILES.md) 随 `main` @ a18f04e1（2026-12-12）现树重算（197 文件 / 103,595 行）；origin/main 为 4c916a16。
计数口径：`find SimiGo Packages -name '*.swift' -not -path '*/Tests/*' -not -name 'Package.swift'`，
行数按 `wc -l`；`SimiGoTests/` 与 `tools/` 不计入。代码变动后同步重算模块计数并重新生成 FILES.md，
不要只改单条数字。
