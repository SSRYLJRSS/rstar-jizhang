# ADR-0085：联网汇率默认开启与首次隐私同意

- 状态：**已接受**（owner 2026-12-17 拍板「默认开启、首次启动先同意」；2026-12-19 再次确认 Q1 首次启动即弹、排在现有启动提示之后，升级老用户以前手动关掉的保持关、没碰过弹一次同意，拒绝后记住决定不再弹并由设置页手动开启，开关同意后才显示为开；正式修订 [ADR-0077](ADR-0077-multi-currency-ledger.md) §10.4）
- 相关：ADR-0077（多币种汇率、隐私同意与离线，本 ADR 修订其 §10.4 默认开关语义）、ADR-0083（单币种账本显示，不改变联网汇率入口）
- 范围：`fx_enabled` 读取语义、首次启动同意与拒绝/手动开启流程、共享同意弹窗、文档与双语同意文案；不改 schema、迁移、备份格式、CSV、JNI、包名、bridge 签名或 DTO 字段，不新增依赖与后台网络入口。
- 约束：金额 `i64` 分、时间 `i64` UTC 毫秒；未同意时零联网；不覆盖用户已保存的自托管 URL/源顺序；文案集中 `l10n.dart`，测试只用合成数据与假桥接。

## 背景

1. 既有实现中 `fx_enabled` 默认关闭，新装与升级用户都需要自行进入 设置 → 账本管理 手动打开联网汇率并同意隐私说明。owner 决定改为默认开启，但不能静默联网：未同意前仍须零请求，首次启动先展示一次隐私同意。
2. 直接把 `fx_enabled` 的缺省从关闭改成开启会让首次进入账本管理页在同意前自动同步。读取语义需要同时满足「未同意＝关」「同意后默认开」「用户显式关闭后保持关」「拒绝后不再弹」四种状态，且不能破坏现有 `fx_set_settings(enabled=true)` 的同意门。
3. `getConfig` 缺键返回空串而非 null，现有配置值可能出现缺失、空串、显式 `"0"`/`"false"` 或损坏值；判定与读取必须按明确真值表处理，损坏值保守处理。
4. 既有设置页同意弹窗可被系统返回键与点击遮罩关闭；首次启动弹窗还须与版本/单币种升级提示串行，避免叠弹并保证「必须做出明确决定」。旧版本发布均早于 `fx_*` 键引入，真实升级用户都落在「无记录」档，按推荐口径弹一次。

## 决策

### 1. `fx_get_settings` 的 `enabled` 为复合值（Rust）

- `fx_get_settings_on` 返回的 `enabled = consent_version == 1 && fx_enabled 不是显式关闭`。显式关闭仅指配置值为 `"0"` 或忽略大小写等于 `"false"`；缺 `fx_enabled` 键、空串或损坏值（如 `"maybe"`/`"off"`）不视为显式关闭，已同意时派生为开启。
- `consent_version` 仅 `1` 视为已同意；缺失、`0`、非法整数或损坏值均不算同意，此时 `enabled=false` 且 Dart 各联网入口零请求。
- `fx_accept_consent_on` 继续只校验并写入 `fx_consent_version="1"`，不写 `fx_enabled`、不动 URL/源顺序；`fx_set_settings_on` 继续强制 `enabled=true` 需 `consent_version==1`，并显式写 `fx_enabled` 为 `"1"`/`"0"`。关闭后再次开启必须由调用方写回 `"1"`。
- 不新增、不改名任何 DTO 字段、bridge 签名、配置键或 schema；`FxSettingsDto.enabled` 的语义由「原始标志」变为「已同意且未显式关闭」。

### 2. 首次启动同意与设置页手动开启（Dart）

- 判定函数 `shouldShowFxConsent(consentVersion, fxEnabled)` 使用非空 `String`（对应 `getConfig` 缺键返回 `''`）：`consentVersion.trim() == '1'` 为已同意；`fxEnabled.trim()` 为 `'0'` 或忽略大小写 `'false'` 为显式关闭；仅「未同意且未显式关闭」需要弹窗。新装 `''/''` 必弹；老用户曾显式 `fx_enabled=0` 不弹；`consent_version=1` 不弹（含 `fx_enabled` 损坏值）；`consent_version` 损坏且未显式关闭时保守弹窗且仍零联网。`readConfig` 失败时不弹、不写状态，Rust 复合门保持零联网，设置页手动开启路径仍可用。
- 启动首次同意（`acceptOnly=true`）作为独立步骤排在 `showStartupUpgradeNotices` 之后串行 `await`，不改该函数签名。同意只调用 `fx_accept_consent(1)`，不调用 `fx_set_settings`，不触碰 URL/源顺序，由 Rust 复合语义自动派生开启。拒绝调用 `fx_set_settings(enabled=false)`，回传从当前设置读取的 `self_host_url/source_order`（不传空覆盖），持久化 `fx_enabled="0"` 后不再弹窗。
- 设置页手动开启（`acceptOnly=false`）保留既有行为：同意后先 `fx_accept_consent(1)`，再 `fx_set_settings(enabled=true, 当前 self_host_url, 当前 source_order)` 写回 `"1"`；否则残留的 `fx_enabled="0"` 会让复合门保持关闭，用户无法在设置页重新打开。
- 同意后不发请求；所有既有联网入口继续只由 `FxSettingsDto.enabled` 门控，不新增后台任务或联网入口。

### 3. 共享同意弹窗与文案

- 启动与设置页共用 `showFxConsentDialog`（同一 `AlertDialog` + 两按钮，保留 `fx.consentAgree`/`fx.consentDecline` key），外层 `PopScope(canPop:false)` 且 `barrierDismissible:false`，系统返回键、手势与点击遮罩均不可关闭，必须点「同意并开启」或「取消」。
- 同意说明沿用现有中英文案键，补充「之后可随时在 设置 → 账本管理 里关闭或重新开启」；不新增视觉风格、页面或文案体系。

## 影响（迁移、兼容、测试）

- **兼容**：配置键与存储格式不变；旧库无 `fx_*` 键时 `consent_version=0`、`enabled=false`；备份/恢复随 `configs` 原样处理且受复合门判读。旧客户端（如存在）读取同一 `fx_enabled` 键仍按原标志工作。
- **默认开启范围**：新装与真实升级用户首次启动同意后 `fx_enabled` 可无键而 `enabled=true`；曾手动关闭（`fx_enabled="0"`/`"false"`）的用户保持关闭且不弹窗；拒绝后写入 `"0"`，重启不再弹。
- **隐私**：同意前零 HTTP；开启后仅发送所选币种代码到 Frankfurter/欧洲央行；`README.md` 与同意文案注明该限定。
- **原生产物**：Rust 实现变化需按维护手册重生成 FRB 绑定并重编双 ABI，刷新 `jniLibs` 与 `scripts/native-artifacts.lock`；预期 FRB 结构无变化。
- **测试**：Rust 覆盖全新库未同意关闭、同意后缺键派生开启、显式关闭后同意仍关闭、`consent=1` 配合 `fx_enabled` 真值/损坏值与 `consent_required`；Dart/Widget 覆盖判定真值表、启动同意/拒绝与保留 URL/顺序、重启不弹、拒绝后设置页手动开启写回 `"1"`、返回键与遮罩不可关闭、三提示串行一次一个弹窗、同意动作零请求与 `fx_service` 派生开启后自动同步。
- **不做**：不改版本号、不改 `local.properties`、不开启 R8、不把同意扩展为系统权限流程（INTERNET 权限安装时授予，应用内逻辑门为准）。
