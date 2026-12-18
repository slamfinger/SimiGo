# VeriCarry v2.2.8 (build 43) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-43-7ae3e422.dmg` |
| 大小 | 23,649,785 bytes |
| DMG SHA-256 | `13ffd0ce3c44c8abc738fa60b9dee2e8592506f62126dba58876deb89cc256d8` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 43 |
| DMG 内可执行文件 SHA-256 | `7ae3e422efde0696281abaa0058805da8447747fa63e740e2996cd851199fae0`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `9ac337f9`（`chore(release): bump build to 43`），其前 `b44f2a85`
  （`docs(code-map): refresh snapshot to main @ ccd959cc`）；`origin/main` 为 `f8f068aa`，本地领先 31 个提交（未推送）。
- 版本 bump：`CURRENT_PROJECT_VERSION` 42 → 43（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 42 之后 37 个提交）

- **409 `information_demand_conflict` 修复**（`ccd959cc`）：被后续评估取代（`SUPERSEDED`）的 demand 在依据
  回来、且存储结果按当前评估逐字段复核一致时复位为 `RESOLVED`；relay 路径（`withHostTurn`）包上
  `prepareInfoTurnDegrading`，IS 读失败降级转发；trace 增加 `sources_unavailable` / `sources_changed`。
- **ESISDatabase 领域拆分**（`ed504db1` → `6f74baa2`）：结算消费/摘要、双源依赖/失效、源身份/受管续接、
  外部根/执行状态写、信息复用/检索记录、会话链接/外部文件索引/旧图导入、房间关闭/空间分配、源时间回填、
  事务/绑定助手等逐域搬出，`ESISDatabase.swift` 只剩 schema/迁移（3,304 行）。
- **HTTPServer 传输/管理面拆分**（`0a9e5289`、`d9c9322e`）：管理路由按域拆分；请求解析、参数提取与响应
  助手从 `HTTPServer.swift` 搬出（3,195 行 + 三个新文件）。
- **退役 MCP IR 适配面**（`9884a363`）。
- **文档快照与验收证据**：`docs/code-map` 刷新到 `ccd959cc`；验收证据索引更新。

## 已验证（本机）

- 打包核对：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 43；
  `VeriCarry.app` 24 个文件，无 sqlite / jsonl / log；`nm` 无 `___profc_` 覆盖插桩；
  `redact_binary_paths.py` 对本地主目录前缀与本机用户名各 3,104 处等长擦除，`leftover forbidden literals: none`，
  二进制内本机用户名匹配 0，随后 adhoc 重签。
- 装机：`tools/install_dmg.sh` 把 build 43 换入 `/Applications/VeriCarry.app`
  （SHA-256 前 8 位校验 `7ae3e422`），旧包留在
  `/Applications/VeriCarry.app.bak-20261218-224910`；新进程 PID 23587（22:49:10 启动）
  监听 `*:8000`，稳定运行未崩。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200。
  - `POST /v1/vericarry/search`（`{"query":"VeriCarry","limit":3}`）→ `status=settled`、3 条命中、
    `candidates_examined=228`；`GET /v1/vericarry/is/object` → `verified=true`、`payload_size=2301`。
  - `POST /v1/vericarry/es/consume`（新问题）→ `status=miss`（预期），返回字段完整。
  - `GET /v1/vericarry/is/status` → `objects=82183`、`index_entries=104744`、preflight 各项 ok；
    `GET /v1/vericarry/env` → 数据库可用，`schema_version=69`。
- **409 修复的实机读数**：在同一会话 `01a284fb-06a`、同一路由
  （`provider_bypass` / `POST /v1/responses` / `deepseek-v4.1-flash-1214`）上，修复前
  22:09:57–22:10:07 连续 6 次 409（`information_demand_conflict`）；装入 build 43 后
  22:49:20–22:49:45 的 5 轮同路由请求全部 `reason=completed`，该时段 `[REJECT]` 行数为 0。
  安装版二进制含新 trace 字面量 `sources_unavailable`。
- 构建日志：`build/release` 下 Release 编译通过（xcodebuild 成功，无错误）。

## 未证 / 边界

- GitHub Release 上传与便携三平台（Windows / Linux）资产未在本轮重新打包或上传；
  本轮只产出 macOS DMG 并在本机实机验证；GitHub Release 最新发布仍为 `v2.2.8-41`。
- 未做全新机器零配置首启与第三方环境；未公证，首次打开仍需在「系统设置 → 隐私与安全性」放行。
- 未跑完整 `xcodebuild test` 套件（本轮验证口径是安装版实机请求；源码测试基线见
  [验收证据索引](../ACCEPTANCE_EVIDENCE.md) 的 `ccd959cc` 读数）。
- 本轮未向 `origin/main` 推送（本地提交 `9ac337f9` 及本记录）。
