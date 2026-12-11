# 移植地图：Windows / Linux

**快照**：2026-12-09 现树。
**用途**：回答"要在 Windows 或 Linux 上跑 SimiGo，得动哪里"。本页只写现状与缺口，不写计划。

## 1. 判定口径

一个模块算**可移植**，需要同时满足两条：

1. **语言面**：只依赖 Foundation、SQLite（经 `CSQLite` 系统模块）、libc（经 `LibC`）。
2. **工程面**：不 import AppKit / SwiftUI / Network / MLX / Security。

第二条是硬条件：`Network.framework` 没有 Linux/Windows 实现，`MLX` 只有 Apple 载体，
`Security` 是 Keychain。三者都不能靠编译开关绕过去，只能换成别的实现。

## 2. 模块现状

| 模块 | 文件 | 行 | 判定 | 卡在哪 |
|---|---:|---:|---|---|
| SimiGoRuntimeContract | 37 | 30,000+ | **核心可移植** | libc 经 `LibC.swift` / `WindowsFileSystem.swift`；macOS 全量测试通过，Windows/Linux 由 CI 验证 |
| ExternalBrain | 2 | 278 | **可移植** | 无 |
| SimiGoHeadless | 4 | — | **可移植，Windows 待 CI** | 独立 loopback HTTP / OpenAI 兼容网关；raw socket 无第三方依赖 |
| ProcessRunner | 1 | — | **可移植，Windows 待 CI** | 子进程 `PATH` 分隔符与键名大小写按平台处理；已纳入根包测试 |
| ProcessTermination | 1 | — | **可移植，Windows 待 CI** | 单进程与进程树终止共用层；已纳入根包测试，桌面 Runtime 已接入 |
| ProcessInspection | 1 | — | **可移植，Windows 待 CI** | 端口归属与进程身份共用层；已纳入根包测试，桌面 Runtime 已接入 |
| PlatformSockets | 1 | — | **可移植，Windows 待 CI** | loopback socket 共用层；Windows Winsock / POSIX 分支已纳入根包测试 |
| Model 内容身份 | 1 | 512 | **可移植** | 摘要走 `NativeSHA256.Hasher`，文件走 `LibC`；根包 `SimiGoModelIdentity` 目标，Windows/Linux 由 CI 编译并跑 4 例 |
| Inference / Policy 工具治理 | 1 | 269 | **可移植** | `ToolGovernance.swift` 只依赖 Foundation，已随 `SimiGoInferenceHost` 编译；其余 4 个策略文件的卡点见 §5 |
| SimiGoCollection | 22 | 8,035 | 近可移植 | `TranscriptTailer` 等 4 文件直用 Darwin |
| LOCALBCore | 6 | 5,469 | 近可移植 | `Security` 2 处已 `canImport` 守卫；Darwin 2 处 |
| Protocol / Context | 7 | 1,768 | 近可移植 | `IRAdapters` 用 swift-crypto 的 `Crypto`（可移植） |
| Protocol / Continuation | 6 | 1,592 | 近可移植 | `SettlementEntry` 用 CoreFoundation（corelibs 有） |
| Protocol / Transport | 3 | 4,586 | 接缝就位，无第二实现 | Network 只在 `NetworkTransport.swift`；listener / connection 都过 `WireListener` / `WireConnection` |
| Protocol / Wire | 11 | 16,772 | 部分 | Chat / Responses 仍直接写 connection |
| Inference / Policy | 9 | 3,158 | 近可移植 | 宿主接缝（Runtime / ProcessRuntime）已脱离 AppKit、MLX 与 wire 编译；`ManagedGGUFRuntime` 仍认 HTTPServer |

Inference / Policy 剩下 4 个文件各自卡在哪（2026-12-10 实测，编译期报错）：

- `ExecutionPolicy.swift`：`RuntimeTuning`（外壳配置入口）不在核心包里，屏蔽它就等于改掉这个配置入口。
- `RequestBudget.swift`：2026-12-11 实测。`import Crypto` 已去掉，摘要改走
  `NativeSHA256.Hasher`（与 `GGUFModelIdentity` 同一条路，输出逐字节一致）；
  但文件仍编不进根包——真正的卡点是 8 处 `RuntimeConfig.tuning.*`（外壳配置单例）。
  下一刀是给这几个校准值一个注入面（启动时读一次 config.json），而不是再动哈希。
