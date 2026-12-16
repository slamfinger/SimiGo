# SimiGo 代码骨架入口（CODE_MAP）

**快照**：`main` @ `e7324080`，2026-12-16 现树。
**范围**：产品源码 217 个 Swift 文件 / 107,939 行（排除测试、`tools/` 与 4 个 `Package.swift`）。
**用法**：先读本页建立模块与入口地图，再按任务进入 [逐文件字典](FILES.md)。
**边界**：本页是导航，不替代源码与测试；行为以当前源码为准。
**移植**：Windows / Linux 的目标与缺口见 [PORTABILITY.md](PORTABILITY.md)。

## 1. 模块规模

| 模块 | 文件 | 行数 | 角色 |
|---|---:|---:|---|
| SimiGoRuntimeContract | 37 | 30,187 | ES/IS 语义核心（MLX-free，SQLite；libc 只经 `LibC.swift`） |
| SimiGo2Experimental | 17 | 2,704 | MLX 载体（执行状态、分段引擎、内存前缀身份） |
| ExternalBrain | 2 | 278 | 网关后的可选外部网页来源 |
| SimiGoCollection | 22 | 8,734 | 会话采集与独立导出 target |
| QoderTurns | 1 | 164 | 单文件轮次重建工具（`simigo-qoder-turns`） |
| LOCALBCore | 9 | 6,441 | 局域网信任域（vendored，swift-crypto） |
| SimiGoHeadless | 4 | 400 | 无头 OpenAI 兼容中继（loopback，零第三方依赖） |
| SimiGoHeadlessEntry | 1 | 12 | `simigo-headless` 入口 |
| SimiGoServerEntry | 1 | 134 | `simigo-server` 入口（安装/采集子命令＋`PortableHost`） |
| SimiGoTray | 16 | 4,651 | 非 Apple 的托盘壳（Win32 / StatusNotifierItem）与两平台原生设置窗 |
| SimiGoTrayEntry | 1 | 27 | `simigo-tray` 入口 |
| SimiGo/Protocol/Transport | 6 | 5,429 | 传输接缝：socket 唯一持有层 |
| SimiGo/Protocol/Wire | 10 | 15,728 | 四个 wire 面＋管理面 |
| SimiGo/Protocol/Context | 7 | 1,796 | 规范消息层与摘要前缀压实 |
| SimiGo/Protocol/Continuation | 9 | 1,583 | 准入、结算与分支 |
| SimiGo/Inference/Engine | 8 | 6,194 | 推理载体（MLX / llama.cpp / 云端） |
| SimiGo/Inference/Memory | 3 | 486 | 进程内前缀池与会话缓存元数据 |
| SimiGo/Inference/Policy | 9 | 2,855 | 门、预算、治理与宿主接缝 |
| SimiGo/Inference/Host | 1 | 220 | 无模型的 ES/IS 宿主 |
| SimiGo/Inference/Observe | 3 | 845 | 执行状态投影与进度观测 |
| SimiGo/App | 15 | 7,525 | macOS UI 壳 |
| SimiGo/Headless | 7 | 1,888 | 无头入口（产品引导、LOCALB 管理、非 Apple 宿主与安装器） |
| SimiGo/System | 12 | 4,652 | 系统集成、进程与端口共用层 |
| SimiGo/Model | 11 | 3,246 | 模型身份、目录发现、配置与类型 |
| SimiGo/Lifecycle | 2 | 1,276 | 运行时生命周期 |
| SimiGo/Observability | 3 | 484 | 运行状态与 trace |
| **合计** | **217** | **107,939** | |

## 2. 模块依赖

`SimiGoRuntimeContract` 被 72 个产品文件 import，覆盖 App、Protocol、Inference 与 `SimiGoTray`
（不 import 的是 `SimiGoCollection`、`LOCALBCore`、`ExternalBrain`、`SimiGoHeadless`、QoderTurns 与三个入口 target）：

- App 13 · Continuation 8 · SimiGo2Experimental 6 · Wire 6 · Headless 6 · System 6 ·
  Engine 5 · Model 5 · Context 4 · Policy 3 · SimiGoTray 2 · Transport 2 · Memory 2 ·
  Observability 2 · Host 1 · Lifecycle 1。

其余跨模块 import（按被 import 的目标计）：

```text
SimiGoRuntimeContract ← 72（上列）
SimiGoInferenceHost   ← 34（根包 target：Contract 之外的宿主接缝、策略与类型）
LOCALBCore            ← 12（Engine 4 · Headless 3 · Transport 2 · Wire · Policy · Host）
SimiGo2Experimental   ← 7（Engine 4 · Memory 2 · Host 1）
SimiGoCollection      ← 4（App 3 · QoderTurns 1）
SimiGoSocketTransport ← 4（Transport 2 · SimiGoTray · Headless）
SimiGoHTTPServer      ← 5（SimiGoTray 4 · SimiGoServerEntry 1）
SimiGoTray            ← 2（SimiGoTrayEntry）
ExternalBrain         ← 1（Wire/ExternalResearch）
SimiGoHeadless        ← 1（SimiGoHeadlessEntry）
```

