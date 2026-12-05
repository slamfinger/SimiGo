# 研究资料已迁出本仓

2026-12-06 起，本仓不再保存研究正文或实验证据。原先留在本仓的三处研究材料已全部转入
[`slamfinger/ES-IS-research`](https://github.com/slamfinger/ES-IS-research)：

| 原位置 | 件数 | 去向（研究仓） |
|---|---:|---|
| `docs/research/`（es-is 6 件 + 2026-09 历史档案 15 件） | 21 | `docs/research/es-is-core/`、`docs/research/archive/2026-09/` |
| `docs/experiments/` | 199 | `docs/research/experiments/` |
| `docs/upstream/`（P2 推导） | 8 | `docs/upstream/p2-20261106/` |
| `tools/` 下的 V17 / bench 运行器 | 11 | `tools/legacy/v17/` |

逐件映射（原路径、现路径、sha256、是否与既有件同字节）见研究仓
[`docs/MIGRATION_2026-12-06.tsv`](https://github.com/slamfinger/ES-IS-research/blob/main/docs/MIGRATION_2026-12-06.tsv)；
本仓这一侧的记录见 [`../MIGRATION_2026-12-06_RESEARCH_SPLIT.md`](../MIGRATION_2026-12-06_RESEARCH_SPLIT.md)。

## 为什么不在这里留备份

同一份文件在两个仓各存一份、各自演进，已经实测漂移过：`docs/upstream` 的 8 件副本里 6 件与产品码分叉，
其中 5 个符号在产品码 0 命中（R-15、R-18，见研究仓 `docs/decisions/RULINGS.md`）。一处一份，
跨仓只引用 `(repo, commit, path)`，不复制。

## 阅读边界

- 本目录只剩这一页历史记录，不构成当前产品状态、计划或授权入口。
- 引用研究结论前，到研究仓按 commit 取原文，并核对该件正文自记的证据状态与 commit 锚点。
- 产品能力仍以根 `README.md`、`RELEASE.md`、代码与 `docs/knowledge/open-problems/` 为准。
