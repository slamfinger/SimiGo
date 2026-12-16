# 从 SimiGo 升级：旧档案的一次性接管

**性质**：升级路径说明（操作者可见）。产品事实以源码与测试为准，本文描述当前实现的行为边界。

## 背景

SimiGo → VeriCarry 的改名同时移动了六个身份面：受管根目录（`~/.simigo` → `~/.vericarry`）、权威库文件名（`simigo.sqlite3` → `vericarry.sqlite3`）、环境变量（`SIMIGO_HOME` → `VERICARRY_HOME`）、Keychain service 名（`com.simigo.*` → `com.vericarry.*`）、bundle id（`SwiftUI.SimiGo` → `SwiftUI.VeriCarry`，连带 UserDefaults 域与 Application Support 容器）、HTTP 路由（`/v1/simigo/*` → `/v1/vericarry/*`）。

改名只换了名字，**没有**自动搬运任何东西。一台跑过旧包的机器，历史仍在旧名字下；改名后的构建只看新名字，于是把这样的档案读成"从未存在"：空库、默认配置、没有引擎台账、一份全新的 LOCALB 身份。

一次性接管就是为了补上这一段。

## 何时执行

每次启动的第一件事，在**任何**权威库被打开之前。菜单栏应用、便携宿主（`vericarry-server`）都走同一条路径。

顺序有硬性要求：打开权威库会**创建**它。若先打开库、再接管，就会先造出一个空库——而空库看起来就是权威档案，旧历史再也接不上。

## 接管什么

| 对象 | 动作 |
|---|---|
| 受管根目录 `~/.simigo` | 整体移入 `~/.vericarry`；数据库按新名改名，WAL/SHM 边车随库同走 |
| `config.json` | 采用旧文件（它才是操作者的真实设置）；新根原有的默认文件保留为 `config.json.pre-adoption-<时间戳>` |
| 其余受管文件（`bin/`、`engine-ledger.jsonl`、`manifests/`、`localb/`…） | 逐项移入；新根已有的同名项一律保留，不覆盖 |
| LOCALB 传输身份 | 索引在当前 service 名下重建，**私钥与证书是同一批字节**，SPKI 指纹不变 → 已配对的客户端仍然配对 |
| LOCALB 记录签名密钥 | 同一把 32 字节密钥复制到当前 service 名 → 旧记录仍然可验 |
| 云端 API 凭据 | 按 credential id 复制到当前 service 名 |
| Application Support 容器 | 逐文件递归接管（当前容器已存在的文件一律保留） |

## 不接管什么（失败关闭）

- **不覆盖**：新根自己的文件永远优先。
- **不删除**：搬不动的项留在原地，并写进收据。旧 service 名的 Keychain 条目也保留——旧包仍能找到自己的身份。
- **两个档案不合并**：如果新根已经有权威库，旧根就是**另一个**档案（例如另一份安装的残留），整个旧根原样留下，交由操作者判断，不把它的设置混进来。
- **没有权威库就不接管**：旧根若没有数据库，它不是一个可接管的档案。
- **隔离根不碰真档案**：`VERICARRY_HOME` 重定向或测试宿主下，旧根一律视为不存在。

## 收据

接管结果写在 `~/.vericarry/manifests/legacy-profile-adoption.json`：决策（adopted / skipped / failed）、原因、搬动的每一项、被保留的文件、失败项、以及旧根的最终位置。

收据让接管**至多发生一次**：下一次启动读到收据即跳过。部分失败会写进收据，下一次启动续传剩下的项。

判定口径一览：

| 情形 | 决策 |
|---|---|
| 新根无库、旧根有库 | adopted（接管） |
| 新根有库、旧根有库 | skipped：`managed-root-already-authoritative`（两个档案，不合并） |
| 新根无库、旧根无库 | skipped：`no-legacy-database` |
| 无旧根 | skipped：`no-legacy-root` |
| 已有收据 | skipped：`already-adopted` |

## 操作者视角

- 确认接管是否发生：读收据；启动日志里有一条 `[LEGACY_PROFILE] adopted …`（便携宿主走 stdout）。
- 旧根仍在：正常。接管是**移动**，不删除；旧根里剩下的多半是旧包留下的残骸（旧安装包、引擎副本、第二个身份），确认新包可用后由操作者清理。
- 旧包与新包不要同时跑：旧包会以旧名字再开一个空档案，Codex 之类的客户端会连到那个空档案上。

## 实现位置

- 接管规则与收据：`Packages/VeriCarryRuntime/Sources/VeriCarryRuntimeContract/LegacyProfileAdoption.swift`
- 启动编排（根目录 → Keychain → Application Support）：`VeriCarry/App/LegacyProfileAdoptionRunner.swift`
- LOCALB service 名接管：`Packages/LOCALBCore/Sources/LOCALBCore/LOCALBTransportIdentityStore.swift`、`LOCALBProductionSigner.swift`
- 云端凭据接管：`VeriCarry/Model/CloudAPIKeychainStore.swift`
