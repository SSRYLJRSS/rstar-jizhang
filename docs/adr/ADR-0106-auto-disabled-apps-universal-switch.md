# ADR-0106：全应用独立自动记账总开关——`auto_disabled_apps` 归一化、集合清理与三通道门禁

> 真子集注记（[ADR-0108](ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md)）：v2 规则包的 P1 包名护栏只约束可运行规则中的 `packageNames`，范围窄于本文的用户禁用集合契约；它不改变本文 API、归一化、256 上限或三通道门禁。
- 状态：已批准 / 生效（owner 2026-12-27 批准公共边界）
- 日期：2026-12-27（基线 `main` @ `626d36be`）
- 相关：ADR-0082（规则目录/订阅/动态白名单，§3.1 `set_auto_settings_on`/`set_auto_app_enabled_on`/`AutoConfig::app_disabled` 5 项过滤与禁用约定部分被本 ADR 取代）、ADR-0084（v1 规则包冻结与版本绑定）、ADR-0059（通知监听）、ADR-0065（JNI 自动记账结果码）、ADR-0079（截图 OCR）、ADR-0091（联网总开关）、ADR-0099（版本化规则联网同意）、ADR-0100（规则来源优先覆盖层）、ADR-0101（无内置规则与无规则文案）、ADR-0102（规则包 v2 与一次性种子）、ADR-0037（v5.2 UI 视觉与触达）。
- 依据：owner 2026-12-27 决策 Q1=A（优先来源 + 自动回退）、Q2=C（所有检测到的已安装 App 独立总开关）、Q4=B（保留底部 `NavigationBar`），以及事项 110 自动记账规则管理前端重构规划与实施契约。
- 范围：只扩展自动记账应用禁用集 `configs.auto_disabled_apps` 的读写、运行时门禁、两个薄 Bridge API、Dart 扩展网关与 FRB/双 ABI 刷新；不改 DB schema、不改包名/JNI 符号/CSV 列/备份格式、不新增权限、不开启 R8、不建 tag/Release。应用/订阅页面信息架构由同一事项的 Flutter 批次（Batch 2 → Batch 3 严格串行）实施，本 ADR 只冻结公共边界。

## 背景

1. 当前 `configs.auto_disabled_apps` 以逗号分隔保存，读取只做 `split/trim/过滤空`（`crates/rstar-bridge/src/auto.rs:255-286`）；`AutoConfig::app_disabled` 只查 `auto::app_key_for_pkg` 给出的 5 个活跃 key（`auto.rs:202-214,246-249`），`AUTO_APPS` 也是 5 项（`auto.rs:190-199`）。
2. `set_auto_settings_on` 与 `set_auto_app_enabled_on` 硬编码 5 项白名单：非 5 项 key 被静默丢弃，未知 key 在单键 API 返回 `StorageError::Invalid`（`crates/rstar-bridge/src/api_impl/auto.rs:125-185,211-225`）。`AutoBookkeepingPage` 保存其他设置时原样回传 `disabledApps`（`app/lib/src/pages/auto_bookkeeping_page.dart:318,340,358,405,443`），因此仅保存无关设置也可能洗掉非 5 项禁用键。
3. 规则事实表已有 10 个 canonical App 及精确包/前缀 spec（`crates/rstar-autoparse/src/catalog.rs:78-97,100-166`），但 UI 无法对全部已检测到的已安装 App 提供独立总开关；`auto_apps()` 与诊断/设置页继续保持 5 项兼容（`api_impl/auto.rs:193-203`、`auto_diagnostics_gateway.dart:148`、`auto_bookkeeping_gateway.dart:171`）。
4. owner 已拍板 Q2=C：所有已检测到的已安装 App 都有独立总开关；需要在不改 schema 的前提下，把配置命名空间从 5 个 key 扩展到 10 canonical + 合法第三方包/前缀 spec，同时避免 canonical 包名/过宽前缀与历史冗余 key 造成“开关看似 ON 实际半禁用”。

