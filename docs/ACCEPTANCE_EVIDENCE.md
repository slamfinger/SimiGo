# 验收证据索引（2026-12-18）

**性质**：当前状态的证据导航，不是研究记录，也不替代源码与测试。每条只写已经存在、可复核的读数，并标明层级与边界；不复述研究仓的实验过程，不把测试层通过扩大为安装版、第三方 Agent 或跨平台验收。

**用法**：先看本节层级口径，再按条目进入原始记录；引用数字必须带日期与口径。

## 1. 层级口径

| 层级 | 含义 | 原始记录在哪 |
|---|---|---|
| 源码 / 单测 | `swift test` 与 Xcode 测试 | `VeriCarryTests/`、`Packages/*/Tests/` |
| CI | `Open Source CI` 与跨平台车道 | `.github/workflows/`、GitHub Actions 运行记录 |
| 本机安装版 | 装进 `/Applications` 后跑真实请求 | [build 43 打包记录](releases/PACK_v2.2.8-build43_20261218.md)「已验证（本机）」；[build 42 记录](releases/PACK_v2.2.8-build42_20261218.md)；[v2.2.8 发布说明](releases/RELEASE_NOTES_v2.2.8.md) §九（构建 41） |
| 本机多 Agent 客户端 | Codex / ZCode / Qoder 在同一安装版窗口内 | [IS 外部轮次合同](architecture/IS_EXTERNAL_TURN_CONTRACT_20261030.md) §11 |
| 本机大模型操作 | 本机 MLX 模型经受管入口作答 | 本机 `~/.vericarry/logs/native_mlx_trace.log*`；`RealModel*` 测试类 |
| 跨平台发行 | Windows / Linux 包与安装实跑 | [Portable shell ADR](decisions/ADR_PORTABLE_SHELL_20261215.md)「取证」；[RELEASE.md](../RELEASE.md) |

