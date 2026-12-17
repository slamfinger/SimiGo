# VeriCarry v2.2.8 发布说明

## 一、版本

| 项 | 值 |
| --- | --- |
| 版本 / 构建号 | 2.2.8 / 41 |
| 版本性质 | 正式发布（VeriCarry 首包；本地模型思考开关与内存回收修复） |
| 分支 / 提交 | `main`；发布时以 tag 指向的提交为准 |
| 平台 | Apple Silicon macOS 26.4+ |
| 产物 | `VeriCarry-v2.2.8-41-c7578aee.dmg` |
| 大小 | 23,654,707 bytes |
| DMG SHA-256 | `eed86e3b4a18c712d415d04a0ea79ce6f818fb1006edd4fc998234ae1cc4f64d` |
| 可执行文件 SHA-256 前八位 | `c7578aee` |
| 签名 | ad-hoc，未公证；首次打开需在「系统设置 → 隐私与安全性」放行 |

DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

产品是什么、安装形态与能力面，见 [v2.2.7 说明](RELEASE_NOTES_v2.2.7.md)。第一至九节保留
构建 33 的说明与证据；第十二节写构建 41 相对 33 的变化。

## 二、一处配置

设置散落在各处的问题在本版收口：`~/.vericarry/config.json` 成为唯一入口。

- **安装即生成**：首启向导落位时写出 `config.json`；缺项按内置默认补齐，已有值不动。
- **硬编码参数外置**：窗口、预填、并发、检索、摘要、预算等常量改为从配置读取，改完重启生效。
- **大模型参数搬进来**：以前写在 plist 里的模型参数，现在由 `config.json` 承载并统一读写。
- **外部依赖自举**：`hf` 不再要求本机已装 Homebrew —— 有 brew 就用 brew，没有就用受管虚拟环境
  装 `huggingface_hub[cli]`，与 llama.cpp 一样落到 `~/.vericarry/bin`。

## 三、产品仓只留产品代码

- 研究资料整体迁出到 `ES-IS-research`，产品仓只留迁移记录（#463）。
- 无头实验入口与测量工具、四个研究开关一并移出（#471 / #472）。
- 首页重写为产品实现介绍，不再是研究专项的落地页（#489）。

## 四、接入：契约给方向，护栏不设门

- 消费契约挂进 agent 的指令块（#434），交付点收敛为一处（#435）。
- 拆掉三道曾把正常请求挡在门外的判据：`unknown_tool`、`session_id`、复用准入。
  工具是否可用是 agent 使用者的职责，VeriCarry 不再替客户端判定。
- 本地模型代称统一：客户端写 `local` 即接当前已加载的模型；换模型不再切断云端转发（#409）。
- 原行检索只在共享两个查询词时准入（#465），相关度排序、时间携带、关键词作为数据处理（#483）。

## 五、前缀、折叠与重建

- 分叉时用已结算的 digest 重建被客户端删掉的历史（#456）。
- 折叠跟随客户端数组：问句之后的腿不算（#459），重复问句折到最近一次（#404）。
- 一条拓扑规则取代客户端形状表（#482）；prompt 形状改为一次测量的 trace，不再落表、不再生成文件。
- 预填步长按本轮真实工作量取档，暖会话不再被误降档（#481）。

## 六、平台边界与界面

- 平台边界、模块划分与并发隔离声明（#485）：引擎、协议、信息空间分层，为移植 Windows / Linux 让路。
- 菜单与版本页：模型行即开关（点开即启动、再点即停），版本页收拢 API 地址（本地 / 局域网，可复制）
  与日志入口，设置面板变短（#484）。

## 七、本版内的修复

- **流式失败轮先落账，再发终止事件**：两条流式 lane 原本在 `defer` 里关闭待定轮，而终止事件已经
  进了发送队列；连接可能先关，账本比客户端自己的历史晚一轮。现在失败路径在发终止事件之前关闭待定轮
  （`terminalizePendingInfoTurn` 幂等，`defer` 再跑一次是空操作）。
- 摘要首行是标题不是结论（#457）；压缩应答在发送队列上收口（#460）；超限时保最新轮（#461）。
- 云端流在 `[DONE]` 之后没有 `finish_reason` 是供应商的省略，不再判成半截流（#407）。

## 八、证据

- CI：`Open Source CI` run 49091821389（head `77a959ca`），9 项成功、1 项预注册跳过
  （Real MLX smoke）。P0/P1 的 12 个用例组、answer-reuse 回归、targeted tests、
  Windows / Ubuntu 跨平台车道、LOCALB 核心包与 Release audit 全绿。
- 本地：Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）无错误。
- 发布链：`release_chain.py` 7/7 PASS；`release_manifest.py check` PASS（567 输入 / 7 排除 /
  574 候选）；`open_source_audit.sh` 全 PASS。
- 打包核对：`hdiutil verify` VALID；`codesign --verify --deep --strict` 通过（adhoc）；
  包内 2.2.8 / 33，24 个文件，无 sqlite / jsonl / log；可执行文件路径字面量已擦除。

## 九、边界（这一版没有证明的）

- **流式失败轮的顺序修复没有本地复现**：原竞态在本机 5 次运行都没有出现，证据是 CI 上该 job 由红转绿。
  这是「按代码路径改对了」，不是「抓到了现场」。
