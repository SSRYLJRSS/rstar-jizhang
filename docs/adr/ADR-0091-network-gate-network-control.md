# ADR-0091：统一联网总开关「联网控制」与 `network_enabled`（NetworkGate、恢复语义、门控与发布拆分）

- 状态：**提议**（owner 2026-12-21 已拍板 Q1-C / Q2-A / Q3 不立即补跑 / Q4 不做硬杀 / Q75-1 A；本 ADR 为 C 级公共边界/产品语义落盘，待 owner/评审确认后 76a–76f 与 #75 方可合入）
- 日期：2026-12-21（基线 `F:/vibecode/jizhang/rust-rewrite` main @ `4e3a0572cec673b178b0e1aaa8ef0abf69cae47d`）
- 编号说明：ADR-0090 已预留给 item 74 的分类检查，本决策使用 **0091**。
- 关联：[ADR-0085](ADR-0085-fx-default-on-consent.md)（FX 默认开与首次同意，本 ADR 在其外增加统一总开关）、[ADR-0077](ADR-0077-multi-currency-ledger.md)（多币种汇率联网）、[ADR-0074](ADR-0074-update-checkpoints.md)（更新检查点与 `pendingPrompt`）、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则订阅与 v1 规则包）、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)（规则包错误映射）、[ADR-0068](ADR-0068-cloud-photo-incremental-backup.md)（照片云同步）、[ADR-0070](ADR-0070-backup-password-keystore.md)（备份密码与自动备份）、[ADR-0025](ADR-0025-oauth-callback-binding.md)（阿里云盘 OAuth 回调绑定）。
- 范围：Dart 侧新增纯 Dart `NetworkGate`（不联网）、`configs` 新键 `network_enabled`、启动/救援/迁移的加载顺序、页面恢复 Q1-C 三段语义、五套 HTTP 栈与平台外链/WebView 的门控、稳定错误码与文案优先级、静态审计白名单与 76a–76f 拆分、#75 的 Q75-1 入口决策。
- 约束：不改 Rust、不改 DB schema、不改备份格式/CSV 列/bridge 签名/DTO、不新增 pub/Rust 依赖、不开启 R8、不手改生成物；测试只用合成数据与 fake/override；release 不暴露占位页、假按钮或只 toast 的入口。

## 背景

1. 应用当前没有统一联网开关：汇率（`fx_transport.dart:72`）、节假日（`holiday_service.dart:186,199`）、更新检查（`update_checker.dart:105`）、阿里云盘（`alipan.dart:1160,1224,1432,1484`）、规则订阅（`auto_rules_fetch.dart:69`）是 5 套独立 `dart:io HttpClient` 栈，各有子开关/同意状态，但用户无法一次性停止之后的新网络请求；外部链接与阿里云盘授权 WebView 也没有统一拦截点。
2. 既有 `configs` 表经 `get_config`/`set_config` 读写，缺键返回空串；`backup_package.rs:260` 写 `.rstar`/云备份包时只删 `configs` 中 `alipan_` 前缀键，其余配置键（包括新增的 `network_enabled`）会随备份/恢复迁移。这使「联网总开关」与备份语义发生交集：若直接随备份恢复，会静默覆盖用户在本机关闭联网的意愿（本机关 + 备份开 → 恢复后重新联网）。
3. 启动时 `RustLib.init()` 不打开 DB，DB 由 `ensureDb()` 在 `RstarApp._checkMigrationGate`（`main.dart:160-225`）打开；`get_config` 经 `with_conn`，未 open 会报“数据库未打开”。既有 `main.dart:96` 无条件启动 `UpdateFlow.start()`，若在其前/DB 未开时读 `network_enabled` 会失败或误判。迁移/救援 pending 路径同样不能提前读配置。
4. 首次 FX 同意弹窗由 `AppShell._startupTasks` 挂载后经 `_showStartupNotices`（`app_shell.dart:287,298-332`）调用 `showFxConsentIfNeeded`（`app_shell.dart:308-328`）。若 gate 在 `_loading` 期间把 `enabled` 报为 false，首次同意会被静默跳过，因此启动顺序必须是先完成 `attachStoreAndReload()` 再发布主界面就绪。
5. 更新与订阅存在「请求发出后、结果采用前」运行期翻转：`UpdateChecker._runCheck` 会读/清盘 `pendingPromptVersion` 并写 `lastAttemptMs`；订阅更新会在 fetch 后确认锚点、写 wrapper、`replacePack`/reload。若只在入口判断，翻转后仍会产生状态写入或弹确认框，因此需要执行中守卫与快照恢复。
6. 阿里云盘授权经 `MainActivity.startAlipanAuth` 启动导出 Activity `AlipanAuthActivity`，其 `onCreate` 可直接接受外部应用显式 intent 携带 `EXTRA_URL`/`EXTRA_STATE`（`AlipanAuthActivity.kt:33-90`，`EXTRA_URL="auth_url"`、`EXTRA_STATE="auth_state"`）拉起 WebView 加载 URL（`:90 view.loadUrl(url)`）；这构成平台威胁边界，Dart 侧 `NetworkGate` 无法覆盖外部显式拉起。

## 决策

### 1. 目标、范围、非目标，以及「默认开」与「fail-closed」的区别

**目标**：
- 设置页新增「联网控制」入口/页面（UI 名固定「联网控制」，内部键 `network_enabled`），提供总开关与各功能联网状态说明；总开关关闭后，之后不再发起新的网络请求，本地记账、本地备份、本地恢复、导入导出等本地能力照常。
- 用单一事实源 `NetworkGate` 统一门控 5 套 HTTP 栈、平台外链/授权、启动弹窗与更新/订阅执行中翻转；关闭态零副作用（不发请求、不写失败/时间/退避/锚点/提示状态）。
- `network_enabled` 随备份迁移的事实下，采用 Q1-C 恢复策略保护用户本机关闭意愿。

**范围**：
- 新增 `app/lib/src/network_gate.dart`、`app/lib/src/cloud/restore_network_preference.dart`（76d）、`app/lib/src/pages/network_control_page.dart`（76b）、`app/test/support/network_gate_test_support.dart`、`app/test/network_gate_audit_test.dart`、`app/test/network_gate_test.dart`、`app/test/network_gate_integration_test.dart`。
- 改造启动闸门、恢复热路径、更新/订阅/FX/节假日/云盘/备份/照片同步/平台 channel/格式与文案；#75 的 Q75-1 入口改造。

**非目标（本次不做）**：
- 不设「按功能细粒度总开关」：联网控制页对各功能只做状态说明+跳转，子开关（`fx_enabled`、`holiday_online_enabled`、`auto_check`、`update_state` 等）保持原值，不被总开关改写。
- 不拦截/不迁移历史持久化的失败原因（`update_state.dart` 无 reason 字段，不写也不做旧原因字符串迁移）。
- 不硬杀已打开的 WebView/在途请求（Q4）。
- 不立即补跑关闭期间错过的同步/检查（Q3）。
- 不改 schema/备份格式/CSV 列/bridge 签名/DTO，不新增网络框架/依赖，不开 R8，不改包名/JNI 符号。

**「默认开」与「fail-closed」是两件不同的事（刻意区分）**：

| 情形 | 判定 | 理由 |
|---|---|---|
| 配置键缺失、空串、未知/损坏值（非可识别的 `0`/`false`/`1`/`true`） | **按默认开**（`_loaded=true, state=enabled`） | 新装与升级用户默认允许联网；值损坏无法表达用户关闭意愿，安全回退产品默认值 |
| 读取配置抛异常 | **fail-closed**：`_loaded=false, _loadFailed=true, state=disabled`，`enabled=false`，不缓存为已加载、零请求、不抛出到启动闸门 | 无法确认用户意愿时不能擅自联网；后续 `guard()`/`reload()` 可重试读取，成功后按真实值恢复 |
| `_storeReady=false`（DB 未就绪/迁移/救援 pending） | 未 attach：`enabled=false`；`reload()` 不抛；`guard()` 不读 config、不重试、抛 `NetworkDisabledException`（`override==true` 直返除外） | DB 未开时读 config 本身就会失败，且必须零副作用 |
| attach 后加载中 `_loading=true` | `enabled=false`、`isLoadedForRestore=false`；`guard()` await 当前 `_inFlight` | 加载未完成不得乐观放行；`_afterDbReady` 先完成 attach 再发布就绪避免首次 FX 同意被跳过 |