- `LifecycleGates.swift`：`AgentExecutionKey` 定义在 `Protocol/Wire/StreamTokenFilter.swift`，跟着它纳入就等于把 wire 拉进核心。
- `ExecutionLineage.swift`：`Synchronization.Mutex` 要求 macOS 15，而根包声明 `.macOS(.v14)`。
| Inference / Memory · Engine | 13 | 8,482 | 不可移植 | MLX / llama.cpp 载体 |
| Inference / Host · Observe | 4 | 1,078 | 部分 | 依赖引擎快照类型 |
| App | 15 | 7,064 | 不可移植 | AppKit / SwiftUI / SystemConfiguration |
| System | 6 | 3,696 | 部分 | `EngineOrphanSweep` / 进程三件套已跨平台化；`EnvManager` 仍是 launchctl / brew 路径 |

## 3. 三条边界（做完的）

### libc：`LibC.swift` 是唯一的门

`Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract/LibC.swift` 是 ES/IS 核心唯一
import `Darwin`/`Glibc` 的地方：系统调用包装、错误分类和 `FileStat` 时间戳字段的平台差异。
Windows 的 `WindowsFileSystem.swift` 把合成描述符映射到真实 `HANDLE`，保留逐组件禁重解析点、
句柄身份校验、位置独立读取和跨线程安全。SQLite 经 `Sources/CSQLite` 模块映射到
macOS/Linux 的 `sqlite3` 或 Windows SDK 的 `winsqlite3`。

根目录 `Package.swift` 是独立的 Contract 包，同时纳入零依赖的 `ExternalBrain` 网关客户端、
`ProcessRunner` 子进程环境支持、`PlatformSockets` loopback 层和 `simigo-headless` 可执行文件，
不依赖 MLX；Windows/Linux CI 直接运行 `swift test --package-path .`，会编译并测试无头服务、
子进程环境、进程终止、进程检查与 socket。桌面外壳、原有 HTTP 监听器和推理载体不在这个核心包内。

### 无头网关：`simigo-headless`

`Packages/SimiGoHeadless` 是独立入口，只监听 `127.0.0.1`，把 OpenAI / Anthropic 兼容请求转发到远端上游：

- `GET /health`、`GET /v1/models`。
- `POST /v1/chat/completions`、`POST /v1/responses`、`POST /v1/messages`。
- `SIMIGO_UPSTREAM_BASE_URL` 与 `SIMIGO_UPSTREAM_API_KEY` 必填；`SIMIGO_UPSTREAM_MODEL` 可强制覆盖模型，
  `SIMIGO_HEADLESS_PORT` 默认 `8787`。
- 客户端 `Authorization` 不透传，上游密钥只从环境读取；非 loopback 上游禁止明文 HTTP。
- 请求头上限 64 KiB、正文上限 1 MiB；拒绝重复 `Content-Length` 和 `Transfer-Encoding`。
- 保留非流式上游状态码和响应体；流式响应按 chunk 原样转发上游字节。

shortcut: 连接串行处理；多客户端并发成为瓶颈时再加有界连接池。它不含 TLS 监听、GUI、MCP、
本地推理或 ES/IS 持久化，不能替代桌面 Transport。macOS 上 6 个网关测试随根包全量测试通过；
Windows Winsock 分支仍需 CI 原生编译验证。

### socket：`Transport` 与 `PlatformSockets`

桌面 `Protocol/Transport/HTTPServer.swift` 不认识 Network：接受连接、发、收、取消都走
`WireConnection`，创建/启动/停止监听器走 `WireListener`，工厂入参是平台中立的
`NetworkTransport.Configuration`（bind host、`UInt16` 端口、plaintext / TLS 身份与 SPKI、
Bonjour）。`NWListener` / `NWConnection` / `NWProtocolTLS` / `sec_identity_create` 只出现在
`NetworkTransport.swift`，换平台就是再写一个同协议的文件，`HTTPServer` 不动。
上层问 transport 的只有两件事：

- `ConnectionContext.isLoopbackPeer`：是不是本机对端（loopback / unix socket）。由
  transport 在 accept 时判定一次，MCP 与 management 不再自己解析 endpoint 类型。
- 写入：`sendRaw(_:context:close:)`。上下文里不出现连接对象。

`SimiGo/System/PlatformSockets.swift` 是根包与 llama.cpp 载体共用的 loopback socket 层，
只绑定 `127.0.0.1`。Windows 使用 Winsock，且不启用允许重复活跃绑定的 `SO_REUSEADDR`；
POSIX 沿用 `SO_REUSEADDR`，Linux 发送使用 `MSG_NOSIGNAL`，Darwin 使用 `SO_NOSIGPIPE`。
`ManagedGGUFRuntime.nextLoopbackPort()` 通过它申请内核临时端口，不再直写 Darwin `sockaddr_in`。
macOS App 构建通过；`GGUFEngineClientTests` 的 10 个测试（含临时端口分配与 loopback 参数固定）
全部通过。Windows Winsock 分支仍由 CI 原生验证。

