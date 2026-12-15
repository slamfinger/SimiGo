# ADR：Windows / Linux 的壳是托盘，没有 Web UI（2026-12-15）

**状态：形状与边界生效；Windows 托盘适配器已实现并随跨平台车道构建（见文末「取证」）。
同日修订：壳不再包含页面——托盘只有"复制地址、退出"两项（owner 裁定 "不使用 web ui，就是软件包"）。**

macOS 的壳是 `SimiGo/App`：AppKit + SwiftUI，菜单栏 + 设置窗口，依赖 Keychain、Network、
MLX。这些在 Windows / Linux 上一条都拿不到（`PORTABILITY.md` §1）。所以 off-Apple 不是
"把那个壳移植过去"，而是**另一个壳**，它的形状必须先定下来，否则每一轮移植都会重新发明一次。

## 决定

1. **壳只有两个动作：复制地址、退出。** 没有窗口，没有页面。托盘没有别的菜单项。
2. **"地址"是给 Agent 的那个**：`http://127.0.0.1:<port>`，OpenAI 兼容根。不是局域网绑定
   的那个（那一个要给能做 LOCALB 握手的对端），也不是任何页面路径。
3. **交付物是一份软件包**：`simigo-tray.exe` + `simigo-server.exe` + 运行时 DLL，解压即用。
   形态与 macOS 相同——一个可安装、可运行的构建，不是一堆散落文件。
4. **设置只在 `config.json`。** 托盘没有设置项，也不显示它。
5. **不引第二条渲染链**：没有内嵌 WebView（Electron / Tauri / WKWebView），也没有浏览器。
6. **托盘是瘦启动器**：拉起或连上 `simigo-server`、复制地址、退出宿主。它自己不监听、
   不解析请求、不碰数据库、没有自己的配置。

## 宿主仍服务 `/ui`，但壳不用它

`GET /ui` 那套资产在上一条裁定之前就落地并有测试（见「实现锚点」）。它没有跟着壳一起变成
死代码：那道门、那份 CSP、那组字节相等断言都还在跑。**壳不再引用它**——托盘不打开浏览器，
也就没有"操作者的面"这回事。要不要把这个端点一并删掉，是另一条独立裁定，不随本 ADR 生效。

## 为什么那个端点仍然只对 loopback 明文开放

局域网绑定（`SIMIGO_BIND=0.0.0.0`）是给 Agent 的，那一侧走 TLS + LOCALB 的
challenge → 签名 → 消费。浏览器不会做这套仪式，所以：

- 非 loopback 对端：`403 UI_LOOPBACK_PLAINTEXT_ONLY`；
- TLS 监听器上：同一句拒绝。

给一个"能打开、但每个 fetch 都失败"的页面，比给一句实话更糟。

## 为什么那个端点"只读"是结构性的，不是风格

`route()` 的 browser-origin 守卫拒绝**任何**带 `Origin` 的请求（那是防止任意网站借 loopback
读 Owner/IS 的既有边界）。浏览器对 same-origin 的 **GET / HEAD 不发 `Origin`**，对
`POST` 会发。所以：

- 页面里的读操作（`/v1/models`、`/v1/simigo/env`、`/v1/simigo/search`、
  `/v1/simigo/is/object`）现在就能用；
- 页面里**写不了**任何东西，不是因为没人写那个按钮，而是因为那条请求会被 403。

要让这个端点具备写能力，先要裁定"是否允许 same-origin 写"——那是一条独立的安全决定，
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
  工具链，要么用车道出的那份包。车道现在出包（exe + 运行时 DLL），但还没有人把它装进一台
  Windows 机器点过一次。
- **Linux 托盘**：仍走 StatusNotifierItem（D-Bus），未实现。Linux 上今天没有壳，
  直接跑 `simigo-server`，把 Agent 指到 `http://127.0.0.1:<port>`。

## 关联

`docs/code-map/PORTABILITY.md` §4 第 5 项；`RELEASE.md` 的"未做"清单。