### 2. owner 决策记录（2026-12-21，原文选项）

以下为 owner 于 2026-12-21 明确拍板的选项（原文摘录，不再重开）：

- **Q1-C（`network_enabled` 与备份/恢复）**：**C 随备份但恢复后保留本机关闭、其余采用备份并提示**。原文：「① 提交前捕获（进入 `runRecoveryExclusive` 前或 action 第一步、`commitRstarRestore`/`restoreBackup`/`_photoRestore.commit` 之前）：`NetworkGate.instance.isLoadedForRestore ? (NetworkGate.instance.wasLoadedOff ? off : on) : getConfig(key: 'network_enabled')`（仅此时读恢复前旧库；读异常记 `unreadable`，不抛；旧库读值规则同 gate）；② 提交 + `ensureDb()`；③ 单次 reload（已 attach `reload()`，未 attach `attachStoreAndReload()`；由共享 helper `finishRestoreNetworkPreference(intent)` 在 action 内 `ensureDb()` 后只做一次并返回可空 notice key，`runRecoveryExclusive` 不另 reload）→ 比较 ① 与恢复后值：本机关且恢复后开（含备份缺 key 默认开）→ `NetworkGate.instance.setEnabled(false)`（写 `setConfig(key: 'network_enabled', value: '0')` + 同步 state + notify）并返回/提示 `restoreKeptNetworkOffNotice`；① 为 `unreadable` 且恢复后读取成功 → 不写回并返回/提示 `restoreAdoptedNetworkSettingNotice`（仅此精确分支）；本机开+备份关 → 保守跟随备份关（不主动打开，无提示）；恢复后读取失败 → fail-closed 保持关（`NetworkGate.enabled == false`）、零请求、不写 `network_enabled`，返回/提示 `restoreNetworkReadFailedNotice`；页面在 `_afterRestore`/自定义 `widget.afterRestore`/`_restorePaired` 收到非空 notice key 即显示 SnackBar……代价是每个页面恢复热路径（`.rstar`/`.db`/配对恢复，76d）需额外读写+提示+测试；启动救援/迁移热路径（76a）不做 Q1-C 捕获/回写/提示，只做 attach/reload；救援 attach 读到开时静默按开生效，不显示恢复提示。」
- **Q1-C 恢复写回失败补充（76d 收口）**：恢复本身已完成但把 `'0'` 保存回配置失败时，页面不得误报「恢复失败」；helper 返回/提示 `restoreNetworkSaveFailedNotice`，并对当前进程调用 `failClosedForRestoreWriteFailure()` 保持内存 fail-closed，直到用户显式保存成功（见 §5 第四结果）。
- **Q2-A（外链 + WebView 是否一并拦截）**：**A 都拦**。原文：「`openUrl`/WebView 授权启动都算应用发起网络，需平台详细结果与专属提示；不拦会让“之后不再发起新的网络请求”文案不成立；代价是平台 channel 新增详细结果、多处调用方与测试改造；不硬杀已打开 WebView。」`startAlipanAuth` 在 B 下也仍按 A 拦（它进入应用内 WebView 加载远程授权页并继续 `exchangeCode`，不属于系统浏览器外链）；owner 选 A，`openUrl` 与 `startAlipanAuth` 都拦。
- **Q3（重新开启总开关是否立即补跑）**：**不立即补跑**。原文：「等下一自然触发再执行；自然触发时刻包括：启动后 `kAutoCheckDelay` 冷启动定时器、回前台 `resumed`、前台检查点到点（`_slotTimer`/`nextUpdateCheckpoint`）、系统时间/时区变化 `onSystemTimeChanged`、用户手动点检查更新/汇率更新/云备份/云恢复/照片同步/订阅更新、节假日在页面请求在线数据、打开账本管理页时 FX 自动同步（`books_page.dart:141-143`）、保存后 5 分钟照片去抖（`photo_sync_service.dart:264-271`）、启动/回前台自动备份 tick（`app_shell.dart:288-292,343-347` → `BackupService.maybeAutoBackup`，仅云端上传受 gate，本地备份照常）。」定时器守卫放在到点回调 `maybeAutoCheck`，`_scheduleNextCheckpoint` 同步 void 照常排下一次检查点，保证重开后到下一检查点会自然触发。
- **Q4（是否硬杀在途 WebView/请求）**：**不做**。原文：「纯 Dart 默认方案；已打开授权网页/在途请求可能继续到结束，文案已如实说明；硬杀需要 Android 原生改动、编译、release 装机验证，且可能打断 OAuth 回调，风险高。若 owner 明确要求，才单独立项。」
- **Q75-1（#75 已保存明细）**：**A**。原文：「删除主页面 50 行块（`auto_bookkeeping_view.dart:248-249,977-1010`；网关 `listAutoDetails(..., limit: 50)` 的展示用途随之取消，可把 limit 降为 10 或不再为主页面取 saved，改动同步测试桩），在“更多与排查”保留单行入口，文案固定为「最近自动入账」（右侧 chevron，key `autoRecentSavedEntry`），点击以 `MaterialPageRoute` 打开 `AutoDiagnosticsPage` 并定位到 `SectionHeader(autoDiagRecentTitle)`「最近自动账单与草稿」（zh `l10n.dart:6631` / en `10677`），方案①：75a 拥有 `auto_diagnostics_page.dart` 可选 `focus` + `focus == recent` 非懒滚动 `SingleChildScrollView`+`Column` + `_data != null` 首次成功加载后仅一次受保护 reveal（回调判 `mounted`/`currentContext != null`、`_didApplyFocus` 防重复、高亮定时器 `dispose` 取消、失败/重试不抛），兼容 `const AutoDiagnosticsPage()`，显示合并后最近 10 条只读（已保存取 10 + 草稿全量合并排序取 10）。」

### 3. `network_enabled` 配置键、三态与启动顺序

#### 3.1 配置键与三态

- 内部配置键固定为 **`network_enabled`**，经既有 `getConfig(key: 'network_enabled')` / `setConfig(key: 'network_enabled', value: ...)`（Rust `get_config`/`set_config`）读写，写值为 `'1'`（开）/`'0'`（关）；不新增 bridge 签名、DTO 或 schema。
- 对外有效三态：**未加载 / 开 / 关**。内部记录 `_storeReady`（已 attach）、`_loaded`、`_loadFailed`、`_loading`、`_inFlight`、`state`（`enabled`/`disabled`）与写世代（用于作废在途旧读）。加载中视为未加载；读取失败按关生效但**不缓存为已加载**。
- 读值规则（trim + lower 后）：`0`/`false` → 关（`_loaded=true, state=disabled`）；`1`/`true` → 开；缺失/空串/未知/损坏值 → 按默认开（`_loaded=true, state=enabled`）；读取异常 → fail-closed（`_loaded=false, _loadFailed=true, state=disabled`，notify UI，不抛出）。
- 不新增 `refreshForRestore` 之类的恢复刷新 API：恢复后刷新统一走 `reload()`（已 attach）或 `attachStoreAndReload()`（未 attach 且 DB 已确认就绪）；回写本机关用 `setEnabled(false)`。

#### 3.2 启动顺序：统一 `_afterDbReady(AppInfo info)`（76a）

