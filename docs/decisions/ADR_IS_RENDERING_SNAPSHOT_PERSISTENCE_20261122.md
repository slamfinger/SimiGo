# ADR：IS 渲染快照持久化（2026-11-22）——已废止

**状态：已废止（2026-12-13）。** 本 ADR 描述的磁盘渲染快照后端与跨进程
`poolBind` 装置已从产品移除。产品只保留进程内的 `ISContextLedger`：冻结渲染块
是过程内存，进程重启代价是一次重建，不构成连续性要求。

`is_render_snapshots` 表仍保留，但只服务客户端压缩摘要的**文本重建**
（`rebuildCompactedSummary` / `compactAnswer` 的 `is-rebuild:` 作用域），
不是 KV，也不是跨进程渲染快照。

原文与实现源码（`PrefixSnapshotStore`、`ExecutionStatePrefixPool`、
`ISRenderingSnapshotStore` 安装路径、相关测试）已迁入研究仓：

`ES-IS-research/docs/research/prefix/disk-kv-retired-20261213/`

现行替代：`IS` 语义结果复用 + 进程内渲染账本；磁盘 KV 与磁盘渲染快照都不是
产品连续性路径。
