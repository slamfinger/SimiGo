# SimiGo

> **本地与云端 Agent 共用的信息空间与执行连续性运行时。**
> macOS 菜单栏应用，单端口 8000，同时是推理入口与信息空间的宿主。

SimiGo 让 Agent 已经完成的工作活过一次会话：结果带着来源、版本、依赖与有效性**结算**进信息空间（IS），下一次执行可以检索到它、核验它，然后直接消费，而不是重新问一遍。

**SimiGo 不是推理引擎。** 它不替代负责推理的模型，也不替代负责规划与用工具的 Agent；它管的是这两者周围的信息与执行生命周期。研究背景、实验证据与结论边界在 [ES-IS-research](https://github.com/slamfinger/ES-IS-research)（私有仓），本仓只讲产品实现。

## 装好之后有什么

| 能力 | 现有实现 |
|---|---|
| 推理入口 | 单端口 8000 挂四类协议：`/v1/chat/completions`、`/v1/completions`、`/v1/responses`、`/v1/messages`；外部 Agent 另有 `/mcp` |
| 本地引擎 | 内置 MLX（Apple Silicon 原生）；llama.cpp / GGUF（可检测已装、按锁定版本重建、或采用外部服务端）；Ollama、LM Studio、SGLang 为「采用型」外部服务端 |
| 云端路由 | 每个云端上游一条路由，按 provider 的模型名直呼；请求由 SimiGo 转发并进入同一条结算路径 |
| 信息空间 | `~/.simigo/simigo.sqlite3`：内容寻址对象、结算记录、来源与依赖边、失效传播、检索结算 |
| 轮次进库 | 新轮次写库即补机械摘要与关键词（确定性抽提，零模型调用）；按内容判据归房间，每轴最多一个房间 |
| 摘要前缀替换 | 数组前 k−1 条按内容折叠进摘要、只有最新一条保原文；工具腿与消息元素同一规则；不满足覆盖校验时有界 fail-open，绝不渲染错误内容 |
| 采集 | 一次按钮把目录里的会话搬进库（Markdown 导出、Codex 日志、ChatGPT 导出、Google AI Studio、DeepSeek `conversations.json`），同时回填来源时间 |
| 缺口与补录 | 设置页显示五项缺口（轮账、时间、摘要、关键词、房间），缺了才出现「开始」，一次按序跑完 |
| 局域网 | 可开，绑 `0.0.0.0` 并经 Bonjour 广播；非回环连接必须走 TLS 且带客户端凭证 |
| 配置 | 一份 `~/.simigo/config.json`（`settings` / `models` / `tuning`），首次启动自动生成，可手改；密钥仍在 Keychain |

## 安装

从 [Releases](https://github.com/slamfinger/SimiGo/releases) 取最新 DMG，把 `SimiGo.app` 拖进 `Applications`。产物是 ad-hoc 签名、未公证，首次打开需在「系统设置 → 隐私与安全性」放行。当前产物的身份、大小与 SHA-256 见 [RELEASE.md](RELEASE.md)。

## 首次启动会建什么

全部建在 `~/.simigo` 下，**缺什么补什么，已有的绝不动**：

| 路径 | 行为 |
|---|---|
| `simigo.sqlite3` | 不存在则新建并跑完建表/迁移；已存在则只跑幂等迁移（`schemaVersion` 不到才补，到了就跳过），不重建、不清空 |
| `config.json` | 不存在则写入全部参数的代码默认值；已存在则读它，版本落后时原地补写新键 |
| `bin/` `logs/` `manifests/` `sources/` `staging/` `build/` `state/` | 运行目录；`bin` 放自举下载的引擎与 `hf` |
| `manifests/bootstrap-report.json` | 每次启动的引导报告（逐步状态、发现的模型数、schema 版本） |

引导永不致命：失败写进报告并记日志，应用照常启动。云端 key 不在明文里，存在 Keychain。

## 接 Agent

本机回环即 owner，无凭证；局域网连接需要 Bearer 客户端凭证。接入合同、可用的 OpenAI-compatible 入口与 MCP 生命周期见 [docs/AGENT-ACCESS.md](docs/AGENT-ACCESS.md)。

## 配置

`~/.simigo/config.json` 三块：`settings`（端口、监听模式、引擎、模型目录、契约追加、诊断开关）、`models`（每模型生成参数：temperature、ctxSize、GPU 层数、`sleepIdleSeconds` 等）、`tuning`（运行时参数：空闲卸载 30 s、SSE 心跳 5 s、请求头/体超时、预填分档 [2048,1024,512]、并发档位、预算采样与校准有效期）。

改完重启生效；`tuning` 每轮带文件时间戳复查，保存即对下一轮生效。缺键保持代码默认值，整块删掉也合法。文件解析失败时改名为 `config.corrupt-<时间戳>.json` 保留，不会被静默覆盖。详见[部署指南](部署指南.md)。

## 从源码构建

需要 Apple Silicon macOS + Xcode：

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

最后两个开关不能省：本机 `xcodebuild` 默认给 C 目标加 `-fprofile-instr-generate`，包会大六成（24 MB → 38 MB），测试构建还可能在 `yyjson` 上撞 `___llvm_profile_runtime` 未定义符号。打包走 `tools/make_release_dmg.sh`。模型权重不随仓库分发，由用户从模型发布方另行获取。

普通 `xcodebuild test` 不构成用户数据隔离保证（App-hosted 测试可能触及真实 `~/.simigo`）；隔离边界与跑法见 [CONTRIBUTING.md](CONTRIBUTING.md) 与 `tools/run_isolated_tests.sh`。

## 不做的事

- 不替代 Agent 的 planner，不接管客户端的工具规划与执行。
- 不把「同一模型」当作结果仍然有效的证明；语义复用看结果自身的来源、依赖与有效性，只有物理 KV 表示才要求模型/tokenizer/布局相容。
- 不承诺「所有 backend 都已通过跨载体验收」：MLX 与 llama.cpp 各有自己的读数，单侧读数不外推到另一侧。

## 文档

- [文档导航](docs/README.md) · [代码地图](docs/code-map/README.md) · [架构决策](docs/decisions/README.md)
- [当前未关闭问题](docs/knowledge/open-problems/README.md) · [工程教训](docs/lessons/README.md)
- [部署与源码构建](部署指南.md) · [当前发布记录](RELEASE.md) · [发布历史](docs/releases/README.md)
- 研究线（假设、实验、证据、失败记录）：[ES-IS-research](https://github.com/slamfinger/ES-IS-research) —— 本仓不保留研究副本

## License

源码与参考实现采用 Apache-2.0；文档采用 CC-BY-4.0；SimiGo 名称与官方品牌不随源码许可授予。模型权重不随本仓库分发。详见 [LICENSE](LICENSE)、[LICENSE-DOCS](LICENSE-DOCS)、[NOTICE](NOTICE)、[OPEN_SOURCE.md](OPEN_SOURCE.md)。
