# VeriCarry v2.2.7 (build 57) 打包记录

**性质**：本轮打包与本机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.7-57-70a4b486.dmg` |
| 大小 | 25,474,054 bytes |
| DMG SHA-256 | `09e052e13fa39664c399b4c9bd169a9f1d1d85f0524cab41403f58ebfb79f085` |
| 版本 | CFBundleShortVersionString 2.2.7 / CFBundleVersion 57 |
| DMG 内可执行文件 SHA-256 | `70a4b48668ebcd71dfb62b033c4d7d68fb981bea0c612594d4e2dc77c03c2381`（擦除路径并重签后计算，与文件名一致） |
| 构建产物可执行文件 SHA-256 | `f3ce907cff2ef5d4b573dfc9bfbdd475f3a77b9b0577de603655e82b1b83430d`（未擦除，未进 DMG） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，合并提交 `cb1258f`（含 #409、#410）
- 版本 bump 提交 `20658a1 chore(build): build 57`（56 → 57；MARKETING_VERSION 仍 2.2.7）
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，derivedData `build/release`）

## 这一版是什么

- **#409**：换本地模型不再切断云端流——监听器常驻，引擎是可替换后端；点哪个装哪个；设置面板的模型列表只列探测到的云端/本机模型，选模型只改参数不装载（装载只由菜单「启动 / 切换」决定）。
- **#410**：机械摘要三处实测缺陷——拉丁句点不再切断 `127.0.0.1:8000` / `config.toml`；关键词按 CJK 连续段各自滑窗，不再跨 Q/A 接缝拼词；回执剥除补上「简报未注入」。文档同步为「摘要恒为机械档」。

## 已验证

- `hdiutil verify` → VALID
- 挂载后 `codesign --verify --deep --strict VeriCarry.app` → 通过
- `redact_binary_paths.py`：leftover forbidden literals: none（家目录前缀与用户名各 3,028 处等长擦除）
- DMG 内含 `VeriCarry.app`、`Applications` 软链接、`安装VeriCarry.app`
- `swift test --package-path Packages/VeriCarryRuntime`：690 tests / 0 failures（#410 分支上）

## 未证

- 没有把这个 DMG 装进 `/Applications` 跑首启与真实会话；安装形态只在既有流程上未变。
- 未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
- 历史 270 条机械摘要不重算（按设计）：旧行 source carrier 绑的是问题原文 SHA-256，替换校验不受影响。