### UI：`SimiGo/App` 是唯一的壳

AppKit / SwiftUI / 状态栏都在这一层。独立无头入口在 `Packages/SimiGoHeadless`。

### 子进程环境：`ProcessRunner`

根包直接从 `SimiGo/System/ProcessRunner.swift` 编译该文件，桌面调用方保持不变。Windows 使用
`;` 分隔 `PATH`，保留环境原有 `Path` 键名并大小写无关地去重；POSIX 保持 `:` 与 `PATH`。
缺少或为空 `PATH` 时只写入 SimiGo 托管目录，不隐式加入当前目录。`HF_ENDPOINT` 仍优先使用
调用方显式值，空值才回退到镜像。`ProcessRunner.prependingToPath` 供 GGUF 启动按顺序前置引擎目录；
Windows 不再写入 Homebrew 的 macOS 路径。根包测试覆盖上述分支；Windows 分支由 CI 原生执行。

### 进程终止：`ProcessTermination`

根包直接从 `SimiGo/System/ProcessTermination.swift` 编译该文件，桌面 `ProcessRuntime` 已统一调用它。
单进程终止在 Windows 上使用 `OpenProcess` + `TerminateProcess`，POSIX 使用 `SIGKILL`；进程树终止在
Windows 上调用系统目录解析出的 `taskkill.exe /PID <pid> /T /F`，POSIX 使用 `pkill -9 -P <pid>`。
调用均不拼接 shell；PID 0、负数和当前进程被拒绝，当前进程仍可查询存活状态。桌面停止与启动超时清理
先终止进程树再终止父进程，避免 Windows 父进程退出后无法发现后代。

shortcut: POSIX `pkill -P` 只覆盖直接子进程；引擎会派生孙进程时再升级为进程组追踪。
`ProcessInspection` 在 Windows 上通过 `GetExtendedTcpTable` 查 IPv4 LISTEN 所有者，通过
`QueryFullProcessImageNameW` 取进程映像路径，并按解析符号链接后的完整路径大小写无关比对；POSIX 保留
`lsof`/`ps` 与可执行文件基名匹配。命令以参数数组启动，不拼接 shell。端口归属与身份检查的 3 个测试
随根包执行，Windows WinSDK 分支仍需 CI 原生验证。

### 孤儿引擎清扫：`EngineOrphanSweep`

根包从 `SimiGo/System/EngineOrphanSweep.swift` 编译该文件，`Service` 在每次本地加载前调用。它只读
`ProcessInspection.processTable()`，因此两端共用同一张进程表：POSIX 走 `ps -axo pid=,ppid=,command=`，
Windows 走 `CreateToolhelp32Snapshot`（映像名 + 父 PID）。判定不变——不是自己的子进程、父进程不是活着的
SimiGo。终止走 `ProcessTermination`：POSIX 先 `SIGTERM` 再等 2 秒后 `SIGKILL`，Windows 直接
`TerminateProcess`，随后用 `isRunning` 复核。3 个测试（孤儿被终止、自己的子进程不动、选择规则）
随根包执行；Windows 分支由 CI 原生编译并运行同一组测试。

### 推理宿主：`RuntimeHost`

`Inference/Policy/RuntimeHost.swift`（`Runtime` 协议 + `ProcessRuntime`）现在随根包的
`SimiGoInferenceHost` 目标编译，macOS 应用仍编译同一份文件。为此把三处仅属于外壳的依赖改成注入：

- UI 日志走 `log: (String, HostLogLevel) -> Void`，`BackendConfig` 的 macOS 查找链走
  `shellResolution` 闭包，引擎身份账本走 `recordLaunch` 闭包。默认值在无外壳宿主上是静默。
- `gatewayBackend`（`HTTPServer.Backend`）只在有 wire 层时存在：该目标用 `SIMIGO_CORE_PACKAGE`
  定义排除它，`#if` 而不是 `canImport(Network)`，因为 macOS 上 Network 可导入但 HTTPServer 不在包里。
- `AsyncLock` 移到 `SimiGoRuntimeContract`（两个包都编译该目录），MLX 目标不再因一个锁被迫参与。

`BackendConfig` 的 `executableResolution` 在无外壳时解析 `~/.simigo/bin/llama-server[.exe]`，
与自举安装目录一致；macOS 的顺序（AppConfig → Homebrew/系统 → 默认路径）原样保留在
`Service.swift` 的 `shellResolution` 里。3 个宿主测试（缺失可执行文件被报告且启动被记账、
参数模板不重算、未启动时 stop 安全）随根包执行。

