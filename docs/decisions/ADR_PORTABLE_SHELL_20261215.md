# ADR：Windows / Linux 的壳是托盘 + 设置窗口，没有 Web UI（2026-12-15）

**状态：形状与边界生效；Windows 壳已实现并随跨平台车道构建、出包（见文末「取证」）。
同日两次修订：先定「托盘 + 本地 Web UI」，后改为「只有托盘、没有页面」，
最终定为与 macOS 同形——托盘、设置，无浏览器页面；宿主 `/ui` 端点一并删除。
2026-12-16：Linux 壳落地（StatusNotifierItem + DBusMenu，进程内 D-Bus 协议实现），
设置项打开同一份 `config.json`，不再要求用户直接跑 `vericarry-server`；同日出包
`VeriCarry-linux-x64.tar.gz` 并在 Ubuntu 24.04 GNOME 会话里取证（见文末「取证」）。
同日晚些时候设置面与 macOS 对齐：两个壳的设置窗口都编辑同一组宿主键（端口、监听模式、
本地模型与引擎、云端上游、诊断日志），Linux 用原生 GTK3 设置窗口（运行时 dlopen，无显示或
无 GTK 时回退桌面编辑器）。**

macOS 的壳是 `VeriCarry/App`：AppKit + SwiftUI，菜单栏 + 设置窗口，依赖 Keychain、Network、
MLX。这些在 Windows / Linux 上一条都拿不到（`PORTABILITY.md` §1）。所以 off-Apple 不是
"把那个壳移植过去"，而是**另一个壳**，它的形状必须先定下来，否则每一轮移植都会重新发明一次。

## 决定

1. **壳的形状跟 macOS 相同：托盘 + 菜单 + 设置窗口。** 托盘菜单：状态（地址）、复制地址、
   重启服务、设置…、退出。设置窗口是原生 Win32 窗口，不是内嵌 WebView，也不是浏览器页面。
2. **"地址"是给 Agent 的那个**：回环的 OpenAI 兼容根，`http://127.0.0.1:<port>`；切到局域网
   模式后监听在每个接口（含回环）都终止 TLS，托盘给出的地址与它的健康探测随之变成
   `https://127.0.0.1:<port>`（`TrayPlan.scheme`）。不是局域网绑定地址的那个（那一个要给
   能做 LOCALB 握手的对端），也不是任何页面路径。
3. **设置只写 `config.json`，设置面与 macOS 对齐。** 设置窗口编辑宿主实际读取的键
   （`APIPort`、`APIListenMode`、`LLaMAModelPath`、`LlamaServerBin`、`CloudAPIProfiles`、
   `vericarry.traceDiagnostics`），保存时把同一份 `~/.vericarry/config.json` 的 `settings` 块原样保留
   其余键（`models`、`tuning`、`version` 及其它设置不动）。解析不了的文件不覆盖，报错留给操作者。
   云端上游的 API Key 不进 `config.json`：存 `PlatformSecretStore`（Windows 为 `~/.vericarry/secrets`
   下的 DPAPI 信封，Linux 优先 libsecret、不可用时回落私有文件；与 macOS Keychain 同一条边界）。两个设置窗口都提供网络模式（仅本机 / 局域网）；
   2026-12-16 起 Windows 的局域网监听由进程内 SChannel 终止 TLS（`Packages/CSChannel`，
   与 Linux 的进程内 OpenSSL 同一条边界）。没有第二份配置；保存后由托盘重启它启动的
   宿主重新读取，没有宿主可重启时由「重启服务」重新读取。
4. **交付物是一份软件包**：`vericarry-tray.exe` + `vericarry-server.exe` + 运行时 DLL（含传递依赖，
   API-set 契约名除外），解压即用。形态与 macOS 相同——一个可安装、可运行的构建，不是一堆散落文件。
5. **不引第二条渲染链**：没有内嵌 WebView（Electron / Tauri / WKWebView），也没有浏览器页面；
   宿主不提供 `/ui`（原三份内嵌资产已删除）。
6. **托盘是瘦启动器**：拉起或连上 `vericarry-server`、复制地址、重启它自己启动的宿主、打开设置窗口、
   退出。它自己不监听、不解析请求、不碰数据库、没有自己的配置。宿主若由操作者另行启动，
   托盘不杀它，只提示自行重启。

## 为什么删除 `/ui`

页面与"设置只在 `config.json`"这条裁定冲突：页面曾提供只读的宿主状态与 IS 检索，但
`/ui` 只是一个浏览器面，壳已经改成本地窗口，页面失去归属。删除后宿主只保留 API 路由
（`/v1/*`、`/health` 等），未知路径继续 fail-closed 为 `LOCALB_ROUTE_UNKNOWN`。

