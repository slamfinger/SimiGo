# VeriCarry v2.2.7 (build 59) 打包记录

**性质**：本轮打包与本机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.7-59-b9d17344.dmg` |
| 大小 | 25,556,937 bytes |
| DMG SHA-256 | `39e60049acd27c1219a2e14ec0924d85df883f22c0e88acda8319948a169a1c9` |
| 版本 | CFBundleShortVersionString 2.2.7 / CFBundleVersion 59 |
| DMG 内可执行文件 SHA-256 | `b9d17344…`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，合并提交 `fc20ccd`（#412 squash），其前 `a80c55c`（#411 与 manifest 修正）
- 版本 bump：`CURRENT_PROJECT_VERSION` 58 → 59（MARKETING_VERSION 仍 2.2.7）
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，derivedData `build/release`）

## 这一版是什么

- **#411 / `c16e22a`**：chat、responses、mcp 三个入口各记一行 `[INGRESS_IR]`——face、ok、
  `sha256(canonicalBytes)` 前 16 位、消息数、工具数。adapter 解析失败只记账（ok=false），
  不改请求行为。这是"工具腿到底带什么进 prompt"的观测面。
- **#412 / `fc20ccd`**：话题链收到 genesis（`turn_semantics` + `topic_scope_clarification`，
  不再建 `topic_genesis`/`topic_assignment`）；归属只走主线；brief 按话题分段
  （连续同键合成 `t3–t9: …`）；压缩检查点拆成"不看轮数、只看字符预算"
  （`TRIGGER_TURNS` 8→0、`TRIGGER_CHARS` 6000→200000、`BUDGET_CHARS` 1500→4000、新增 `DENSE_RECENT`=8）。
- **日志开关**（`ff4adbb`，随 #412 进包）：`diagnosticsEnabled` 优先级
  = `VERICARRY_TRACE_VERBOSE` > `VERICARRY_TRACE_DIAGNOSTICS` > 设置面板「诊断日志」 > 构建默认；
  Release 默认只留 `[PERF] [BUDGET] [IS_PHASE] [MLX] [MEM] [FAILURE_AUDIT]`。
  `[INGRESS_IR]` 不在白名单里——做 prompt 形状实验时在设置里打开诊断日志（一次，持久）。

## 已验证

- CI `47106907154`（分支 `ff4adbb`）：7 job success + 1 常设 skipped
  （Real MLX governed KV restore smoke）。
- 同一 CI 覆盖：LOCALB core、macOS targeted、P0/P1 HTTP+MCP、Release audit、
  answer-reuse 隔离回归、Transcript collection、VeriCarryRuntime contract（隔离源目标）。
- `xcodebuild -configuration Debug build`：BUILD SUCCEEDED。
- `hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict VeriCarry.app` → 通过，
  `flags=0x2(adhoc)`、`TeamIdentifier=not set`；包内 `CFBundleVersion` 读回 59。
- `redact_binary_paths.py`：本机绝对路径前缀与本机用户名各 3,038 处等长擦除，
  leftover forbidden literals: none。
- DMG 内含 `VeriCarry.app`、`Applications` 软链接、`安装VeriCarry.app`。
- 装机：新包已换入 `/Applications/VeriCarry.app`（build 59，codesign 通过），
  旧包留在 `/Applications/VeriCarry-58-backup.app`。**在跑的进程仍是 58**
  （pid 25884，19:04 启动，占用 :8000）——没有为了装机杀掉它，退出重开才切到 59。

## 未证

- 生产库 `~/.vericarry/vericarry.sqlite3` 仍是 **v63**，v64 迁移在装机后第一次开库时才跑；
  迁移后的 `turn_semantics` 行数没有实测读数。
- Release 装配后日志白名单的实际效果：首小时只有 6 类，需要在装机后看日志确认。
- `[INGRESS_IR]` 只有打开诊断日志才出现，装机后默认没有这一行。
- 200K 冷重建的真实代价（一次冷 prefill 的时长）未测。
- 未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
