# IS 外部轮次数据契约（2026-10-30）

**性质**：外部轮次的数据层合同与检索资格规则；当前产品调用方是 Qoder 采集桥（§3.1.1）。
它不是云端代理能力说明：VeriCarry 不代任何外部 provider 发请求。
**权威实现**：`Packages/VeriCarryRuntime/Sources/VeriCarryRuntimeContract/ESISDatabase.swift`。
**阅读边界（2026-11-05 复核）**：

- §1–5 是**来源无关**的存储合同：它约束「怎么把一条外部轮次写进 IS」，不约束「外部轮次从哪个口进来」。代码入口与合同测试仍在；2026-11-06 起产品侧调用方是采集桥（§3.1.1）。
- 云端代理**转发**（`forwardToRemote`）与 HTTP 自动捕获已删除；§3.1 的转发流程、§3.2 的 `[REMOTE_IS]` trace、§6 的转发 E2E 只作历史说明。删除的是入口，不是合同。
- §9–11 是 2026-10-30 的特定客户端 / 安装版窗口快照，不是当前安装版状态，也不能外推到其他版本或所有 Agent；采集桥的验收必须独立取得，不能拿 §9–11 的读数代替（见 §8）。
- 本文中的“可检索”仅指 turn_state='committed' 的 chat 行可进入 InformationLoop 检索输入；不等于该内容已具备跨请求答案复用资格，更不等于已完成 ES continuation 消费验收。

**边界**：本文只记录产品代码与测试层已经成立的事实。真机验收读数另见
`ES-IS-research:docs/research/prefix/managed-kv-restore-20261026/ACCEPTANCE-20261026-BUILD-97043902.md`
（测试层读数不写入该文件）；W4、Agent 分类取证等未关闭项见 §8。

**状态（2026-11-06）**：云端代理已从源码树删除 —— `RemoteOpenAIRuntime`、
`RemoteOpenAIBackend`、`forwardToRemote`、`HTTPServerRemoteIS.swift`（其中的请求/回答提取与
自动外部轮次捕获路径）一并移除。**删掉的是唯一的自动入口，不是合同**：
`recordExternalTurn` / `recordExternalResponse` / `verifyExternalTurn` 一字未改，
数据层合同测试仍在。2026-11-06 起采集桥是这套合同的第一个产品调用方（§3.1.1）。

本文因此分成三层，请勿混读：

- **仍成立的数据合同（来源无关）**：§1 的三种状态、§2 的 schema v16 与
  `source_kind` / provenance 列、§3.3 的内部记账、§3.4 的本地重试不收养外部行、
  §4 的并发不变量、§5 的检索资格。
- **当前产品入口**：§3.1.1 的采集桥（transcript → 外部轮次）。
- **已删除的代理入口（历史机制）**：§3.1.2 的转发流程、§3.2 的 `[REMOTE_IS]` trace、
  §6 的转发 E2E。仅保留为历史行为的描述，供读历史行时对照。

## 1. 三个状态是三个问题

历史外部 API 轮次可以只被记录，也可以完成结算并进入检索输入。把「入库」「结算」「可检索」
当同一个开关是此前 Codex 污染事件的根因之一，因此三者分开定义：

| 状态 | 含义 | 载体 |
| --- | --- | --- |
| 已记录 recorded | 文本与来源已落库，任何检索都不会选中它 | `chat_messages.turn_state='recorded'` |
| 已结算·已验证 committed | 该请求两行（用户/回答）都到齐，且回答被判定完整 | `turn_state='committed'` + `verified_at` |
| 可检索 retrievable | 在 committed 之上，还要通过消费方的范围/来源/依赖检查 | `chatIndexRows(sessionIDs:)` 等只读 committed |

已记录不等于可检索：`chatIndexRows` 只 SELECT `turn_state='committed'`
（`ESISDatabase.swift:3069` 起，条件在 `:3076`）。在途文本可以被记录，
但不会因为「已经在数据库里」就成为另一个并发请求的已结算知识。