## 实现锚点

- `Packages/VeriCarryTray`：
  - `TrayPlan`：端口只走 `PortableHost.resolvedPort` 一条路——托盘不能有第二个端口答案；
    配置读不出来时回落到产品默认，而不是 0。`TrayPlanTests` 钉这两条。
  - `ShellSettings`：读写 `config.json` 的宿主键，保留其余块；解析失败拒写。平台无关，
    `ShellSettingsTests` 在三条车道上跑。云端上游的增删改与 Key 的读写也在这一层，
    `PortableHost.Configuration` 从同一份 `config.json` + 凭据文件读上游表。
  - `Autostart`：登录项由操作系统持有，不进 `config.json`。Windows 写
    `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 的 `VeriCarry` 值（`WinSDK.WinReg`，
    数据是带引号的 tray 路径）；Linux 写 `$XDG_CONFIG_HOME/autostart/vericarry.desktop`
    （绝对 `XDG_CONFIG_HOME` 优先，否则 `$HOME/.config`；`Exec` 按 Desktop Entry 规则引用、
    `%` 双写）。两个设置窗口的「开机自启（下次登录）」读的是这个系统登记项；保存时先改登录项
    再写 `config.json`，后者失败会尽力把登录项改回原状态。`AutostartTests` 在 Linux/Windows
    车道原生跑。
  - `SingleInstance`：托盘的单实例门，窗口与宿主启动之前的早退。Windows 用
    `Local\VeriCarryTray` 命名互斥量（登录会话内唯一）；Linux 用
    `<托管根>/state/tray.lock` 上的非阻塞 `flock`。锁在进程退出时由系统释放。
    `SingleInstanceTests` 在两条车道各跑一次「第二次获取报已运行」。
  - `Win32Tray`：隐藏窗口、托盘图标、菜单（状态 / 复制地址 / 重启服务 / 设置… / 退出）、
    拉起或连上同目录 `vericarry-server.exe`。
  - `Win32SettingsWindow`：原生 Win32 窗口（STATIC / EDIT / BUTTON / CHECKBOX / COMBOBOX /
    LISTBOX 控件）：端口、本地模型与引擎、诊断日志、两个地址、配置文件路径，以及云端上游
    列表（增删、协议、API Key 写入凭据文件）。「安装引擎」在后台线程跑同目录
    `vericarry-server --install-engine`（`EngineBootstrap`），完成后回填 `LlamaServerBin`；
    「采集」把「采集目录」填的导出目录交给 `vericarry-server --collect <dir>`
    （`CollectionBootstrap`），结果显示在消息框里。
    「下载模型」把「模型 URL」交给 `vericarry-server --install-model <url>`
    （`ModelBootstrap`），完成后回填 `LLaMAModelPath`。
    保存后写回 `config.json` 并重启本托盘启动的宿主。
- `vericarry-tray` 入口（`Packages/VeriCarryTrayEntry`）：Windows 上运行托盘；其它平台打印说明后退出 0。
- `DBusWire` / `DBusConnection`：D-Bus 消息编解码与 EXTERNAL 鉴权的 Unix socket 连接。编码器
  与参考实现（python `dbus-next`）逐字节对过 Hello、`a{sv}` 与 `(ia{sv}av)` 三种消息；
  连接层由 `FakeDBusTests` 用一个假会话总线跑通握手 → Hello → RequestName →
  RegisterStatusNotifierItem → GetAll → GetLayout → Event 点击。
- `StatusNotifier` / `TrayResponder`：`org.kde.StatusNotifierItem` 属性（含 22×22 ARGB32 图标）
  与 `com.canonical.dbusmenu` 菜单树。菜单项与 Windows/macOS 同形：状态、复制地址、重启服务、
  设置…、退出；点击通过同一个 `TrayAction` 分发。
- `LinuxSettingsWindow`：原生 GTK3 设置窗口（Notebook：设置 / 版本；端口、监听模式、
    本地模型与引擎、诊断日志、两个地址、配置文件路径、云端上游列表与编辑器）。GTK 在运行时
    `dlopen("libgtk-3.so.0")`，包不链 GTK、无编译期头文件依赖；创建失败（无 GTK/显示）回退
    桌面默认编辑器打开 `config.json`。所有持久化仍走 `ShellSettings`。「安装引擎」与 Windows
    同一个 `EngineBootstrap`，结果经 `g_idle_add` 回到 GTK 主循环；「采集目录」+「采集」
    调用 `CollectionBootstrap`（同一个 `vericarry-server --collect`），结果写回窗口状态标签；
    「模型 URL」+「下载模型」走 `ModelBootstrap`（同一个 `vericarry-server --install-model`）。
- `LinuxTray`：在会话总线上申请 `org.kde.StatusNotifierItem-<pid>-1` 并注册到
  `StatusNotifierWatcher`（找不到 `org.kde` 时回退 `org.freedesktop`）；无会话总线或无 watcher
  时明确说明并退出 0，不残留子进程。`设置…` 打开 `LinuxSettingsWindow`（失败回退编辑器打开
  `~/.vericarry/config.json`）；保存后重启本托盘启动的宿主；
  `重启服务` 重新读配置并只重启本托盘启动的宿主；复制地址依次尝试 `wl-copy`/`xclip`/`xsel`，
  失败则 `notify-send` 提示。

## 取证

- **绑定能不能从 Swift 调到**：能。2026-12-15 在 CI 的 windows-latest 车道上
  `swiftc -typecheck` 通过 `Shell_NotifyIconW` + `NOTIFYICONDATAW`（`PROBE|tray|PASS`），
  同一批探针里 `sspi` 失败、`getaddrinfo` 通过。所以托盘不需要像 SChannel 那样手写 ABI 层。
- **适配器与设置窗口**：windows-latest 行编译 `vericarry-tray`（含 Win32 适配器与窗口），
  ubuntu-24.04 行编译并运行同一产品（在非 Windows 上它说明该平台以哪个壳为准后退出）。
  第一次进车道时它当场抓到五处 `BOOL` 当 `Int`、`LPCWSTR` 赋可变指针、`TrackPopupMenu`
  返回值当命令 id 的误用——这条车道因此不是形式上的。
- **打包**：windows-latest 行出包 `VeriCarry-win-x64`（`vericarry-tray.exe` + `vericarry-server.exe`
  + 传递闭包内的运行时 DLL；`api-ms-win-*` / `ext-ms-*` 由 OS 解析，不进包；缺失依赖让步骤失败）。
- **Linux 协议与守护**：ubuntu-24.04 行编译并运行 `vericarry-tray` 的 Linux 适配器；
  `VeriCarryTrayTests` 里的 `FakeDBusTests` 用真实 Unix socket 跑完整对话，`dbus-run-session`
  再用真实 libdbus 验证 EXTERNAL 鉴权、Hello、RequestName（runner 无 watcher，按预期在
  “no StatusNotifierWatcher” 处退出 0）。
- **Windows 安装器（2026-12-17）**：`tools/vericarry.nsi` 由 NSIS 编译，把同一份 staged 目录装到
  `%LOCALAPPDATA%\Programs\VeriCarry`（per-user，`RequestExecutionLevel user`），建开始菜单
  快捷方式、HKCU `Uninstall\VeriCarry` 卸载项与卸载器；卸载器仅当 HKCU `Run\VeriCarry` 值等于
  `"$INSTDIR\vericarry-tray.exe"` 时删除该自启项。CI 的 windows-latest 行在打包后静默跑
  `setup /S`，检查 exe、快捷方式、卸载项，从安装目录跑 `portable_host_smoke.sh` 并断言 PASS，
  再静默卸载（`/S _?=$dir`）并断言 exe、快捷方式、注册表项都被删掉。
- **Linux 打包**：ubuntu-24.04 行出包 `VeriCarry-linux-x64.tar.gz`（`vericarry-tray` + `vericarry-server`
  + `ldd` 解析到 `/lib`、`/usr/lib` 之外的运行时库，含整套 Swift 运行时）。Swift 链接会同时记下
  工具链的 runtime 路径，所以打包用 `patchelf --set-rpath '$ORIGIN'` 把运行路径只钉在包目录：
  即使机器上装了 Swift，加载的也是包内的副本。打包后 `ldd` 断言 `libswiftCore` / `libFoundation`
  全部解析到包内，包内 `vericarry-tray` 在无会话总线时给出原因并退出 0，包内 `vericarry-server` 跑一遍
  `tools/portable_host_smoke.sh`（IS 写入、检索、结算）。
  同一条车道还用 `tools/package_linux_deb.sh` 把同一份 staged 目录打成
  `vericarry_<version>-<build>_<arch>.deb`：文件装到 `/opt/vericarry/`，`/usr/bin` 放指向
  tray/server 的符号链接，附 `/usr/share/applications/vericarry.desktop` 与 64×64 图标（与
  托盘 DBus 图标同形），`Depends` 由可执行体与私有库的 NEEDED 反查所属 Debian 包得出
  （libc6 / libstdc++6 / libssl3t64 …，不把 Swift 运行时算作系统依赖），`Recommends` 写 GTK3 与
  libsecret。2026-12-17 在 Parallels Ubuntu 24.04 ARM64 实测：`dpkg -i` 安装后
  `desktop-file-utils` / `hicolor-icon-theme` 触发通过，`/usr/bin/vericarry-server` 跑
  `portable_host_smoke.sh` PASS，`vericarry-tray` 无会话总线时说明原因并退出 0，`dpkg -r` 干净卸除。
- **Linux RPM 包（2026-12-18）**：`tools/package_linux_rpm.sh` 从同一份 staged 目录打出
  `vericarry-<version>-<build>.<arch>.rpm`。布局与 `.deb` 相同（`/opt/vericarry`、`/usr/bin`
  符号链接、desktop entry、64×64 图标）；依赖不翻译 Debian 包名，交给 rpmbuild 的 ELF
  soname 生成器：外部需求是 `libc.so.6`、`libssl.so.3`、`libcurl.so.4`、`libstdc++.so.6`、
  `libsqlite3.so.0` 等发行版通用能力，包内 Swift 运行时通过同包 `Provides` 自足（`rpm -qp
  --requires` 里没有外部 Swift 运行时）。在真实 Fedora 45 容器根文件系统里第一次
  `dnf install` 当场抓到两处 Ubuntu 构建面与 Fedora 的差异：Ubuntu 的 libcurl 导出
  `CURL_OPENSSL_4` 符号版本而 Fedora / CentOS 的 libcurl 不导出，dnf 拒绝安装
  `nothing provides libcurl.so.4(CURL_OPENSSL_4)(64bit)`；Fedora 45 的 rpm 6 默认
  `_pkgverify_level all`，直接 `rpm -i` 未签名包会拒绝（本机用 `--nosignature` 才能装，
  但 `dnf install` 对本地包只警告 `skipped OpenPGP checks` 并成功）。spec 因此用
  `%global __requires_exclude` 只去掉 `libcurl.so.4(CURL_OPENSSL_4)(64bit)`，保留无版本的
  `libcurl.so.4()(64bit)`；动态加载器对无版本 libcurl 只打印
  `no version information available`，实跑正常。CI 的 ubuntu-24.04 行断言该版本化需求
  不再泄漏，并在空 `rpmdb` 根下 `rpm --root --nodeps -i` 安装、检查 `/opt/vericarry` 与
  `/usr/bin` 链接、`rpm -q` 查询、`rpm -e` 卸除并断言清空。
  **真实发行版实跑（2026-12-18，Parallels Ubuntu 24.04 ARM64 上的容器根文件系统，aarch64）**：
  - Fedora 45（dnf5，glibc 2.44，默认 OpenSSL 4，libcurl 8.21）：`dnf install` 通过并自动
    从更新仓补装 `openssl3-libs`（满足 `libssl.so.3`/`libcrypto.so.3`），`rpm -V` 干净，
    `portable_host_smoke.sh` 打印 `SMOKE|verdict|PASS`（models / is-only / search / round /
    turn-hit / settle），`vericarry-tray` 无会话总线时说明原因并退出 0，`dnf remove` 后
    `/opt/vericarry`、`/usr/bin` 链接与 desktop entry 全部清空。
  - Fedora 43（dnf5）与 CentOS Stream 10（dnf4，RHEL 10 兼容基线）：同样通过
    `dnf install` → `rpm -V` → host 冒烟 PASS → 托盘无总线退出 0 → `dnf remove` 清空；
    CentOS Stream 10 的基础库已满足全部 Requires，无额外补装。
  - 最高 GLIBC 符号需求是 `GLIBC_2.38`，即 Fedora 39+ / RHEL 10+；RHEL 9（glibc 2.34）
    会被依赖解析拒绝。
- **真实桌面会话**：2026-12-16 在 Parallels 的 Ubuntu 24.04.3 ARM64 GNOME 桌面上从源码构建并运行
  `vericarry-tray`。它向 gnome-shell 的 `org.kde.StatusNotifierWatcher` 注册成功，
  `RegisteredStatusNotifierItems` 出现 `org.kde.StatusNotifierItem-<pid>-1`；`GetAll` 返回
  `Title="VeriCarry — http://127.0.0.1:8000"`、`Status=Active`、22×22 `IconPixmap`、`Menu=/MenuBar`；
  `GetLayout` 返回与共享菜单同形的 5 项；向 `/MenuBar` 发 `Event(7, "clicked")` 后托盘退出，
  它拉起的 `vericarry-server` 同时停止。
- **Windows 壳与设置（Parallels Windows 11）**：2026-12-16 在 Parallels Desktop 的 Windows 11
  虚拟机里从车道产出的 `VeriCarry-win-x64` 包运行 `vericarry-tray.exe`。托盘拉起同目录
  `vericarry-server.exe`，`/health` 200；打开 `VeriCarry 设置` 后控件带出当前配置（端口 8237、
  本机地址 `http://127.0.0.1:8237/v1`、配置文件路径、诊断日志、网络模式“仅本机”——当时是
  #569 之前的构建，Windows 还没有局域网 TLS）。新增云端上游 `Backup Cloud`（模型 `gpt-x`、Key）保存后
  `config.json` 写入 `CloudAPIProfiles` 且其它键原样保留，Key 落 `secrets/<id>` 不进
  `config.json`；端口改成 8239 保存后 `config.json` 更新、宿主在 8239 重启、8237 下线；
  从托盘退出后它启动的 `vericarry-server.exe` 也退出。