- 移除 `main.dart:96` 无条件 `UpdateFlow.instance.start()`。**绝不在 `main()` 中或 DB 打开前 `ensureLoaded()`/读 `network_enabled`。**
- `RstarApp` 内新增单一私有 helper `Future<void> _afterDbReady(AppInfo info)`，顺序固定：
  1. `if (!mounted) return;`
  2. 先按 `info` 更新用于分支判断的 `_pendingMigration` 等字段（**不发布就绪、不切主界面**）；
  3. **仅当 `!info.pendingMigration`**：先 `await NetworkGate.instance.attachStoreAndReload()`（内部吞读异常；失败仍正常进应用、effective 关）→ `UpdateFlow.instance.start()`（幂等；每个发起点仍先 guard）→ **attach/start 完成后**再更新其余状态（`_gateChecked`/`_gateError`/`_dbDir`/`_pendingCurrency` 等）并 `setState` 发布就绪。这样主界面/`AppShell._startupTasks` 挂载时 gate 已结束 `_loading`，`_showStartupNotices`（由 `AppShell._startupTasks` 在挂载后调用，`app_shell.dart:287,298-332`）内 76c 的 `showFxConsentIfNeeded`（308-328）不会被 `_loading` 跳过；**`_afterDbReady` 不预写启动通知/FX 同意检查**。
  4. 若 `info.pendingMigration == true`：**不 attach、不读 config、不启动更新调度、不触发 FX 同意**，只更新状态并发布迁移闸门，待迁移确认成功后再走同一 helper。
- 四个入口统一走 `_afterDbReady`，不复制逻辑：
  - `_checkMigrationGate`（`main.dart:160-225`）：`ensureDb()` 成功（无论 pending 与否）调用 `_afterDbReady(info)`；`catch` 现有 rescue/future/other 分类保持；`_retryStartupGate`（250-259）只重置状态并 `await _checkMigrationGate()`。
  - `_onRescueCompleted`（`main.dart:227-248`）：`syncCurrencySession` + `ensureDb()` reopen + 照片路径缓存后调用 `_afterDbReady(reopened)`；若 `reopened.pendingMigration == true`，helper 不 attach/不读/不 start/不 FX 同意，等 `_onMigrationConfirmed` 成功后再走 helper；为 false 时先 attach 完成再发布就绪/start/consent；`catch` 仍走 `_retryStartupGate`。
  - `_onMigrationConfirmed`（`main.dart:261-293`）：迁移确认并 `ensureDb()` 成功后调用同一 `_afterDbReady(info)`，由 helper attach→reload→start 后再 `setState` 发布就绪。
- **救援/迁移不做 Q1-C**：`_checkMigrationGate`/`_onRescueCompleted`/`_onMigrationConfirmed` 只做 `attachStoreAndReload()`/`reload()`，不读恢复前旧库、不写回、不显示 Q1-C 恢复提示（四键）；救援 attach 若读到开，直接按开生效并静默。
- 启动竞态消除：加载完成前不启动更新调度；`getConfig(key: 'network_enabled')` 抛异常时 `_afterDbReady` 仍完成界面切换，effective 关（`_loading=false, _loaded=false`），后续 `guard()` 重试读取成功后恢复。`config=0` 冷启动时更新/FX/节假日/照片/云上传/订阅零请求，不写 `alipan_last_attempt_ms/last_error`、`photo_sync_pending/last_error/last_ms`、`update_state.lastAttemptMs/lastCheckMs`、FX 同步记录、订阅锚点；不弹 FX 同意；不清既有 `pendingPrompt`（内存与磁盘均不变）；`_refreshAutoCheck` 不展示旧 `pendingPromptVersion` 且不清磁盘值。
- `AppShell._refreshAll`（`app_shell.dart:452-461`）可调用 `reload()` 作补充，但不是唯一挂点；gate notify 只刷 UI，不触发网络动作。

### 4. `NetworkGate` 完整 API 契约（76a，纯 Dart，不联网）

新增 `app/lib/src/network_gate.dart`：`NetworkGate extends ChangeNotifier`，单例 `NetworkGate.instance`，可注入 config reader 与测试用 `bool? _override`。

**字段**：`_storeReady`、`_loaded`、`_loadFailed`、`_loading`、`_inFlight`（`Future<void>?`）、写世代、`state`（`enabled`/`disabled`）。

**同步 getter 与公式（写死）**：

```dart
bool get enabled =>
    _override != null
        ? _override!
        : (_storeReady && !_loading && _loaded && !_loadFailed && state == NetworkGateState.enabled);

bool get isLoadedForRestore => _storeReady && _loaded && !_loadFailed && !_loading;
bool get wasLoadedOff => isLoadedForRestore && state == NetworkGateState.disabled;
```

- **override 优先**；`_override==true` 时即便未 attach 也 `enabled==true`、`guard()` 直接返回不读 config；`_override==false` 覆盖已加载开（getter=false、guard 抛异常）。访问器 `isLoadedForRestore`/`wasLoadedOff` **不受 test override 影响**。
- 未加载/加载中/失败无 override 时绝不返回 true。

**`Future<void> attachStoreAndReload()`**：仅由已确认 `ensureDb()` 成功且 `!pendingMigration` 的路径调用。置 `_storeReady=true`；开始置 `_loading=true` 并 notify；串行读取 `network_enabled`（与 `reload()` 共享 `_inFlight`，并发只读一次）；成功置 `_loaded=true,_loadFailed=false,state=读值,_loading=false` + notify；失败在内部 catch，置 `_loaded=false,_loadFailed=true,state=disabled,_loading=false` + notify，**不向 `_checkMigrationGate` 抛出**（读失败仍正常进入应用，不落启动救援页）。

**`Future<void> reload()`**：**未 attach（`_storeReady==false`）直接 return，不抛、不调用 `getConfig`**。已 attach 才重读 config：已有 `_inFlight` 则复用；否则置 `_loading=true` 并 notify；读成功置 `_loaded=true,_loadFailed=false,state=读值,_loading=false`（若期间 `setEnabled` 已成功写回，则以写值为准并丢弃旧读结果）+ notify；读失败保留 `_storeReady=true`（供后续 `guard()` 重试），`_loaded=false,_loadFailed=true,state=disabled,_loading=false` + notify；不抛。加载期间 `enabled` 因 `!_loading` 恒为 false。

**`Future<void> guard()`**（失败抛 `NetworkDisabledException`，优先级固定）：
1. `_override == false` → 抛 `NetworkDisabledException`；`_override == true` → 直接返回（**未 attach 也不读 config、不抛**）。
2. `!_storeReady` → 不读 config、不发请求、**不重试 `reload()`**，直接抛 `NetworkDisabledException`。
3. `_loading` → await 当前 `_inFlight`，完成后按结果返回或抛。
4. 已 ready 但 `!_loaded`（含上次 `_loadFailed`）→ 调一次 `reload()` 重试并 await（与并发共享 `_inFlight`；**仅重试一次**，重试后仍失败/关闭即抛，不循环）。
5. 已加载且 `state==enabled` → 返回；已加载且关（或重试后仍非开）→ 抛 `NetworkDisabledException`。

**`Future<void> setEnabled(bool v)`**：**要求 `_storeReady==true`，否则抛 `StateError` 且不写 config**；写 `setConfig(key: 'network_enabled', value: v ? '1' : '0')`；**写成功才**同步置 `_loaded=true,_loadFailed=false,_loading=false,state=(v?enabled:disabled)` 并 notify，同时递增写世代使在途 `_inFlight` 旧读结果作废（旧读完成检测到世代已变则丢弃结果，不覆盖/不清写值）；失败保持原状态并把错误抛给页面显示（不假装切换成功）。