## 2. Schema（迁移 v16，`vericarry-external-turn-provenance-v16`）

`chat_messages` 新增列，全部追加、不重写历史行：

| 列 | 类型 | 语义 |
| --- | --- | --- |
| `source_kind` | TEXT NOT NULL DEFAULT `'local'` | `local` / `external` |
| `source_provider` | TEXT NULL | 来源标识：转发期为 `openai-compatible`，采集期为来源 agent 名（当前 `qoder`） |
| `request_id` | TEXT NULL | 生产方请求身份，同一请求的用户/回答两行共享 |
| `verified_at` | TEXT NULL | 结算发生时刻 |

旧行默认 `source_kind='local'`，原有 `turn_state` 保持不变；v16 不做回填、
不做语义改写。新增索引 `idx_chat_messages_request`、`idx_chat_messages_source`。

`turn_state` 取值：`pending` / `recorded` / `committed` / `internal`。
`internal` 是「保留但不参与结算」的终态（见 §3.3）。

## 3. 写入与结算规则

### 3.1 写入规则（与入口无关）

三个方法就是全部写入面，任何入口都只调用它们：

1. `recordExternalTurn`：写用户行 `turn_state='recorded'`（`internalOperation` 声明则写
   `internal`）。同 `(session_id, request_id)` 已存在用户行时返回既有行，不追加。
2. `recordExternalResponse`：写回答行，同样 `recorded`（或 `internal`）。
3. `verifyExternalTurn`：要求两侧都在，把该 `(session_id, request_id, source_kind='external')`
   下 `turn_state='recorded'` 的两行改为 `committed` 并写 `verified_at`；只更新 `recorded` 行，
   重复调用幂等。「两侧都在」是提交条件，不是入口条件。

`recorded` 这一步与入口无关：它表达「已入库、未验证」，不是「转发中」。转发入口是
「请求先到、答案后到」，所以会停在 `recorded`；采集入口是「两行同时到手」，record 完
立即 verify 即可，合同不需要分叉。

### 3.1.1 采集入口（2026-11-06 起的产品调用方）

> 本地 agent（Qoder 等）的会话是它**用自己的云端 API** 产生的：VeriCarry 没有发那个请求，
> 也没有那次执行的状态。因此采集桥按外部轮次合同落库，**不借 ES 结算通道**——事后给一次
> 外部调用补一个 ES，就是把观测冒充执行。

入口是**一次性导入**：选目录 → 扫到不再读出字节 → 释放 lease 结束。它不是常驻 tail；
之后的新会话由 agent 自己走 MCP（§3 方式 B）进 IS。

`VeriCarry/App/ExternalTurnSink.swift`：

判据是**答案完整 + 问答绑定成立**，不是「归因是否完美」：采集的是已经结束的历史，
`recorded` 原本的用途（防止在途文本被并发请求当成记忆）在这里不存在。

| 候选 disposition | 写法 | 落到的状态 |
| --- | --- | --- |
| `eligible` | 两行 + verify | `committed`，可检索 |
| `requiresReview(.fileOrderAfterCompaction)` / `(.fileOrderNoChain)` | 两行 + verify | `committed`，可检索 |
| `deferredAutoTurn(.queuedCommand)` | 两行 + verify | `committed`，可检索 |
| `requiresReview(.interrupted)` | 两行，不 verify | `recorded`，入库不检索 |
| `deferredAutoTurn`（续跑 / 通知 / 回调） | 两行，不 verify | `recorded`，入库不检索 |
| `internalRecord`（子代理 / 侧链） | 两行，`.internalOperation` | `internal`，只留审计 |

不检索的两档各有一条理由：被打断的回答是残缺的，agent 自造的「继续 / 通知 / 回调」
不是对话。压缩导致的 parent 链断裂不属于这两类——同一 segment 内 anchor 之后紧跟的
终答仍是文件事实。