- **Linux 设置窗口（Parallels Ubuntu 24.04 ARM64）**：同日在该 VM 里从分支源码构建
  `vericarry-tray`，Xvfb + AT-SPI 下打开 GTK 设置窗口：端口、监听模式、本机/局域网地址、
  配置文件路径、云端上游（`Demo — demo-model (Chat Completions)` 与 Key 已保存提示）均
  显示当前值；端口 8137 改 8139 点保存后 `config.json` 更新，宿主在 8139 重启、8137 下线；
  经窗口新增一条云端上游并填 Key 保存后，`config.json` 写入 `CloudAPIProfiles`，Key 落
  `secrets/<id>`。
- **Windows 局域网模式（#569/#570 后复验，Parallels Windows 11）**：`config.json` 写
  `APIListenMode=lan`、`APIPort="8000"` 后宿主监听 `0.0.0.0:8000`；`https://10.211.55.5:8000/health`
  返回 200 `{"model":"local","status":"ok"}`，明文同端口无响应；服务端证书 DER 与
  `localb/transport-identity-default.json` 的 `certificate` 逐字节相等；未带凭据的
  `/v1/models` 401、`/localb/auth/challenge` 503。手写 `"APIPort": 8000`（数字）时，
  `vericarry-server` 的 `RuntimeConfig.tuning` 走 `ConfigStore`，整份文档解码失败被改名成
  `config.corrupt-*.json` 并用默认值继续；`ConfigStore` 现在接受数字/布尔形式的设置值
  （macOS 侧同样）。