## 决策

### 1. 存储与命名空间（零 schema 迁移）

- 唯一持久位置继续为 SQLite `configs` 表的 `auto_disabled_apps` 文本键（`auto.rs:59-60`），零 DB schema 变更，随 `ledger.db` 自然进入既有备份/恢复；与 `auto_overrides.ini`、`source_priority.json` 正交（ADR-0082/ADR-0100）。
- 值采用逗号分隔 token，token 命名空间固定为：
  - 10 个 canonical key：`alipay/wechat/jd/taobao/meituan/pdd/dcep/unionpay/douyin/mybank`（`catalog.rs:100-166`）；
  - 通过校验的第三方精确包名或 `.` 结尾前缀 spec（如 `com.example.pay`、`com.example.`）；
  - 不存空串、不存非 canonical 无点 token（如 `"nope"`）、不存过宽冲突前缀（如 `com.tencent.`、`com.`）。
- `AutoConfig.disabled_apps` 与 `AutoSettingsDto.disabled_apps` 类型保持 `Vec<String>`，不新增 DTO 字段（`auto.rs:216-231`、`crates/rstar-bridge/src/api.rs:5522-5547`）。`AutoSettingsDto.disabled_apps` 文档注释更新为“归一后的 canonical key 或第三方包/前缀 spec”；`AutoAppDto` 结构不变（`api.rs:5549-5558`）。
- 存储上限 `MAX_DISABLED_APPS = 256`（新增常量）。读路径截断至 256（旧库历史超限不阻塞读取，下一次写回仅保留前 256 项）；写路径超过 256 返回 `StorageError::Invalid("too_many_disabled_apps")` 并回滚，避免静默丢新设置。顺序采用 first-seen 去重后的稳定顺序，不做字典重排，兼容既有 `"wechat, meituan," → ["wechat","meituan"]` 断言（`auto.rs:4520-4533`）。

### 2. 唯一归一/校验函数与读写规则

在 `crates/rstar-bridge/src/auto.rs` 提供无 I/O 的共享函数：

```rust
pub const MAX_DISABLED_APPS: usize = 256;

/// 输入必须已由入口 trim；失败值只返回稳定内部码，由入口映射为 StorageError。
pub fn normalize_disabled_app_key(raw: &str) -> Result<String, &'static str>;

pub(crate) fn package_spec_contains(outer: &str, inner: &str) -> bool;
pub(crate) fn package_specs_overlap(a: &str, b: &str) -> bool;
```

- `package_spec_contains(outer, inner)`：`outer == inner` 为真；否则 `outer.ends_with('.') && inner.starts_with(outer)` 为真；其余为假。`package_specs_overlap(a,b) = contains(a,b) || contains(b,a)`。所有比较大小写敏感。
- `normalize_disabled_app_key(raw)` 规则：
  1. 空串 → `Err("empty_key")`；入口先 `trim()`，未修剪的空白由字符集校验拒绝。
  2. 命中 10 个 canonical key 之一 → `Ok(raw.to_string())`。
  3. 非 canonical 必须含 `.` 且通过 `catalog::is_valid_pkg_spec`（`catalog.rs:593-611`）：长度 1..=128 字节、ASCII `[A-Za-z0-9_.-]`、不以 `.` 开头、不含 `..`、末尾 `.` 仅允许单个且主体非空；否则 → `Err("invalid_pkg_spec")`。
  4. 若存在 canonical App 的 package spec `c` 满足 `package_spec_contains(c, raw)`，归一为 `Ok(app.key)`：例 `com.tencent.mm → wechat`、`com.sankuai.`/`com.sankuai.meituan`/`com.sankuai.meituan.` → `meituan`、`com.ss.android.ugc.aweme` → `douyin`。**注：历史更窄 canonical 子前缀（如 `com.sankuai.meituan.`）归一为 `meituan` 后将覆盖整个 canonical 族（含 `com.dianping.v1`），与运行时 `catalog::app_key_for_pkg` 一致**。
  5. 若 `raw.ends_with('.')` 且存在 canonical package spec `c` 满足 `package_spec_contains(raw, c)`（同时第 4 步未归一），返回 `Err("canonical_prefix_conflict")`：拒绝 `com.tencent.`、`com.` 等会吞并 canonical App 的过宽前缀。
  6. 其余合法第三方精确包/前缀原样保留（例如 `com.example.pay`、`com.example.`）；第三方大小写不折叠。
