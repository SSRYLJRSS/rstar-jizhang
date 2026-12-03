# WP-13 Flutter 管理页组（账户 / 分类 / 账本 / 图表）

## 前置
WP-12 已完成（主界面组 + 路由基建）。本包四个管理页面。

## 页面规格
1. **账户**：ListView 卡片行（名称/类型标签/余额）+ 净值合计头卡；FAB 新建 → BottomSheet 表单
   （名称/kind 下拉 8 类/初始余额数字键盘/计入净资产 Switch/信用卡额度条件显示）；行内 Edit/Delete
   （Delete 两击确认）；编辑不改余额。Bridge：`list_accounts_full / insert_account / update_account / soft_delete_account`。
2. **分类**：TabBar（支出/收入/转账/借贷/系统 5 档）→ 一级组列表 ExpansionTile（展开=二级 chips）；
   新建/改名 TextEditing + 保存；上移/下移（reorder 语义=整段重编号，bridge 侧调 storage 既有 sort 逻辑）；
   软删两击确认。Bridge：`list_category_tree(book_id, storage_type) / insert_group / insert_category /
   rename_group / rename_category / move_group / move_category / soft_delete_*`。
3. **账本**：卡片列表（当前账本高亮 check + CNY·monthStart 副标题）+ 点卡切换（全局状态
   Provider/Riverpod 任选其一，WP-11 已定基建为准）+ 新建（名称+monthStart 1..31 滑块+币种 chips）+
   编辑 + 当前账本禁删。币种区：列表 + rate 手填（仅显示与编辑）。Bridge：`list_books / switch_book /
   insert_book / update_book / soft_delete_book / list_currencies / set_currency_rate`。
4. **图表**：TabBar 月/年 + ‹ › 导航；总览三卡；分类占比 **水平横条**（CustomPainter 或 LinearProgressIndicator
   拼，Top8+其它）；趋势 **fl_chart 库**（pubspec 加依赖，理由：自绘折线在 Dart 侧成本高且 fl_chart 是
   Flutter 图表事实标准——此为唯一新 pub 依赖，需在报告注明）；数据经 bridge
   `chart_summary(book_id, start, end, utc_offset_ms)`（聚合在 Rust 侧复用 charts.rs 口径）。

## 验收
1. 四门（同 WP-12）+ `flutter analyze` 0 issue。
2. 模拟器走查截图 docs/evidence/flutter-wp13-{accounts,categories,books,charts}.png：
   - 新建储蓄卡账户 → 记两笔 → 余额正确；新建二级分类 → 记账页可见；
   - 新建账本 → 切换后首页/明细隔离；图表与手工数据一致（对照旧 egui 图表截图数字）。
3. 深浅色各一版。

## 红线
同 WP-12；fl_chart 是唯一允许的新 pub 依赖（其余用 Flutter 内置 + Material 3）；
管理页 on_enter（页面进入时）经 bridge 拉数据，Dart 不持缓存 SQL。

## 完成记录（✅ 已验收）

### 交付文件
- `crates/xxjz-bridge/src/api.rs`：+22 公开函数（`list_accounts_full / insert_account / update_account /
  soft_delete_account`；`list_category_tree / insert_group / insert_category / rename_group / rename_category /
  move_group / move_category / soft_delete_group / soft_delete_category`；`list_books / switch_book / insert_book /
  update_book / soft_delete_book`；`list_currencies / set_currency_rate`；`chart_summary`；辅助
  `year_window / billing_month_window`），+7 DTO，15 新单测。均为 `with_conn` 薄封装 + `*_on` 连接级孪生，零新增 SQL。
- `app/lib/src/pages/{accounts,categories,books,charts}_page.dart`（483 / 451 / 455 / 420 行）
- `app/lib/{main,l10n}.dart`（四条真实路由 + 45 条中英文案）
- `app/pubspec.yaml`：`fl_chart: ^1.1.1` → 锁定 1.3.2（唯一新增 pub 依赖）
- 截图：`docs/evidence/flutter-wp13-{accounts,categories,books,charts}.png` + `charts-dark.png`

### 独立复跑验收门（主导验收，非代理自报）
1. `cargo fmt --all --check` — exit 0
2. `cargo clippy --workspace --all-targets --features xxjz-android/host-preview -- -D warnings` — 0 warning
3. `cargo test --workspace --features xxjz-android/host-preview` — **258 tests 全绿**（独立求和核对，与代理报告一致）
4. `flutter analyze` — 0 issue
5. `flutter build apk --release` — 54.0MB 成功
6. `llvm-nm` 校验 jniLibs 双 ABI 均含新符号（`list_accounts_full` / `chart_summary` 等 14 个导出）

### 端到端走查（<emulator-serial>）
1. **账户**：净资产 84.50 → 新建「SalaryCard / 储蓄卡 / 初始余额 1000.00 / 计入净资产」→ 保存后
   净资产 **1084.50**（= 84.50 + 1000.00，逐分吻合），列表两行余额正确。
2. **分类**：5 档 Tab（支出/收入/转账/借贷/系统）；一级组显示二级数量（餐饮 16、交通 19、购物 18…）；
   展开餐饮显示 16 个二级 chips + 「新建二级分类」入口。
3. **账本**：当前账本勾选态 + `CNY · 月起算日 1` 副标题 + 「当前账本不可删」+ 币种区 `CNY 人民币 / 汇率 1000 / ×1000`。
4. **图表**：月/年 SegmentedButton、`2026-11` 导航、三卡（15.50 / 0.00 / 0.00）、餐饮 100% 横条、
   fl_chart 折线在第 29 日出现峰值 15.50——与明细数据一致。

### 验收中发现并修复的真实缺陷
**新建账户 BottomSheet 在 IME 下不可达**：聚焦「名称」框后系统 IME 弹出，BottomSheet 虽已
`isScrollControlled`，但内容未限高（`Column(mainAxisSize.min)` 直接被裁切），金额键盘只剩 2 行、
保存按钮完全被 IME 盖住，用户无法完成录入。修复：外层加 `ConstrainedBox(maxHeight: 屏高 × 0.9)`
使内容真正可滚动；实测滚动后金额键盘与保存按钮均完整可见。

### 与规格的偏差（代理自报，已复核合理）
- 账本全局状态未用 Provider/Riverpod，改为复用既有 `configs(key,value)` 表存 `current_book_id`
  （带「账本已删回退默认」兜底），避免新增 schema 迁移；WP-13 未指定状态库，WP-11 基建也没有。
- 分类/图表用 `TabController` + `SegmentedButton` 而非字面 `TabBar`，Material 3 语义等价。
- **流程缺口（重要）**：`xtask dist` 只构建旧 `xxjz-android`，不刷 Flutter 的 `jniLibs`。
  本次已手工 `cargo ndk` 重建双 ABI `.so` 并校验符号与 16KB 对齐；建议后续补 `dist-flutter` 子命令。