**测试缝**：`void overrideForTest({bool enabled = true})`、`void resetForTest()`（清 `_override`、`state`、`_storeReady/_loaded/_loadFailed/_loading/_inFlight`、写世代与 `_loading`）；生产代码禁止使用 override。配套 `test/support/network_gate_test_support.dart` 提供 `useNetworkGateForTest({bool enabled = true})`（内部 override + `addTearDown(resetForTest)`），所有触达 gate 的既有测试 `setUp` 注入开，关闭用例用 `overrideForTest(enabled:false)` 或 fake reader；DB/启动顺序测试不 override。

**状态与 `guard()` 语义表（写死）**：

| 状态 | `enabled`（无 override） | `isLoadedForRestore` | `guard()` 行为 |
|---|---|---|---|
| 未 attach（`_storeReady=false`） | false | false | 不读 config、不重试，抛 `NetworkDisabledException`（override true 例外直接返回） |
| attach 后加载中（`_loading=true`） | false | false | await 当前 `_inFlight`，完成后按结果返回或抛 |
| 已加载开 | true | true | 返回 |
| 已加载关 | false | true | 抛 `NetworkDisabledException` |
| 读失败（`_loaded=false,_loadFailed=true`） | false | false | 调一次 `reload()` 重试（**仅重试一次**），成功按真实值返回/抛，失败即抛 |
| `_override==true` | true | 按内部状态（override 不影响访问器） | 直接返回，不读 config |
| `_override==false` | false | 按内部状态 | 直接抛 `NetworkDisabledException` |

### 5. Q1-C 恢复三段顺序与全部接入路径（76d；helper 新文件 `app/lib/src/cloud/restore_network_preference.dart`）

**三段顺序（写死，页面级恢复统一）**：

1. **提交前捕获本机意图**（进入 `runRecoveryExclusive` 前或 action 第一步，早于 `commitRstarRestore`/`restoreBackup`/`_photoRestore.commit`）：
   `NetworkGate.instance.isLoadedForRestore ? (NetworkGate.instance.wasLoadedOff ? off : on) : getConfig(key: 'network_enabled')`
   - 仅当 gate 未加载时才读恢复前旧库；读异常记 `unreadable`，不抛；旧库读值规则同 gate（trim+lower 后 `0`/`false`=off，`1`/`true`/缺失/未知=on）。
   - 由 `captureRestoreNetworkIntent()` 实现。
2. **提交 + `ensureDb()`**：执行对应恢复 commit 与 `ensureDb()`（`.db` 另有 `syncCurrencySession`）。
3. **单次 reload + 比较/回写/提示**：由共享 helper `Future<String?> finishRestoreNetworkPreference(intent)` 在 action 内 `ensureDb()` 后只执行一次刷新——已 attach 调 `reload()`，未 attach 调 `attachStoreAndReload()`（页面恢复路径此时 DB 已确认就绪）；返回可空 notice key 供页面展示 SnackBar：
   - ① 为 `off` 且恢复后 `enabled == true`（含备份缺 key 默认开）→ 调 `NetworkGate.instance.setEnabled(false)`（写 `setConfig(key: 'network_enabled', value: '0')` + 同步 state + notify）并返回 `restoreKeptNetworkOffNotice`；
   - ① 为 `off`、恢复后开，且上述回写 `'0'` 失败（`setEnabled(false)` 抛错）→ **第四个结果**：恢复已完成、不抛错给页面误报恢复失败；调用 `NetworkGate.instance.failClosedForRestoreWriteFailure()` 让当前进程内存保持 fail-closed（`enabled == false`，后续 `reload()`/`attachStoreAndReload()` 也不能把有效状态翻回开），返回 `restoreNetworkSaveFailedNotice`；该保护持续到用户显式调用 `setEnabled(...)` 成功保存一次（清除标记并按写入值生效），或进程重启后按磁盘值重新加载；
   - ① 为 `unreadable` 且恢复后读取**成功** → 不写回，返回 `restoreAdoptedNetworkSettingNotice`（**仅此精确分支使用该键**）；
   - 本机开 + 备份关 → 保守跟随备份关（不主动打开、无提示，返回 `null`）；本机关 + 备份关 → 保持关、无提示；
   - ③ **恢复后读取失败** → gate fail-closed 保持关（`NetworkGate.enabled == false`）、零请求、不写 `network_enabled`，返回 `restoreNetworkReadFailedNotice`（不与 `restoreAdoptedNetworkSettingNotice` 共用文案）。

**接入路径清单**：

| 路径 | 位置 | 要求 |
|---|---|---|
| 统一恢复协调器 | `app/lib/src/cloud/recovery_coordinator.dart:64-75` `runRecoveryExclusive` | 只负责串行与暂停照片同步，**不自己 reload**；每路径只经 helper 刷新一次，禁止双 reload |
| 本地 `.rstar` 恢复 | `app/lib/src/pages/backup_page.dart:815-831` `_commitRstarFromPath` | 进入 `runRecoveryExclusive` 前捕获（早于 `commitRstarRestore`）→ `commitRstarRestore` + `ensureDb()` → helper 单次 reload/attach → 非空 notice 在恢复成功后展示 SnackBar 再刷新；不依赖 `BackupPage._refreshAll`（450-454）或 pop 后 AppShell `_push`（441-445） |
| 本地/云端 `.db` 恢复 | `backup_page.dart:903-912` `_commitDbFromPath` | 进入 `runRecoveryExclusive` 前捕获（早于 `restoreBackup`）→ `restoreBackup` + `syncCurrencySession` + `ensureDb()` → 同一 helper；非空 notice 显示 SnackBar；该函数被本地 `.db` 与云端 `.db` 恢复共用 |
| 云盘恢复/配对恢复 | `app/lib/src/pages/cloud_page.dart:640-644` `_afterRestore`、`:753-756` 配对 commit 后 | 进入 `runRecoveryExclusive` 前（`_photoRestore.commit` 前）捕获 → `_photoRestore.commit` + `_afterRestore` 内 `ensureDb()` → `_afterRestore` 在 `ensureDb()` 后调用 helper 一次，**收到非空 notice key 显示 SnackBar**，再照片缓存/`_reload()`；`_restorePaired` 用默认 `_afterRestore` 时不重复调用，若传入自定义 `widget.afterRestore` 则在其返回后（DB 已就绪）调用 helper 一次并**同样展示非空 notice SnackBar**；UI 监听即时刷新 banner/按钮 |
| 启动/迁移闸门与救援 | `main.dart:160-225,227-248,261-293` | **不做 Q1-C**：只走 `_afterDbReady` 的 attach/reload；不捕获旧库、不写回、不显示恢复提示（四键） |

**测试要点（76d）**：`.rstar`、本地 `.db`、云端 `.db`、配对恢复、启动救援、迁移确认六类路径分别用 `network_enabled=0/1` 的合成备份/库验证；Q1-C 三组合（本机关+备份开 / 本机关+备份无 key / 本机开+备份关）外加恢复前旧库读不到兜底，均用 mock config 记录调用顺序，断言「① 捕获在 commit 前」（未加载时旧库 `getConfig(key: 'network_enabled')` 早于 `commitRstarRestore`/`restoreBackup`/`_photoRestore.commit`）且「③ 只 reload 一次」（commit 后 config 读取次数为 1、无第二次 reload）；恢复后读取失败分支断言 `NetworkGate.enabled == false`、不写 `network_enabled`、helper 返回并显示 `restoreNetworkReadFailedNotice`；回写 `'0'` 失败分支断言不误报恢复失败、helper 返回并显示 `restoreNetworkSaveFailedNotice`、当前进程保持关闭且后续 `reload()` 不翻回开，显式 `setEnabled` 成功保存后才恢复一致；`restoreAdoptedNetworkSettingNotice` 只在「恢复前旧库读不到 + 恢复后读取成功」精确分支出现；云盘 `_afterRestore`/自定义 `widget.afterRestore`/`_restorePaired` 三处均断言非空 notice SnackBar；救援/迁移不出现 Q1-C 读写与提示。