归因关系只有三态：`parentChain` / `fileOrderAfterCompaction` / `fileOrderNoChain`。
无绑定的回答走 `.orphanAssistant`，不产生轮次，也就不存在第四种 disposition。
原先的 `unattached` 是从未可达的枚举值（`resolveRelation` 没有任何路径产出它），
已删除：问答要成对才成立，IS 里没有「孤儿轮次」这种行。

- `session_id` = `qoder:<project>/<session>`，与本地会话共用同一个信息空间。
- `request_id` = `SourceIdentity.operationKey`（源类型 / 会话 / 轮次 / 消息 / 修订的摘要），
  重投同一候选只会读回既有行，不追加。
- `source_provider` = `qoder`。
- 采集器只读 transcript；写入面仅 `$VERICARRY_HOME/vericarry.sqlite3` 的 `chat_messages` /
  `information_items` 行，不写 `is_objects` 之外的新载体，也不新增路由。
- 非轮次事件（基线、无答案闭合、解析失败、孤儿、压缩）没有问答对，不写 IS：它们是采集器的
  诊断，不是信息。

### 3.1.2 转发入口（`forwardToRemote`）——历史机制

> **历史机制（已删除）**：以下转发流程随云端代理一并移除。当前源码树中不存在
> `forwardToRemote`、不存在 `HTTPServerRemoteIS.swift` 的提取/捕获路径；
> `VeriCarryTests/RemoteISForwardingTests.swift` 随之退出。本节保留为历史行为的描述，
> 供读历史 `source_kind='external'` 行时对照。

对 `POST /v1/chat/completions`、`/chat/completions`、`/v1/completions`、
`/completions`、`/v1/responses`（仅当 `remoteBackend != nil` 时走转发）：

1. **转发前** `beginExternalTurn`：从请求体抽取用户文本，写用户行
   `turn_state='recorded'`。写库失败不影响客户端请求。
2. 上游返回后 `finishExternalTurn`：抽取回答文本；只有
   `completed == true` 且文本非空才调用 `verifyExternalTurn`。
3. `verifyExternalTurn` 要求该 `(session_id, request_id, source_kind='external')`
   的用户行与回答行都存在，然后把 `turn_state='recorded'` 的两行改为
   `committed` 并写 `verified_at`；只更新 `recorded` 行，重复调用幂等。

「完整」的判据按 wire 区分：

| wire | 非流式 | 流式 |
| --- | --- | --- |
| chat / completions | `finish_reason != "length"` | 收到 `[DONE]`；`length` 结尾不结算 |
| responses | `status` 缺省或 `"completed"` | `response.completed`；`incomplete/failed/error` 不结算 |

HTTP 状态不在 2xx 时不结算。流式捕获上限 8 MiB，超限则不结算（用户行保持
`recorded`）。

### 3.2 未结算的三种留痕（历史机制）

`[REMOTE_IS]` trace 逐条说明发生了什么，便于回放。该 trace 随代理转发路径一并移除：

- `recorded=user request=… session=…`
- `recorded=answer_absent …`（回答侧没有可结算文本）
- `recorded=answer_unverified …`（回答文本有，但被判不完整）
- `verified=1|0 …`（`1` 表示该请求的两行已提交）
- `record_failed=open_db|user|answer …`（写库失败，不影响转发）

### 3.3 内部记账（`internalOperation`）

数据层 API 接受显式的 `eligibility: .internalOperation`，并将用户/回答行都以
`turn_state='internal'` 落库；文本保留可审计，`verifyExternalTurn` 对它返回 0 行变更，
不会成为可检索知识。

**调用通道边界**：当前 `/v1/chat/completions` 本地受管路径仍解析
`metadata.vericarry_request_scope` / `client_metadata.vericarry_request_scope` /
`X-VeriCarry-Request-Scope`，并将结果用于本地聊天轮次的 `commitChatTurn`。
这不等于旧代理的外部轮次捕获仍存在：这些字段不会因此调用
`recordExternalTurn` / `recordExternalResponse`，也不恢复云端 API 转发。
本节测试直接调用外部轮次数据层 API，不能证明外部 Agent 可通过 HTTP 将结果写入这组
外部轮次行；MCP 外部结果接入属于另一条显式 ES 生命周期合同（见
[Agent 接入说明](../AGENT-ACCESS.md) §3）。

