# VeriCarry v2.2.8 (build 42) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-42-c2297455.dmg` |
| 大小 | 23,687,114 bytes |
| DMG SHA-256 | `2fca8ee1b7a13b7e3e738e59fc4e92e0f8f89e0351a5493ef24693de80923f9c` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 42 |
| DMG 内可执行文件 SHA-256 | `c229745577e2d1391d3126a1e01995705cf9bad2b6723a8aca49cfc94fa0a526`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `e77ac866`（`chore(release): bump build to 42`），其前 `3c397793`
  （`test(chat): isolate socket transport question from shared IS reuse`）；`origin/main` 为 `3c397793`。
- 版本 bump：`CURRENT_PROJECT_VERSION` 41 → 42（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（v2.2.8-41 之后 32 个提交）

- **协议层有界重构**（`ee5db03f` → `d18df32a`）：把 `HTTPServerChat.swift` 与
  `HTTPServerResponses.swift` 的纯逻辑与机械区段拆到独立文件（Digest rendering、answer reuse、
  continuation、state/parameters/identity/history/information、streaming/non-streaming、纯响应
  体构造、纯请求契约/历史组装/身份归一化/续写载荷/云端中继渲染等），入口名称与行为保持。
- **测试合同对齐**（`cc634dc4`、`3c397793`）：`ResponsesSettlementConsumption` 按 R-42 合同对齐；
  chat socket transport 用例与共享 IS 复用隔离。
- **文档快照与验收证据**（`dd4faad6`、`aec871c3`、`2e05cec2`、`aaaf1583`、`f8f068aa`）：
  `docs/code-map` 刷新到 main @ `cc634dc4`；新增/更新验收证据索引与 Digest 指标措辞。
- **便携发行**（v2.2.8-41 后同主线）：Windows 每用户安装器、Linux deb/rpm 同车道出包与
  release 附件回填（`21d8afa5`、`52dfdb89`、`f0b39163`、`856b941e` 等）。

## 已验证（本机）

- 打包核对：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 42；
  `VeriCarry.app` 24 个文件，无 sqlite / jsonl / log；`nm` 无 `___profc_` 覆盖插桩；
  二进制内 `/Users/` 字面量 0。
- 路径擦除：`redact_binary_paths.py` 对 `/Users/` 与 `mr.simi` 各 3,036 处等长擦除，
  `leftover forbidden literals: none`，随后 adhoc 重签。
- 装机：`tools/install_dmg.sh` 把 build 42 换入 `/Applications/VeriCarry.app`
  （SHA-256 前 8 位校验 `c2297455`），旧包留在
  `/Applications/VeriCarry.app.bak-20261218-142301`；新进程 PID 42692（14:23:02 启动）
  监听 `*:8000`，稳定运行未崩。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200；`POST /v1/vericarry/search` → 命中 3 条；
    `GET /v1/vericarry/is/object` → `verified=true`、`payload_size=2301`（全文可读）。
  - `POST /v1/vericarry/es/consume`（新问题）→ `status=miss`（预期），返回字段完整。
  - `GET /v1/vericarry/is/status` → `objects=81901`、`index_entries=104270`、
    `corrupt_objects=0`、`dangling_references=0`、`deep_verified=false`；
    `GET /v1/vericarry/env` → 数据库可用，`schema_version=69`（迁移后库正常开库）。
  - IS 复用路径：`POST /v1/chat/completions`（`model=local`，已结算问句）→
    `answer_reuse=true`、`model_calls=0`、带 `settlement_id`。
  - **本机大模型实跑**：`POST /v1/vericarry/models/load`
    `{"id":"ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit"}` → 202 `loading`，监听器重建后恢复；
    `POST /v1/chat/completions`（`model=local`，冷启 12.1s）→ 原样输出 `VC42-ck9q-7731`；
    流式（`stream=true`）→ 2 个 SSE chunk + `[DONE]`，文本 `STREAM-OK`；
    `POST /v1/responses`（`model=local`）→ `status=completed`，文本 `正常`；
    模型切换后 `search` 仍正常命中。
- 构建日志：`build/release` 下 Release 编译通过（xcodebuild 成功，无错误）。

## 未证 / 边界

- GitHub Release 上传与便携三平台（Windows / Linux）资产未在本轮重新打包或上传；
  本轮只产出 macOS DMG 并在本机实机验证。
- 未做全新机器零配置首启与第三方环境；未公证，首次打开仍需在「系统设置 → 隐私与安全性」放行。
- 未跑完整 `xcodebuild test` 套件（本轮验证口径是安装版实机请求；源码测试基线见
  [验收证据索引](../ACCEPTANCE_EVIDENCE.md) 的 `cc634dc4` 读数）。
- 本轮未向 `origin/main` 推送（本地提交 `e77ac866` 及本记录）。