### 6. 更新与订阅的执行中翻转守卫

**更新（76a，`app/lib/src/update/update_flow.dart`、`update_checker.dart`）**：

- `UpdateFlow.maybeAutoCheck`（**`Future<void>`**）：入口先查 gate/`guard()`，关闭时**直接 `return`**——不调 `check`、不动 `pendingPrompt`/`result`、不抛未处理异常、不把 `UpdateUnknown` 当返回值；定时器到点回调先 `unawaited(maybeAutoCheck())` 再 `_scheduleNextCheckpoint()`，`_scheduleNextCheckpoint`（217-231）是**同步 void，不在入口加 guard/await**（否则关闭时跳过排程，重开后到点不会触发）；guard 放在真正发起点（`maybeAutoCheck`、`UpdateFlow.check`、`UpdateChecker.check` 与 `_runCheck` 顶部）。
- `UpdateFlow.check`（`Future<UpdateResult?>`）：在 `update_flow.dart:129` 任何手动 `pendingPrompt` 清理**之前**先 `guard()`；关闭直接返回 `UpdateUnknown(networkDisabled)`，不清内存 `pendingPrompt`、不改 `result`（135）、不清盘；检查前先保存 `pendingPrompt` 快照，执行中翻转/手动已预清内存时用快照恢复；**不把 `networkDisabled` 写入 `result`**；捕获 `UpdateChecker.check` 顶部 guard 抛出的 `NetworkDisabledException` 转为返回 `UpdateUnknown(networkDisabled)`。
- `UpdateChecker.check` / `_runCheck`（`update_checker.dart:463-481`、`512+`）：在 513 读取 state 与 517-520 手动清盘 `pendingPromptVersion` **之前** guard；`_runCheck` 的 **`try` 必须包住 `await _store.load()`（513）、清盘 `await _store.save()`（517-520）与 `_markFailure`（806-807）**，并在清盘前保存磁盘 `pendingPromptVersion` 快照；内**每次 await 之后**（`_store.load()`、`_safeLocalVersion()`、`_probeTag()`、`_fetchRelease()` 等）以及任何 `_markFailure`/`_markSuccess` 写盘前、返回 `UpToDate`/`UpdateAvailable` 前再 `await guard()`（可把 guard 放 `_markFailure`/`_markSuccess` 内部并统一包裹返回值）；**fetch/transport 抛错路径先 `on NetworkDisabledException` 捕获**（优先于普通 catch），与执行中翻转一样恢复磁盘 `pendingPromptVersion` 快照（若此前被手动清盘），返回 `UpdateUnknown(UpdateUnknownReason.networkDisabled)`，不写 `_markFailure`（806-807）/不写 `lastAttemptMs/lastCheckMs`、不覆盖旧 `result`、不清盘。
- `_refreshAutoCheck`（183-191）：在 `config=0` 启动时只读本地 `update_state` 更新 `autoCheck`/停 timer，**不展示旧 `pendingPromptVersion`、也不清磁盘旧值**（`pendingPrompt.value` 保持空/原值，等后续自然检查成功或重开后的正常触发再决定）。
- 新增 `UpdateUnknownReason.networkDisabled` → `updateReasonText` 映射 `updateReasonNetworkDisabled`；`update_state.dart` 无 reason 持久化字段，不做旧原因迁移。

**订阅（76e，`auto_rules_fetch.dart`、`auto_subscription_gateway.dart`、`auto_subscription_models.dart`）**：

- `HttpSubscriptionFetcher.fetch`（`auto_rules_fetch.dart:68-87`）顶部 guard，关闭返回 `FetchedBytes(errorCode: 'network_disabled')`（不抛未捕获异常）；`fetchErrorCode`/`errorCodeOf` 原样透传；`fetchLinkPack`（527-536）转 `AutoSubException('network_disabled')`。
- `AutoSubscriptionUpdater.update`（`auto_subscription_gateway.dart:211-409`）：函数入口先 guard，并显式 `try/catch NetworkDisabledException → return SubscriptionUpdateResult.failed('network_disabled')`；**每次 await fetch 返回后、任何采用结果/返回 upToDate/任何锚点确认或写盘/`replacePack` 调用之前统一 `await NetworkGate.instance.guard()`**，失败走 `restorePreRequest() + failed('network_disabled')`；`replacePack` 调用前的失败回滚基线统一为 `rollbackWrapper ?? preRequestWrapper`，因此初始锚点提升后 `replacePack` 抛普通错误仍恢复 pre-request wrapper、旧包不变；**B2 例外（本地提交语义）**：`replacePack` 一旦成功即视为本地已提交成功，此后 `reload` 不再 guard、不因总开关翻转回滚 wrapper 或返回 `failed('network_disabled')`，`replacePack`/`reload` 期间翻关仍完成本地 reload 并返回 `updated`；保留 fetch 返回 `network_disabled` 的二次检查（`fetchErrorCode` 308-312）；关闭/翻转发生在 `replacePack` 之前时**不弹锚点确认、不写 wrapper、不改包、恢复 pre-request wrapper**；catch（284-288/301-311）不能吞成 `network_error`；覆盖链接来源、文件来源 anchor 不变、文件来源 anchor 变化、初始锚点提升后 `replacePack` 失败、`replacePack`/`reload` 中翻关、check upToDate 路径。
- `errorCodeOf`（`auto_subscription_models.dart:11-24`）扩展为先识别 `NetworkDisabledException`（取 code）、`AlipanException.code=='network_disabled'`、`AutoSubException`，再走字符串首段解析（双保险）；`subscriptionErrorText` 映射 `autoSubErrorNetworkDisabled`。

### 7. 唯一错误码/优先级、平台详细结果与格式归属

#### 7.1 稳定错误码与异常

- 统一错误码：**`network_disabled`**（唯一）。
- `NetworkDisabledException`：固定 `code = 'network_disabled'`；`toString()` **固定以 `network_disabled` 开头**（如 `network_disabled: 联网总开关已关闭`），`message` 用可读短句；不把原始码当用户文案、不泄露 URL/底层异常。
- `AlipanException('联网总开关已关闭', code: 'network_disabled')`（`alipan.dart:85-100` 支持 code）；**message 用可读短句，不写原始码**；`format.userError` 以 `e.code=='network_disabled'` 判定专用文案。
- 其他载体：订阅 `FetchedBytes(errorCode: 'network_disabled')` / `AutoSubException('network_disabled')`；FX `FxSyncStatus.masterDisabled` + `master_disabled`（不复用 `skippedDisabled`）；更新 `UpdateUnknownReason.networkDisabled`；平台 `PlatformActionResult.networkDisabled`。

#### 7.2 平台动作详细结果与 `openReleasePageResult`（76a）

