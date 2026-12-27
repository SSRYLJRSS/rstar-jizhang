# 发布清单：公测后每次发版的硬约束

> 适用：从 1.50 首个公测版起，每一次 release 都必须逐条成立。
> 执行者是 owner；任何一条不通过就停发，修完递增 `versionCode` 再来。
> 构建、签名、上传的完整步骤见 [`release.md`](release.md)；环境与排错见
> [`pitfalls.md`](pitfalls.md)。
>
> 本清单只写「必须成立什么」和「怎么判定」，不重复构建命令。判据以本清单为准；
> 与其它文档冲突时，先停下确认，不自行放宽。

## 0. 每次发布逐条打勾

- [ ] `bash scripts/gate.sh` 全绿；没有未写明理由的 SKIP，也没有拿旧输出充数。
- [ ] 本轮若动过 bridge、FRB 配置、Rust 依赖或 JNI：FRB 已重生成、双 ABI 已重编，
      `sha256sum -c scripts/native-artifacts.lock` 全部 `OK`；生成物未被手改。
- [ ] `app/android/local.properties` 同时具备 `alipan.client.id`、`alipan.client.secret`、
      `alipan.auth.scheme` 与 4 项 release 签名参数；缺项时 release 构建必须失败（守卫有效）。
- [ ] APK 的 `versionName` 是本次版本号，`versionCode` 严格大于上一发布版。
- [ ] APK 签名证书 SHA-256 与既定指纹一致（完整值见 §3）。
- [ ] `aapt2` 读出 APK 内 `alipan_client_id` 与 `alipan_auth_scheme` 均非空。
- [ ] 真机 `adb install -r` 覆盖升级成功；升级前后账本数据对账一致（不丢数据）。
- [ ] 真机三态走查通过：有新版 / 已最新 / 网络失败；三态都不影响本地记账。
- [ ] 检查点与自动提示走查通过（§5.1）：漏检补查、忽略/下次提醒、自动开关。
- [ ] 记下 APK 的 `sha256`，上传后回读 Release 资产，摘要与本地一致。
- [ ] 根目录 `README.md` 的截图与版本号已与本次 APK 同步（截图放 `docs/assets/`）；
      README 由 owner 重写，本清单只做发布前对照，不在发布提交里代改。

## 1. 硬约束与原因

### 1.1 bridge / 依赖改动必须重生成 FRB 与双 ABI

`app/lib/src/rust/api.dart`、`frb_generated.*` 与 `jniLibs/*/librstar_bridge.so` 都是
生成物，禁止手改。只要改了 bridge 签名/DTO、`flutter_rust_bridge.yaml`、Rust 依赖或
JNI 入口，就必须按 [`pitfalls.md`](pitfalls.md) 重生成并刷新 **arm64-v8a + x86_64**
两套 `.so`，再更新 `scripts/native-artifacts.lock`。

发布前在仓库根执行：

```bash
sha256sum -c scripts/native-artifacts.lock
```

必须逐行 `OK`。出现 `FAILED` 说明 `.so` 被手换、来自别的分支或旧构建：停发，回到
生成步骤重来，**不要顺手重编覆盖**（先确认工作树里没有别人的未提交产物）。

### 1.2 云盘凭据与签名只能在 local.properties，且守卫必须生效

`app/android/app/build.gradle.kts` 从 `local.properties`（其次同名环境变量/`-P`）
读取 `alipan.client.id`、`alipan.client.secret`、`alipan.auth.scheme` 和
`rstar.release.storeFile/storePassword/keyAlias/keyPassword`。这些都**不进仓库**。

release 构建有两条硬门：

- 配置了签名文件（`rstar.release.storeFile`）却没有 `alipan.client.id` → `GradleException`；
- 缺少任一项签名参数 → `GradleException`，**禁止回落 debug 签名**。

