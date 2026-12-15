# ADR：Windows / Linux 的壳是托盘 + 设置窗口，没有 Web UI（2026-12-15）

**状态：形状与边界生效；Windows 壳已实现并随跨平台车道构建、出包（见文末「取证」）。
同日两次修订：先定「托盘 + 本地 Web UI」，后改为「只有托盘、没有页面」，
最终定为与 macOS 同形——托盘、设置，无浏览器页面；宿主 `/ui` 端点一并删除。**

macOS 的壳是 `SimiGo/App`：AppKit + SwiftUI，菜单栏 + 设置窗口，依赖 Keychain、Network、
MLX。这些在 Windows / Linux 上一条都拿不到（`PORTABILITY.md` §1）。所以 off-Apple 不是
"把那个壳移植过去"，而是**另一个壳**，它的形状必须先定下来，否则每一轮移植都会重新发明一次。

## 决定

1. **壳的形状跟 macOS 相同：托盘 + 菜单 + 设置窗口。** 托盘菜单：状态（地址）、复制地址、
   重启服务、设置…、退出。设置窗口是原生 Win32 窗口，不是内嵌 WebView，也不是浏览器页面。
2. **"地址"是给 Agent 的那个**：`http://127.0.0.1:<port>`，OpenAI 兼容根。不是局域网绑定
   的那个（那一个要给能做 LOCALB 握手的对端），也不是任何页面路径。
3. **设置只写 `config.json`。** 设置窗口编辑宿主实际读取的键（`APIPort`、`LLaMAModelPath`、
   `LlamaServerBin`），保存时把同一份 `~/.simigo/config.json` 的 `settings` 块原样保留其余键
   （`models`、`tuning`、`version` 及其它设置不动）。解析不了的文件不覆盖，报错留给操作者。
   没有第二份配置。
4. **交付物是一份软件包**：`simigo-tray.exe` + `simigo-server.exe` + 运行时 DLL（含传递依赖，
   API-set 契约名除外），解压即用。形态与 macOS 相同——一个可安装、可运行的构建，不是一堆散落文件。
5. **不引第二条渲染链**：没有内嵌 WebView（Electron / Tauri / WKWebView），也没有浏览器页面；
   宿主不提供 `/ui`（原三份内嵌资产已删除）。
6. **托盘是瘦启动器**：拉起或连上 `simigo-server`、复制地址、重启它自己启动的宿主、打开设置窗口、
   退出。它自己不监听、不解析请求、不碰数据库、没有自己的配置。宿主若由操作者另行启动，
   托盘不杀它，只提示自行重启。

## 为什么删除 `/ui`

页面与"设置只在 `config.json`"这条裁定冲突：页面曾提供只读的宿主状态与 IS 检索，但
`/ui` 只是一个浏览器面，壳已经改成本地窗口，页面失去归属。删除后宿主只保留 API 路由
（`/v1/*`、`/health` 等），未知路径继续 fail-closed 为 `LOCALB_ROUTE_UNKNOWN`。

## 实现锚点

- `Packages/SimiGoTray`：
  - `TrayPlan`：端口只走 `PortableHost.resolvedPort` 一条路——托盘不能有第二个端口答案；
    配置读不出来时回落到产品默认，而不是 0。`TrayPlanTests` 钉这两条。
  - `ShellSettings`：读写 `config.json` 的宿主键，保留其余块；解析失败拒写。平台无关，
    `ShellSettingsTests` 在三条车道上跑。
  - `Win32Tray`：隐藏窗口、托盘图标、菜单（状态 / 复制地址 / 重启服务 / 设置… / 退出）、
    拉起或连上同目录 `simigo-server.exe`。
  - `Win32SettingsWindow`：原生 Win32 窗口（STATIC / EDIT / BUTTON 控件），保存后写回
    `config.json` 并重启本托盘启动的宿主。
- `simigo-tray` 入口（`Packages/SimiGoTrayEntry`）：Windows 上运行托盘；其它平台打印说明后退出 0。

## 取证

- **绑定能不能从 Swift 调到**：能。2026-12-15 在 CI 的 windows-latest 车道上
  `swiftc -typecheck` 通过 `Shell_NotifyIconW` + `NOTIFYICONDATAW`（`PROBE|tray|PASS`），
  同一批探针里 `sspi` 失败、`getaddrinfo` 通过。所以托盘不需要像 SChannel 那样手写 ABI 层。
- **适配器与设置窗口**：windows-latest 行编译 `simigo-tray`（含 Win32 适配器与窗口），
  ubuntu-24.04 行编译并运行同一产品（在非 Windows 上它说明该平台以哪个壳为准后退出）。
  第一次进车道时它当场抓到五处 `BOOL` 当 `Int`、`LPCWSTR` 赋可变指针、`TrackPopupMenu`
  返回值当命令 id 的误用——这条车道因此不是形式上的。
- **打包**：windows-latest 行出包 `SimiGo-win-x64`（`simigo-tray.exe` + `simigo-server.exe`
  + 传递闭包内的运行时 DLL；`api-ms-win-*` / `ext-ms-*` 由 OS 解析，不进包；缺失依赖让步骤失败）。

## 未取证

- **Linux 托盘**：仍走 StatusNotifierItem（D-Bus），未实现。Linux 上今天没有壳，
  直接跑 `simigo-server`，把 Agent 指到 `http://127.0.0.1:<port>`。

## 关联

`docs/code-map/PORTABILITY.md` §4 第 5 项；`RELEASE.md` 的"未做"清单。