- 读路径：`auto_config(conn)` 逐项 `trim` → 跳过空项 → 归一失败项静默跳过 → first-seen 去重 → 截断到 256。`auto_settings_on`、`auto_settings_window_on`、`get_auto_disabled_apps` 全部返回同一 `auto_config()?.disabled_apps`，保证四处一致（`api_impl/auto.rs:25-98`）。
- `set_auto_settings_on(..., disabled_apps, ...)`：保持历史容错，逐项 trim 后归一，非法/过宽项静默丢弃，first-seen 去重；超过 256 项返回 `Invalid` 并回滚整事务。不再按 5 项白名单过滤，从而保证 `AutoBookkeepingPage` 修改 `draft_mode`/`notify` 等不丢失 `douyin`/第三方禁用键（`api_impl/auto.rs:164-178`）。
- `set_auto_app_keys_enabled(keys, enabled)`：严格写入口。`keys` 为空 → `Invalid("empty_keys")`；任一元素空/非法/过宽 → `Invalid(...)` 并回滚；所有项先归一、first-seen 去重：
  - `enabled=false`（OFF）：逐个 key `k`，若存在已存键 `stored` 满足 **`package_spec_contains(stored, k)`**（已有键覆盖 `k`；canonical key 只与同名 canonical key 相等）则跳过追加；否则移除全部满足 **`package_spec_contains(k, stored)`**（被 `k` 覆盖）的已存键，再追加 `k`；结果保持最小覆盖集。例：OFF `com.example.a` 遇已存 `["com.example."]` 保持不变；OFF `com.example.` 遇已存 `["com.example.a","com.example.b"]` 收敛为 `["com.example."]`。
  - `enabled=true`（ON）：对每个归一 key `k`：① 若 `k` 为 canonical key，目标集合为 `{k} ∪ canonical_app(k).packages`，移除等于该目标 `k` 或与任一目标 spec `package_specs_overlap` 的已存键；② 若 `k` 为第三方 spec（含 `.`），目标集合为 `{k}`，**仅移除已存第三方键中与 `k` 满足 `package_specs_overlap` 的项，严禁触碰任何 canonical key**（**注：清除更宽第三方前缀如 `com.example.` 会同时解除该前缀对兄弟子包如 `com.example.b` 的禁用，不做前缀拆分重构**）；不追加。
  - 合并后超过 256 → `Invalid("too_many_disabled_apps")` 并回滚；成功返回归一后的最新 `Vec<String>`。
- `set_auto_app_enabled_on(conn, key, enabled)` 保留既有签名，内部委托 `set_auto_app_keys_enabled_on(conn, &[key], enabled)`；支持 10 canonical 与合法第三方，非法/过宽仍返回 `Err`（`api_impl/auto.rs:211-225`）。基线不存在 `set_auto_app_enabled_at`，本 ADR 不引入该接口。

### 3. 运行时判定、三通道门禁与 UI 等价口径

- `AutoConfig::app_disabled(&self, pkg: &str) -> bool`：
  1. 先调用 `catalog::app_key_for_pkg(pkg)`（10 canonical，精确优先、最长前缀，`catalog.rs:196-217`）；命中时返回 `disabled_apps` 是否包含该 canonical key。
  2. 未命中时仅对 `disabled_apps` 中含 `.` 的项做第三方匹配：`k == pkg`，或 `k.ends_with('.') && pkg.starts_with(k)`；大小写敏感。无匹配返回 `false`。
