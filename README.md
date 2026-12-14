# SimiGo

> **A persistent information runtime for AI Agents.**
>
> **让 Agent 已完成的工作，活过一次模型调用。**

一次模型调用会结束，一个会话可以关闭，模型进程和它的 KV Cache 也可以被释放。但已经完成、仍然有效的工作，不应该因此消失。

SimiGo 为本地与云端 Agent 提供持久化的信息空间与执行连续性运行时。它把已完成的结果连同来源、版本、依赖和有效性依据一起结算保存，让后续执行可以重新检索、核验并消费，而不必把全部历史重新塞进上下文。

**SimiGo 不是推理引擎，也不是 Agent Planner。** 模型负责推理，Agent 负责规划和工具调用；SimiGo 管理它们周围的信息与执行生命周期。

---

## 为什么需要 SimiGo

Agent 的上下文是临时的：请求结束、会话关闭、模型卸载或上下文压缩，都会改变下一次执行能够看到的内容。

仅仅保存聊天记录并不能回答几个关键问题：

- 这项结果当初来自哪里、基于哪个版本？
- 它依赖的文件、数据或其他结果是否仍然有效？
- 新的执行能否安全地使用它，还是必须重新计算？
- 历史中哪些内容值得保留，哪些内容应该进入当前模型上下文？

SimiGo 将**执行如何继续**与**哪些信息仍然成立**分开处理，让已完成的工作不再等同于一段必须原样保留的对话历史。

## 核心机制

### Execution State（ES）：执行连续性的权威

ES 记录执行身份、谱系、位置、分支与推进关系，决定一次执行如何继续。它不是模型进程，也不是 KV Cache 的别名。

### Information Space（IS / PALACE）：已结算信息与有效性的账本

IS 保存已完成的结果及其可核验依据。一个结果不只是文本，而是带有内容完整性、来源、版本、依赖闭包、有效性依据和结算合同的信息对象。

后续执行使用信息前，需要重新检查结果及其依赖。检查分两类，结论不同：**完整性**是硬条件——记录缺失、被标记为迁移旧数据、内容为空，都不是一份已验证结果，不能复用；**新鲜度**是风险状态——来源变化、上游失效、内容被改写，说明这份结果已经不是最初那份，但它已经结算的事实不会被“取消”，因此仍可复用，风险随结果一起交给消费方，由当前任务决定是否重算。

这条划分是有意的：失效标记推翻的是“它仍然适用于现在”的判断，不是“它曾经被正确结算”这件事。把两者混为一谈，等于让任何上游变动都抹掉账本里已有的结论。来源身份只用于追溯；它本身不等于结果有效性的证明，也不自动成为语义复用的身份门。

### Backend / carrier：实际计算的承载层

MLX、llama.cpp、模型进程和 KV Cache 承担具体计算与物理状态。它们可以变化，但不能替代 ES 的执行权威或 IS 的信息有效性判断。

### 一次已完成工作如何进入下一次执行

```text
旧执行 / 模型 / 工具
        |
        v
   结果完成
        |
        v
  语义合同与来源依据
        |
        v
   ES 推进 + IS 结算
        |
        v
  保存结果、版本、依赖与有效性
        |
        v
  后续执行检索并重新核验
        |
    +---+------------------------------+
    |                                  |
    v                                  v
  记录完整                        记录缺失 / 内容为空
    |                                  |
    v                                  v
  零模型调用复用                  拒绝复用，转入生成
  来源变化、上游失效或内容被改写的
  结果随附风险提示，由消费方
  决定是否重算
```

这描述的是系统机制，不代表所有模型、Agent、后端和安装形态都已经完成相同范围的端到端验收。

## Digest：让最小充分信息进入上下文

持久化信息只有能在下一次执行中被正确使用，才真正有价值。

SimiGo 的 Digest 路径把已完成的历史内容按内容折叠为摘要，并在受管推理请求中替换相应的历史消息元素；工具调用与工具结果也遵循同一内容规则。最新一轮仍保留原文。摘要携带来源信息，使呈现压缩不改变信息的核验依据。

替换前需要通过覆盖和连续性校验；校验不足时采用有界 fail-open，保留相应原始内容，而不是把不完整摘要当成事实注入模型。