每次发布都要确认守卫没有被绕过：不要为了「先出个包」注释掉守卫或把凭据硬编码进代码。
只要 release 构建成功且 §3 的凭据核验非空，就说明守卫链生效。

### 1.3 APK 必须同签名，覆盖升级不能丢数据

发布包必须用同一张证书签名。`apksigner` 读到的
`Signer #1 certificate SHA-256 digest` 必须等于：

```text
720719034eb5de1aac177171ca9ea897a3881e5aea8adcdb5cd597a2cf55777e
```

不等就停发：换证书意味着老用户只能卸载重装，本地账本会丢。

同签名之外还要验证升级路径本身：

```bash
adb install -r app/build/app/outputs/flutter-apk/app-release.apk
```

必须安装成功（不能出现 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`），升级后账本数据仍在，
且 §4 的对账一致。无障碍/通知等系统授权在覆盖升级后可能被重置，按 §5 复查。

### 1.4 版本号只增不减

一次发布**同时**改两处，少一处都不算改：

| 位置 | 字段 |
|---|---|
| `app/pubspec.yaml` | `version: <versionName>+<build>`（pub 要求至少三段数字） |
| `app/android/local.properties` | `flutter.versionName` / `flutter.versionCode` / `rstar.versionName` / `rstar.versionCode` |

规则：

- `versionCode` 必须**严格大于**上一发布版，只增不减；
- `versionName` 只能前进，不能原地重发同名版本（更新检查按 versionName 比较，
  同名重发会让已装用户永远显示「已是最新」）；
- Git tag 严格等于 `v<versionName>`，不写其它形式；
- 改完以 `aapt2`/`apksigner` 的实测输出为准，不拿 pubspec 或 `local.properties`
  的文本当 APK 事实。

### 1.5 发布前必须 gate 全绿 + 真机三态走查

发布候选版本必须先跑：

```bash
bash scripts/gate.sh
```

必须 `GATE PASS`。`GATE_SKIP_ANDROID=1` 只在写明理由时使用，且发布版不允许跳过
原生符号核对。

然后在真机（非 root、装上一发布版）走查更新检查的三态，见 §5。三态缺一不可：
只测「有新版本」会漏掉「误报已最新」和「网络失败把界面卡死」。

### 1.6 更新失败不得影响本地功能

更新检查是附加动作，不是启动或记账的前置条件：

- 断网、DNS 失败、GitHub 限流、超时：只显示「无法确定」，不弹强制框、不阻塞启动；
- 新版本信息里的说明/大小缺失：仍可打开 Release 页，不降级成「已是最新」；
- 远端 tag 解析失败或格式不认识：按「无法确定」处理，**绝不**提示更新、**绝不**
  把远端版本当成更高版本；
- 任何更新检查异常都不得影响记账、备份、恢复与本地数据读取。

走查时在飞行模式下完成一笔记账、一次备份、一次恢复，确认全部可用。

### 1.7 V2-7 起无内置规则（ADR-0101）

- 规则页在无可用规则时显示空态说明并可进入订阅页签；系统应用行只用于采集开关，不出现空白伪规则详情页。
- 没有任何规则包（未装官方种子且无第三方订阅）时：无障碍/通知不生成草稿，OCR 返回 `NoRule`（未知包仍 `UnsupportedPackage`，空文本/列表页仍先分别报 `NoText`/`ListPage`）；不允许以“内置兜底”解释通过。
- v1 与 v2 规则源均保留；行为回滚按 [`release.md`](release.md) §5.13（更高 `version` 的 v2 包或 v2 归档恢复）。
- 发布前必须补齐 O4：v2 四镜像与 `rules-feed-v2` 五资产发布并获 owner 授权执行 `bash scripts/check-rules-feed.sh --remote`；同签 release 覆盖升级/回滚与 `.rstar` 导出对账；api34 矩阵按 `docs/reports/upgrade-path-matrix.md` 逐格实测。以上未完成前不得发布 2.0。

## 2. 发布前命令清单（本机）

以下命令在仓库根执行，`APK` 指本次产物。详细环境变量见 [`release.md`](release.md) §2。

```bash
# 1) 门禁
bash scripts/gate.sh

