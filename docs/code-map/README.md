# SimiGo 代码骨架入口（CODE_MAP）

**快照**：`refactor/move-experiment-code` @ 2026-12-06 现树（实验件迁出后按 `wc -l` 重算）。
**范围**：产品源码 171 个 Swift 文件 / 101,162 行（排除测试与 `Package.swift`）。
**用法**：先读本页建立模块与入口地图，再按任务进入 [逐文件字典](FILES.md)。
**边界**：本页是导航，不替代源码与测试；行为以当前源码为准。

## 1. 模块规模

| 模块 | 文件 | 行数 | 角色 |
|---|---:|---:|---|
| SimiGoRuntimeContract | 34 | 29,569 | ES/IS 语义核心（MLX-free，SQLite；主文件已拆三件） |
| SimiGo2Experimental | 20 | 3,983 | MLX 载体（执行状态、分段引擎、前缀池） |
| ExternalBrain | 2 | 278 | 网关后的可选外部网页来源 |
| SimiGoCollection | 22 | 8,035 | 会话采集与独立导出 target |
| QoderTurns | 1 | 164 | Qoder 轮次解析 |
| LOCALBCore | 6 | 5,469 | 局域网信任域（vendored，swift-crypto） |
| SimiGo/Protocol | 26 | 24,475 | HTTP/MCP 传输壳＋摘要前缀压实 |
| SimiGo/Inference | 27 | 13,305 | 推理编排与生命周期门 |
| SimiGo/App | 14 | 6,855 | macOS UI 壳 |
| SimiGo/System | 6 | 4,086 | 系统集成与引擎身份账本 |
| SimiGo/Headless | 2 | 829 | 无头入口 |
| SimiGo/Model | 7 | 2,264 | 模型身份、配置与类型 |
| SimiGo/Lifecycle | 2 | 1,411 | 运行时生命周期 |
| SimiGo/Observability | 2 | 439 | 运行状态与 trace |
| **合计** | **171** | **101,162** | |

## 2. 模块依赖

```text
SimiGoRuntimeContract (34 / 29,569)  ← ES/IS 核心，55 个文件 import
        ▲
Protocol (15) · App (12) · Inference (11) · Model (3) · System/Observability (3+2)
        │
        ├─ App → SimiGoCollection (22) / QoderTurns (1)
        ├─ Inference → SimiGo2Experimental (20) / LOCALBCore (6) / MLX stack
        └─ Headless (2) → LOCALBCore + carrier + core
```

## 3. 入口索引

ES/IS 核心文件公共前缀：`Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract/`。
采集文件公共前缀：`Packages/SimiGoCollection/Sources/SimiGoCollection/`。

| 任务 | 入口 | 继续读 |
|---|---|---|
| App 启动 | `SimiGo/App/MenuApp.swift`（366） | `StatusBarCoordinator.swift`（367）→ `SimiGo/System/Service.swift`（1,623） |
| 服务宿主 | `SimiGo/System/Service.swift`（1,623） | `SimiGo/Inference/InformationSpaceRuntime.swift`（210，无模型）或 `NativeMLX.swift`（4,569）/ `ManagedGGUFRuntime.swift`（329） |
| HTTP / MCP | `SimiGo/Protocol/HTTPServer.swift`（4,052） | `HTTPServerMCP.swift`（3,114）/ `HTTPServerChat.swift`（4,904）/ `HTTPServerCompletions.swift`（794）/ `HTTPServerResponses.swift`（4,338）/ `HTTPServerManagement.swift`（1,780） |
| ES/IS 启动 | `Bootstrap.swift`（205） | `ESISDatabase.swift`（12,691）＋ `ESISDatabaseInformationSpace.swift`（3,863）＋ `ESISDatabaseIndexingAndSearch.swift`（2,154） |
| 结算 / 消费 | `SettlementConsumption.swift`（560） | `NativeDeclarativeResultContract.swift`（714）/ `SnapshotContract.swift`（920）/ `ManagedContinuation.swift`（576）/ `ISAdmission.swift`（306） |
| 检索 | `InformationLoop.swift`（1,788） | `ESISDatabaseIndexingAndSearch.swift`（2,154） |
| 摘要前缀替换 / 压实 | `SimiGo/Protocol/DigestPrefixCompaction.swift`（331） | `ISContextLedger.swift`（306，内存摘要链＋渲染快照持久化）/ `HTTPServerChat.swift`（4,904，替换门）/ `SimiGo/App/TurnDigestScheduler.swift`（1,315） |
| 推理 | `SimiGo/Inference/NativeMLX.swift`（4,569） | `NativeMLXSessionOperations.swift`（890）/ `NativeMLXPrefixPool.swift`（640）/ `PrefixMemoryPool.swift`（460）/ `LifecycleGates.swift`（673） |
| GGUF | `SimiGo/Inference/ManagedGGUFRuntime.swift`（329） | `GGUFEngineClient.swift`（279） |
| 采集 | `CollectionRunner.swift`（384） | `TranscriptSourceAdapter.swift`（83）→ `Adapters/*` → `TranscriptTailer.swift`（1,850）/ `TurnAccumulator.swift`（724）→ `CandidateInbox.swift`（263）/ `Core/CollectionCandidateInbox.swift`（1,163） |
| 无头 | `SimiGo/Headless/EnvBootstrapEntry.swift`（143） | `LocalBManagementEntry.swift`（686） |

## 4. 按任务阅读路径

- **协议 / API**：`MenuApp` → `Service` → `InformationSpaceRuntime` 或模型宿主 → `HTTPServer` → `HTTPServerMCP` / Chat / Responses → continuation / settlement 入口 → 核心。
- **结算 / IS**：`Bootstrap` → `ESISDatabase` → `SettlementConsumption` → `NativeDeclarativeResultContract` / `SnapshotContract` / `ManagedContinuation`。
- **采集**：`CollectionRunner` → `TranscriptSourceAdapter` → 各 adapter → `TranscriptTailer` / `TurnAccumulator` → `CandidateInbox`。
- **推理 / KV**：`NativeMLX` → `NativeMLXPrefixPool` / `PrefixMemoryPool` → `NativeMLXSessionOperations`；GGUF 走 `ManagedGGUFRuntime` → `GGUFEngineClient`。
- **摘要 / 前缀替换**：`TurnDigestScheduler`（生成＋有界重试）→ `ISContextLedger`（内存摘要链 / 渲染快照暖加载）→ `DigestPrefixCompaction`（检查点边界＋有界 brief）→ `HTTPServerChat` 替换门（覆盖/连续性/轮账校验，bounded fail-open）；阈值与开关在 `SimiGo/Lifecycle/RuntimeTuning.swift`。
- **UI**：`MenuApp` / `StatusBarCoordinator` → `Settings` / `ExecutionStateGraph` / `TurnDigestScheduler`。

## 5. 平台边界

- `ESISDatabase` 的文件身份读取依赖 Darwin POSIX 接口（`realpath` / `lstat` / `fstat` / `open` + `O_NOFOLLOW`）。
- 核心多处使用 CryptoKit；`LOCALBCore` 使用 swift-crypto，保留跨平台路径。
- `HTTPServer` 使用 Network.framework 与 Security；LOCALBCore 提供跨平台 TLS 组件。
- `SimiGo2Experimental` 是 MLX 载体；Protocol 与 App 不 import 该载体。

## 6. 更新

本页随 `refactor/experimental-clean` 2026-12-06 现树重算（170 文件 / 102,705 行）。代码变动后同步重算模块计数，并重新生成 [逐文件字典](FILES.md)；不要只改单条数字。