**两种复用不可混为一谈：**

- **语义信息复用（IS）**：后续执行重新核验已结算结果及其依赖；不以旧 KV 必须驻留为前提。
- **物理前缀 / KV 复用（Backend）**：复用模型的物理表示，必须满足模型、tokenizer、KV 布局、命名空间和前缀内容等兼容条件。

Digest 改变的是送入模型的上下文呈现；IS 决定信息是否仍可消费；KV 层决定物理表示是否可复用。它们相互配合，但不是同一项能力。我们不把摘要替换本身宣传为 KV 命中率或推理速度提升。

## 产品现在能做什么

| 能力 | 当前实现 |
|---|---|
| 受管推理入口 | 单端口提供 `/v1/chat/completions`、`/v1/completions`、`/v1/responses`、`/v1/messages` |
| Agent 接入 | 提供 `/v1/simigo/*` HTTP 路由与信息空间消费协议；MCP 门已关闭，Codex、Qoder、ZCode 等 Agent 一律走同一套 HTTP 路由 |
| 本地模型 | 内置 MLX；支持 llama.cpp / GGUF 的受管路径，也可采用 Ollama、LM Studio、SGLang 等外部服务端 |
| 云端模型 | 可配置云端上游路由；受管请求进入 SimiGo 的信息检索、上下文与结算路径。云端 API 不获得本地 KV 或 ES 快照续接权限 |
| 信息空间 | SQLite 持久化内容寻址对象、结算记录、来源与依赖关系、有效性和检索数据 |
| 轮次整理 | 新轮次写入时生成确定性机械摘要与关键词，并按内容判据归入信息空间房间 |
| 会话采集 | 支持从多种会话导出与客户端记录导入信息空间，包括 Markdown、Codex 日志、ChatGPT 导出、Google AI Studio 和 DeepSeek `conversations.json` |
| Digest 替换 | 对受管请求按内容折叠历史消息与工具腿；覆盖校验不足时有界回退原文 |
| 局域网访问 | 可启用局域网监听；非回环连接要求 TLS 与客户端凭证 |
| 参数管理 | `~/.simigo/config.json` 统一管理 `settings`、`models`、`tuning`；密钥保存在 macOS Keychain |

SimiGo 不负责替代 Agent 的规划器，也不接管客户端自身的工具规划与执行。客户端是否进入受管路径，取决于它实际使用的 SimiGo HTTP 接入方式，而不是仅仅因为它使用某个模型。

## 实现与证据边界

我们区分**代码已经实现**、**测试覆盖**、**真实机器读数**和**跨后端验收**，不将它们互相替代。

- 产品代码已有 ES 推进、IS 结算与检索、受管 Chat / Responses 路径、Digest 替换和条件复用机制。
- MLX 与 llama.cpp / GGUF 各有其执行和载体实现；一个后端的结果不自动证明另一个后端符合相同合同。
- Wire 层与便携宿主 `simigo-server` 已在 Windows / Ubuntu 车道真编译并跑通 `/v1/models`、chat completion、本地引擎与上游路由；桌面外壳仍只有 macOS 一种形态。逐项现状见 [可移植性底账](docs/code-map/PORTABILITY.md)。
- 测试中的零模型调用复用，不等于已经释放旧模型进程和 KV Cache 后，再从全新执行状态完成真实模型续接。
- Digest 的替换正确性有测试覆盖，但**来源充分性目前无自动检查**：用于判定充分性的 L3 九格线已闭合为不可用（研究仓 R-25——判据由构造保证），因此既不等于已证明物理 KV 命中或推理成本下降，也不能读作「来源一定带全」。见 [Open Problems 第 15 条](docs/knowledge/open-problems/README.md)。
- 安装形态走过真实使用：每次打包后都装入 `/Applications` 启动并服务真实请求（当前实例 2.2.8 (36)）；未覆盖的是全新机器上的零配置首启与第三方环境。
- 不同 Agent、API wire、云端路由和安装版本的能力，以各自的实际接入与验收范围为准。
- 渲染合同（纯函数、形状不变、易失层不落表、腿按操作分派、折与不折是结果比较）是当前产品不变量，见 [渲染是纯函数](docs/knowledge/invariants/INVARIANT_RENDER_IS_A_PURE_FUNCTION.md)。研究裁定的结论落在本仓何处，由 [裁定落点表](docs/knowledge/ruling-landings.tsv) 登记，并由 tools/ruling_landings.py 校验——**引用一个研究裁定，等于承诺本仓有一处落点**。

