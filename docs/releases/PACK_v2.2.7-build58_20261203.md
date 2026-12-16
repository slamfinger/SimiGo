# VeriCarry v2.2.7 (build 58) 打包记录

**性质**：本轮打包与本机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.7-58-e907df8f.dmg` |
| 大小 | 25,467,560 bytes |
| DMG SHA-256 | `2762aec74b2b6457c321c782e435f391b3a7e0c40c78e21bf67479191ac3e772` |
| 版本 | CFBundleShortVersionString 2.2.7 / CFBundleVersion 58 |
| DMG 内可执行文件 SHA-256 | `e907df8f…`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，合并提交 `b786eb8`（#408 squash）
- 版本 bump：`CURRENT_PROJECT_VERSION` 57 → 58（MARKETING_VERSION 仍 2.2.7）
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，derivedData `build/release`）

## 这一版是什么

- **#408**：一级菜单删掉「选择模型...」及其 `NSOpenPanel`——那个按钮在选模型迁到设置面板之后就只剩一个弹访达的动作；面板/菜单的模型列表过滤 `Service.pseudoModelIDs`（`local`、`mlx`、`llama`、`gguf` 等代称与引擎名），`/v1/models` 仍照发 `local` 供 Agent 用代称。
- **#408（IS 半）**：demand 身份的 basis 从 v8 升到 v9，把 `resultSchema` / `rankingSchema` 折进 id。此前 #381 升 resultSchema 时没动 basis，同一 id 既有 v2 载荷又对应 v3 求值，守卫只能判「缓存与当前求值不一致」且该行不可改写 → 那窗每轮 `[IS_DEGRADED] reason=carrier … diverges`，旧包上直接 503。
- PR 重基到 `abae698` 时撞到的实质冲突：`#409` 已在 `public extension Service` 里定义过 `pseudoModelIDs`，PR 又 `private` 声明了一份 → `invalid redeclaration` 编译失败。处置为删掉重复声明，列表过滤直接落在既有集合上。

## 已验证

- `hdiutil verify` → VALID
- 挂载后 `codesign --verify --deep --strict VeriCarry.app` → 通过；`flags=0x2(adhoc)`，TeamIdentifier 未设置（与 build 57 同形）
- `redact_binary_paths.py`：家目录前缀与用户名各 3,028 处等长擦除，leftover forbidden literals: none
- DMG 内含 `VeriCarry.app`、`Applications` 软链接、`安装VeriCarry.app`
- **产物级点验**：DMG 内可执行文件里字符串「选择模型」出现 **0 次**（build 57 的二进制里还有）——这个按钮确实不在发出去的包里了，不只是源码删了
- `swift test --package-path Packages/VeriCarryRuntime`：690 tests / 0 failures（#408 分支上）
- `xcodebuild -configuration Debug build`：BUILD SUCCEEDED

## 未证

- 没有把这个 DMG 装进 `/Applications` 跑首启与真实会话；菜单的观感要在装机后看。
- 那窗 `[IS_DEGRADED] … diverges` 是否随 basis-v9 消失，只有装机后才有读数。
- basis-v8 的旧 demand 行成为不再命中的死行，未做清理。
- 未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