- 保留旧签名 `PlatformChannel.openUrl`/`startAlipanAuth -> Future<bool>` 兼容既有测试（内部调用详细方法，总开关关时详细方法返回 `networkDisabled`，旧方法返回 `false`）；新增 `enum PlatformActionResult { ok, failed, networkDisabled }` 与 `Future<PlatformActionResult> openUrlResult(...)`、`startAlipanAuthResult(...)`；详细方法内先 guard/读 gate 再调原生，关时直接返回 `networkDisabled`、不调原生；旧调用方不得再用 bool 混淆「总开关关」与「无浏览器/失败」。
- **`UpdateFlow.openReleasePage([String url]) -> Future<bool>`** 保留兼容包装（`openReleasePageResult(url).then((r) => r == ok)`）；新增 `Future<PlatformActionResult> openReleasePageResult([String url = kReleasePageUrl])`，实现走 `PlatformChannel.openUrlResult`。76a 只在 `update_flow_test.dart`/`platform_channel_test.dart` 加详细结果单测；76c 再把 `update_prompt_host.dart:143-149`、`about_page.dart:170,189`（**`_openReleasePage`/`UpdateUrlOpener` 闭包统一走 `openReleasePageResult`，并替换 opener 注入以便测试**）等生产调用改为详细结果，按 `ok`/`failed`/`networkDisabled` 三分支：`ok` 正常；`networkDisabled` 显示专属 `externalLinkNetworkDisabled`（或按钮禁用+说明），**不走**“打开失败可复制链接”；`failed` 才走 `showUpdateOpenFailedDialog`。`auto_subscription_page.dart:358` 与 `auto_rules_fetch.dart:266-269` 的 `openHttpsSupportUri` 支持链接同样用详细结果（`auto_rules_fetch.dart` 与 76e 串行 76c→76e）；`update_dialogs.dart` 补 `networkDisabled` 专属原因态。
- `cloud_page.dart:364` 的 `startAlipanAuth` 归 **76d**：改用 `startAlipanAuthResult`，按 `ok`/`failed`/`networkDisabled` 处理（`networkDisabled` 显示 `alipanErrorNetworkDisabled`、不进入授权失败重试），并移除审计白名单对应调用点。
- 关于页“检查更新”关闭态（76c，UX S3 写死）：按钮**禁用**并就地显示 `updateReasonNetworkDisabled` + 「去联网控制」入口（`networkDisabledGo` 跳到联网控制页）；「自动检查更新」开关保持原值（绑定配置值）只禁用、不显示成已关、不写 `auto_check`；关于页/设置 `_aboutSubtitle` **先查 gate**，关闭直接返回 `updateReasonNetworkDisabled`、不显示旧 `UpdateFlow.result` 失败原因；页面监听 gate 即时切换。

#### 7.3 文案唯一优先级与 `format.dart` 串行路径

- `userError`（`format.dart:35-92`，**76a 先落地唯一优先级与基础格式**）：**先判 `AlipanException` 且 `code=='network_disabled'` → `alipanErrorNetworkDisabled`**；再判其他 `network_disabled`（`NetworkDisabledException`、`AutoSubException`、字符串首段 `network_disabled`、Bridge 错误码）→ 通用 `networkDisabledGeneric`；之后才走既有 `AlipanException` 其他分支与 `_networkHints`（319-339）。**任何 `network_disabled` 都不能落入“检查网络” `errNetwork`**；`_networkHints` 末尾加防误判兜底测试。优先级写进 `format.dart` 注释与测试。
- `fxErrorText`（`format.dart:273-301`）：新增 `master_disabled` → `fxErrorNetworkDisabled`；`skippedDisabled` 仍对应子开关关闭文案，两者不混用。**归属 76c**：**`format.dart` 是 76a→76c 串行共享路径**——76a 先落 `userError`/基础格式，76c 在其上串行补 `fxErrorText` 的 `master_disabled` 分支 + `fx_error_test.dart`（并补 `fxErrorText` 的 `master_disabled` 断言）。
- `subscriptionErrorText`（`auto_subscription_models.dart:27-54`）`network_disabled` → `autoSubErrorNetworkDisabled`，透传不被 `network_error` 覆盖。
- `updateReasonText` 的 `UpdateUnknownReason.networkDisabled` → `updateReasonNetworkDisabled`；`settings_page.dart` `_aboutSubtitle` 与关于页副标题先查 gate，关闭直接返回 `updateReasonNetworkDisabled`（或中性说明），开启时共用 `updateReasonText` 覆盖全部现有 `UpdateUnknownReason` 与新增 `networkDisabled`。
- 旧 `UpdateUnknown` 的 `result`/`pendingPrompt` 在总开关关闭时保留，不清空、不覆盖为失败；只有手动检查请求/关闭态提示显示 `updateReasonNetworkDisabled`。
- 文案表见规划 §2.4.3（中英同步，含 4 个核心专用错误键 `fxErrorNetworkDisabled`/`autoSubErrorNetworkDisabled`/`updateReasonNetworkDisabled`/`alipanErrorNetworkDisabled`，以及 `networkDisabledGeneric`、三个 banner、`externalLinkNetworkDisabled`、`networkDisabledGo`、`holidayNetworkDisabledReason`、`networkFeature*Subtitle`、恢复四键 `restoreKeptNetworkOffNotice`/`restoreAdoptedNetworkSettingNotice`/`restoreNetworkReadFailedNotice`/`restoreNetworkSaveFailedNotice` 等）；`l10n.dart` 为跨卡共享路径，需按卡序串行合入。

### 8. 备份语义、`configs` 只清 `alipan_` 前缀的事实与 Q1-C 隐私取向

- **基线事实**：`crates/rstar-storage/src/backup_package.rs` 写 `.rstar`/云备份包前构造干净 DB 副本，在 `:260` 只执行 `DELETE FROM configs WHERE substr(key, 1, 7) = 'alipan_'`（清云凭据 `alipan_` 前缀键），其余 `configs` 键（如 `month_start`、`theme_mode`、`fx_*`、`holiday_online_enabled`）随备份迁移；因此新增 `network_enabled` 也会随 `.rstar`/`.db` 备份携带并可在恢复后写回。
- **Q1-C 的隐私取向**：本机关闭联网是用户的明确隐私意愿。若恢复备份时直接采用备份值，会出现「本机关、备份开 → 恢复后重新联网（定时器/页面/FX/照片/订阅可能重新发起请求）」的 OFF→ON 静默反转。Q1-C 选择「恢复后保留本机关闭、其余采用备份并提示」：本机关且恢复后开（含备份缺 key 默认开）→ 强制回写 `network_enabled='0'` 并提示 `restoreKeptNetworkOffNotice`，若该回写失败则保持当前进程内存 fail-closed 并提示 `restoreNetworkSaveFailedNotice`（直到显式保存成功或重启）；本机开 + 备份关 → 保守跟随关、无提示；本机读不到 → 采用备份值（若恢复后读取成功）并提示 `restoreAdoptedNetworkSettingNotice`；恢复后读取失败 → fail-closed 保持关、不写 `network_enabled`、提示 `restoreNetworkReadFailedNotice`。
- **代价**：每个页面恢复热路径（`.rstar`/本地 `.db`/云端 `.db`/配对恢复，76d）都需要捕获前状态、单次 reload、比较回写与 SnackBar 提示及对应测试；启动救援/迁移（76a）不做 Q1-C，避免把迁移/救援误当应用内恢复（救援读开时静默按开生效）。不新增本机 support 文件、不改备份格式，也不新增 `refreshForRestore` API。
- **不做**：不把 `network_enabled` 移出备份（选 A/B 才需要）、不在启动救援/迁移热路径显示恢复提示、不把旧持久化原因字符串迁移（无字段）。

### 9. 外部链接与 WebView 边界、平台威胁边界、静态审计