- **本机测试基线**（2026-12-18，提交 `cc634dc4` 的验证记录）：`build-for-testing` PASS；`ResponsesSettlementConsumptionHTTPTests` 12/12、`SettlementConsumptionEntryParsingTests` 1/1；14 组 app-hosted 套件 168 tests / 0 failures（此前 P0 基线的 4 failures 已按 R-42 合同对齐修正并纳入 macOS CI）。
- **重构后复验**（2026-12-18，提交 `203ad99b`，IS/ES 工具层按域拆分后）：`swift test --filter 'MechanicalDigestTests|ISContextLedgerTests'` 41 tests / 0 failures；14 组 app-hosted 套件 168 tests / 0 failures（隔离跑）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `0a9e5289`，HTTPServerManagement 路由按域拆分后）：`swift test --filter VeriCarryHTTPServerTests` 37 tests / 1 skipped（需本机权重）/ 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`--allow-running-instance --cache-write-not-required`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `ed504db1`，ESISDatabase 结算消费/结算摘要两域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `f8b53076`，ESISDatabase 双源依赖/失效域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `34eb00be`，ESISDatabase 源身份/受管续接两域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `0b1ab889`，ESISDatabase 外部根/执行状态写两域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `772be0c2`，ESISDatabase 信息复用/检索记录域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `a2a9a689`，ESISDatabase 会话链接/外部文件索引/旧 JSON 图导入三域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `9a92d7b3`，ESISDatabase 房间关闭/回填与空间分配重试两域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `9884a363`，ESISDatabase 源时间回填与 demand 结算缝两域拆分＋移除退役 MCP IR 适配面后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；12 组 app-hosted 套件（原 10 组＋IRTests/IRNormalizationTests）102 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `41b4532d`，ESISDatabase spaces/房间维护与图读写权威两域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `033764ac`，ESISDatabase IS 载体/依赖区间与 C-stage 失败审计两域拆分后）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `6f74baa2`，ESISDatabase 事务/绑定助手、生产者身份绑定与 as-of 引用拆分后；主文件只剩 schema/迁移）：`swift test --filter VeriCarryRuntimeContractTests` 751 tests / 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `d9c9322e`，HTTPServer 请求解析/参数提取/响应助手从 `HTTPServer.swift` 搬出后）：`swift build` PASS；`swift test --filter VeriCarryHTTPServerTests` 37 tests / 1 skipped（需本机权重）/ 0 failures；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **修复复验**（2026-12-18，提交 `ccd959cc`，`information_demand_conflict` 409 修复：被取代的 demand 在依据回来时复位；relay 路径 IS 读失败降级）：`swift test --filter VeriCarryRuntimeContractTests` 753 tests / 0 failures（含新增 2 例）；12 组 app-hosted 套件（10 组基线＋`InformationPreparationDegradeTests`＋`ResponsesPassthroughTests`）79 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `e25b0888`，`ConnectionContext` 从 `HTTPServer.swift` 搬出到 `HTTPServerConnectionContext.swift` 后）：`swift build` PASS；`swift test --filter VeriCarryHTTPServerTests` 37 tests / 1 skipped（需本机权重）/ 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `5a82d1f6`，SSE 心跳与直写 SSE 传输从 `HTTPServer.swift` 搬出到 `HTTPServerSSE.swift` 后）：`swift build` PASS；`swift test --filter VeriCarryHTTPServerTests` 37 tests / 1 skipped（需本机权重）/ 0 failures；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `7acb3327`，`TranscriptTailer.swift` 按四组件拆为路径访问/游标存储/扫描/尾随主类后）：`swift test --package-path Packages/VeriCarryCollection` 227 tests / 0 failures（`TranscriptTailerTests` 62 / 0）；`swift build` PASS；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `01b5e0ea`，`CollectionCandidateInbox.swift` 的 SQLite 连接/Statement 底层搬到 `Core/CollectionSQLite.swift`、quarantine 流程保持整块后）：`swift test --package-path Packages/VeriCarryCollection` 227 tests / 0 failures；`swift build` PASS；10 组 app-hosted 套件 69 tests / 2 skipped / 0 failures（隔离跑，`passed=true`；首轮因并发运行实例写真实根目录仅 noninterference 检查为 false，复跑 `passed=true`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `c1365afa`，`NativeMLX.swift` 的会话选择纯逻辑与入站转写工具回显归一化搬到 `NativeMLXSessionSelection.swift`（87）与 `NativeMLXToolEchoNormalization.swift`（143）后；主件 3,823 → 3,598 行）：`xcodebuild build-for-testing` PASS；`swift build` PASS；10 组 app-hosted 套件＋`SessionAdoptionTests`/`SessionEvictionSelectionTests`/`SessionOperationLeaseTests`/`SessionEvictionCacheReclaimTests`/`SessionGenerationGateQuiescenceTests`/`SessionGenerationAdmissionTests`/`ToolEchoShapeNormalizationTests` 128 tests / 2 skipped / 0 failures（隔离跑，`passed=true`，tag `phase4-mlx-extract4`）；含 `DigestPrefixSubstitutionTests` 的 185 tests / 2 skipped / 0 failures（该轮因并发运行实例仅 noninterference 检查为 false）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `37966c2b`，`NativeMLX.swift` 的会话续接签名纯逻辑（`isPrefix`/`firstPrefixMismatch`/`messagesMatchForReuse`/`continuityText`/`prefixDiffLine`）搬到 `NativeMLXContinuity.swift`（105）后；主件 3,598 → 3,504 行，4 个 private 助手放宽为 internal，规则本身未改）：`xcodebuild build-for-testing` PASS；`swift build` PASS；10 组 app-hosted 套件＋`SessionAdoptionTests`/`SessionEvictionSelectionTests`/`SessionOperationLeaseTests`/`SessionEvictionCacheReclaimTests`/`SessionGenerationGateQuiescenceTests`/`SessionGenerationAdmissionTests`/`ToolEchoShapeNormalizationTests` 128 tests / 2 skipped / 0 failures（隔离跑，`passed=true`，tag `phase4-mlx-continuity`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `d0877b6d`，`NativeMLX.swift` 的工具 schema 选择（`toolsForChoice`/`makeToolSpecs`/`toSendable`）搬到 `NativeMLXToolSpecs.swift`（66）后；主件 3,504 → 3,451 行，2 个 private 助手放宽为 internal）：`xcodebuild build-for-testing` PASS；`swift build` PASS；10 组 app-hosted 套件＋`SessionAdoptionTests`/`SessionEvictionSelectionTests`/`SessionOperationLeaseTests`/`SessionEvictionCacheReclaimTests`/`SessionGenerationGateQuiescenceTests`/`SessionGenerationAdmissionTests`/`ToolEchoShapeNormalizationTests`/`ToolChoiceSelectionTests` 139 tests / 2 skipped / 0 failures（隔离跑，`passed=true`，tag `phase4-mlx-toolspecs`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `4437a5a1`，`NativeMLX.swift` 的 KV 缓存设置映射 `makeKVCacheConfiguration` 搬到 `NativeMLXKVCacheConfiguration.swift`（60）后；主件 3,451 → 3,398 行，无访问级别变化）：`xcodebuild build-for-testing` PASS；`swift build` PASS；10 组 app-hosted 套件＋`SessionAdoptionTests`/`SessionEvictionSelectionTests`/`SessionOperationLeaseTests`/`SessionEvictionCacheReclaimTests`/`SessionGenerationGateQuiescenceTests`/`SessionGenerationAdmissionTests`/`ToolEchoShapeNormalizationTests`/`ToolChoiceSelectionTests`/`KVCacheSettingsTests` 153 tests / 2 skipped / 0 failures（隔离跑，`passed=true`，tag `phase4-mlx-kvcache`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。
- **重构后复验**（2026-12-18，提交 `b0cd24a3`，`NativeMLX.swift` 的消息形态投影 `diagnosticNormalizedMessages` 与 `assistantToJSON` 搬到 `NativeMLXMessageProjection.swift`（67）后；主件 3,398 → 3,343 行，无访问级别变化）：`xcodebuild build-for-testing` PASS；`swift build` PASS；10 组 app-hosted 套件＋`SessionAdoptionTests`/`SessionEvictionSelectionTests`/`SessionOperationLeaseTests`/`SessionEvictionCacheReclaimTests`/`SessionGenerationGateQuiescenceTests`/`SessionGenerationAdmissionTests`/`ToolEchoShapeNormalizationTests`/`ToolChoiceSelectionTests`/`KVCacheSettingsTests` 153 tests / 2 skipped / 0 failures（隔离跑，`passed=true`，tag `phase4-mlx-msgprojection`）；`release_manifest.py check` 与 `ruling_landings.py` PASS。