App 只 import Contract / Collection / InferenceHost（宿主接缝），不 import Wire、Transport 与任何推理载体；
`SimiGo2Experimental` 只被推理层（Engine / Memory / Host）import。

## 3. 入口索引

ES/IS 核心文件公共前缀：`Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract/`。
采集文件公共前缀：`Packages/SimiGoCollection/Sources/SimiGoCollection/`。

| 任务 | 入口 | 继续读 |
|---|---|---|
| App 启动 | `SimiGo/App/MenuApp.swift`（344） | `StatusBarCoordinator.swift`（310）→ `SimiGo/System/Service.swift`（1,192） |
| 服务宿主 | `SimiGo/System/Service.swift`（1,192） | `SimiGo/Inference/Host/InformationSpaceRuntime.swift`（220，无模型）或 `Engine/NativeMLX.swift`（3,799）/ `ManagedGGUFRuntime.swift`（315） |
| HTTP | `SimiGo/Protocol/Transport/HTTPServer.swift`（4,207） | `Wire/HTTPServerTools.swift`（2,317）/ `HTTPServerChat.swift`（5,175）/ `HTTPServerCompletions.swift`（792）/ `HTTPServerResponses.swift`（4,167）/ `HTTPServerManagement.swift`（1,854） |
| off-Apple 宿主 | `Packages/SimiGoServerEntry/Sources/SimiGoServerEntry/SimiGoServerMain.swift`（134） | `SimiGo/Headless/PortableHost.swift`（469）→ `PortableLocalEngine.swift`（72）/ `Transport/SocketTransport.swift`（281）/ `Transport/PlatformTLS.swift`（435） |
| 托盘壳（Win / Linux） | `Packages/SimiGoTrayEntry/Sources/SimiGoTrayEntry/main.swift`（27） | `LinuxTray.swift`（251）/ `Win32Tray.swift`（293）→ `TrayPlan.swift`（54）/ `TrayResponder.swift`（275）/ `ShellSettings.swift`（342）→ `LinuxSettingsWindow.swift`（801）/ `Win32SettingsWindow.swift`（712） |
| 安装 / 采集（无 GUI） | `SimiGo/Headless/EngineInstaller.swift`（266）/ `ModelInstaller.swift`（226） | `PortableCollection.swift`（25）→ `MultiFormatCollection` |
| 无头中继 | `Packages/SimiGoHeadless/Sources/SimiGoHeadless/HeadlessRunner.swift`（20） | `LoopbackHTTPServer.swift`（188）→ `OpenAIRelay.swift`（131） |
| ES/IS 启动 | `Bootstrap.swift`（205） | `ESISDatabase.swift`（12,374）＋ `ESISInfoSpace.swift`（4,071）＋ `ESISIndexSearch.swift`（2,153） |
| 结算 / 消费 | `SettlementConsumption.swift`（483） | `DeclarativeResult.swift`（752）/ `SnapshotContract.swift`（920）/ `ManagedContinuation.swift`（576）/ `ISAdmission.swift`（259） |
| 检索 | `InformationLoop.swift`（2,073） | `ESISIndexSearch.swift`（2,153）/ `SegmentationTables.swift`（45） |
| 摘要前缀替换 / 压实 | `SimiGo/Protocol/Context/DigestPrefixCompaction.swift`（334） | `ISContextLedger.swift`（314，内存摘要链＋进程内冻结渲染块）/ `HTTPServerChat.swift`（5,175，替换门）/ `SimiGo/App/TurnDigestScheduler.swift`（1,502） |
| 推理 | `SimiGo/Inference/Engine/NativeMLX.swift`（3,799） | `MLXSessionOps.swift`（459）/ `NativeMLXPrefixPool.swift`（124）/ `PrefixMemoryPool.swift`（329）/ `LifecycleGates.swift`（676） |
| GGUF | `ManagedGGUFRuntime.swift`（315） | `GGUFEngineClient.swift`（292） |
| 采集 | `CollectionRunner.swift`（385） | `TranscriptSourceAdapter.swift`（83）→ `Adapters/*` → `TranscriptTailer.swift`（1,857）/ `TurnAccumulator.swift`（724）→ `CandidateInbox.swift`（263）/ `Core/CollectionCandidateInbox.swift`（1,160） |
| Apple 侧无头 | `SimiGo/Headless/EnvBootstrapEntry.swift`（144） | `LocalBManagementEntry.swift`（686） |

## 4. 按任务阅读路径