### 已测量的读数

下表来自装入 `/Applications` 后运行的安装实例，不是构建目录；数据源是运行时为每个**进入折叠渲染的请求**写下的 `[ELEMENT_PREFIX]` 行，不是事后重建。

**复现前提**：该行是诊断级的。Release 构建默认丢弃它，除非打开诊断（设置里的诊断日志，或 `SIMIGO_TRACE_DIAGNOSTICS=1`）。命令：`python3 tools/digest_metrics.py`。

**单位由行自带标记**：新写入的行带 `unit=bytes`，计 UTF-8 字节；标记加入之前写的行计的是 Swift **字符数**，不是字节——摘要输出是中文，两者相差约三倍。工具按单位分流统计，两种单位**从不混算**。下表的绝对量是**字符口径**（快照取自标记加入之前），比率不受单位影响（同一单位的前后比）。

| 读数 | 数值（2026-12-14 22:11 快照，字符口径） | 口径 |
|---|---|---|
| Digest · 折叠区间 | 19.0 亿字符 → 9.6 亿字符（−49.5%） | 2026-12-11 → 12-14，8,153 条 `[ELEMENT_PREFIX]` 行（8,003 条发生折叠）。口径 = 整条渲染数组的 `content` 文本在**元素折叠**前后；轮级摘要替换**已经**应用在这个数组上，所以这个差只隔离元素折叠，不含轮级替换自身的节省；不含 `tool_calls.arguments` |
| Digest · 被替换元素 | 16.0 亿字符 → 5.6 亿字符（−64.4%） | 只统计被替换的元素与工具腿（含工具腿参数） |
| 单请求节省 | 中位 −48.1%；p10 −19.0%；p90 −61.1% | 只统计发生折叠的行；p10 / p90 取下位序统计量，不是插值分位数 |
| 会话覆盖 | 50 个会话中 9 个出现正节省 | 剔除请求最多的会话 `01a247b3-4e3`（7,680 行）后为 573 行 −34.3%；「50」是 trace 中出现过的会话数，不是产品全部会话 |
| 折叠规则版本 | `rule=v2` 4,623 行 · `rule=v3` 3,630 行 | 窗口内混了两个规则版本（v2→v3 是操作分派，v3 之后是比较式折叠与预算迁移），聚合值跨越两个版本 |
| IS 账本 | 41,116 条已提交轮次 · 10,543 条轮摘要 · 11,204 个结算（其中 7,593 个检索结算） | 本机 `~/.simigo/simigo.sqlite3`，**不由上面的脚本产出**：`chat_messages` where `turn_state='committed'`；`turn_digests`；`settlements`；`retrieval_settlements`。库随使用增长，计数按 2026-12-14 读取 |
| 零模型调用复用 | 测试流量 82 次；生产流量另有 80 次，但属另一条机制 | 账本 `information_reuse_events` where `model_calls=0`：这 82 行的 76 个 `session_id` **全是测试与探针标签**（`info-…`、`t1-complete-…`、`ab-on/off-…`、`probe-shape-…` 等），实际服务 Codex 的会话 `01a247b3` 在该表 **0 行**，故不得读作真实流量下的复用计数；同库 `settlement_consumptions` 仅 7 行、全部是 2026-10-26 A/B 实验的 `exact-repeat` 夹具。生产流量里的零模型调用是 `[COMPACT_ANSWER] … model_calls=0`（2026-12-13/14，旗舰会话 80 次）——用 IS 直接回答客户端的**压缩请求**，本地合成的答复不进响应历史，与答案复用短路（`simigo.answer_reuse`）不是同一机制，两者不得合并计为同一证据 |
| 运行时契约测试 | 761 例 | 外部独立 `swift test` 761/761 通过（2026-12-14） |