- 既有统一写入入口 `store_once_with_options` 在任何写入/草稿/去重之前执行 `if !cfg.enabled || (!package.is_empty() && cfg.app_disabled(package)) { return Ok(StoreResult::Disabled); }`（`auto.rs:1529-1568`）。A11y（`nativeOnEvent`）、通知（`nativeOnNotification`）、OCR（`store_ocr`）三通道都经此门禁：A11y/通知映射 `RESULT_DISABLED = 4`（`auto_result.rs:13,24`），OCR 映射 `OCR_DISABLED = 4`（`ocr_result.rs:22,99`、`auto.rs:1920-1936`）。命中时零写库、零草稿、零悬浮窗、零通知；配置在下一事件立即生效。
- 边界隔离：`auto::app_key_for_pkg` 保持当前本地遍历 `AUTO_APPS` 5 项的语义/实现（`auto.rs:190-214`），不扩成 10 项；`catalog::watched_app_key_for_pkg` 只查 `ACTIVE_WATCHED_APPS` 5 项（`catalog.rs:168-178,219-227`）；`nativeIsWatchedPackage`/动态白名单继续只使用活跃 5 项。全量 10 canonical 只用于 `AutoConfig::app_disabled` 的禁用判定。
- **UI 侧 `AppDisabledState` 等价口径**：对 `switchKeys ∪ packages`（去重）的每个 `target` 按与 `normalize_disabled_app_key` 同口径分类——① `target` 为 10 canonical key 之一，或被任一 canonical App `K` 的 package spec `packageSpecContains` 覆盖（如 `com.tencent.mm`→`wechat`、`com.sankuai.`/`com.sankuai.meituan`/`com.dianping.v1`→`meituan`），归为 canonical 目标 `K`：`fullHit = disabledSet.contains(K)`、`partialHit = false`（不进入第三方 `.` 分支）；② 仅真正非 canonical 第三方 spec（含 `.`）走第三方 `packageSpecContains` / 前缀 `partialHit` 分支。全部 `fullHit` → `disabled`，全不命中 → `enabled`，其余 → `partial`，与运行时 `AutoConfig::app_disabled` 严格等价。

### 4. 公开 API、FRB 与 Dart 网关

- 新增两个薄 Bridge API（`crates/rstar-bridge/src/api.rs` 公开导出，`crates/rstar-bridge/src/api_impl/auto.rs` 提供连接级 `_on` 版本），不改既有 DTO：
  ```rust
  pub fn get_auto_disabled_apps() -> Result<Vec<String>, BridgeError>;
  pub fn set_auto_app_keys_enabled(
      keys: Vec<String>,
      enabled: bool,
  ) -> Result<Vec<String>, BridgeError>;
  ```
  FRB 生成后的 Dart 形态固定为 `Future<List<String>> getAutoDisabledApps()` 与 `Future<List<String>> setAutoAppKeysEnabled({required List<String> keys, required bool enabled})`。
- Dart 侧新增独立扩展接口 `AutoDisabledAppsGateway`（`loadDisabledAppKeys` / `setAppKeysEnabled`），`BridgeAutoRulesGateway` 与 `FakeAutoRulesGateway` 均实现之；`AutoRulesPage`/`AutoRuleDetailPage` 停止调用旧 `loadAutoApps`/`setAppEnabled` 并清理旧 `initialAutoDisabled` 路径，全量总开关唯一走 `AutoDisabledAppsGateway`。
- `auto_apps()` / `auto_apps_on` 保持返回 5 个活跃 `AutoAppDto`（`api_impl/auto.rs:187-203`），`auto_bookkeeping_gateway.dart:171`、`auto_diagnostics_gateway.dart:148` 等现有下游继续消费 5 项，不在本 ADR 扩容。
- FRB/原生生成物：按 `docs/maintenance/pitfalls.md:64-107` 运行 `flutter_rust_bridge_codegen generate`（严格 `2.13.0`）→ `cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release` → `sha256sum` 刷新 `scripts/native-artifacts.lock` → `bash scripts/check-native.sh`（15 个 JNI 符号/声明摘要、双 ABI `LOAD=0x4000`、`RstarAccessibilityService.java ≤ 209` 行不变，`scripts/check-native.sh:60-150`）。禁止手改生成物或 `.so`。

