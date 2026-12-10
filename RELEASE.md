# 当前发布记录：SimiGo v2.2.8

本文是**当前**可下载产物的身份与安装形态记录。发布说明正文在
[docs/releases/RELEASE_NOTES_v2.2.8.md](docs/releases/RELEASE_NOTES_v2.2.8.md)，
产品能力与安装要求见该文件。

历史候选构建的身份记录已移到
[docs/releases/HISTORICAL_CANDIDATE_v2.2.4-34.md](docs/releases/HISTORICAL_CANDIDATE_v2.2.4-34.md)，
不再代表当前产物。

## 产物身份

| 项 | 值 |
| --- | --- |
| Release | [SimiGo v2.2.8 (2)](https://github.com/slamfinger/SimiGo/releases/tag/v2.2.8-2)（Latest） |
| tag | `v2.2.8-2` |
| 文件 | `SimiGo-v2.2.8-2-73ed828d.dmg` |
| 大小 | 23,899,286 bytes |
| DMG SHA-256 | `e2ec1a9da3e70b5f4e1042c0de3bccbd8c301d4776c08b82b043d9c3e6070659` |
| 可执行文件 SHA-256 | `73ed828dc9c0f2ec04970f850423bfb2a62b9b4adbf4d4fdfe7c5f1552493fe4` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 2` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |

## 安装形态

打开 DMG，把 `SimiGo.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按锁定版本构建 llama.cpp、按需自举 `hf`、在 `~/.simigo` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.simigo` 下的库与配置——升级不重置信息空间。
DMG 内 `SimiGo.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

交付形态收口：`~/.simigo/config.json` 一处管住全部参数，安装即生成；研究资料、实验入口与
四个研究开关全部移出产品仓；契约进 agent 的指令块，门拆掉只留护栏；前缀与折叠按客户端数组走，
预填按本轮工作量取档。细节与**未证明的边界**在
[发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md) 里，不在本文复述。

## 本版未包含

- Developer ID 签名与公证：本机没有相应凭据，发布件是 ad-hoc 签名，离线可分发的
  免 Gatekeeper 安装未做。
- 安装版端到端复验：没有把该 DMG 装进 `/Applications` 跑首启向导与真实请求。
- 流式失败轮顺序修复的现场复现：本机 5 次运行都没有触发原竞态，证据是 CI 转绿。