数据层合同测试：`ExternalTurnContractTests` 中的
`testInternalOperationIsKeptButNeverPromoted` 与
`testInternalOperationStaysOutOfRetrievalBesideCommittedHistory`。原真实 HTTP 转发测试
`testInternalDeclaredForwardedTurnIsKeptButNeverPromoted` 随代理路径移除；
当前保留的是数据层断言，不是 HTTP E2E。

### 3.4 本地重试不收养外部行

`lastUserMessage` 只取 `source_kind='local'` 的最近用户行（`ESISDatabase.swift`
中该查询的 `source_kind='local'` 条件）。外部行属于另一个生产方的请求身份，
本地轮次的 retry 复用不得采纳或提升它。

数据层测试 `testLocalRetryReuseNeverAdoptsAnExternalRow` 验证：同一会话中存在外部
`recorded` 用户行时，本地同文请求创建独立行；本地提交不会提升外部行。该测试证明
数据层隔离，不证明当前产品存在外部请求生产调用方。

## 4. 并发不变量

- 结算键是 `(session_id, request_id, source_kind='external')`，不是「最近一行」：
  一个请求的在途文本不可能被另一个请求的结算顺手提升。
- `verifyExternalTurn` 要求两侧都在，单边在途（只有用户行）不会提交。
- 测试（`ExternalTurnContractTests`）：
  `testVerifyingOneRequestNeverPromotesAnotherInFlightTurn`、
  `testVerificationRequiresBothSidesOfTheRequest`。

## 5. 检索资格

`committed` 只是「这一行自己的事实」。某次请求能否消费它，还要看该请求的范围：
`chatIndexRows(sessionIDs:)` 按会话取 committed 行，`InformationLoop.resolve`
在其上做查询匹配。内部记账行（`internal`）与在途行（`recorded`）在数据层就被排除。

## 6. 端到端链路（历史机制；当前保留数据层合同测试）

**已退出**：`VeriCarryTests/RemoteISForwardingTests.swift` 曾用真实 `HTTPServer` + 真实
`forwardToRemote` + loopback 桩上游验证转发链路（完整回答提交、流式 `[DONE]` 提交、
`finish_reason='length'` 不提交、internal 声明不获检索资格）。该文件与被测的转发路径
一并删除，不再有 E2E 覆盖。

**仍保留**：`Packages/VeriCarryRuntime/Tests/VeriCarryRuntimeContractTests/ExternalTurnContractTests.swift`
（数据层合同测试）覆盖数据层后果 —— 记录/结算两行、`verified_at`、并发不变量、
内部记账不被提升。这些是历史外部轮次存储合同的兼容性守卫。

数据层测试不写真实 `~/.vericarry`；App 层的隔离注入条件
（`VERICARRY_HOME` / `VERICARRY_CACHE_ROOT` / `VERICARRY_STATE_GRAPH_STORE` 缺失即 `XCTSkip`）
同样适用于其余 App 侧套件。

## 7. 未覆盖面（当前实现的已知空洞）

以下三条属于代理捕获时代，捕获路径已删除，不再是当前实现的空洞：

- `GET /v1/models` 不产生轮次，不捕获。
- 只有工具调用、没有文本的响应：回答侧没有可结算文本，用户行保持 `recorded`。
- 捕获上限 8 MiB 之外的流式响应不结算（用户行仍 `recorded`）。

仍然成立：

- 外部轮次与 ES/KV 复用契约（结算消费边）尚未接线：本契约只覆盖 IS 留存与检索资格。
- `chatIndexRows` 仍为模块内 API；应用层只能经 `InformationLoop` 观察可检索性。

## 8. 未关闭项