# 2) 原生产物未漂移与原生门禁（缺 NDK 即失败，不跳过）
sha256sum -c scripts/native-artifacts.lock
bash scripts/check-native.sh

# 3) 版本与签名（示例：本次 1.50 / 7，上一版 6）
bash scripts/verify_release_apk.sh \
  app/build/app/outputs/flutter-apk/app-release.apk 6 v1.50
```

`verify_release_apk.sh` 的第二个参数是**上一发布版**的 `versionCode`（不是本次的）；
第三个参数传本次 tag 时，脚本会断言 APK 的 `versionName` 与 `v<versionName>` 一致。
脚本找不到 Android SDK 时会 `WARN` 并跳过对应检查，所以先确认工具存在：

```bash
: "${ANDROID_HOME:?ANDROID_HOME 未设置}"
ls "$ANDROID_HOME"/build-tools/*/apksigner* >/dev/null
ls "$ANDROID_HOME"/build-tools/*/aapt2*   >/dev/null
```

## 3. 版本、签名与内置凭据核验

```bash
APK=app/build/app/outputs/flutter-apk/app-release.apk
BT="$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)"

# 版本：versionName / versionCode
"$BT/aapt2" dump badging "$APK" | grep -E "package: name=|versionName=|versionCode="

# 签名指纹
"$BT/apksigner" verify --print-certs "$APK" | grep -i "SHA-256"

# 内置云盘凭据：只判非空，不打印具体值
"$BT/aapt2" dump resources "$APK" \
  | grep -A1 -E "alipan_client_id|alipan_client_secret|alipan_auth_scheme" \
  | grep -oE '"[^"]+"' \
  | awk '{ print (length($0) > 2 ? "非空" : "空") }'
```

判据：

- `versionName` 与本次版本号逐字相等，`versionCode` 与本次值相等且大于上一版；
- 证书 SHA-256 等于 §1.3 的完整指纹；
- `alipan_client_id`、`alipan_auth_scheme` 都有非空值（`alipan_client_secret` 同样
  必须非空；不要在日志/PR 里贴出具体值）。

## 4. 覆盖升级与账本对账

在真机上保留上一发布版与账本数据，然后：

```bash
adb install -r app/build/app/outputs/flutter-apk/app-release.apk
adb shell dumpsys package com.cxincx.rstar_flutter | grep -E "versionCode=|versionName="
```

升级后判据：

- 安装成功（不是 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`）；
- 版本号与本次一致；
- 账本、账户、预算、备份记录仍在；
- 用同一份数据做升级前后的对账：应用内「备份 → 不加密」导出 `.rstar`，解出库后
  对 `details` 按 `book_id` 比较 `count(*)` 与 `sum(amount_cents)`，两份结果逐行相等。
  非 root 真机读不到 `/data/data/**`，不要写裸 `adb shell sqlite3`。

## 5. 真机三态走查（更新检查）

在真机上分别构造成三种状态，确认界面与本地功能都符合预期：

1. **有新版**：远端 Release 的 tag 高于本机 `versionName`。
   判据：关于页/设置页出现「发现新版本」入口；点「去下载」能打开 Release 页；
   同时本地记账、备份、恢复照常可用。
2. **已最新**：远端 tag 等于或低于本机 `versionName`。
   判据：显示「已是最新版本」；**不得**出现新版本入口（远端更低时尤其不能误报）。
3. **网络失败**：飞行模式或断网后手动检查。
   判据：提示「无法确定」及原因，不崩溃、不强制弹窗、不把状态写成「已是最新」；
   退出更新界面后记账/备份/恢复全部正常。

补充：带后缀的 tag（如 `v1.50-beta`）必须按低于同数字正式版（`1.50`）处理，
不能提示更新。

