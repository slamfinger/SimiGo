# VeriCarry v2.2.8 (build 45) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-45-7c38530e.dmg` |
| 大小 | 23,657,014 bytes |
| DMG SHA-256 | `3ab9e65f517158aeda2b4bff4b235eb8f9dd4a675c5a68c6e3cc1dd0c21b0f2c` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 45 |
| DMG 内可执行文件 SHA-256 | `7c38530e1c22019ca406f433c87856eff5da5407aae5364224c3aa10db86a18e`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `de1652f9`（`chore(release): bump build to 45`），其父 `2363ecf9`
  （`fix(cloud): keep transient model-probe failures retryable`）；打包前已把 `2363ecf9` 推到
  `origin/main`（`ef50d21e..2363ecf9`）。
- 版本 bump：`CURRENT_PROJECT_VERSION` 44 → 45（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 44 之后 2 个提交）

- **云端模型探针三态化**（`2363ecf9`）：未列出的模型 id 去探测云端画像时，原先任何失败
  （网络、HTTP、缺 key）都被折叠成 `Bool false` 并负缓存 60 秒，再报 404「no configured cloud
  provider lists it」；现改为 `listed / notListed / unavailable` 三态，只对「已完成的列表里确实
  没有该 id」做负缓存，重装路由时清空该缓存，`unavailable` 以可重试的 503 暴露；同时去掉
  `startCloudAPI` 里重复的一次 `/models` 刷新。
- **代码图谱快照**：`docs/code-map` 重算到 `2363ecf9`（296 文件 / 110,013 行；Engine +82、
  Transport +36、Wire +6、System +3）。

## 已验证（本机）

- 打包核对：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 45；
  `VeriCarry.app` 24 个文件，无 sqlite / jsonl / log；`redact_binary_paths.py` 对本地主目录前缀
  与本机用户名各 3,144 处等长擦除（`size 75,017,680 -> 75,017,680`），`leftover forbidden literals: none`，
  随后 adhoc 重签。
- 装机：`tools/install_dmg.sh` 把 build 45 换入 `/Applications/VeriCarry.app`
  （SHA-256 前 8 位校验 `7c38530e`），旧包留在
  `/Applications/VeriCarry.app.bak-20261219-114153`；新进程 PID 8622 监听 `*:8000`；
  落位后二进制 SHA-256 为 `7c38530e1c22019ca406f433c87856eff5da5407aae5364224c3aa10db86a18e`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200（本地 + 云端路由列表）。
  - `POST /v1/vericarry/search`（`{"query":"VeriCarry","limit":3}`）→ 200、`status=settled`、3 条命中、
    `candidates_examined=273`；`GET /v1/vericarry/is/object` → 200、`verified=true`、`payload_size=2483`。
  - `POST /v1/vericarry/es/consume`（新问题探针）→ 200、`status=miss`（预期），字段完整。
  - `GET /v1/vericarry/is/status` → 200、`objects=82517`、`index_entries=105384`、`schema_version=69`、
    `preflight` 全 ok；`GET /v1/vericarry/env` → 200、数据库可用、`schema_version=69`。
  - `POST /v1/responses`（`model=deepseek-v4.1-flash-1214`，`stream=false`）→ 200、`status=completed`、
    `error=null`；本机 trace 记录 `[SETTLE_SKIP] wire=responses reason=tool_leg` 与
    `[PASSTHROUGH] finish=1 tools=1`。
  - 未知模型探针 `POST /v1/responses`（`model=no-such-model-xyz-999`）→ **404**
    `Unknown model "no-such-model-xyz-999": not a local model, and no configured cloud provider lists it`
    （三态里是 `notListed` 而非 `unavailable`；trace 唯一一条 `[REJECT]` 就是这次刻意探针）。

## 未证 / 边界

- GitHub Release 上传与便携三平台（Windows / Linux）资产未在本轮重新打包或上传；
  本轮只产出 macOS DMG 并在本机实机验证；GitHub Release 最新发布仍为 `v2.2.8-41`。
- 未做全新机器零配置首启与第三方环境；未公证，首次打开仍需在「系统设置 → 隐私与安全性」放行。
- 未跑完整 `xcodebuild test` 套件（源码测试基线见 [验收证据索引](../ACCEPTANCE_EVIDENCE.md)）。
- `unavailable → 503` 这条分支本轮只由单元测试覆盖（`CloudModelProbeOutcomeTests`），
  本机实机探针走的是 `notListed → 404`，未人为制造探测失败去现场触发 503。
- 本轮 `POST /v1/responses` 走云端 API 路由（`deepseek-v4.1-flash-1214`），未触发本机 MLX 模型。
