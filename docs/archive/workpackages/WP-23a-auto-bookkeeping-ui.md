# WP-23a 自动记账：开关门控 + 设置页 + 已保存明细（P0）

## 前置

- 引擎 `xxjz-autoparse`（9 类 App）与 JNI 接线 `crates/xxjz-bridge/src/auto_jni.rs` 已完成（WP-03/09/14）。
- 现状：`nativeOnEvent` 无条件解析入库；抽屉「自动记账」是 `PlaceholderPage`；用户没有任何入口开启无障碍服务。
- 规格：`docs/ui-spec/01-app-map.md` §24（40-auto）、原版 strings `auto_*`。

## 交付

### 1. 配置键（`configs` 表，bridge `get_config/set_config` 同库）

| 键 | 值 | 默认 |
|---|---|---|
| `auto_bookkeeping` | `"1"` / `"0"` | 空 = 关（外壳抽屉提示点沿用） |
| `auto_notify` | `"1"` / `"0"` | 空 = 开 |
| `auto_book_id` | 账本 id | 空 = 当前账本 |
| `auto_default_account` | 账户 id | 空 = 按名称匹配，匹配不到取首个账户（现状） |
| `auto_disabled_apps` | 逗号分隔的应用 key（`alipay,wechat,...`） | 空 = 全开 |

### 2. 后端（crates/xxjz-bridge）

```rust
pub struct AutoSettingsDto {
    pub enabled: bool,
    pub notify: bool,
    pub book_id: i64,             // 0 = 当前账本
    pub default_account_id: i64,  // 0 = 未设置
    pub disabled_apps: Vec<String>,
    pub today_count: i64,
    pub month_count: i64,
    pub total_count: i64,
}
pub fn auto_settings() -> Result<AutoSettingsDto, BridgeError>;
pub fn set_auto_settings(enabled: bool, notify: bool, book_id: i64,
                         default_account_id: i64, disabled_apps: Vec<String>)
    -> Result<(), BridgeError>;

pub struct AutoAppDto { pub key: String, pub pkgs: Vec<String>, pub enabled: bool }
pub fn auto_apps() -> Result<Vec<AutoAppDto>, BridgeError>;  // 10 组内置应用
pub fn set_auto_app_enabled(key: String, enabled: bool) -> Result<(), BridgeError>;

pub fn list_auto_details(book_id: i64, limit: i64) -> Result<Vec<DetailDto>, BridgeError>;
```

- 应用 key → 包名表（`auto.rs` 常量，key 由 Dart 经 l10n 转显示名）：
  `alipay`=com.eg.android.AlipayGphone；`wechat`=com.tencent.mm；`unionpay`=com.unionpay；
  `jd`=com.jingdong.app.mall,com.jd.jrapp,com.jd.waimai；`taobao`=com.taobao.taobao,com.tmall.wireless；
  `meituan`=com.sankuai.*；`douyin`=com.ss.android.ugc.*；`pdd`=com.xunmeng.pinduoduo；
  `dcep`=cn.gov.pbc.dcep；`mybank`=com.mybank.android.phone。
- 门控（`auto.rs` / `auto_jni.rs`）：
  1. `store_once` 打开连接后先读 `auto_bookkeeping`：非 `"1"` → `StoreResult::Disabled`（静默，不通知）；
  2. 包名映射到 key 命中 `auto_disabled_apps` → 同上；
  3. 账本取 `auto_book_id`（缺省当前账本）；账户优先 `auto_default_account`（同账本内），否则按名，再否则首个；
  4. `auto_notify != "1"` → 不发系统通知（`auto_jni` 判断，`StoreResult::Stored.notice` 仍返回）。
- `map_draft` 增加 `AutoTarget { book_id, default_account_id }` 入参（现有测试同步补默认值）。
- 单测：关闭不落库、禁用 App 不落库、默认账户生效、默认账本生效（合成数据）。

### 3. 平台通道（无新 pub 依赖）

`MainActivity.kt` 加 `MethodChannel("com.cxincx.xxjz_flutter/platform")`：

| 方法 | 行为 |
|---|---|
| `isAccessibilityEnabled` | 读 `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES` 是否含本服务 |
| `openAccessibilitySettings` | `Settings.ACTION_ACCESSIBILITY_SETTINGS` |
| `openUrl(url)` | `ACTION_VIEW`（授权页打开浏览器） |
| `pickFile` | `ACTION_OPEN_DOCUMENT`（`*/*`），把选中 URI 复制到 cache 返回路径 |
| `saveFileAs(srcPath, name)` | `ACTION_CREATE_DOCUMENT`，把 srcPath 流式写入用户选的 URI |
| `getDeviceLabel` | `Build.MANUFACTURER + " " + Build.MODEL`（云盘设备头/关于页） |

Dart 侧 `app/lib/src/platform/channel.dart` 薄封装（`MissingPluginException` 兜底 null）。

`AndroidManifest.xml`：补 `<uses-permission android:name="android.permission.INTERNET"/>`（WP-23c 用）。

### 4. 前端 `app/lib/src/pages/auto_bookkeeping_page.dart`

结构（原版 40-auto 对齐，卡片分组）：

1. 状态卡：大开关（写 `auto_bookkeeping`）+ 服务状态行（已开启/未开启 + 「去开启」按钮 → 通道）；
   未开启无障碍时显示说明卡（系统设置路径）。
2. 应用开关列表：`auto_apps()` 10 行，行 = 应用名 + Switch（写 `disabled_apps` 反向）。
3. 记账设置：目标账本（PickerSheet 账本列表）、默认账户（PickerSheet 账户列表）、
   「已保存明细 N 笔 / 本月 N 笔 / 今日 N 笔」。
4. 通知：`auto_notify` Switch。
5. 已保存明细：最近 50 条（`list_auto_details`）+ 行点击进编辑页；空态文案。
6. 说明卡：支持的应用/场景、隐私（全部本地）、如何保活（厂商后台设置提示，不自动改系统）。

路由：`/auto-bookkeeping` 指向新页（替换 `PlaceholderPage`）；外壳 `_autoBookkeeping` 徽标逻辑不变
（读同一配置键）。

### 5. l10n

`app/lib/src/l10n.dart` 新增中英双语 key（自动记账、开启/关闭、去设置、已保存明细、应用名 10 个、
默认账户/账本、通知、隐私说明等）；禁止页面内硬编码中文。

## 验收

1. `cargo fmt --all` / `cargo clippy --workspace --all-targets -- -D warnings` / `cargo test --workspace` 全绿。
2. FRB codegen + 双 ABI `.so` + `flutter analyze` 0 issue。
3. 装机：总开关开 → 逐页关闭（模拟器无真实支付，用 `adb shell am` 无法触发无障碍文本，
   以「开关持久化 + 服务状态显示 + 门控单测 + 合成事件 JNI 自测」为验收；真机真实支付仍留给用户）。
4. 关总开关后手动触发一次合成事件（bridge 单测覆盖）→ 零入库。
5. 列表页：已保存明细数与 DB `SELECT COUNT(*) FROM details WHERE from_src=2` 一致。

## 红线

- 不改 `xxjz-autoparse` 解析逻辑；不改 Java 桩的采集/通知语义（只加通道类）。
- 用户可见文案一律 l10n；金额仍 i64 分。