- **安装版复验已做（本机）**：每次打包后都装进 `/Applications` 启动并跑真实请求，不是只在
  构建目录里跑。当前安装实例为 2.2.8 (36)（备份 35），进程自 2026-12-14 00:31 起服务，
  `~/.vericarry/logs/native_mlx_trace.log` 里是该实例写下的 `[DIGEST_*]`／`[ELEMENT_PREFIX]` 行。
  仍未做的是全新机器上的零配置首启与第三方用户环境。
- ad-hoc 签名、未公证；换机器首次打开要放行。
- Real MLX governed KV restore 在本版按预注册跳过，未在本版执行。
- `config.json` 的迁移只在开发机上验证：从旧 plist 读到的值与写入 `config.json` 的值一致，
  没有在全新机器上跑「零配置首启」。

## 十、本构建（2）相对（1）

- `/v1/models` 一行一个名字：本地只公布 `local`，云端行用供应商自己的模型 id（#494）。
  客户端按名字选模型时，不再看到本机导入清单里的多行本地副本，也不会把
  `Cloud API · …` 这类展示名当成模型名回送。
- 发布页正文与 `RELEASE.md` 对齐到实际上传的资产：上一版正文写的是重建前的哈希，
  与下载到的文件不一致；本版正文里的文件名、大小与 SHA-256 都取自这颗 DMG。

## 十一、本构建（33）相对（2）

### 平台：从"部分模块可编译"到"宿主端到端"

- 协议 / 传输 / 推理宿主的依赖边界拆开（#495–#513）：`Network`、`Security`、MLX 都退到守卫内，
  libc 收敛到 `LibC.swift` 一门，Windows 的文件层补上（#490），摘要换 swift-crypto（#496）。
- 完整 Wire 层（`VeriCarryHTTPServer`）与便携宿主（`vericarry-server`）在 windows-latest 与 ubuntu-24.04
  车道真编译并跑端到端：models、chat completion、本地引擎、上游路由（#533 的 run 49063256007）。
- 便携宿主支持本地 llama.cpp 引擎（`VERICARRY_ENGINE_GGUF`，别名 `local`）与多上游表
  （`chat` / `responses` / `anthropic` 三种 wire）；启动子进程前先清扫被 `-9` 打死留下的孤儿引擎
  （#533）。分支 fork / delete 仍拒绝——它们需要本地分支存储。
- 现状与缺口按模块记在 `docs/code-map/PORTABILITY.md`（#527 刷新）。

### 接入：MCP 面关闭

- MCP facade 收掉（#515）：客户端不再经 MCP 读 IS，一切以契约为准；契约块内的顺序钉住（#510）。

### 复用：失效是提示，不是拒绝

- 失效开关删除（#516、#529）：上游依赖失效、缺失、内容被改写，都保留原结算并按风险提示复用；
  只有自身记录缺失、内容为空这类完整性缺口继续拒绝。
- 复用不再要求 `demand_id` 对齐（#507、#524）；检索准备失败时仍以已结算答案服务（#506 / #509）。

### 折叠与替换：去门，预算进配置

- 位置折叠按 R-33 首次到达（#508）；一条腿是一次操作而不是一段文本（#531）。
- 尺寸门槛删除：折与不折只看"比原文短"，渲染预算从 `~/.vericarry/config.json` 读（#534）。
- 压缩标尺改量渲染后的轮（问句 + 折叠指针 + digest 头），不再按原始 leg 字节（#528）。

### 构建

- llama.cpp 按锁定版本重建，不再拉取会移动的 UI 资源（#530）。
- Xcode 构建告警清零（#526）。

## 十二、本构建（41）相对（33）

### VeriCarry 首包

- 产品名与显示名统一为 VeriCarry（`CFBundleDisplayName = VeriCarry`），首页移除名称说明。
- 本包是 VeriCarry 名称下第一颗发布的 DMG；ad-hoc 签名、未公证。

### 本地模型

- 推理请求里的 `reasoning_effort` / `reasoning` 不再强制把本地模型思考开关改成关闭；
  本地模型按配置的 `disableThinking` 执行，显式 `enable_thinking` / `disable_thinking`
  才覆盖模型配置。
- 卸载或挂起本地模型时清空所有已捕获线程的 MLX compile cache；GGUF 指纹改为在复用缓冲上
  原地 SHA-256，避免每 4 MB 块生成 `Data` 临时分配。

### 平台与外壳（构建 33 之后）

- macOS / Windows / Linux 壳统一为托盘 + 设置窗口；无浏览器页面，宿主不提供 `/ui`。
- Windows / Linux 设置窗可安装引擎、下载模型、按目录采集；Linux 托盘接入
  StatusNotifierItem / DBusMenu；Windows / Linux 局域网 TLS 路径补齐。
- CI 打包 Windows / Linux 的 SwiftPM resource bundles（#575）；Codex 模型目录只保留
  一个管理标记键（#577 后的单拼写修复）。

### 本包验证

- Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）无错误。
- `swift test --package-path Packages/VeriCarryRuntime` 通过；App 目标测试
  `HTTPChatParamsTests`（47）与 `MLXCompileCacheTests`（1）共 48 项通过。
- `release_manifest.py check` PASS（610 输入 / 7 排除 / 617 候选）。
- `hdiutil verify` VALID；挂载后 `codesign --verify --deep --strict` 通过；Info.plist 为
  2.2.8 / 41、显示名 VeriCarry；包内 24 个文件，无 sqlite / jsonl / log；可执行文件路径
  字面量已擦除。