## 2. 本机多 Agent 客户端

- **证据**：[IS 外部轮次合同](architecture/IS_EXTERNAL_TURN_CONTRACT_20261030.md) §11「三方真实客户端窗口：Codex / ZCode / Qoder（2026-10-30 13:45–14:01）」。安装版 PID 63514、`:8000`；三家客户端各发一条「你好」并走受管入口。
- **读数**：Codex 用户轮 261→264（`committed`，结算 `D2450577-…` valid/VALID）与 rollout 分析 262→265（`committed`，结算 `0831BE71-…` valid/VALID）；ZCode 263→`53A24744-…` `committed` / valid / VALID；Qoder 258→269 `committed`，答案结算 `27A4CD73-C5BB-4055-8F4C-6802F13DE42D` valid/VALID（14:01:01，墙钟 15 分 03 秒，靠内存前缀池命中完成）。同窗口三条「你好」共享同一 IS 检索块（`replay=1`）。
- **边界**：这是 2026-10-30 的窗口快照，不是对所有客户端 / wire 的长期保证；ZCode / Qoder 的 scope 归因为推断（需 `VERICARRY_TRACE_CLIENT_HEADERS=1` 才能确认）；证据原件路径 `build/a32/three-agent-live-20261030/` 与 `build/a33/qoder-settled-20261030/` 不在仓内（`build/` 未入库）。