- **采集桥这条生产调用链的 E2E 尚未取得**：§1–5 的合同由源码与隔离数据层测试支持，
  采集侧有 `VeriCarryTests/ExternalTurnSinkTests.swift`（三档落库、重投不追加、
  跨会话可引用）；但「真实 Qoder transcript → 采集器 → sink → 检索命中」的整链
  安装版读数还没取。§9–11 的窗口读数验的是相邻的本地受管路径，**不能代替这条链的验收**。
  在取得该读数之前，不得声称 collection → IS 已端到端验收。缺的是证据，不是链路。
- Agent 分类取证（用户对话 / 后台 rollout / 工具调用 / 内部记账分别的
  发送、落库、检索行为）为路线 01。其中「请求实际发送了什么」已在 §9
  取到客户端侧证据；「服务端收到什么 / IS 存了什么 / 注入了什么」仍需安
  装版窗口（见 §9 末）。
- W4 预算门与 #138 样本污染是独立问题，本文不涉及、也不因本文改动而关闭。

## 9. 客户端请求通道实证（2026-10-30，路线 01 第一步）

用本机回环 stub（`build/a30/capture/stub.py` / `stub_tool.py`）+ 隔离
`CODEX_HOME`（`build/a30/codex_home_capture`）让**真实 Codex 客户端**
`/Applications/Codex.app/Contents/Resources/codex`（0.133.0）直接发请求，
记录原始头部与请求体到 `build/a30/capture/requests*.jsonl`。不经过模型、
不经过安装版、不写真实 `~/.codex` 与 `~/.vericarry`。

**实际发出的通道（两次捕获完全一致）**

| 通道 | 值 |
| --- | --- |
| `POST` 路径 | `/v1/responses`（`wire_api = "responses"`，`stream: true`） |
| 头部 `originator` | `codex_exec`（二进制内另有 `codex_cli_rs` / `codex-tui` / `codex_vscode`，并受 `CODEX_INTERNAL_ORIGINATOR_OVERRIDE` 覆盖） |
| 头部 `user-agent` | `codex_exec/0.133.0 (Mac OS 27.0.1; arm64) …` |
| 头部 `session-id` / `thread-id` | 会话 UUID |
| 头部 `x-client-request-id` | 同会话 UUID |
| 头部 `x-codex-window-id`、`x-codex-beta-features` | 存在（值不含身份语义） |
| 头部 `x-codex-turn-metadata` | JSON：`session_id`、`thread_id`、**`thread_source`**、`turn_id`、`sandbox`、`turn_started_at_unix_ms` |
| 体 `client_metadata` | `{"x-codex-installation-id": …}` |
| 体 `prompt_cache_key` | 会话 UUID |
| 体 `store` | `false` |

**没有的东西**：核心二进制与 `app.asar` 里都**不存在**
`vericarry_request_scope` / `x-vericarry` / `request_scope`（grep 计数 0）。
即 Codex Desktop 当前版本**不会**作 §3.3 意义上的 internal 声明；任何
「把 Codex 后台轮判为内部记账」都不能依赖客户端声明，只能来自服务端可
观测通道（`originator`、`x-codex-turn-metadata.thread_source`、UA）或
带外登记。

**已取到的三类（可回放）**

1. 用户对话轮：1 次 `POST`，`input` 为 3 条 message，`thread_source=user`
   （`build/a30/capture/requests.jsonl`）。
2. 工具轮：同一 `turn_id` 连续 2 次 `POST`；第 2 次 `input` 里追加
   `function_call` + `function_call_output`（工具输出原样回到 wire），
   `thread_source` 仍为 `user`（`requests_tool.jsonl`）。
3. Review 子代理轮：`codex review --uncommitted`，1 次 `POST`，
   **`thread_source=subagent`**，且 `x-codex-turn-metadata` 多出 `workspaces`
   （含 `latest_git_commit_hash`、`has_change…`）（`requests_review.jsonl`）。

**`thread_source` 的取值词汇（同一二进制）**

