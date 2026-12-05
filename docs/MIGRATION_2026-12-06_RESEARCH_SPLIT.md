# 2026-12-06 研究仓分离记录（产品仓一侧）

## 做了什么

把产品仓里全部历史研究资料与实验证据迁入 `slamfinger/ES-IS-research`，产品仓只留这一份记录。

依据：R-14（2026-11-16 裁定，生效）——新 ES-IS 研究件归研究仓，产品码/工具归产品仓，
散落件归仓后不在两处演进。此前 `DIGEST_SUBSTITUTION_CONTRACT` 先落在产品 PR #352、
两周后才复制进研究仓，两个 README 各自主张正本，是这次彻底分离的直接起因。

## 迁出清单

| 路径 | 件数 | 字节 | 研究仓落点 |
|---|---:|---:|---|
| `docs/research/` | 21 | 97 KB | `docs/research/es-is-core/`、`docs/research/archive/2026-09/` |
| `docs/experiments/` | 199 | 4,013 KB | `docs/research/experiments/`（保留各 bundle 内部结构） |
| `docs/upstream/` | 8 | 184 KB | `docs/upstream/p2-20261106/` |
| `tools/{execution_bench,runtime_matrix,step_ab_repeats,v17_*}.py` 等 | 11 | 232 KB | `tools/legacy/v17/` |

239 条记录（228 件研究件 + 11 个运行器）按处置分五类：

| 处置 | 件数 | 含义 |
|---|---:|---|
| `copied` | 134 | 研究仓原来没有，本次按字节复制（含 8 件 P2 上游快照，作为 2026-12-06 快照存放在 `docs/upstream/p2-20261106/`） |
| `copied_rewritten` | 9 | 运行器迁入 `tools/legacy/v17/` 后改了仓内路径字符串（用法行与 `OUT` 路径），源字节与研究仓字节不同，`MIGRATION_2026-12-06.tsv` 同时记 `sha256`（落点）与 `source_sha256`（源） |
| `relocated_existing` | 93 | 研究仓已有整包（V17 矩阵 96 件是产品仓 94 件的超集），只把旧位置 `prefix/trackB-execution-state/` 移到 `experiments/` 下 |
| `duplicate_skipped` | 2 | 同名同字节，不再复制，映射指向既有件 |
| `superseded_by_existing` | 1 | 同名的 V17 `README.md` 研究仓版本更新（多一条 2026-11-21 归仓补记），保留研究仓版本，产品仓版本不导入 |

逐件映射与 sha256：研究仓 `docs/MIGRATION_2026-12-06.tsv`。

## 连带修正

- `release/release-inputs-v2.2.x.json` 原先把 175 件研究文档当作交付输入打包。迁出后由
  `python3 tools/release_manifest.py derive` 重新生成两份清单，研究件不再进入交付集。
- 产品文档里指向这些路径的引用：入口文档改为研究仓固定 URL；其余 22 处裸路径加 `ES-IS-research:` 前缀，不再看起来像仓内文件。
  冻结的历史审计/发布记录只做前缀，不改写其中对当年目录状态的陈述。

## 未迁出（留在产品仓，及理由）

| 目录 | 性质 | 判据 |
|---|---|---|
| `docs/knowledge/` | 产品知识：不变量、findings、open problems | 被 `docs/README.md` 与工具引用，是当前产品入口 |
| `docs/audit/` | 产品代码审计记录 | 审计对象是产品码，不是研究命题 |
| `docs/lessons/` | 事故与回归复盘 | 运维/发布知识 |
| `docs/architecture/`、`docs/decisions/` | 产品契约与 ADR | 实现决策，不是研究过程 |
| `docs/releases/`、`docs/history/` | 发布与历史快照 | 正是"产品仓保留的历史记录" |

`docs/architecture/MLX_LM_REFERENCE_AND_EXPERIMENTAL_ROADMAP_20260918.md` 名字带 "experimental"，
但内容是产品路线快照，暂留；若裁定它属于研究过程，随下一批迁出。

## 未点验

- 未在本机跑 `xcodebuild test`；本次改动只删文档与运行器、改 JSON 清单，不触 Swift 源码。
- `tools/legacy/v17/` 下的运行器迁到研究仓后未重跑（需要产品真机与旧 build）。
- 研究仓侧索引与检索工具见同批 PR；两仓合并顺序：先研究仓，再产品仓（产品仓链接指向研究仓 `main`）。