## 3. 本机大模型操作

- **本机 trace**：`~/.vericarry/logs/native_mlx_trace.log.1` 中 `route=ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit` 共 82 行 `[PROTOCOL]` 记录（日志时间 2026-12-17 02:46 – 2026-12-18 01:11），经 Responses 受管入口；2026-12-17 03:09–03:10 的一条本机模型请求（`r=206f3e41`，`toolCalls=1`）产出 Codex app 工具调用，随后记录 `mcp__codex_app_read_thread_terminal` 的工具结果。本机库 `chat_messages` 中该模型累计 1,960 行（最后一条 2026-12-17 17:11 UTC）。
- **测试**：`VeriCarryTests/` 的 7 个 `RealModel*` 测试类（`GenerationCompletionRealModelE2ETests`、`ResponsesContinuationRealModelE2ETests`、`ToolEchoContinuationRealModelE2ETests`、`RealModelStreamingCancelRetryE2ETests`、`LiveSessionCeilingEvictionRealModelTests`、`MemoryReliefRealModelTests`、`GGUFManagedEntryRealModelE2ETests`），缺本机权重时 `XCTSkip`，不拿 stub 顶替。
- **边界**：trace 是请求发生时的诊断读数（Release 默认需开诊断日志才有）；样本只代表本机已加载模型与当次配置，不外推到其他模型 / 架构族。

## 4. 跨平台发行

- **GitHub Release**：`v2.2.8-41`（published 2026-12-17T01:24:57Z，target `main`，非 draft / prerelease）共 7 个资产：`VeriCarry-v2.2.8-41-c7578aee.dmg`、`VeriCarry-v2.2.8-41-win-x64.zip`、`vericarry_2.2.8-41_x64-setup.exe`、`VeriCarry-v2.2.8-41-linux-x64.tar.gz`、`vericarry_2.2.8-41_amd64.deb`、`vericarry-2.2.8-41.x86_64.rpm`、`VeriCarry-v2.2.8-41-SHA256SUMS.txt`（覆盖 5 个便携包）。DMG 大小 `23,654,707` bytes、SHA-256 `eed86e3b…f64d` 与 [RELEASE.md](../RELEASE.md) 一致。
- **2026-12-18 复核**：GitHub Releases API 返回的资产 `digest`（sha256）与 [RELEASE.md](../RELEASE.md) 的 DMG 值及 `SHA256SUMS.txt` 的 5 条便携包值逐条一致（DMG `eed86e3b…f64d`、win-x64 `b0be3afa…2cb2`、linux-x64 `420f2d3b…8bb1`、setup.exe `8979bc4d…2a65`、deb `1a3e3bf5…e7c3`、rpm `9ea17c62…e1f6`）。
- **实跑取证**：[Portable shell ADR](decisions/ADR_PORTABLE_SHELL_20261215.md)「取证」记录了 Parallels Windows 11（托盘、设置窗、局域网 TLS）、Ubuntu 24.04 GNOME（托盘、GTK 设置窗）、Fedora 45 / Fedora 43 / CentOS Stream 10 容器根文件系统（`dnf install` → `rpm -V` → host 冒烟 PASS → 托盘无会话总线退出 0 → `dnf remove` 清空），以及 CI 的 NSIS 安装 / 卸载与 deb / rpm 打包断言。
- **本机 build 42 安装版（未上传 Release）**：[build 42 打包记录](releases/PACK_v2.2.8-build42_20261218.md)记录 DMG `VeriCarry-v2.2.8-42-c2297455.dmg`（23,687,114 bytes，SHA-256 `2fca8ee1…3f9c`）装进 `/Applications` 后的真实请求与 MLX 模型输出；GitHub Release 最新发布仍为 `v2.2.8-41`。
- **本机 build 43 安装版（未上传 Release）**：[build 43 打包记录](releases/PACK_v2.2.8-build43_20261218.md)记录 DMG `VeriCarry-v2.2.8-43-7ae3e422.dmg`（23,649,785 bytes，SHA-256 `13ffd0ce…56d8`）装进 `/Applications` 后的真实请求（含 409 修复的实机读数：同会话同路由 5 轮 `completed`、0 次 `REJECT`）；GitHub Release 最新发布仍为 `v2.2.8-41`。
- **CI**：最近一次 `Open Source CI` 成功运行为 run `50270979963`（head `6bf73076`，2026-12-18），覆盖工具层拆分、code-map 快照、打包记录修正、LOCALB 就绪探测竞态修正与验收证据更新。此前同主线的一次运行 `50257010359`（head `90dbf499`）仅因 `LOCALBRequestAuthWiringTests.testConnectionCapRefusesExcessAndReleasesIncompleteRequestSlots` 的就绪探测竞态失败（4 条断言，与 run 44562670568 同签名）；测试侧修正见 `2917448a`（探测等待服务端关闭后再返回），本地 secure lane 28/28 × 3 轮通过。2026-12-18 晚在该修正之上用当前树的隔离测试宿主复跑 5 轮：`LOCALBRequestAuthWiringTests` **28/28 × 5（140 用例，0 失败）**，每轮约 24s。
- **边界**：[RELEASE.md](../RELEASE.md)「本版未包含」列出的项仍按原件（Developer ID 签名 / 公证、全新机器零配置首启、x86_64 Fedora / RHEL 实跑、人工鼠标点击与面板图标视觉外观等）。

