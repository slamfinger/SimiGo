# 移植地图：Windows / Linux

**快照**：`refactor/platform-boundary` @ 2026-12-08 现树。
**用途**：回答"要在 Windows 或 Linux 上跑 SimiGo，得动哪里"。本页只写现状与缺口，不写计划。

## 1. 判定口径

一个模块算**可移植**，需要同时满足两条：

1. **语言面**：只依赖 Foundation、SQLite3、libc（经 `LibC`）、swift-crypto。
2. **工程面**：不 import AppKit / SwiftUI / Network / MLX / Security。

第二条是硬条件：`Network.framework` 没有 Linux/Windows 实现，`MLX` 只有 Apple 载体，
`Security` 是 Keychain。三者都不能靠编译开关绕过去，只能换成别的实现。

## 2. 模块现状

| 模块 | 文件 | 行 | 判定 | 卡在哪 |
|---|---:|---:|---|---|
| SimiGoRuntimeContract | 36 | 29,728 | **可移植** | 无（libc 全部经 `LibC.swift`） |
| ExternalBrain | 2 | 278 | **可移植** | 无 |
| SimiGoCollection | 22 | 8,035 | 近可移植 | `TranscriptTailer` 等 4 文件直用 Darwin |
| LOCALBCore | 6 | 5,469 | 近可移植 | `Security` 2 处已 `canImport` 守卫；Darwin 2 处 |
| Protocol / Context | 7 | 1,768 | 近可移植 | `IRAdapters` 用 CryptoKit |
| Protocol / Continuation | 6 | 1,592 | 近可移植 | `SettlementEntry` 用 CoreFoundation（corelibs 有） |
| Protocol / Transport | 2 | 4,316 | 不可移植 | `NWListener` / `NWConnection` / TLS |
| Protocol / Wire | 11 | 16,772 | 部分 | Chat / Responses 仍直接写 connection |
| Inference / Policy | 9 | 3,158 | 近可移植 | 含宿主接缝（Runtime / 进程后端）；shell 调用 lsof/ps |
| Inference / Memory · Engine | 13 | 8,482 | 不可移植 | MLX / llama.cpp 载体 |
| Inference / Host · Observe | 4 | 1,078 | 部分 | 依赖引擎快照类型 |
| App | 15 | 7,064 | 不可移植 | AppKit / SwiftUI / SystemConfiguration |
| System | 6 | 3,696 | 不可移植 | launchctl / brew 路径（宿主接缝已移出到 Policy） |

## 3. 三条边界（做完的）

### libc：`LibC.swift` 是唯一的门

`Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract/LibC.swift` 是 ES/IS 核心唯一
import `Darwin`/`Glibc` 的地方：10 个系统调用包装 + `stat` 时间戳字段的平台差异
（Darwin `st_*timespec` / Linux `st_*tim`）。核心其余 35 个文件不再出现 `Darwin.`。

### socket：`Transport` 是唯一持有 socket 的层

只有 `Protocol/Transport/HTTPServer.swift` 认识 `NWListener` / `NWConnection`。上层问它的
只有两件事：

- `ConnectionContext.isLoopbackPeer`：是不是本机对端（loopback / unix socket）。由
  transport 在 accept 时判定一次，MCP 与 management 不再自己解析 endpoint 类型。
- 写入：`sendRaw(_:context:close:)`。上下文里不出现连接对象。

### UI：`SimiGo/App` 是唯一的壳

AppKit / SwiftUI / 状态栏都在这一层。无头入口在 `SimiGo/Headless`。

## 4. 换平台要补的五件事

1. **HTTP 监听器**：实现 accept / send / receive / cancel 四个动作，替换 `Transport`。
   Wire 层除 §5 那两处直接写以外不需要改。
2. **进程启动**：`System/EnvManager.swift` 里的 brew、llama.cpp 构建、`launchctl` 全部是 macOS 路径。
   接缝本身（`Inference/Policy/RuntimeHost.swift`：`Runtime` + `ProcessRuntime`）已经不含 AppKit，
   只需把这 5 个 shell helper（`lsof`/`ps`/`kill`）换成平台对应实现。
3. **凭据保管**：`Security`（Keychain）→ DPAPI / libsecret。
4. **推理载体**：MLX 只有 Apple。Linux/Windows 走已有的 managed llama.cpp 路径
   （`Inference/Engine/ManagedGGUFRuntime.swift` + `GGUFEngineClient.swift`）。
5. **外壳**：托盘（Windows）/ 无头 + CLI（Linux）。

## 5. 未收口（现状，不是计划）

- `Wire/HTTPServerChat.swift`、`Wire/HTTPServerResponses.swift` 仍 direct-call
  `context.connection.send(...)`（keepalive 终态写），这两个文件仍 `import Network`。
- `CryptoKit` 20 个文件。Linux 上没有 CryptoKit，需换成 swift-crypto 的 `Crypto`
  （Xcode 工程目前没有引入 swift-crypto 产品）。
- 未守卫的 `import Darwin` 还有 13 个文件（App 2、System 4、Model 2 +
  Collection 4 + LOCALB 2 + Experimental 1）。
- **只在本机 macOS 26/27 工具链上编译过。`Glibc` 分支从未被编译器验证**——
  第一次接 Linux 工具链时，先编 `SimiGoRuntimeContract`，那里是第一道门。
