# VeriCarry v2.2.8 (build 44) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-44-1bbe87a7.dmg` |
| 大小 | 23,652,335 bytes |
| DMG SHA-256 | `b93d13e65324011e9d50ff2cedeae7d9826c4106b944dcae4afe926339d74f6c` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 44 |
| DMG 内可执行文件 SHA-256 | `1bbe87a7cc96fedb943ae4b91e1d9381fde6262554bdd6516927e71264c60e02`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `e20b18ad`（`chore(release): bump build to 44`），其父 `e12ea078`
  （`docs(code-map): refresh snapshot to main @ 41ec0740`）；打包前已把 `e12ea078` 推到
  `origin/main`（`290c079a..e12ea078`）。
- 版本 bump：`CURRENT_PROJECT_VERSION` 43 → 44（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 43 之后 23 个提交）

- **HTTPServer 传输组件**（`e25b0888`、`5a82d1f6`）：连接上下文、SSE 心跳与直写 SSE 传输从
  `HTTPServer.swift` 搬出。
- **采集层**（`7acb3327`、`01b5e0ea`）：`TranscriptTailer` 按路径访问/游标/扫描拆成四件；
  `CollectionCandidateInbox` 的 SQLite 连接与语句层拆出（quarantine 保持整块）。
- **NativeMLX 纯逻辑**（`c1365afa`、`37966c2b`、`d0877b6d`、`4437a5a1`、`b0cd24a3`）：会话选择与工具
  回显归一化、续接签名、工具 schema 选择、KV 缓存配置映射、消息形态投影陆续搬出，主件不再含独立纯函数。
- **共享结算门**（`dfdd0741`）：chat/responses 两线的 compaction、tool_leg 与不可结算判定合并为
  `settleGatePasses`/`commitNonSettledChatTurn`，trace 字段保持不变。
- **批量缩写改名**（`41ec0740`）：41 个产品文件名与 76 个 internal/private 长助手函数按约定表缩写；
  公开 API、wire 名称、HTTP 路由、JSON 字段与 trace 标签不变。
- **文档快照与验收证据**：`docs/code-map` 随各重构刷新至 `41ec0740`；验收证据索引更新。

## 已验证（本机）

- 打包核对：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 44；
  `VeriCarry.app` 24 个文件，无 sqlite / jsonl / log；`nm` 无 `___profc_` 覆盖插桩；
  `redact_binary_paths.py` 对本地主目录前缀与本机用户名各 3,128 处等长擦除，`leftover forbidden literals: none`，
  随后 adhoc 重签。
- 装机：`tools/install_dmg.sh` 把 build 44 换入 `/Applications/VeriCarry.app`
  （SHA-256 前 8 位校验 `1bbe87a7`），旧包留在
  `/Applications/VeriCarry.app.bak-20261219-003326`；新进程 PID 52222（00:33:26 启动）
  监听 `*:8000`，稳定运行未崩；落位后二进制 SHA-256 与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200（本地 + 云端路由列表）。
  - `POST /v1/vericarry/search`（`{"query":"VeriCarry","limit":3}`）→ 200、`status=settled`、3 条命中、
    `candidates_examined=253`；`GET /v1/vericarry/is/object` → 200、`verified=true`、`payload_size=2301`。
  - `POST /v1/vericarry/es/consume`（新问题探针）→ 200、`status=miss`（预期），字段完整。
  - `GET /v1/vericarry/is/status` → 200、`objects=82292`、`index_entries=104948`、`schema_version=69`、preflight ok；
    `GET /v1/vericarry/env` → 200、数据库可用、`schema_version=69`。
  - `POST /v1/responses`（`model=deepseek-v4.1-flash-1214`，`stream=false`）→ 200、`status=completed`、
    `error=null`；本机 trace 记录 `[SETTLE_SKIP] wire=responses reason=tool_leg`（共享结算门）与
    `[PASSTHROUGH] finish=1 tools=1`，无 `[REJECT]`。
- 构建日志：`build/release` 下 Release 编译通过（xcodebuild 成功，无错误）。

## 未证 / 边界

- GitHub Release 上传与便携三平台（Windows / Linux）资产未在本轮重新打包或上传；
  本轮只产出 macOS DMG 并在本机实机验证；GitHub Release 最新发布仍为 `v2.2.8-41`。
- 未做全新机器零配置首启与第三方环境；未公证，首次打开仍需在「系统设置 → 隐私与安全性」放行。
- 未跑完整 `xcodebuild test` 套件（源码测试基线见 [验收证据索引](../ACCEPTANCE_EVIDENCE.md) 的
  `41ec0740` 读数）。
- 本轮 `POST /v1/responses` 走云端 API 路由（`deepseek-v4.1-flash-1214`），未触发本机 MLX 模型。