- **协议 / API**：`MenuApp` → `Service` → `InformationSpaceRuntime` 或模型宿主 → `HTTPServer` → `HTTPServerTools` / Chat / Responses → continuation / settlement 入口 → 核心。
- **结算 / IS**：`Bootstrap` → `ESISDatabase` → `SettlementConsumption` → `DeclarativeResult` / `SnapshotContract` / `ManagedContinuation`。
- **采集**：`CollectionRunner` → `TranscriptSourceAdapter` → 各 adapter → `TranscriptTailer` / `TurnAccumulator` → `CandidateInbox`。
- **推理 / KV**：`NativeMLX` → `NativeMLXPrefixPool` / `PrefixMemoryPool` → `MLXSessionOps`；GGUF 走 `ManagedGGUFRuntime` → `GGUFEngineClient`。
- **摘要 / 前缀替换**：`TurnDigestScheduler`（生成＋有界重试）→ `ISContextLedger`（内存摘要链 / 进程内冻结渲染块）→ `DigestPrefixCompaction`（检查点边界＋有界 brief）→ `HTTPServerChat` 替换门（覆盖/连续性/轮账校验，bounded fail-open）；阈值与开关在 `SimiGo/Lifecycle/RuntimeTuning.swift`。
- **off-Apple 宿主**：`SimiGoServerMain` → `PortableHost`（读一次 `config.json`＋socket 监听，LAN 即 TLS＋可选 llama.cpp 子进程＋云端上游）→ `HTTPServer` / Wire；拒绝无法服务的模型，不冒名降级。
- **托盘壳**：`simigo-tray` → `LinuxTray` / `Win32Tray` → `TrayPlan`（端口与地址）→ `TrayResponder`（D-Bus 属性与菜单布局）/ `ShellSettings`（同一份 `config.json`）→ `LinuxSettingsWindow` / `Win32SettingsWindow`；安装、下载与采集一律转调宿主的 CLI（`HostCommand`）。
- **无头中继**：`SimiGoHeadlessMain` → `HeadlessRunner` → `LoopbackHTTPServer` → `OpenAIRelay`（只转发到上游，不含 ES/IS）。
- **UI**：`MenuApp` / `StatusBarCoordinator` → `Settings` / `ExecutionStateGraph` / `TurnDigestScheduler`。

## 5. 平台边界

- `SimiGoRuntimeContract/LibC.swift` 是核心唯一的 C 库门；非 Apple 的文件调用由 `WindowsFileSystem.swift` 把合成 fd 映射到 `HANDLE`。
- `Network` 只出现在 `Protocol/Transport/NetworkTransport.swift`；`HTTPServer` 只认 `WireListener` / `WireConnection`（`WireTransport.swift`），由 `NetworkTransport` 或 `SocketTransport` 提供实现。
- `SocketTransport` 的明文构造只收 loopback；LAN 绑定走带 `PlatformTLSContext` 的构造，TLS 由 `PlatformTLS.swift` 进程内终止（Linux 用系统 OpenSSL，Windows 用 SChannel；macOS 走 `NetworkTransport`），没有明文 LAN 端口。
- `Security` 出现在 5 个文件：`NetworkTransport`（仅 Apple 编译）、`HTTPServerTools`（`canImport` 守卫）、`CloudAPIKeychainStore` 与 LOCALB 两件（`canImport` 守卫）。
- `CoreFoundation` 只在 `TypesBridge.swift`、`ManagedGGUF+Slot.swift` 与 `SimiGoCollection/Core/SnapshotSupport.swift` 导入；`CFGetTypeID` 判断共 5 处（4 个文件：另含 `SlotProgressMonitor`）。
- `CryptoKit` 仍写在 3 个产品文件：`InformationLoop` / `DeclarativeResult`（`canImport` 守卫）与 Apple-only 的 `SimiGo2Experimental/PrefixIdentity`；其余加密走 swift-crypto 的 `Crypto`（15 个文件）。
- `MLX` 只在推理层：`Engine/NativeMLX.swift`、`Engine/MLXSessionOps.swift`、`Memory/*` 与 `SimiGo2Experimental`（5 个文件）。
- `SimiGo2Experimental` 是 MLX 载体；Protocol 与 App 不 import 该载体。

## 6. 更新

本页与 [逐文件字典](FILES.md) 随 `main` @ `e7324080`（2026-12-16）现树重算（217 文件 / 107,939 行）。
计数口径：`find SimiGo Packages/*/Sources -name '*.swift' -not -path '*/Tests/*' -not -name 'Package.swift'`，
行数按 `wc -l`；`SimiGoTests/`、`Packages/*/Tests/`、`.build/` 与 `tools/` 不计入。代码变动后同步重算模块计数并重新生成 FILES.md，
不要只改单条数字。