不能把宿主可编译等同于桌面推理已在 Windows 运行：`ManagedGGUFRuntime` 仍依赖 `HTTPServer` 与
`MainActor` 的节点配置，桌面 Transport 与外壳仍未移植（见 §4）。

## 4. 换平台要补的五件事

1. **HTTP 监听器**：照 `WireListener` / `WireConnection` 再写一份 (Winsock / POSIX socket)，
   同目录新文件即可；`HTTPServer` 与 Wire 层不动。
2. **进程启动**：`System/EnvManager.swift` 里的 brew、llama.cpp 构建、`launchctl` 全部是 macOS 路径。
   接缝本身（`Inference/Policy/RuntimeHost.swift`：`Runtime` + `ProcessRuntime`）已经不含 AppKit，
   并可脱离 MLX 与 wire 层单独编译；外壳相关的三件事已改为注入（见 §3）。剩下的 macOS 路径在
   `EnvManager` 的安装/构建流程，不在接缝里。
3. **凭据保管**：`Security`（Keychain）→ DPAPI / libsecret。
4. **推理载体**：MLX 只有 Apple。Linux/Windows 走已有的 managed llama.cpp 路径
   （`Inference/Engine/ManagedGGUFRuntime.swift` + `GGUFEngineClient.swift`）。
5. **外壳**：托盘（Windows）/ 无头 + CLI（Linux）。

## 5. 未收口（现状，不是计划）

- Wire 层已不再命名 Network：keepalive / 终态写走 `ConnectionContext.sendWireChunk(_:isComplete:completion:)`，
  取消走 `cancelWireConnection()`。`Transport` 也过门：`WireConnection` 与 `WireListener` 两个协议
  定义在 `Transport/NetworkTransport.swift`，`NW*` 与 `Security` 只在该文件；`HTTPServer.swift`
  已经没有 `import Network`。第二份实现是换平台的唯一新增。
- 加密已换到 swift-crypto 的 `Crypto`：18 个源文件（App 16、SimiGoCollection 2）不再
  `import CryptoKit`，App 目标显式链接 `Crypto`（4.5.2，经 `Package.resolved` 钉住）。
  只剩 macOS 专用测试包 `SimiGoTests` 仍用 CryptoKit。
- 模型内容身份已过门：`Model/GGUFModelIdentity.swift` 不再直接 `import Darwin`，摘要走
  `NativeSHA256.Hasher`（Apple 用 CryptoKit，其他平台用包内可移植实现），文件系统走
  `LibC.stat` / `open` / `fstat` / `read` / `close`。该文件随根包 `SimiGoModelIdentity`
  目标编译，Windows 与 Linux 车道原生编译并运行 4 个身份用例（摘要等于字节摘要、同字节两次
  解析一致、重写后身份改变、目录被拒），加 1 个分块摘要用例。门的公开面因此扩到
  `LibC` 的文件调用与 `FileStat` 字段，Windows 侧新增 `LibC.stat`（跟随符号链接，与
  POSIX `fstatat(..., 0)` 同义）。
- 未守卫的 `import Darwin` 剩 8 个产品文件。三处是死导入，已删除：
  `System/Service.swift`、`Model/InferenceNodeCfg.swift`、`LOCALBCore/LOCALBI0Support.swift`。
  剩下 8 个各自要补什么：
  - App 1：`BootstrapRunner.swift`（`lstat` 判 legacy 图是否存在）
  - System 1：`EnvManager.swift`（`rename` 原子落位引擎二进制）
  - Collection 4：`RootFileIdentity`、`CollectionLease`、`TranscriptTailer`、
    `Core/CollectionCandidateInbox`（`stat`/`fstat`/`open`/`pread`/`realpath`/`write`，且禁跟随）
  - LOCALB 1：`LOCALBRegistryStore.swift`（`lstat`/`fstat`/`flock`）
  - Experimental 1：`SimiGo2Experimental/PrefixSnapshotStore.swift`（`stat`/`open`/`fstat`/`O_EXCL` 建文件）
  - `SimiGoRuntimeContract/LibC.swift` 是唯一允许直接 import Darwin 的门。
- Contract 已在 macOS 27 工具链完成全量 XCTest；Windows/Linux 分支已进入 CI，但本机没有
  Windows 工具链，不能把源码适配等同于原生 Windows 验证通过。下一次接 Windows 工具链时，
  从根目录的 Contract 与 `simigo-headless` 开始，再补桌面 Transport 与推理载体。