- **Linux 托盘重入（2026-12-16）**：GNOME 的 watcher 在 `RegisterStatusNotifierItem` 返回前
  就会对托盘发 `GetAll`，旧实现等返回后才读总线，卡到 25 s 超时；现在注册期间也应答
  method call（`LinuxTray.swift` / `DBusConnection.swift`）。

## 未取证

- **设置窗口的「安装引擎」**：`EngineBootstrap` 有单元测试（假 server 脚本），两个窗口里的按钮
  尚未在 Parallels VM 里点过；真实下载也只在 CI 的 `--install-engine` 步骤里走过。
- **设置窗口的「下载模型」**：`ModelBootstrap` 有单元测试（假 server 脚本），
  `--install-model` 本机 CLI 对本地 HTTP 文件实跑过；VM 里按钮未点过，也未从 Hugging Face 下过真实权重。
- **设置窗口的「采集」**：`CollectionBootstrap` 有单元测试（假 server 脚本），按钮本身未在 VM
  里点过；`--collect` 的真实导入在 CI 与本机 CLI 均跑过。
- **鼠标与视觉效果**：真实 GNOME 会话里验证的是总线注册、菜单布局与 `dbusmenu` 的 `Event`
  点击，没有人工用鼠标点面板图标；图标在面板上的像素外观也未逐像素核对。
- **RPM 包在 x86_64 真实发行版与图形桌面上的运行**：真实 `dnf`/`rpm` 实跑的是 aarch64 容器
  根文件系统（Fedora 43/45、CentOS Stream 10）；发布件里的 x86_64 RPM 由 CI 构建并只做了
  元数据与文件列表检查，未在 x86_64 Fedora/RHEL 机器上实跑，也未在带 GNOME 会话的 Fedora
  桌面上验证托盘面板图标与设置窗口。RPM 未做 GPG 签名，Fedora 45 上直接 `rpm -i` 会被
  `_pkgverify_level all` 拒绝，`dnf install ./vericarry-…rpm` 会警告后安装。
- **更新检查**：尚未实现；托盘与设置窗没有检查新版本或下载更新的入口。

## 关联

`docs/code-map/PORTABILITY.md` §4 第 5 项；`RELEASE.md` 的"未做"清单。