窗口随日志轮转滚动，数值会变：同一脚本在 2026-12-14 23:31 复算为 8,253 行（8,103 条发生折叠）、−49.4%、−64.3%、中位 −47.8%、p10 −19.3%。**引用必须带快照时刻，复现以脚本为准。**

单点会漂移，序列才稳：同一口径（字符单位）下逐日的折叠节省为 12-11 −54.8%、12-12 −47.3%、12-13 −52.5%、12-14 −45.5%（2026-12-14 23:58 复算：8,313 行、8,163 条发生折叠、−49.4% / −64.3%、中位 −47.6%、p10 −19.5%、p90 −61.1%）。稳定的是「折叠掉四成到五成」这个量级，不是某个单点的精确值。每版打包后都装入 `/Applications` 启动并跑真实请求（见 [v2.2.8 发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md) §九「安装版复验已做」），发布读数因此是**每版重采**的——快照漂移不等于无人复验。

这些是**渲染层**读数：说明进入模型的历史确实被折叠，不说明 KV 命中、TTFT 或推理速度（载体层读数另见 `docs/lessons/`）。字符不等于字节，字节不等于 token，换算取决于内容与分词器。折叠了多少还取决于当时生效的 `tuning.digest*Chars` 预算（默认 900/240/1200/160，启动时读一次），不是产品常量。

研究假设、实验设计、原始读数和日期化更正单独维护；本页只介绍产品机制与当前实现，不把研究中的目标当成已交付能力。

## 安装与使用

- **下载**：前往 [GitHub Releases](https://github.com/slamfinger/SimiGo/releases) 查看已发布的安装包。请以对应版本的 [RELEASE.md](RELEASE.md) 核对提交身份、签名状态、文件大小和 SHA-256；主分支版本号不等于正式发布。
- **首次启动**：SimiGo 在 `~/.simigo` 下初始化信息空间、配置和运行目录。已有数据库与配置按版本迁移，不应被当作可随意覆盖的临时缓存。
- **接入 Agent**：本机使用 OpenAI-compatible API 与 `/v1/simigo/*` 路由；局域网客户端使用注册的客户端凭证。具体端点、身份与请求合同见 [Agent 接入说明](docs/AGENT-ACCESS.md)。
- **配置**：`~/.simigo/config.json` 分为 `settings`、`models`、`tuning`。缺失字段采用代码默认值；云端密钥不写入该文件。便携宿主 `simigo-server` 读同一份 `settings`（`APIPort`、`LLaMAModelPath`、`LlamaServerBin`），环境变量优先，且只读不写。

## 从源码构建

需要 Apple Silicon macOS 与 Xcode：

```bash
git clone https://github.com/slamfinger/SimiGo.git
cd SimiGo
tools/open_source_audit.sh
xcodebuild build \
  -project SimiGo.xcodeproj \
  -scheme SimiGo \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath build/release \
  ENABLE_CODE_COVERAGE=NO \
  CLANG_COVERAGE_MAPPING=NO
```

模型权重由用户从模型发布方另行获取并遵守其许可；本仓库不分发模型权重。普通 `xcodebuild test` 不构成用户数据隔离保证；隔离测试边界和跑法见 [CONTRIBUTING.md](CONTRIBUTING.md) 与 `tools/run_isolated_tests.sh`。

## 文档

- [Agent API 接入合同](docs/AGENT-ACCESS.md)
- [架构决策索引](docs/decisions/README.md)
- [代码地图](docs/code-map/README.md)
- [可移植性底账](docs/code-map/PORTABILITY.md)
- [当前未关闭问题](docs/knowledge/open-problems/README.md)
- [部署与源码构建](部署指南.md)
- [当前发布记录](RELEASE.md) · [发布历史](docs/releases/README.md)

## License

源码与参考实现采用 Apache-2.0；文档采用 CC-BY-4.0；SimiGo 名称与官方品牌不随源码许可授予。模型权重不随本仓库分发。详见 [LICENSE](LICENSE)、[LICENSE-DOCS](LICENSE-DOCS)、[NOTICE](NOTICE)、[OPEN_SOURCE.md](OPEN_SOURCE.md)。