- **Q2-A 都拦**：`PlatformChannel.openUrl`/`startAlipanAuth` 在调 MethodChannel 前 guard/读 gate 并返回详细结果 `networkDisabled`；关闭时 `openUrlResult`/`startAlipanAuthResult` 返回 `networkDisabled`、不调原生。覆盖更新提示宿主、关于页 `_openReleasePage`/`UpdateUrlOpener`（76c）、订阅支持链接 `openHttpsSupportUri`（76c）、`cloud_page.dart:364` 的阿里云盘授权（76d，`startAlipanAuthResult` 三分支）。
- **平台威胁边界（明示不承诺防住）**：`AlipanAuthActivity.kt:33-90` 为导出 Activity（`AndroidManifest.xml:48-59` 声明导出），外部应用可用显式 intent 携带 `EXTRA_URL`/`EXTRA_STATE` 直接拉起，绕过 Dart 侧 `NetworkGate` 在 WebView 中 `loadUrl(url)`（`:90`），仅受该 Activity 既有官方主机（`alipan.com`/`alipan.com.cn` 及子域）/一次性 state 约束。常规应用内入口（`cloud_page.dart:364` 及未来调用方）必须走 `startAlipanAuthResult` + gate；入站 deep-link 回调（`ACTION_VIEW` 本应用 scheme）是回调回本应用，不算主动外联。若要收紧原生入口（校验调用方/限制 `EXTRA_URL` 仅 deep-link 场景）另立 Android 原生卡，不在本 ADR 范围。
- **Q4 不硬杀**：已打开的 WebView、已发出的在途请求可能继续到结束（文案 `networkMasterNote` 如实说明），不做原生硬杀/中断；`INTERNET` 权限保持系统安装时授予，应用内逻辑门为准。
- **不做旧持久化 reason 迁移**：`update_state.dart` 只有 `lastCheckMs/lastAttemptMs/skippedVersion/pendingPromptVersion/autoCheck/etag/knownAvailable*`，无 reason 字段，因此不写也不迁移旧原因字符串。
- **静态审计测试 `app/test/network_gate_audit_test.dart`（76a 落地并纳入门禁，随后逐卡收紧，76f 全禁）**：扫描 `app/lib` 所有 `HttpClient(`、`PlatformChannel.openUrl`/`openUrl(`、`PlatformChannel.startAlipanAuth`/`startAlipanAuth(` 调用点及 Android `loadUrl(` 调用点；每个调用点须位于 `NetworkGate` 守卫之后，或命中显式白名单并带原因。

**76a 初始白名单（逐项原因；76b/76c/76d/76e 每卡迁移后删除对应业务项，76f 收敛为无业务调用点白名单）**：

| 白名单项 | 原因 | 收紧卡 |
|---|---|---|
| `app/lib/src/network_gate.dart`（基础设施定义） | gate 自身定义/公式，不发起 HTTP，不属于业务调用点 | 永久保留（基础设施） |
| `app/lib/src/platform/channel.dart` 的 guard 包装层（`openUrl`/`openUrlResult`、`startAlipanAuth`/`startAlipanAuthResult` 定义） | 平台 channel 的 guard 包装/旧 bool 兼容层本身 | 永久保留（基础设施） |
| `app/lib/src/update/update_checker.dart:105` 的 `HttpClient(` | 76a 负责更新传输层 guard 与执行中翻转，随 76a 迁移后移除 | 76a |
| `app/lib/src/update/update_flow.dart:174` 的 `PlatformChannel.openUrl`（兼容包装内部） | 76a 新增 `openReleasePageResult` 走 `openUrlResult`；旧兼容包装保留在 76a 内并受 guard 保护，后续调用方迁移归 76c | 76c（调用方迁完后仅基础设施保留） |
| `app/lib/src/fx/fx_transport.dart:72` 的 `HttpClient(` | FX 传输层守卫归 76c | 76c |
| `app/lib/src/holiday_service.dart:186,199` 的 `HttpClient(` | 节假日在线守卫归 76b | 76b |
| `app/lib/src/cloud/alipan.dart:1160,1224,1432,1484` 的 `HttpClient(` | 阿里云盘 transport 守卫与可读 message 归 76d | 76d |
| `app/lib/src/pages/auto/auto_rules_fetch.dart:69` 的 `HttpClient(` | 订阅 fetch 守卫归 76e | 76e |
| `app/lib/src/pages/auto/auto_rules_fetch.dart:268` 的 `PlatformChannel.openUrl`（`openHttpsSupportUri`） | 支持链接详细结果改造归 76c（与 76e 串行 76c→76e） | 76c |
| `app/lib/src/pages/cloud_page.dart:364` 的 `PlatformChannel.startAlipanAuth` | 阿里云盘授权启动改用 `startAlipanAuthResult` 归 76d | 76d |
| `app/android/app/src/main/kotlin/com/cxincx/rstar_flutter/AlipanAuthActivity.kt:33-90`（`view.loadUrl(url)`，`:90`） | 导出 Activity 显式 intent + `EXTRA_URL`/`EXTRA_STATE` 可绕过 Dart gate 的平台威胁边界；正常 `startAlipanAuth` 启动前由 Dart 守卫，入站 deep-link 不算外联；76d 迁移 `cloud_page.dart:364` 后仍保留为平台边界说明 | 76f 仅作说明（无业务调用点） |

- 76f 断言：白名单中**不得再有业务调用点**（仅保留基础设施定义/原生入站说明）；断言 `app/lib` 无 `package:http`/dio/WebView 新导入、`pubspec.yaml` 不新增直接网络依赖（`pubspec.lock` 中 transitive `http 1.6.0` 不是应用直接网络栈，不断言 lockfile 没有 http）。

### 10. 发布列车与实施卡序（76-0 先于全部代码卡）

- **76-0（本 ADR）先于 76a–76f 与 75a/75b**：仅改 `docs/adr/ADR-0091-network-gate-network-control.md` 与 `docs/adr/README.md` 索引；ADR 未被 owner 确认 Q1–Q4（及 Q75-1）前，76a–76f 与 #75 不得合入。实施卡按已拍板选项编排；若改选其他选项（Q1-A/B、Q2-B、Q3 立即补跑、Q4 硬杀、Q75-1 B/C）须另加文件/卡并先更新本 ADR。
- **发布列车约束**：76a–76f 与 #75/#82 同发布列车；**联网控制 UI 入口（76b）不得在 76c/76d/76e 服务/传输门控完成前单独发布**（否则存在漏网请求）；`#82`（应收应付）不改本 ADR 的公共边界，保持已关闭状态、不因本决策重开。
- **共享文件串行**：
  - `format.dart`：**76a→76c** 串行（76a 落 `userError` 唯一优先级与基础格式；76c 补 `fxErrorText` 的 `master_disabled` 分支 + `fx_error_test.dart`）；
  - `app_shell.dart`：76a→76c 串行（76a 启动 gate/`_refreshAll`；76c 启动通知/FX 同意门控）；
  - `l10n.dart`：跨卡共享路径，按卡片顺序串行合入；
  - `auto_rules_page.dart`：**76b→75b** 顺序（76b 先加 `initialTab`，75b 后改规则详情去重）；
  - `auto_rules_fetch.dart` 与 `auto_subscription_page.dart`：**76c→76e** 串行（76c 先改支持链接/关闭态，76e 后改 fetch/update 门控）；
  - `auto_diagnostics_page.dart` 归 **75a**（`focus: AutoDiagnosticsFocus.recent` 非懒滚动 + 受保护 reveal）；
  - `restore_network_preference.dart` 是 **76d** 新文件（Q1-C 共享 helper）。
  - 测试支持文件 `app/test/support/network_gate_test_support.dart` 与其他跨卡共享路径按卡片顺序串行合入。
- **卡片分工摘要**：
  - **76a**：`NetworkGate` 全 API/状态机、`_afterDbReady` 启动/救援/迁移、`format.dart` 基础格式、`NetworkDisabledException`/`AlipanException` 可读 message、`PlatformActionResult`/`openReleasePageResult`、更新执行中翻转、静态审计落地（初始白名单）、`app_shell.dart` 补充 reload。
  - **76b**：设置入口「联网控制」与页面、`auto_rules_page.dart` `initialTab`、节假日/日历/周期、`_aboutSubtitle` 先查 gate；**不得单独发布**。
  - **76c**：FX 全栈 `masterDisabled`/`master_disabled` + `format.dart` `fxErrorText`（串行）、启动/books FX 同意门控、`update_prompt_host`/`about_page`（含 `_openReleasePage`/`UpdateUrlOpener` 归 76c）与 `update_dialogs` 外链三分支、支持链接 `openHttpsSupportUri`（`auto_rules_fetch.dart` 串行先改）、关于页检查更新关闭态。
  - **76d**：阿里云盘/备份/照片/云恢复门控（含 `cloud_page.dart:364` `startAlipanAuthResult`）、Q1-C 三段顺序与 `restore_network_preference.dart`、云盘三处 SnackBar、in-flight `network_disabled` 无写入。
  - **76e**：订阅 fetch/update 四类执行中翻转（`auto_rules_fetch.dart`/`auto_subscription_page.dart` 在 76c 之后串行）、错误码透传、本地导入保持。
  - **76f**：集成测试（`network_gate_integration_test.dart`）、静态审计白名单收为全禁/仅基础设施、文档/CHANGELOG、全量 `bash scripts/gate.sh`。
  - **75a/75b**：Q75-1 A 的 75a（主页面删 50 行、单行「最近自动入账」入口、诊断页 `focus`/受保护 reveal、320×640 @2.0x 首屏预算/溢出回归）与 75b（规则详情去重+回主页面定位，`auto_rules_page.dart` 在 76b 之后）。

