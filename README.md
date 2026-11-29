# SimiGo

> **A persistent information runtime for AI Agents.**  
> **Make AI work persist beyond a model call.**

SimiGo gives local and cloud Agents a shared, verifiable **Information Space**. Completed work can be retrieved, checked against its sources and dependencies, and settled for future executions—without treating chat history, a running model process, or its KV cache as the source of truth.

**SimiGo is not an inference engine.** It does host local backends (MLX, llama.cpp) and exposes an OpenAI-compatible entry, but it does not replace the model that reasons or the Agent that plans and uses tools. It manages the information and execution lifecycle around them, so work can remain useful as models, sessions, and execution processes change.

[Architecture](#the-model) · [How it works](#from-a-model-call-to-continuous-work) · [Research and evidence](#research-and-evidence) · [Agent integration](docs/AGENT-ACCESS.md) · [Documentation map](docs/README.md)

---

## Why SimiGo

An Agent's context is temporary. A model call ends; a session can be closed; a model process and its KV cache can be released. Yet the work already completed may still matter to the next task.

Ordinary conversation history is not enough to make that work safe to reuse. A later execution needs to know what was established, where it came from, which versions and dependencies it relied on, and whether those facts are still valid.

SimiGo addresses this as an information-continuity problem. What the Information Space preserves is not merely data, but the conditions under which completed work can be understood, verified, and used again:

- **Preserve completed work as verifiable information**, not merely as text in a transcript.
- **Let a new execution re-evaluate and consume prior results** when their integrity, validity, dependencies, and declared contract still hold.
- **Keep information continuity separate from physical model state.** Semantic reuse does not require the old model process or its KV representation to remain alive.

The central question is:

> Can completed computation outlive the model process and its KV cache, then be verified and used by a genuinely new execution—without repeating work that is already complete?

## Origin of the research

SimiGo began with a problem in local model execution. What emerged was that the thing which must persist is not the model's runtime state, but completed work that is still valid and can be verified and used by a later execution. Execution state alone could not say how that work should remain, so the Information Space came first; retrieval, Brief, and Digest followed to make it findable, understandable, and usable again — each answering a problem the previous stage exposed.

Digest Substitution then returned the question to the physical layer of inference: can completed information replace model-facing history in the actual inference path, release the old KV cache, and let a new execution continue without redoing the work? This was not a pre-planned product route. SimiGo is neither an information-management tool that later acquired inference nor an inference engine that later acquired memory; it asks whether completed, still-valid work can outlive the execution and become something the next inference can rely on.

## From a model call to continuous work

The same managed information lifecycle can serve local and cloud model routes:

```mermaid
flowchart TD
    A["Agent task"] --> B["SimiGo managed request"]
    B --> C["Retrieve from Information Space"]
    C --> D["Brief + source context"]
    D --> E["Model reasoning"]
    E --> F["Settle completed result"]
    F --> G["Information Space"]
    G --> H["A later, fresh execution"]
    H --> C
    subgraph Backends
      L["Local model runtime"]
      R["Configured Cloud API"]
    end
    E --- L
    E --- R
```

A request enters SimiGo's managed path. SimiGo retrieves relevant information and source context, the selected model reasons, and completed work can be settled back into the Information Space. A later execution can retrieve and re-check that work instead of assuming that the previous prompt or model state still exists.

Brief is the orientation layer: a short, project-level judgement of what the space contains, how far the work has got, and what remains open. It gives a new execution the frame in which retrieved material can be understood, without replaying the history that produced it.

The Information Space remains the information authority. The model remains responsible for reasoning. SimiGo does not infer that a result is valid merely because it was produced by the same model.

## The model

SimiGo separates three responsibilities that are often collapsed into a single model session.

| Part | Responsibility | Not the same as |
|---|---|---|
| **Information Space (IS / PALACE)** | Holds settled results, provenance, versions, dependency relationships, validity basis, and consumption records | Chat history, an unqualified vector cache, or execution authority |
| **Execution State (ES)** | Governs execution identity, lineage, progress, branching, settlement, and continuation | A model process, KV cache, or physical snapshot |
| **Backend / carrier** | Performs computation and holds backend-specific physical state: local runtimes, model processes, KV representations, or a Cloud API | The semantic truth or validity of a settled result |

**ES governs how execution continues. IS governs what information is settled and whether it may be consumed.** The backend performs the computation; it does not become the authority for the meaning or validity of the result.

This also separates two forms of reuse:

- **Semantic result reuse:** a fresh execution verifies a settled result and its dependency closure through IS. It can consume the result without carrying the old KV representation.
- **Physical representation reuse:** a compatible backend may reuse a prefix or KV representation to reduce repeated prefill. This is a separate optimization with stricter model, tokenizer, layout, namespace, and prefix-boundary requirements.

SimiGo does not claim that KV caches are unnecessary. It removes the assumption that the continued availability of a particular KV cache is what makes completed information reusable.

## What the current code does

The current mainline brings the information lifecycle into the managed Agent request path.

### Local and cloud Agents, one information lifecycle

- Managed local model requests and configured Cloud API requests use the same InformationTurn path.
- Chat Completions and Responses requests can retrieve IS information, receive Brief and source context, and settle completed results through SimiGo.
- Cloud model identity is recorded as provenance. A cloud request does **not** acquire local KV, branch, or ES snapshot-continuation authority.
- Authenticated HTTP Brief access is available directly. MCP remains available for compatibility and explicit lifecycle integrations, but it is not a prerequisite for ordinary Agent IS / Brief access.

### Source-aware Digest

Long conversation history is a presentation format, not the source of truth. SimiGo can replace eligible settled turns in the model-facing prefix with compact digests while preserving a source carrier containing the precise fields needed for later verification.

- The source carrier preserves source identity, version, status, supersession relationship, and value.
- Only a valid, continuous covered prefix is substituted. Invalid or incomplete source material falls back to raw history; source blocks are not silently truncated to fit a budget.
- Digest generation uses an available, idle local model. When local inference is busy or unavailable, SimiGo uses a deterministic mechanical fallback; cloud inference is not used to create the digest.
- The digest changes how information is presented to the model. It does not replace the IS record or decide whether a source is valid.

This is a fail-open presentation strategy: preserve the original information whenever a safe substitution cannot be established.

## Research and evidence

SimiGo is both a working product and an ongoing systems-research project. Its claims are tied to explicit experiment scopes rather than generalized from a single green test.

### Carrier-independent result continuity

The research has separately exercised the core path on MLX and llama.cpp: settle a result, release the old execution carrier and KV state, create a new execution context, and consume the verified result through IS.

These are backend-specific experimental results. They do not establish that KV representations are portable between engines, nor do they imply universal backend conformance.

### Digest substitution

The successor13 L3 experiment tested whether a digest plus its source carrier could preserve source selection and binding under a bounded research-isolated task.

- Digest arm: 9/9 valid cases passed the contract.
- Raw-history arm: 7/9 passed the contract.
- The raw arm was not a perfect control, and the result is scoped to one model, one build, one greedy run, no tools, and an ordered nine-case sequence.
- Across the nine digest cells the experiment issued `model_calls=117`. The Digest B6 receipts recorded zero positive cache hits. That zero is a property of the fixture, not a measurement of the substituted pipeline: the receipts predate the IR semantic layer and were produced by an Agent-direct harness that assembled the substituted prefix itself, so no stable prefix ever reached the backend as a prefix. **It does not prove physical KV reuse or cache-performance gains — and it does not show that a substituted prefix stays cold.** The raw − digest difference is not attributed to substitution alone.

See the [Digest substitution contract](docs/research/es-is/DIGEST_SUBSTITUTION_CONTRACT_V0.1_20261126.md) and [experiment index](docs/experiments/README.md).

### Local + Cloud implementation status

The dual local / Cloud API managed path is merged into `main` in [PR #373](https://github.com/slamfinger/SimiGo/pull/373). Mainline tests cover routing, shared IS behavior, Brief access, tool-policy preservation, and fallback behavior.

The full real-machine local-model + Cloud API end-to-end run, including live settlement readback and digest behavior across both routes, remains to be verified. A merged implementation and passing CI are not presented as a substitute for that real-machine evidence.

### What SimiGo does not claim

- That it is a model, inference engine, or Agent planner.
- That all model backends share a portable KV representation.
- That every settled result is automatically reusable; integrity, validity, dependencies, contract, and applicable policy still matter.
- That the bounded Digest semantic/structural result proves lower latency, positive KV cache hits, or universal token-cost savings.
- That CI coverage alone proves every installed-build or real-model integration path.
- That a recovery-cost comparison between IS recovery and repeated prefill has been measured; the paired N2 / N0 observation is still pending.

## Work with SimiGo

SimiGo is designed to sit alongside Agent and model systems rather than replace them.

- **Agent integration:** [managed API, Information Space, Brief, and MCP contracts](docs/AGENT-ACCESS.md).
- **Research and experiments:** [experiment index](docs/experiments/README.md), [ES / IS research notes](docs/research/es-is/README.md), and [Digest substitution contract](docs/research/es-is/DIGEST_SUBSTITUTION_CONTRACT_V0.1_20261126.md).
- **Current limitations:** [open problems and evidence boundaries](docs/knowledge/open-problems/README.md).
- **Project documentation:** [documentation map](docs/README.md).

---

## 中文说明

**SimiGo 是面向 AI Agent 的持久化信息运行时。让 Agent 的工作超越一次模型调用而持续存在。**

SimiGo 让本地与云端 Agent 使用同一个受管信息空间。已经完成的工作可以被检索、依据来源和依赖重新验证，并结算为后续执行可以使用的信息；它不把聊天记录、正在运行的模型进程或 KV Cache 当作事实本身。

**SimiGo 不是推理引擎。** 它确实托管本地后端（MLX、llama.cpp）并对外提供 OpenAI 兼容入口，但它不替代负责推理的模型，也不替代负责规划和调用工具的 Agent。它管理 Agent 周围的信息与执行生命周期，让工作能够跨模型、会话和执行进程延续。

### 研究是怎么走到今天的

SimiGo 从解决本地大模型执行问题开始。逐渐发现，真正需要持续存在的不是模型的运行状态，而是已经完成、仍然有效、可以被后续执行验证和使用的信息。执行状态本身回答不了「工作以什么形式留下」，于是有了信息空间；检索、Brief、Digest 随后出现，让这些信息能被找到、被理解、被重新使用——每一步都在回答上一步暴露的问题。

Digest Substitution 又把问题带回模型推理物理层：已完成的信息能否在真实推理路径中替代模型历史上下文、释放旧 KV Cache，让新执行不重做已完成的工作？这不是预先规划的产品路线。SimiGo 既不是后来附带推理能力的信息管理工具，也不是后来增加记忆功能的推理引擎；它始终在问：已完成且仍然有效的工作，能否脱离执行过程，成为下一次推理真正可以依赖的基础？

### 它解决什么问题

Agent 的上下文是临时的。模型调用会结束，会话可以关闭，模型进程和 KV Cache 也可以释放。但已经完成的工作仍然可能对下一项任务有价值。

普通聊天历史不足以保证安全复用。后续执行还需要知道结果从哪里来、依赖哪些版本和来源、这些依据现在是否仍然有效。信息空间保存的不只是数据，而是已完成工作能够被后续执行重新理解、验证和使用的条件。

SimiGo 研究并实现的是：**已完成的计算能否脱离旧模型进程与 KV Cache，在新的执行状态中重新核验并继续使用，而不重复完成过的工作？**

Brief 是定位层：用一段简短的项目级判断说明这个信息空间里有什么、工作做到哪、还有什么没关。它让新的执行先得到理解检索材料的框架，而不必重放产生这些材料的历史。

### 三个不同的职责边界

- **Information Space（IS / PALACE）**：保存已结算结果、来源、版本、依赖关系、有效性依据及消费记录。
- **Execution State（ES）**：管理执行身份、谱系、进度、分支、结算与续接。
- **Backend / carrier**：承载实际计算和物理状态，例如本地运行时、模型进程、KV 表示或云端 API。

ES 决定执行如何继续；IS 记录什么信息已经结算、现在能否消费；Backend 负责计算，但不裁决结果的语义与有效性。

因此需要区分两种复用：

- **语义结果复用**：新的 ES 通过 IS 重新验证结果及其依赖闭包，不必携带旧 KV 表示。
- **物理表示复用**：兼容的 Backend 可以复用前缀或 KV 表示，减少重复 prefill；它有独立且更严格的模型、Tokenizer、KV 布局、命名空间和前缀边界要求。

SimiGo 并不排斥 KV Cache，而是不再把已完成信息的可延续性建立在某一份 KV Cache 必须持续驻留这一前提上。

### 当前主线实现

- 本地模型请求与配置的 Cloud API 请求进入共同的 InformationTurn 路径。
- Chat Completions 和 Responses 可使用统一的 IS 检索、Brief、来源上下文、结算和 Digest 前缀替换路径。
- 云端模型身份作为来源记录；云端请求不获得本地 KV、分支或 ES 快照续接权限。
- 普通 IS / Brief 访问有受认证的 HTTP 入口，不再要求 MCP 作为前置条件；MCP 继续保留为兼容和显式生命周期集成方式。

### Digest：压缩呈现，不改变事实来源

SimiGo 可以将符合条件的已结算历史轮次替换为紧凑摘要，同时保留精确来源载体。来源块失效、覆盖不完整或预算不足时，系统回退保留原始历史，不静默丢弃来源依据。

Digest 改变模型看到的上下文呈现方式，不替代 IS，也不独立裁决来源有效性。本地模型空闲时可以生成摘要；本地推理繁忙或不可用时采用确定性的机械摘要，不使用云端推理生成摘要。

### 研究证据与边界

MLX 和 llama.cpp 已分别进行载体独立性实验；这不代表两种引擎的 KV 表示可以互换，也不代表所有后端都已统一认证。

Digest successor13 L3 研究隔离实验中，Digest 臂 9/9 通过合同，raw 历史臂 7/9。该结果是单模型、单 build、单次 greedy、无工具的有限范围读数；raw 不是完美控制。九格 digest 共发出 `model_calls=117` 次生成，B6 回执没有正向 cache hit。**那个 0 是夹具属性，不是对替换后管线的测量**：该批回执早于 IR 语义适配层，由 Agent 直连的夹具自行拼装替换后的前缀，前缀没有以稳定形态到达后端。因此它既不能证明物理 KV 复用或缓存收益，也**不能读成「替换后仍然冷」**；raw − digest 的差值也不单独归因于替换。

本地与 Cloud API 共同 IS 路径已合入主线（[PR #373](https://github.com/slamfinger/SimiGo/pull/373)），但完整的真实机器双后端端到端验证仍待补齐。代码合并与 CI 通过不能替代真机证据。

### 深入了解

- [Agent API 与接入合同](docs/AGENT-ACCESS.md)
- [实验索引](docs/experiments/README.md)
- [ES / IS 研究笔记](docs/research/es-is/README.md)
- [Digest 替换态消费契约](docs/research/es-is/DIGEST_SUBSTITUTION_CONTRACT_V0.1_20261126.md)
- [当前未关闭问题与证据边界](docs/knowledge/open-problems/README.md)
- [文档导航](docs/README.md)

---

## License

SimiGo source code and reference implementation are licensed under Apache-2.0. Research documents, contracts, and evidence are licensed under CC-BY-4.0. The SimiGo name and official branding are not granted under the source license. Model weights are not distributed with this repository.

See [LICENSE](LICENSE), [LICENSE-DOCS](LICENSE-DOCS), and [NOTICE](NOTICE).
