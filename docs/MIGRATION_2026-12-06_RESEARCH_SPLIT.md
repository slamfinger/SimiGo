# 2026-12-06 研究仓分离记录（产品仓一侧）

## 做了什么

把产品仓里全部历史研究资料与实验证据迁入 `slamfinger/ES-IS-research`，产品仓只留这一份记录。

产品仓的边界按"产品代码与运行相关"划：研究件、实验证据、研究发现、基准记录一律迁出；本仓不再保留研究副本，
也不在正文里维护指向研究仓的链接——需要原件的读者按 `ES-IS-research:<路径>` 到私有研究仓取。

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
- 产品文档里指向这些路径的引用统一改为 `ES-IS-research:` 纯文本（27 处 URL 已去链接；22 处裸路径加前缀）。
  冻结的历史审计/发布记录只做前缀，不改写其中对当年目录状态的陈述。

## 未迁出（留在产品仓，及理由）

| 目录 | 性质 | 判据 |
|---|---|---|
| `docs/knowledge/` | 产品知识：不变量、原则、open problems（findings 已迁出） | 直接指导实现与排障，是产品入口 |
| `docs/lessons/` | 事故与回归复盘 | 运维/发布知识 |
| `docs/architecture/`、`docs/decisions/` | 产品契约与 ADR | 实现决策，不是研究过程 |
| `docs/releases/`、`docs/history/` | 发布与历史快照 | 正是"产品仓保留的历史记录" |

## 第二批（同日，按"只留产品代码与运行相关"复判）

| 路径 | 件数 | 研究仓落点 | 判据 |
|---|---:|---|---|
| `docs/knowledge/findings/` | 8 | `docs/research/findings/` | 实验与生产观察形成的发现，不是产品说明 |
| `docs/architecture/MLX_LM_REFERENCE_AND_EXPERIMENTAL_ROADMAP_20260918.md` | 1 | `docs/research/experiments/` | 实验性路线图，非当前实现计划 |
| `docs/audit/B_HEDGE_SKIP_EXPERIMENT_DESIGN_20260929.md` | 1 | `docs/research/experiments/` | 生产规模对照实验设计（design-only） |
| `docs/benchmarks/README.md` | 1 | `docs/research/records/BENCHMARK_EVIDENCE_POLICY.md` | 基准取数规则，随证据走；本仓已无基准记录 |
| `docs/research/README.md` | 1 | —（删除，不留指针页） | 产品仓不留链接 |

第二批逐件映射：研究仓 `docs/MIGRATION_2026-12-06_BATCH2.tsv`（11 件，sha256 与落点一致）。

## 第三批（同日，owner 裁定「属于研究历史及证据」）

| 路径 | 件数 | 研究仓落点 | 判据 |
|---|---:|---|---|
| `docs/audit/V4-FINDINGS-20261107.md`、`V7-FINDINGS-20261107.md` | 2 | `docs/research/findings/` | 真机读数 |
| `docs/audit/BETA4_PROD_FINDINGS_20260929.md` | 1 | `docs/research/findings/` | 生产日志发现 |
| `docs/audit/PERF_CONVERGENCE_20260929.md` | 1 | `docs/research/experiments/` | beta.4 验证证据链 |
| `docs/audit/OFFICIAL_MLX_CAPABILITY_MATRIX_2026-09-11.md` | 1 | `docs/research/experiments/` | 能力矩阵实测 |
| `docs/history/CORE_ARCHITECTURE_BASELINE_V5_20260912.md` | 1 | `docs/research/archive/2026-09/` | v5.0 架构白皮书（研究基线原件） |

第三批账本：`docs/MIGRATION_2026-12-06_BATCH3.tsv`（6 件）。产品仓 `docs/history/` 只剩 `COLLECTION_INTEGRATION_20261105.md`。

## 第四批（同日，owner 裁定「属于研究历史及证据」）

| 路径 | 件数 | 研究仓落点 | 判据 |
|---|---:|---|---|
| `docs/audit/BETA_AUDIT_3_REAUDIT_20260929.md` | 1 | `docs/research/records/audits/` | beta 发布期生命周期复核（PASS 收据） |
| `docs/audit/BETA_RELEASE_SMOKE_1_20260929.md` | 1 | `docs/research/records/audits/` | suspend/resume 发布冒烟收据 |
| `docs/audit/BETA_STORAGE_1_20260929.md` | 1 | `docs/research/records/audits/` | checkpoint / prefix-pool 保留门禁收据 |

第四批账本：`docs/MIGRATION_2026-12-06_BATCH4.tsv`（3 件）。发布期验证收据随研究证据走；
`docs/audit/` 当时只剩代码评审与设计登记。第五批后这 3 件并入 `records/audits/`（研究仓 BATCH6 记账）。

## 第五批（同日，owner 裁定「进研究仓」，落点 `records`，按原研究结构索引）

| 路径 | 件数 | 研究仓落点 | 判据 |
|---|---:|---|---|
| `docs/audit/` 全部审计与设计登记，连同索引 `README.md` | 21 | `docs/research/records/audits/` | 按日期形成的审计、回归复核与设计登记；owner 判定同属研究历史及证据。原 `README.md` 的三节结构（生命周期 7 / 条件恢复与运行时 8 / 全仓冻结 5）原样保留，作为该集合的索引 |

第五批账本：`docs/MIGRATION_2026-12-06_BATCH5.tsv`（21 条；`README.md` 改了 2 处链接，双记 `source_sha256`）。
产品仓 `docs/audit/` 不再存在，正文 6 处引用改 `ES-IS-research:` 纯文本。

## 链接政策

产品仓文档提到研究件时只写 `ES-IS-research:<路径>` 纯文本，不写 URL：研究仓是私有仓，公开仓里的链接对
仓外读者是 404，且会让"链接是否还有效"变成两仓之间的维护负担。

## 未点验

- 未在本机跑 `xcodebuild test`；本次改动只删文档与运行器、改 JSON 清单，不触 Swift 源码。
- `tools/legacy/v17/` 下的运行器迁到研究仓后未重跑（需要产品真机与旧 build）。
- 研究仓侧索引与检索工具见同批 PR；两仓无顺序依赖（产品仓已不含指向研究仓 `main` 的链接）。