## 5. Digest 与语义充分性

- **渲染层读数**：[README](../README.md)「证据边界」表格（2026-12-14 23:58 复算：历史 −49.4% / 被替换元素 −64.3%；22:11 快照为 −49.5% / −64.4%；均为字符口径）。只宣称渲染层的量，不宣称 KV 命中、TTFT、速度或成本；口径见 [Digest 读数 ADR](decisions/ADR_DIGEST_METRICS_20261214.md)。
- **机制与测试**：机械摘要 + L3 source carrier（`TurnDigestText.sourceCarrier` / `digestWithSourceCarrier`，carrier 字段为 `source_id / version / status / supersedes / value`），源码在 `Packages/VeriCarryRuntime/Sources/VeriCarryRuntimeContract/TurnDigest.swift`；测试见 `TurnDigestSearchTests`、`TurnDigestReceiptTests`、`DigestPrefixSubstitutionTests`、`DigestPrefixCompactionPureTests`。
- **充分性边界**：[Open Problems](knowledge/open-problems/README.md) 第 15 条未关闭：研究仓 R-25（2026-12-10）已把 L3 九格线的「9/9」判为不可用证据；**充分性目前无自动检查**，本仓不宣称充分性。
- **研究仓 2026-12-12 的 100 轮实验**（`ES-IS-research:docs/research/prefix/DIGEST_SUFFICIENCY_100TURN_20261212.md`，未裁定）：100/100 轮落摘要，渲染 23,430 字符，上游实收 96,061 tokens；字面键覆盖 27/29；needle 召回 29/29（按键的 nth-match 裁定后）。仍开着的缺口：答案体 / 工具腿独有且不可推导的事实、token 墙、生产 normal 路径的 IS 块、模型准入。这些是研究 / 产品策略问题，**本仓尚无对应裁定，不据此改产品代码**。

## 6. 不宣称

- 不把测试层通过扩大为安装版、第三方 Agent 或跨平台验收。
- 不宣称 Digest 的语义充分性；只引用带口径的渲染层读数。
- 不把 2026-10-30 的三客户端窗口外推为所有客户端 / wire / 版本的长期结论。
- 不把历史研究读数（含已判不可用的 9/9 线）当作当前产品证据。