- app-server 协议侧 `SessionSource = { "custom": … } | { "subAgent": … } |
  { "internal": … } | { "subagent": … }`；子代理细分为 `subAgentReview` /
  `subAgentCompact` / `subAgentThreadSpawn` / `subAgentOther`。
- wire 实测值：`user`、`subagent`。
- 含义：**客户端自带的来源分类里就存在 `internal`**。因此「内部记账」这类
  轮次可以由 `thread_source` 直接区分，不需要 VeriCarry 自造声明头；但该值
  在真实后台轮上的出现仍需安装版窗口取证（§8）。

**尚未取得**：后台 rollout / 内部记账两类在真实客户端上的 `thread_source`
取值（需触发 Codex 自身的后台轮），以及服务端收到什么、IS 存了什么、检索
注入了什么（需装 a30 包 + 手动起服务 + `VERICARRY_TRACE_CLIENT_HEADERS=1`）。
`build/a30/candidate_identity.json` 为对应安装包身份。
- W4 预算门与 #138 样本污染是独立问题，本文不涉及、也不因本文改动而关闭。

## 10. 服务端第一份真机读数：并发 2 + 取消 + 提交（2026-10-30 03:50–03:56）

安装 a30（exe `0ff340bc…`）、菜单栏起服务后，出现一次真实客户端窗口。原始证据在
`build/a30/evidence/live-20261030-0350/`（日志快照 + 只读库快照 + README）。
该窗口**未开** `VERICARRY_TRACE_CLIENT_HEADERS`，故只有服务端侧，没有客户端请求头。

| 问题 | 读数 |
| --- | --- |
| 服务端收到什么 | 两条 `POST /v1/responses`、`stream=true`、`agent=default`、scope 分别是 `01a18936-c772…` / `-c678…`；`promptTokens` 9,571 / 13,620 |
| IS 存了什么 | id 244（c772，3,616 B）与 245（c678，6 B）两条 `user`、`turn_state=pending`、`source_kind=local`、`source_provider`/`request_id` 为 NULL，正文在 `is_objects` |
| 检索注入了什么 | `[IS] contextInject` 两条按 scope 分开：`c772 index=2 bytes=5012`、`c678 index=3 bytes=589`，均 `replay=0`；各落一条 `is-retrieval` 结算 |
| 在途是否污染他人 | 否。c772 于 03:51:01 `peerClosed` → `CANCEL` → `cancelCommitSkip` → `poisonedSessionEvict`，从未 `committed`/结算；c678 独立完成 |
| 结算 | 只有跑完的那条：245/246 转 `committed`（03:56:06），答案结算 `18EA8656…` `VALID`/`valid` |
| 可检索（下一轮） | **未观测**：本窗口没有同 scope 的后续轮，`replay=1` 未出现 |
| W4 | `skip_record reason=model_warmup` 仍在，样本未记录；与本表其它行无关 |

两条新事实（需裁定，不在本文范围内自行关闭）：

1. **取消的本地轮没有终止态**：id 244 至今仍为 `pending`。fail-closed 成立
   （普通检索只读 `committed`），但行状态不再反映「该请求已死」。
2. **本地路径不写 `request_id` / `source_provider`**，而外部转发路径
   （`recordExternalTurn`）会写。路线 02 要求的「请求身份」目前只在外部路径成立。

## 11. 三方真实客户端窗口：Codex / ZCode / Qoder（2026-10-30 13:45–14:01）

证据：`build/a32/three-agent-live-20261030/`（两段 trace + 只读行导出 + 结算导出 + 哈希）。
安装版 PID 63514、`:8000`；05:14 suspend → 13:46:04 冷加载 5.7 s。owner 在三个客户端各发一条「你好」。

### 11.1 首快照（13:53:41）

