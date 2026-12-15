# ADR：Windows / Linux 的壳是托盘 + 本地 Web UI（2026-12-15）

**状态：形状与边界生效；界面已实现；Windows 托盘适配器已实现并随跨平台车道构建（见文末「取证」）。**

macOS 的壳是 `SimiGo/App`：AppKit + SwiftUI，菜单栏 + 设置窗口，依赖 Keychain、Network、
MLX。这些在 Windows / Linux 上一条都拿不到（`PORTABILITY.md` §1）。所以 off-Apple 不是
"把那个壳移植过去"，而是**另一个壳**，它的形状必须先定下来，否则每一轮移植都会重新发明一次。

## 决定

1. **壳只有两个动作：打开界面、退出。** 第三个是只读的状态。托盘没有别的菜单项。
2. **界面由宿主自己在同一个监听器上服务**，路径 `/ui`。不是第二个进程、第二个端口、
   第二个配置来源。
3. **界面是只读的**：展示宿主状态、检索 IS、读对象。写操作一条都不在界面里。
4. **设置只在 `config.json`。** 界面显示它的路径与当前生效值，不提供编辑框。
5. **不用内嵌 WebView**（Electron / Tauri / WKWebView）：用系统默认浏览器打开
   `http://127.0.0.1:<port>/ui`。理由：不引第二条渲染链、第二套更新节奏、第二个安全边界；
   `/ui` 的字节就是唯一的一份界面。
6. **托盘是瘦启动器**：拉起或连上 `simigo-server`、打开浏览器、退出宿主。它自己不监听、
   不解析请求、不碰数据库、没有自己的配置。
7. **Windows 与 Linux 共用同一份界面**。平台差异只在托盘适配器，不在页面。

## 为什么界面是 loopback + plaintext only

界面是**操作者的面**，不是 Agent 的面。局域网绑定（`SIMIGO_BIND=0.0.0.0`）是给 Agent 的，
那一侧走 TLS + LOCALB 的 challenge → 签名 → 消费。浏览器不会做这套仪式，所以：

- 非 loopback 对端：`403 UI_LOOPBACK_PLAINTEXT_ONLY`；
- TLS 监听器上：同一句拒绝。

给一个"能打开、但每个 fetch 都失败"的页面，比给一句实话更糟。

## 为什么"只读"是结构性的，不是风格

`route()` 的 browser-origin 守卫拒绝**任何**带 `Origin` 的请求（那是防止任意网站借 loopback
读 Owner/IS 的既有边界）。浏览器对 same-origin 的 **GET / HEAD 不发 `Origin`**，对
`POST` 会发。所以：

- 页面里的读操作（`/v1/models`、`/v1/simigo/env`、`/v1/simigo/search`、
  `/v1/simigo/is/object`）现在就能用；
- 页面里**写不了**任何东西，不是因为没人写那个按钮，而是因为那条请求会被 403。

要让界面具备写能力，先要裁定"是否允许 same-origin 写"——那是一条独立的安全决定，
不随本 ADR 生效。

## 实现锚点

- `SimiGo/Headless/WebUIAssets.swift`：三份资产（html / css / js）作为字符串，无构建步骤、
  无 CDN、无外部请求；`asset(forPath:)` 是精确表，未知路径返回 `nil`（不是文件查找）。
  CSP 为 `default-src 'none'` + 三个同源来源，因此不需要 `'unsafe-inline'`。
- `HTTPServer.localbRoutePolicy`：新政策 `.operatorSurface(reason:)`。它既不是 `open`
  （那等于"谁连上谁能读"），也不是 `protected(permission:)`（没有哪个 Agent 权限能读到它）。
- `HTTPServerManagement.route`：`/ui` 前缀在 API switch **之前**分派，到
  `sendWebUIAsset`；门在政策那一步已经关过。
- `Packages/SimiGoHTTPServer/Tests/.../WebUIRouteTests.swift`：字节相等、CSP、`HEAD`
  无体、未知资产 404、TLS 监听器上的 403。

## 取证

- **绑定能不能从 Swift 调到**：能。2026-12-15 在 CI 的 windows-latest 车道上
  `swiftc -typecheck` 通过 `Shell_NotifyIconW` + `NOTIFYICONDATAW`（`PROBE|tray|PASS`），
  同一批探针里 `sspi` 失败、`getaddrinfo` 通过。所以托盘不需要像 SChannel 那样手写 ABI 层。
- **适配器**：`Packages/SimiGoTray`（`TrayPlan` + `Win32Tray`）与 `simigo-tray` 入口。
  `TrayPlan` 的端口只走 `PortableHost.resolvedPort` 一条路——托盘不能有第二个端口答案；
  配置读不出来时回落到产品默认，而不是 0。`TrayPlanTests` 钉这两条。
- **车道**：windows-latest 行编译 `simigo-tray`（含 Win32 适配器），ubuntu-24.04 行编译并运行
  同一产品（在非 Windows 上它说明该平台以哪个壳为准后退出）。第一次进车道时它当场抓到五处
  `BOOL` 当 `Int`、`LPCWSTR` 赋可变指针、`TrackPopupMenu` 返回值当命令 id 的误用——这条车道
  因此不是形式上的。

## 未取证

- **没有人在这台 Windows 上点过那个图标。** 运行需要一份 Windows 构建：要么机器上装 Swift
  工具链，要么 CI 出一个自包含目录（exe + 运行时 DLL）。两者这一轮都没有做。
- **Linux 托盘**：仍走 StatusNotifierItem（D-Bus），未实现。Linux 上今天的壳是页面本身
  （`http://127.0.0.1:<port>/ui`）。
- 本 ADR 不宣称 Windows / Linux 上已经有人用过这个页面：读数只有上面那组测试与两条车道。

## 关联

`docs/code-map/PORTABILITY.md` §4 第 5 项；`RELEASE.md` 的"未做"清单。