### 5. 部分取代 ADR-0082 §3.1 与文档交叉引用

- 本 ADR **仅部分取代 ADR-0082 §3.1** 中 `set_auto_settings_on`/`set_auto_app_enabled_on` 的 5 项白名单过滤与 `AutoConfig::app_disabled` 5 项禁用约定（`docs/adr/ADR-0082-auto-rule-catalog-and-overrides.md:52-65,112,654`）；**`auto_apps()` 5 项返回、`ACTIVE_WATCHED_APPS` 5 项隔离、`catalog::watched_app_key_for_pkg`、10 canonical 事实与 `set_auto_settings_on` 对历史非法值的容错全部保留不变**。
- 落库时在 `docs/adr/ADR-0082-auto-rule-catalog-and-overrides.md` 增加指向 ADR-0106 的修订注记（同时注记 `auto.rs::app_key_for_pkg` 当前为本地 5 项循环 `auto.rs:202-214`，非委托 `watched_app_key_for_pkg`），在 `docs/adr/README.md` 0106 行以有效相对链接 `[0106](ADR-0106-auto-disabled-apps-universal-switch.md)` 登记并同步 0082 行注记，确保 `bash scripts/check-docs.sh` 0 坏链。

## 影响（迁移、兼容、测试、隐私与回滚）

### 1. v1.91 升级与回退披露（本文即回退说明）

- **v1.91 → 新版本**：无需迁移脚本；旧库 `configs.auto_disabled_apps` 中的 `"wechat,meituan"` 等值可直接归一并继续生效，其余 App 默认开启；空/缺失配置默认全开。新版本读取时跳过非法/过宽历史 token 并截断 256，不改变其他配置键。
- **新版本 → 回退 v1.91**：旧版 `auto_config` 仍可读取逗号文本且不崩溃，但 `AutoConfig::app_disabled` 只认 5 项，非 5 项 canonical/第三方禁用状态在旧版中不生效；若在 v1.91 保存任一设置，旧版 `set_auto_settings_on` 会静默丢弃非 5 项 key，导致这些禁用态丢失。本 ADR 正文即为本次回退后果披露，不修改 `docs/maintenance/release.md`；真机覆盖、恢复或替换用户现用 R星须另行确认。

### 2. 兼容、风险与安全隐私

- **更窄 canonical 前缀整族升级**：历史只禁用更窄 canonical 子前缀（如 `com.sankuai.meituan.`、`com.ss.android.ugc.aweme.`）的条目归一为 `meituan`/`douyin` 后，会升级覆盖整个 canonical 族（含 `com.dianping.v1`），与运行时 `catalog::app_key_for_pkg` 归属一致。
- **256 读截断 / 写报错非对称**：旧库超 256 项读回截断取前 256 项，下一次任意写回仅保留这 ≤256 项；正常写路径 >256 项显式报错回滚。
- **ON 集合清理边界与兄弟子包副作用**：ON 只清理与目标包集合重叠的键，第三方 ON 严禁触碰任何 canonical key；但清除更宽第三方前缀（如 `com.example.`）时会同时解除该前缀对兄弟子包（如 `com.example.b`）的禁用，不做前缀拆分重构。
- **隐私与 Android 可见性**：仅存应用 key/包 spec，不存账单/账户/通知正文/截图；不申请 `QUERY_ALL_PACKAGES`（遵循 ADR-0082 Q3=A 与 `AndroidManifest.xml:194-202`）；前缀-only 第三方归未检测区且无开关；测试只用合成数据。
- **并行与生成物运维**：与事项 111（ADR-0107）共享 `docs/adr/README.md`、`app/lib/src/l10n.dart`、`app/lib/src/format.dart`、FRB 生成物、双 ABI `.so`、`scripts/native-artifacts.lock` 与 `scripts/test-floor.txt`；合并冲突只合源码再按 `pitfalls.md:89-107` 重生成。