| 问题 | 读数 |
| --- | --- |
| 服务端收到 | 5 条 user 行、4 个 scope：Codex `01a18b57-ec36…`（「你好」+ rollout 分析）、`01a18b57-ede4…`（标题生成）、`session_756b…`（chat.completions，5 条消息，30,501 tok）、`info-beec0a…`（无身份 chat.completions，2 条消息，26,437 tok，6+ 次重试） |
| IS 存了 | 全部 `turn_state=pending`、`source_kind=local`、`agent=default`、无 `request_id` |
| 检索注入 | 三条「你好」共享同一 685 B 块（`replay=1`）；Codex 标题生成 5,012 B、rollout 分析 4,652 B |
| 结算 | 时点 0 条 answer settlement；Qoder 家族 60 s 取消（13:46:58 / 13:48:01 / 13:49:28 / 13:53:29） |
| W4 | `gate=withdrawn … action=admit`，无 503 |

### 11.2 复快照（13:54–13:56）：两家完成并结算，结论更正

首快照的「0 条 committed」只是时点事实，后续读数如下（`chat-rows-258-266.csv`、
`settlements-window-2.csv`、`trace-segment-2.log`）：

| 行 / 结算 | 事实 |
| --- | --- |
| 263 + `53A24744-…` | ZCode assistant「你好！有什么可以帮你的吗？」`committed`；valid / VALID / state `chat-197fe008` |
| 264 + `D2450577-…` | Codex ec36 assistant `committed`；valid / VALID；user 261「你好」随之 committed |
| 265 + `0831BE71-…` | Codex ec36 rollout 分析回答（224 tok）`committed`；valid / VALID；user 262 随之 committed |
| 258 | Qoder 仍 `pending`（13:54:55、13:55:52 `peerClosed`/`DETACH`） |
| 260 | Codex 标题生成仍 `pending`（13:54:35 `generation_contended` 分离） |

- **ZCode 没有 60 s 看门狗**：`r=cc65fc`（30,501 tok，`s=sessio`）13:46:07 起，13:54:12 prefill
  30501/30501，`ttft=434214 ms`、`stop=complete`、genTokens=8，13:54:15 completed。预算门同样
  先 `reject_estimated estMs=159173` 再 `action=admit`。→ 60 s 只属于 `s=openai` 家族。
- **Qoder 的前缀复用成立但无人接收**：13:47:01 `memPoolCapture tokens=24408` 伴
  `cancelPrefixUnproven captured=24408`；13:55:41 同一 26,437 tok 重试在已断连请求上
  `memPoolHit matchedTokens=24408`；13:55:52 `generation_contended` 分离 → `cancelCommitSkip`
  → `memPoolCaptureRefused (rows 26439 ≠ ledger 0)`；13:55:53 下一重试 `sessionAdopt own=transfer`。
  → 客户端已放弃，258 无 committed。
- **Codex 标题生成走的是失败分离路径**（不是客户端取消）：`memPoolCaptureRefused rows 9567 ≠ ledger 0`。
  其 demand `733c15b3…` 已 `RESOLVED` 并落 `is-retrieval` 结算，但 turn 仍 `pending`：
  **检索结算 ≠ 轮次结算**，两者在库里是分离的。

复快照计数：`settlements` 276（+3：2 条 answer + 1 条 is-retrieval 复用）、`retrieval_settlements` 177、
`information_reuse_events` 1（无新增）。

新增三条事实（需裁定，不在本文范围内自行关闭）：

1. **后台轮与用户轮同权已实证**：rollout 分析（262→265）按普通轮 `committed` 并签发 VALID 结算，
   与用户轮（261→264）无差别；客户端不声明 `vericarry_request_scope`（#139），服务端不读
   `thread_source` → 检索资格当前只由 `turn_state` 一道门决定。
2. **检索结果跨会话共享**：「你好」的两条 demand（`19be…` Qoder、`3633…` 后续复用）均无需新候选即可
   `RESOLVED`；demand id = SHA256(query + keywords + 候选集摘要 + stale)、不含 session
   （`InformationLoop.swift:231-251`）。`chatSessionIDs` 只过滤 chat 行。
3. **完成时长与客户端看门狗决定结局**：ZCode 434 s 完成（无看门狗）、Qoder >100 s 冷 prefill 被
   60 s 取消、Codex 后台轮被 `generation_contended` 分离——三家同窗口的命运差异来自协议/调度，
   不来自 IS 资格。

