# 知识索引

本目录保留由证据提炼、并用于指导产品实现的产品 / 架构知识；研究过程、实验读数与发现归 `ES-IS-research`。

## 分类

- [Principles](principles/README.md)：从历史证据抽象的工程原则，需检查前提是否仍成立。
- [Invariants](invariants/README.md)：以 v5.0 Runtime / Residency 为基线的历史不变量记录，未经复核不代表当前 ES / IS 架构已验证。
- [Open Problems](open-problems/README.md)：当前仍未关闭的问题与待核验风险。
- [裁定落点表](ruling-landings.tsv)：研究仓裁定的结论落在本仓何处。引用一个 R-ID 等于承诺本仓有一处落点；该表由 tools/ruling_landings.py 校验，锚点失效或引用无落点即判失败。

研究过程与实验发现（含原 `findings/`）已迁至 `ES-IS-research`；本目录只保留指导产品实现的条目。演进脉络见 [Evolution](../evolution/README.md)。

## 证据规则

知识层级不是措辞强度：Observation → Finding → Principle → Invariant。升级必须能追溯到具体证据、适用范围和反例；目录存在或文档被命名为“原则”不构成验证。

**当前架构优先级**：根 README 与当前源码 / 测试定义当前产品事实；历史 Knowledge 与 Research 文档提供研究脉络，不反向定义当前实现。