### 5.1 检查点与自动提示（ADR-0074）

在合成数据、可改状态文件的测试环境里逐项确认（改状态文件的方法见设计稿 §7.3；
release 包不可 `run-as` 时改用系统时间，需 owner 同意）：

1. **同检查点不重复**：`last_check_ms` 为当天 09:00 之后，15:00 打开不联网、
   不弹窗；16:05 打开联网一次。
2. **漏检只补一次**：`last_check_ms` 为昨天 16:00 之后，21:00 打开只查一轮、
   最多弹一次；00:30 打开按前一天 16:00 判定。
3. **失败不推进**：飞行模式触发检查后 `last_check_ms` 不变、`last_attempt_ms`
   更新；10 分钟内不重试；自动失败不弹错误框。
4. **自动提示**：自动检查发现新版本且当前无子页/模态、无恢复任务时出现根级弹窗，
   三按钮为「忽略此版本 / 下次提醒 / 打开下载页」；正文说明不会自动安装。
5. **忽略**：点「忽略此版本」后同版本不再弹；关于页手动检查显示「已忽略 vX.Y.Z」
   而不是「已是最新」；发布更高版本后重新提示。
6. **下次提醒**：同一检查点内重开不再弹；下一个检查点版本仍在时再弹。
7. **开关**：关于页「自动检查更新」默认开；关闭后越过检查点启动不联网、不弹，
   手动检查仍可用；开关下方有「只在应用打开时检查」的边界说明。
8. **详情失败**：探针可用、详情 API 不可用时仍提示新版本（大小/说明可能为空），
   且能打开 Release 页。

### 5.2 单币种显示走查（ADR-0083）

在合成账本（含 0 位币种账本）上确认：

1. 首页「本月结余」Hero 右上角只有一枚账本币种胶囊；首页其余卡片、明细、日历、
   搜索/筛选、预算、账户、报表、回收站、自动记账/诊断页金额均为纯数字，无
   `¥`/`$`/ISO 代码/单位后缀；`currency_audit=1` 旧非 RMB 账本按 CNY 只读显示并
   保留审计提示。
2. 记一笔/编辑/模板/退款/组合与各金额输入无币种选择/换汇预览/单位后缀；0 位账本
   无 `.00`、拒绝小数点；保存后库内 `currency_id=0`、原币快照为空。
3. 旧外币明细只显示主币单行数字，编辑回填主币金额；旧外币模板提示重新保存且
   不显示/不沿用原值。
4. 首次启动在 v11 升级提示之后只弹一次单币种提示，文案为「虽然现在支持多个货币，
   但一个账本只能用一个货币」，关闭后 `configs.mc_single_currency_notice=0`。
5. 搜索/图表跨账本按目标账本小数位显示、无币种文字；口径不同时显示「所选账本
   口径不同，数字不可直接比较」。

## 6. 失败处理

- 任一条不通过：停发，修复后递增 `versionCode` 重新出包；不要原地替换已上传的 APK。
- 签名不一致、`native-artifacts.lock` 漂移、凭据为空：视为发布事故，先报告 owner，
  不要在发布窗口里临时改签名或改桥接生成物。
- 回滚只撤分发，不等于允许用户降级：schema 迁移不可逆，已升级用户不能回到旧版。
  具体撤销命令见 [`release.md`](release.md) §5。

## 附录 A：覆盖安装后的系统授权复查

覆盖升级可能重置系统授权，按需复查：

```bash
# 无障碍：本应用的组件登记在伪装类名下，不要只 grep 应用包名
adb shell settings get secure enabled_accessibility_services

# 通知使用权
adb shell settings get secure enabled_notification_listeners
```

判据：无障碍输出包含
`com.google.android.accessibility.selecttospeak.SelectToSpeakService`；通知输出包含
`com.cxincx.rstar_flutter`。服务存活与自动记账不重复需逐应用真机核对。
