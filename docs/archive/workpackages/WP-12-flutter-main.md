# WP-12 Flutter 主界面组（首页 / 记一笔 / 明细列表）

## 前置
WP-11 已完成（工程 + bridge API 面 + 主题基建）。本包在其上做三个主页面，**Material 3 深浅色自适应**。

## 页面规格（对照旧 egui 版功能 1:1，观感对齐 Material 3）
1. **首页**：Scaffold + AppBar（账本名）；汇总卡 GridView（今日支出/收入 + 月支出/收入/转账，Card+圆角+阴影）；
   FAB = 记一笔；最近明细 ListView（时间/类型/分类/账户/金额带符号/备注；借贷行方向符号；外币小字）；入口行
   → 各管理页（占位路由即可）。
2. **记一笔**：底部 ModalBottomSheet 或独立页；类型 SegmentedButton（支出/收入/转账/借贷四档）；
   金额大字 + 自定义数字键盘（ShowModalBottomSheet 内 GridView 4x4，0-9/./⌫/±）；二级分类
   ChoiceChip 网格（按 detail_type 加载，Bridge 调用）；账户 chips；时间 Row（Y/M/D/h/m + 选择器
   showDatePicker/showTimePicker 可后置到 WP-15）；备注 TextField（系统 IME，中文直接可用）。
   保存 = bridge create_*，成功 pop 并刷新。
3. **明细列表**：月导航 ‹ YYYY-MM ›（IconButton 对）；月合计卡；按日分组（组头=日期+星期+日合计）；
   行内删除（Dismissible 或按钮两击确认）；点行进编辑（复用记一笔页 prefill 模式，编辑走 bridge
   update_detail——**本包需新增 bridge 函数 update_detail/soft_delete/get_detail**）。

## Bridge 扩展（xxjz-bridge 新增，Dart 同步）
- `list_groups / list_categories_by_group / list_accounts`（记账页缓存）
- `update_detail(dto) / soft_delete_detail(id) / get_detail(id)`（编辑/删除；update 走旧值读取+账户并集重算，**复用 storage 现有函数**）
- `day_groups(book_id, month_start_ms, month_end_ms, utc_offset_ms) -> Vec<DayGroup>`（日分组在 Rust 侧做好，Dart 直接渲染）

## 验收
1. 四门：`cargo fmt --all` / `clippy --workspace --all-targets --features xxjz-android/host-preview -D warnings` /
   `cargo test --workspace --features xxjz-android/host-preview` / `cargo run -p xtask -- dist`（旧包不回退）。
2. `flutter analyze` 0 issue。
3. 模拟器走查截图 docs/evidence/flutter-wp12-{home,create,list}.png：
   - 记一笔（中文备注 + 分类 + 保存）→ 明细出现 → 月合计更新；
   - 编辑该笔金额 → 列表/月合计变化；删除 → 回收站可见（旧页验证不回归）。
4. 深浅色各一张截图。

## 红线
Dart 禁 SQL；金额 i64 分；文案集中 Dart 侧 l10n 常量类（中英两套，模仿 i18n.rs 结构）；
旧 egui 代码零触碰；bridge 函数一律薄封装复用 storage（禁在 bridge 里重写业务）。

## 完成记录（✅ 已验收）

### 交付文件
- `crates/xxjz-bridge/src/api.rs`（14 个 pub fn + 15 个 `#[test]`）：`open_db / home_summary / list_recent /
  get_detail / update_detail / soft_delete_detail / list_groups / list_categories_by_group / list_accounts /
  day_groups / create_expense / create_income / create_transfer / create_loan`
- `app/lib/src/pages/home_page.dart`（首页）/ `create_page.dart`（记一笔，582 行）/ `list_page.dart`（明细，289 行）/
  `placeholder_page.dart`（占位路由，WP-13/14 填实）
- `app/lib/src/{amount,db,format,l10n}.dart`（金额输入状态机 / DB 入口 / 格式化 / 中英文案表）
- 截图：`docs/evidence/flutter-wp12-{home,create,list}-light.png` + `{home,create}-dark.png`

### 端到端验收（模拟器 <emulator-serial>，api34，release APK 装机）
1. **新建**：FAB → 记一笔 → 键盘输入 88 → 餐饮/早餐 → 选「现金」账户 → 保存。
   首页今日支出 0.00 → **88.00**，本月支出 12.34 → **100.34**（= 12.34 + 88，逐分吻合）；
   最近明细新增该行。
2. **列表**：明细页显示月导航 `2026-11`、月合计卡 100.34、日分组（`11-29 周日` 支 88.00 / 收 0.00、
   `11-28 周六` 支 12.34 / 收 0.00）、行内 `时间 类型 账户` 副标题、借贷行 `+100.00` 方向符号。
3. **编辑**：点行 → 标题变「编辑明细」、金额/分类/账户全部回填 → 金额改 66 → 保存 →
   月合计 **78.34**（= 66 + 12.34），日小计同步。
4. **删除**：行内垃圾桶第一击变红字「确认删除」，第二击生效 → 月合计回落 **12.34**，该日分组整段消失。
5. **深浅色**：`adb shell cmd uimode night yes/no` 切换，Material 3 深浅两套配色均正确（无硬编码颜色）。

### 验收中发现的真实缺陷（已修复）
**首页返回不刷新**：`_openEntry` 原先只 `pushNamed` 不等待返回，导致在明细页编辑/删除后回到首页，
汇总卡与最近明细仍是旧数字（实测删掉 88 后首页仍显示 100.34）。改为 `await pushNamed(...)` 后
`if (mounted) await _reload()`；已实测验证：明细页删除 12.34 → 返回首页本月支出自动归 0.00。

### 已知限制（转 WP-15 处理）
- 时间行目前只读展示 `YYYY-MM-DD HH:mm`，`showDatePicker/showTimePicker` 按本包规格可后置 WP-15。
- 记一笔页账户 chip 位于分类网格下方，小屏需滚动才能看到（旧 egui 版同为滚动布局，非缺陷）。

### 验收中发现的第二个真实缺陷（已修复）
**备注 IME 与自绘键盘抢屏**：点备注框后系统 IME 弹出，而自绘金额键盘仍常驻底部，
两套键盘同时占满下半屏、自绘键盘被顶出可视区（<emulator-serial> 实测复现）。
旧 egui 版无系统 IME 故不存在该冲突，属 Flutter 侧新增问题。修复：
- 新增 `_remarkFocus`（FocusNode）+ `_remarkFocused` 状态；备注聚焦时隐藏自绘键盘
  （`if (!_remarkFocused) _keyboard(s, theme)`），让位给系统 IME；
- 备注框右侧出现「收起键盘」按钮（`s.hideKeyboard`，中英两套文案已入 l10n）；
- 页面包 `GestureDetector(onTap: _dismissIme)`，点空白处收起 IME 回到金额键盘。