### 11. 影响面、风险、回退、不做项与未验证项

**影响面**：
- 新增/修改 Dart 文件与测试见 76a–76f 的 allowed_paths；共享文件按上文串行；`l10n.dart` 中英同步文案、`format.dart` 错误映射、启动顺序、恢复热路径、更新/订阅状态写入路径均受影响。
- 既有触达 gate 的测试需在 `setUp` 注入 `useNetworkGateForTest`（默认开）并在 `tearDown` reset，关闭用例单独 override/fake reader；清单见规划 §2.2.4（如 `migration_gate_test`、`wp09_startup_rescue_test`、`update_*`、`user_error_test`、`platform_channel_test`、`l10n_test`、`app_shell_test`、`fx_*`、`backup_*`、`cloud_*`、`auto_subscription_*` 等，实施时以 `flutter test` 失败清单复核并按归属卡说明）。
- 不改 DB schema、备份格式、CSV 列、bridge 签名/DTO、包名/JNI 符号、不新增 pub/Rust 依赖、不开 R8、不手改生成物（`api.dart`/`frb_generated.*`/`jniLibs` 无需变更）。

**风险与缓解**：
- 启动顺序错误会导致首次 FX 同意被 `_loading` 跳过或 DB 未开读配置失败 → 固定 `_afterDbReady` 先 attach 再 setState，pending 分支不 attach/不读/不 start/不提示；覆盖冷启动默认开、`config=0`、读失败重试、救援 pending true/false 测试。
- 读取失败 fail-closed 若被误缓存为已加载会永久断网 → `_loadFailed` 不置 `_loaded`，`guard()` 仅重试一次；普通 `setEnabled` 写失败保持状态并抛给页面，恢复后回写 `'0'` 失败则走 `failClosedForRestoreWriteFailure()` 保持内存 fail-closed 并提示 `restoreNetworkSaveFailedNotice`；在途旧读用写世代作废，防止覆盖 `setEnabled` 写值。
- 恢复时双重 reload 或捕获晚于 commit 会把本机关闭意愿误判 → 三段顺序写死、`runRecoveryExclusive` 不 reload、mock config 断言调用顺序与单次读取；恢复后读取失败保持关且不写配置。
- 更新/订阅执行中翻转若未覆盖 `_store.load()`/清盘/`_markFailure`/fetch 抛错路径，会写盘或弹确认 → 快照恢复、`on NetworkDisabledException` 优先捕获、每次 await 后 guard、`restorePreRequest()`。
- 静态审计白名单若未逐卡收紧会留下漏网调用点 → 76a 初始白名单带原因、每卡移除对应项、76f 断言无业务调用点。
- 平台威胁边界（导出 Activity 显式 intent）无法由 Dart gate 覆盖 → 文案/审计如实说明，不承诺防住恶意应用显式拉起；如需收紧另立原生卡。

**回退**：
- 76-0 仅文档（本 ADR 与索引），回退即撤销该两处文档变更，不影响代码/数据。
- 代码卡各自可回退：`NetworkGate` 为纯 Dart 新增文件；老库无 `network_enabled` 键时默认开，回退代码后不读该键、不改变既有行为；恢复时写入的 `'0'` 仅是一个普通 `configs` 键，回退后不影响旧版读取；不涉及迁移/数据格式变更。
- 若 Q1-C 恢复路径需回退，可移除 helper 调用与四键提示，但不得回退为静默覆盖本机关闭（否则需重新经 owner 更新本 ADR）。

**不做项**：不硬杀在途 WebView/请求（Q4）；不立即补跑（Q3）；不新增功能级子总开关；不做旧持久化 reason 迁移；不改备份格式/schema/CSV/bridge；不新增依赖；不开启 R8；不在启动救援/迁移做 Q1-C；不做 `network_permission_page.dart`（已改名 `network_control_page.dart`）；不走不存在的 `/about` 命名路由（关于页用 `MaterialPageRoute(AboutPage)`）；不使用 `refreshForRestore`。

**未验证项（明确结论边界）**：
- 本卡（76-0）只写 ADR 与索引，未修改任何代码/测试，未运行构建、门禁或设备；**没有真实库、真实备份或真机验收结论**，也未用真机验证 release APK 的联网控制页、恢复 SnackBar、启动顺序与 `adb shell sqlite3` 对账。
- 文中行号/文件路径来自规划基线 `4e3a0572cec673b178b0e1aaa8ef0abf69cae47d` 的核对；实施期若基线变化需按代码复核并在对应卡测试中锁定行为（测试只使用合成数据与 fake/override，不使用真实账单/令牌/个人路径）。
- 真机 release 装机、320×640 @2.0x 中英联网控制页溢出与 `bash scripts/gate.sh` 全量结果留给 76b/76f 及后续验收卡；本 ADR 的 C 级公共边界与产品语义待 owner/评审确认后生效。

## 备选与否决理由

- **Q1 选 A（直接随备份恢复覆盖）**：实现最简单，但会造成本机关闭联网的隐私意愿被备份静默反转为开（OFF→ON），与本功能「统一关闭联网」的目的冲突，否决。
- **Q1 选 B（设备本地 support 文件不进备份）**：可跨恢复保持本机关闭且不改备份，但需新增本地读写/损坏/默认开/换机语义与测试，且旧备份不携带设置；owner 选 C，保留随备份迁移同时保护本机关闭并给提示。
- **Q2 选 B（仅拦非显式用户动作，放行系统浏览器外链）**：会让“之后不再发起新的网络请求”文案不成立，且需逐调用点证明用户动作；`startAlipanAuth` 在应用内 WebView 加载远程授权页仍须拦。owner 选 A 都拦。
- **Q3 立即补跑**：需要额外 catch-up 协调、限流与测试；owner 选不立即补跑，按自然触发，定时器守卫放在到点回调而非 `_scheduleNextCheckpoint` 入口。
- **Q4 硬杀在途 WebView/请求**：需 Android 原生改动/编译/release 装机验证，且可能打断 OAuth 回调；owner 选不做，文案如实说明已发出请求/已打开授权页可能继续到结束。
- **Q75-1 选 B/C**：B（折叠 3–5 条可编辑）增加页面高度、挤压首屏预算并与诊断页重复；C（保留 50 行）未解决 owner「没必要出现」；owner 选 A（删 50 行 + 单行「最近自动入账」入口 + 诊断页受保护 reveal）。
- **把 `reload()` 与 `guard()` 在未 attach 时抛异常或静默通过**：前者会把启动/迁移路径变成错误路径，后者会在 DB 未开时误放行；改为 `reload()` 未 attach 直接返回不抛、`guard()` 不重试不读 config 并抛 `NetworkDisabledException`（override true 除外）。
- **缓存读取失败为已加载关**：会让后续无法重试恢复真实值；改为 `_loaded`/`_loadFailed` 分离，失败不缓存已加载并在 `guard()` 中仅重试一次。
- **在 `_scheduleNextCheckpoint` 入口加 guard**：关闭时会跳过排程，重开后到点不会触发；改为同步 void 照常排程、守卫放在 `maybeAutoCheck` 等真正发起点。
