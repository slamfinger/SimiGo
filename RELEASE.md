# 当前发布记录：VeriCarry v2.2.8

本文是**当前**可下载产物的身份与安装形态记录。发布说明正文在
[docs/releases/RELEASE_NOTES_v2.2.8.md](docs/releases/RELEASE_NOTES_v2.2.8.md)，
产品能力与安装要求见该文件。

历史候选构建的身份记录已移到
[docs/releases/HISTORICAL_CANDIDATE_v2.2.4-34.md](docs/releases/HISTORICAL_CANDIDATE_v2.2.4-34.md)，
不再代表当前产物。

## 产物身份

本表只记录**已发布**的那一颗产物。主线源码的构建号会继续前进（当前 36，内部构建），
它与本记录不是同一件事：主分支版本号不等于正式发布，发行状态一律以本表为准。
构建号在发布之间不连续，是因为中间的构建（3–32）只在本机用于验证，从未发布；
GitHub 上仍能看到的 v2.2.8 (1)、(2) 两颗旧产物已在标题里标注为被 (33) 取代。

| 项 | 值 |
| --- | --- |
| Release | [VeriCarry v2.2.8 (33)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-33)（Latest） |
| tag | `v2.2.8-33` |
| 文件 | `VeriCarry-v2.2.8-33-a6886d7b.dmg` |
| 大小 | 23,911,388 bytes |
| DMG SHA-256 | `c840266a08fea3f5ba201dd4a525ef9b64532bd755ea3aa77a47918689f8f21c` |
| 可执行文件 SHA-256 | `a6886d7b49c3f8c0976efbc5d8b1a5e2eb8adecf492ca9275818f86199c5c7de` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 33` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按锁定版本构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

交付形态收口之后的第一颗对外构建：`~/.vericarry/config.json` 一处管住全部参数，安装即生成；
研究资料、实验入口与研究开关不在产品仓；契约进 agent 的指令块，门拆掉只留护栏；digest 替换与
折叠按客户端数组走，折叠只看"比原文短"，渲染预算从配置读。

本构建把平台可移植面推进到可运行：完整 Wire 层与便携宿主（`vericarry-server`）在 Windows / Linux
车道端到端通过，本地引擎与多上游表都能在 off-Apple 宿主上起；Windows / Linux 也有同形外壳
（`VeriCarryTray`：托盘 + 设置窗口），交付物是 zip / tar.gz。
MCP 面关闭；IS 复用的失效语义改为风险提示。细节与**未证明的边界**在
[发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md) 里，不在本文复述。

## 本版未包含

- Developer ID 签名与公证：本机没有相应凭据，发布件是 ad-hoc 签名，离线可分发的
  免 Gatekeeper 安装未做。
- 全新机器上的零配置首启：安装版复验本身已做——每次打包后都装入 `/Applications` 启动并跑真实
  请求，trace 有对应 `[DIGEST_*]`／`[ELEMENT_PREFIX]` 行；**未覆盖的是换机、首启向导与第三方环境**。
  落位记录：2.2.8 (37) `cbc63455` 于 2026-12-15 11:39 装入 `/Applications`（备份 36），
  换包时不退出正在服务的实例，因此该实例在重启前仍是 36；重启即 37。
  2.2.8 (38) `03aebfd3` 于 12:22 装入（备份 37），修 `is/object` 接受 `object:` 前缀的 item id。
- Windows / Linux 桌面外壳已落地（macOS 的 App 壳仍依赖 AppKit / SwiftUI，不在两条车道内）。
  外壳形状（2026-12-15 定）：**Windows 与 macOS 同形——托盘 + 设置窗口，无浏览器页面**
  （宿主 `/ui` 已删除）。`Packages/VeriCarryTray` + `vericarry-tray` 随 cross-platform 车道编译，
  Windows 行同时出包（`vericarry-tray.exe` + `vericarry-server.exe` + 运行时 DLL）。
  Linux 托盘（StatusNotifierItem + DBusMenu，D-Bus 会话总线）已随同一 target 落在
  `LinuxTray`，CI 用假会话总线测协议、用 `dbus-run-session` 测真实 libdbus 握手，
  同一条车道出包 `VeriCarry-linux-x64.tar.gz`（可执行体 + 运行时库，runpath 钉在包目录）。
  在 Ubuntu 24.04 GNOME 桌面会话里已验：向真实 watcher 注册、菜单布局、`dbusmenu` 点击退出并
  停掉子宿主；尚未取证的是人工鼠标点击与面板图标视觉外观。
  两条车道已补：设置窗可安装引擎、下载模型（`vericarry-server --install-model <url>`）、
  按目录一键采集（`vericarry-server --collect`）；仍缺 GGUF 分支、DPAPI / libsecret
  凭据后端、MSI/NSIS 与 deb/rpm 安装器、自启与更新检查。
  见 `docs/decisions/ADR_PORTABLE_SHELL_20261215.md`。
- 流式失败轮顺序修复的现场复现：本机 5 次运行都没有触发原竞态，证据是 CI 转绿。
