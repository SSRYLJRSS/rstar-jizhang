# WP-16 设计系统（design/）

## 前置

`docs/ui-spec/02-design-language.md` 与 `docs/adr/ADR-0017-ui-language.md` 已定调。
本包只做**设计系统**，不改业务页面；后续 WP 才会重写页面。

## 交付

```
app/lib/src/design/
├── tokens.dart        # 唯一的数值来源（颜色/间距/圆角/字号/动效/阴影）
├── theme.dart         # buildLightTheme() / buildDarkTheme()
├── components/
│   ├── app_card.dart          AppCard(elevated|outlined|filled)
│   ├── money_text.dart        MoneyText(cents, kind, size)  支出红/收入绿/中性
│   ├── category_avatar.dart   CategoryAvatar(icon, color, size)  圆底/圆角方底
│   ├── section_header.dart    SectionHeader(title)  小写分组标题
│   ├── grouped_list_tile.dart GroupedListTile(icon, title, subtitle, trailing, onTap)
│   ├── pill_tabs.dart         PillTabs(items, selectedIndex, onChanged)
│   ├── day_group_card.dart    DayGroupCard(dateLabel, incomeCents, expenseCents, children)
│   ├── detail_row.dart        DetailRow(avatar, title, subtitle, tags, amountCents, marks)
│   ├── stat_tile.dart         StatTile(label, value, align)
│   ├── budget_progress.dart   BudgetProgressBar(usedCents, totalCents, markerLabel?)
│   ├── empty_state.dart       EmptyState(illustration, message, action?)
│   ├── key_pad.dart           KeyPad(onDigit, onDot, onBackspace, onCalculator, onSaveAndAgain, onSave)
│   ├── picker_sheet.dart      PickerSheet<T>(title, actions, child) + PickerSheet.show(...)
│   └── cover_card.dart        CoverCard(balanceCents, incomeCents, expenseCents, onTap)
└── design_gallery_page.dart   # 组件陈列页（/design 路由，仅 debug 可进）
```

## 令牌取值（照抄，勿改）

```dart
// 颜色
seed              = Color(0xFF2C7AD9)
expenseLight      = Color(0xFFB3261E);  expenseDark = Color(0xFFFFB4AB)
incomeLight       = Color(0xFF0D7A5F);  incomeDark  = Color(0xFF6FD3B4)
warnLight         = Color(0xFF8A6A12);  warnDark    = Color(0xFFF2C94C)
// 间距（4 网格）
s4=4 s8=8 s12=12 s16=16 s20=20 s24=24 s32=32
// 圆角
r8=8 r12=12 r16=16 r20=20 r28=28   // 卡片 16 / sheet 28 / chip 全圆 / 按键 16
// 字号
display=44 headline=32 title=20 body=15 label=13 caption=12
// 动效
page=280ms easeOutCubic; sheet=300ms; press=90ms; chip=160ms
```

- 主题：`ColorScheme.fromSeed(seedColor: seed, brightness: …)`；卡片用 `surfaceContainer*` 阶梯，不用阴影堆叠；
  深色模式禁止 elevation 阴影（靠 surface 提亮）。
- 字体：金额与数字用 `FontFeature.tabularFigures()`。

## 组件验收（design_gallery_page 里必须全展示）

1. `MoneyText`：0 / 12.34 / -1,234.56 / +88.00，浅深两色各一版。
2. `CategoryAvatar`：3 种尺寸（24/40/48）、支出/收入两套色。
3. `GroupedListTile`：带副标题、带 trailing（值 / switch / chevron）三种。
4. `PillTabs`：3 项可切换。
5. `DayGroupCard`：含 2 行 `DetailRow`（含标签与标记）。
6. `KeyPad`：完整 4×3 + 右列（删除/再记/保存）。
7. `PickerSheet`：半屏 + 可滚动内容 + 顶栏（← 标题 🔍 ⊕ ⚙）。
8. `CoverCard`：渐变背景 + 结余大字 + 收/支。
9. `BudgetProgressBar`：正常 / 超支（红色）/ 带「今天」刻度。
10. `EmptyState`：插画位（用 Icon 占位）+ 文案。

## 红线

- 不改任何业务页面、不改 bridge、不加 pub 依赖（除已批准的 fl_chart，本包也不需要）。
- 所有组件必须有 `///` 中文文档注释；金额一律 i64 分入参，组件内部只格式化不计算。
- 颜色/圆角/字号一律来自 `tokens.dart`，组件内不得出现字面量（可引 tokens 常量）。
- 深浅色必须都成立：gallery 页加一个「切换主题」按钮方便截图。

## 验收

- `flutter analyze` 0 issue。
- `cd app && flutter build apk --release` 成功。
- 装机进入 `/design` 截图：浅色 1 张、深色 1 张，存 `docs/evidence/design-gallery-{light,dark}.png`。
- 逐条对照 `02-design-language.md` §A2 的尺寸表：卡片 16dp 圆角、chip 32dp 高、FAB 56dp、导航 56dp。

## 完成记录（✅ 已验收 2026-11-29）

### 交付
- `app/lib/src/design/tokens.dart`（365 行）：颜色/间距/圆角/字号/动效/尺寸唯一来源；
  实测校准：卡片 r16、chip 32dp、FAB 56dp、导航 56dp、行高 56dp、进度条 6dp（原版 2dp，理由写在 token 注释里）。
- `app/lib/src/design/theme.dart`（338 行）：`buildLightTheme() / buildDarkTheme()`，`ColorScheme.fromSeed(#2C7AD9)`，
  浅色 elevation1 极淡阴影、深色零阴影靠 surface 分层，连续圆角用 3.50 的 `RoundedSuperellipseBorder`。
- `components/` 14 个：AppCard / MoneyText / CategoryAvatar / SectionHeader / GroupedListTile / PillTabs /
  DayGroupCard / DetailRow / StatTile / BudgetProgressBar / EmptyState / KeyPad / PickerSheet / CoverCard（共 1924 行）。
- `design_gallery_page.dart`（569 行）：令牌 + 全部组件陈列，右上角深浅切换。
- `main.dart`：接入 `buildLightTheme/buildDarkTheme`（原为内联 ThemeData）；新增
  `initialRoute: String.fromEnvironment('XXJZ_START_ROUTE')` 供证据采集（默认空串，release 行为不变）。

### 验收（主导独立执行）
1. `flutter analyze` → No issues found（复跑两次）。
2. `grep` 校验 `components/` 无颜色字面量、无 `Colors.*`。
3. 装机（<emulator-serial>）截图：`docs/evidence/design-gallery-light.png`、`design-gallery-dark.png`；
   逐段核对 KeyPad 右列（⌫/再记/保存）、DayGroupCard、MoneyText 正负色、EmptyState、PickerSheet 入口。

### 验收中修复的真实缺陷
**`_Mark` 标记撑满整行**：`Container(alignment: Alignment.center)` 在 `Wrap` 中会吃满父级宽度，
「待报销」胶囊渲染成一条整行灰条（截图可见）。改为 `child: Row(mainAxisSize: MainAxisSize.min)`，
宽度交给文字、垂直由 Row 居中。已复验。

### 流程事故留档（已写入 AGENTS §2）
验收期间与 WP-22 并行：WP-22 先生成新 Dart 绑定（17:43）而 jniLibs 仍是旧 .so（13:35），
导致我这边 debug 包启动卡在 Flutter 闪屏，logcat 明确报
`Bad state: Content hash on Dart side (-1013905642) is different from Rust side (1064661262)`。
结论：**codegen 与 jniLibs 必须成对完成**，跨包并行时由主导在两端都更新后再装机。