### 3. 测试、门禁与无设备 `UNVERIFIED` 验收口径

- Rust 回归（`crates/rstar-bridge/src/auto.rs`/`api.rs` 测试模块）：
  1. `normalize_disabled_app_key_canonicalizes_and_rejects_overbroad_prefix`（含更窄子前缀整族升级验证）；
  2. `get_auto_disabled_apps_normalizes_dedups_and_filters_raw_db`（含旧库 >256 读截断用例）；
  3. `set_auto_app_keys_enabled_overlap_cleanup_prefix_migration_and_limits`（含第三方 ON 不碰 canonical、OFF 双向覆盖两例、256/257 边界）；
  4. `set_auto_app_enabled_supports_ten_canonical_and_third_party_rejects_invalid`；
  5. `store_three_channels_block_disabled_canonical_and_third_party_apps`（A11y/通知/OCR → `StoreResult::Disabled` → 结果码 4）；
  6. `set_auto_settings_is_atomic_and_drops_unknown_app`（保持原函数名与原子回滚/触发器/未知键行为不变，末段断言改按 10 canonical 保留语义）；
  7. `set_auto_settings_filters_invalid_dedups_and_rolls_back_over_256`（验证 `set_auto_settings_on` 归一 canonical 包、first-seen 去重、静默过滤空/非法/过宽项且不写回 SQLite、256 通过、>256 返回 `Invalid("too_many_disabled_apps")` 并整事务回滚，与 `set_auto_app_keys_enabled` 对称）；
  8. `v191_legacy_disabled_apps_upgrade_compat`（旧 `"wechat,meituan"` 生效、空配置全开）。
- **自动化门禁（必绿）**：`bash scripts/gate.sh` 全绿（含 fmt/clippy/test/test floor/check-source/write-gates/Flutter format/analyze/test 含 `l10n_test.dart`/`check-native.sh`/`check-docs.sh`/skill/v1/v2 audits）；改动 bridge 不得以 `GATE_SKIP_ANDROID=1` 跳过。
- **设备验收与 `UNVERIFIED` 规则**：有真机或可控模拟器时以合成夹具完成截图与 `adb shell sqlite3` 对账 `configs.auto_disabled_apps`；**若无真机且无可用可控模拟器，截图与 `adb shell sqlite3` 对账项必须在交付报告中逐项标为 `UNVERIFIED` 并写明原因，不得宣称已通过**。

## 备选与否决理由

- **新建 `auto_disabled_app_keys` 表并迁移 schema**：需 DB 迁移与备份兼容，超出最小改动；否决。
- **继续只允许 5 项/对非 5 项静默过滤**：违背 owner Q2=C；否决。
- **允许 `com.tencent.`、`com.` 等过宽前缀按原样保存**：会吞并 canonical App 导致假 ON；否决。
- **ON 只删完全相等 key 不清重叠键**：历史前缀/子键迁移后永久半禁用；否决。
- **把 `auto_apps()` 或 `watched` 扩到 10 项**：破坏诊断/设置页与动态白名单 5 项安全边界；否决。
- **把新 API 塞进既有 `AutoRulesGateway` 主接口**：强迫旧测试替身重写；采用独立 `AutoDisabledAppsGateway` 扩展接口，否决合入主接口。