### 11.3 Qoder 最终结算（14:01:01）：15 分 03 秒后，靠前缀池命中完成

证据：`build/a33/qoder-settled-20261030/`（14:00:09–14:02:55 trace 段 + 行/链导出 + 哈希）。

| 项 | 读数 |
| --- | --- |
| user 行 | 258 `committed`（13:45:58，6 B「你好」） |
| assistant 行 | 269 `committed`（14:01:01，42 B「你好！有什么我可以帮你的吗？」） |
| 答案结算 | `27A4CD73-C5BB-4055-8F4C-6802F13DE42D`，`VALID`/`valid`，14:01:01.910 |
| 检索结算 | demand `20bd247e…` → `is-retrieval:20bd247e…`，14:01:01.818 |
| 墙钟 | 13:45:58 → 14:01:01，**15 分 03 秒** |

- 首轮与多次 60 s 取消均未产出（§11.1）；结算发生在最后一次重试：
  14:00:43 `DETACH stop=1 … generation_contended` → 14:00:49 `memPoolHit matchedTokens=24408/26437`
  → 14:01:01 `mode=cross-session cacheHitTokens=24408 cacheEff=0.92 promptTokens=2029 ttft=12409ms
  genTokens=8 stop=complete` → `RELEASED r=f196a0 s=openai reason=completed`。
  → #136 内存前缀池把该轮从「26,437 tok 冷 prefill」压到 2,029 tok，第一次让 `s=openai` 家族在
  看门狗内完成并结算；§11.2「Qoder 无人接收」应限定为 13:56 时点。
- 14:01:01.822 / 14:01:07.548 两条后台标题/建议请求（scope `info-268f68b3…`、`info-b209bd…`）
  分别复用 `A36A7F4F…` / `2DB5CC75…`（`model_calls=0`），来源结算生成于 2026-10-29；
  本次各新增一条 `committed` assistant 行（268 `{"title":"打招呼"}`、270 `NO_SUGGESTION`）。
  **未裁定**：同 query 跨天/跨 scope 复用标题与建议答案、以及重复后台行进入可检索集是否合格
  （关联 #124/#125/#126）。

### 11.4 可检索资格：当前实现只由 `turn_state` 一道门决定

`chatIndexRows`（`ESISDatabase.swift:3069-3077`）的 SQL 只有
`WHERE c.turn_state='committed'`，不带 role、`source_kind`、前台/后台或 Agent 条件；
`sessionIDs` 参数只做 scope 过滤。demand id 不含 session（§11.2 第 2 条），
所以命中还可跨 Agent 复用。

| 轮次类别 | 入库行 | 结算 | 可检索 |
| --- | --- | --- | --- |
| 用户对话（259/263、261/264、258/269） | 是 | VALID | **是**（committed） |
| 后台 rollout 分析（262/265） | 是 | VALID | **是**（与用户轮同权） |
| 后台标题生成（260） | 是（pending） | 无轮次结算 | **否**（pending） |
| 工具调用中间轮 | 不落库（P2，a31） | 不签发 | 不适用 |
| 后台标题/建议复用（268/270） | 是 | 复用既有 VALID | **是**（committed） |

即当前三态映射为：已记录 = 行存在（含 pending）、已结算 = `settlements` 行、
可检索 = `turn_state='committed'`。**持久化资格与检索资格的分离尚未实现**——
这正是路线 02 要补的合同，不是本窗口的既有行为。

**未覆盖面**：ZCode/Qoder 各自的 scope 归因为推断（前者带显式会话名与 5 条消息，后者无身份、
26.4k 脚手架与既往 Qoder 读数接近）；确认需一次 `VERICARRY_TRACE_CLIENT_HEADERS=1` 窗口。
复快照时（13:56）Qoder 258 与标题生成 260 均无 committed；258 已于 14:01:01 结算（§11.3），
260 仍 `pending`（与 §10 第 1 条同源）。
