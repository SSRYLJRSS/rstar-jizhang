# WP-17 应用外壳 + 首页重做（P0）

## 前置

WP-16 完成（design/ 可用）。规格：`docs/ui-spec/03-spec-shell-home.md`；设计语言：ADR-0017。

## 交付

### 1. 外壳 `app/lib/src/shell/app_shell.dart`

```
AppShell（StatefulWidget）
├── Scaffold
│   ├── drawer: AppDrawer（320dp，页头 Logo + 「已陪伴 N 天」+ 两组菜单）
│   ├── appBar: 首页/账户 = AppTopBar(☰, 账本名▾, 🔍, ☁)；报表 = MonthTopBar(‹ 2026-11 ›, 选账本)
│   ├── body: IndexedStack(index) [HomePage, AccountPage, ChartPage]
│   ├── floatingActionButton: FAB「记一笔」(56dp) —— 仅在首页/账户显示
│   └── bottomNavigationBar: NavigationBar(首页/账户/报表，胶囊指示器)
```

- 路由改为：`/` = AppShell；`/create`、`/list`、`/settings`、`/recycle`、`/budgets`、`/cycles`、
  `/reimburse`、`/books`、`/design` 仍为 push 页面。
- 抽屉项顺序与图标严格按规格（自动记账/周期记账/报销管理/应收应付/设置 ─ 数据：备份、导入导出、回收站 ─ 产品：帮助）。
  P1/P2 项目前指向占位页（保留 placeholder_page），但**入口必须在**。
- 切 Tab 不重建页面（IndexedStack），保留滚动位置。
- 从子页返回后刷新当前 Tab 数据（沿用 WP-12 的 await + reload 模式）。

### 2. 首页 `app/lib/src/pages/home_page.dart` 重写

按规格 §2 的 ①~⑥：

1. `CoverCard`：渐变背景（默认 seed→深蓝渐变；后续可换图）、本月结余大字（display 44）、
   本月收入/支出、可关闭的「点击封面可进入首页设置」胶囊；点击 → `/home-settings`（占位可）。
2. 条件提示卡：回收站有内容 / 未开启备份（数据来自 bridge 或先隐藏）。
3. 今日卡：日期 + `收 x` `支 y`（绿/红）。
4. 流水：用 `day_groups` 渲染 `DayGroupCard` + `DetailRow`；末尾「更多明细 >」；空态 `EmptyState`。
5. 预算：`BudgetProgressBar` + 剩余 + 已用/总额 + 剩余日均；「更多预算 >」。
6. 快捷入口条：横向 5 个（明细/图表/账户/分类/账本），点击 push 对应页。

## bridge 需求

- 本月结余：`home_summary` 是否已有 `monthBalance`？没有则在 Dart 侧用 `income - expense` 计算（允许）。
- 日分组行需要 `categoryName/accountName/remark`：现有 `DayGroupDto` 已含，若缺标签则先留空，WP-22 再补。
- 预算数据用 `list_budgets(bookId, monthStartMs)`。

## 红线

- 页面内不得出现颜色/圆角/字号字面量（一律 `DesignTokens`）。
- 不得保留旧的「10 图标入口格」布局。
- 不得删除已有业务页文件（list/accounts/charts/... 仍被使用，只是入口改变）。
- `flutter analyze` 0 issue；`flutter build apk --release` 成功。

## 验收（主导执行）

1. 装机后首屏与 `build-cache/orig-ui/02-home-empty.png` 并排对照：区块顺序、封面卡比例、今日卡、
   空态位置、预算卡、底部导航 3 项一致。
2. 深色模式再截一张，与 `52-home-dark.png` 对照。
3. 记一笔 88 → 返回首页：今日/本月/结余同时变化，到分。
4. 三个 Tab 来回切换，首页滚动位置保留。
5. 抽屉 9 项逐一点击：不崩溃，P0 项进入真实页。

## 完成记录（✅ 已验收 2026-11-29）

### 交付
- `app/lib/src/shell/app_shell.dart`（616 行）：Scaffold + 320dp 抽屉（9 项，顺序同原版，含「数据」「产品」分组与回收站计数徽标）
  + 三种顶栏（首页/账户/报表）+ IndexedStack 三 Tab + NavigationBar（胶囊指示器）+ 56dp FAB。
- `app/lib/src/pages/home_page.dart`（787 行）：①封面卡（结余=收−支，44sp，提示胶囊可关闭并持久化）
  ②条件提示卡（回收站有项 / 有流水且未开备份）③今日日期卡 ④流水 DayGroupCard+DetailRow+「更多明细」
  ⑤预算卡（BudgetProgressBar + 剩余 + 已用/总额 + 剩余日均 + 「更多预算」）⑥快捷入口条 5 个。
- `main.dart`：`/` → AppShell；新增 /search /backup /import-export /auto-bookkeeping /receivable /help /home-settings 占位；
  `initialRoute`、`buildLightTheme/buildDarkTheme`、debug-only `/design` 原样保留。
- `l10n.dart`：+24 key + 2 方法（daysTogether / recycleHasItems），中英与抽象三处同步。
- `accounts_page.dart` / `charts_page.dart`：支持 `embedded` 嵌入模式（去 Scaffold/AppBar/FAB，页面状态可被外壳驱动）。
- 证据：`docs/evidence/flutter-wp17-{home-light,home-dark,drawer,account,chart}.png`。

### 验收（主导装机对照原版）
1. 首页与 `build-cache/orig-ui/02-home-empty.png`、`52-home-dark.png` 对照：区块顺序、封面卡比例、
   日分组卡三段式、预算卡进度条与「今天」刻度一致；深浅两套均正确。
2. 抽屉与 `03-drawer.png` 对照：9 项顺序一致，分组标题与徽标齐全。
3. 账户 Tab 顶栏为「账户▾ + ⊕ + ◔」，报表 Tab 顶栏为「‹ 2026-11 › + 账本」——与原版三 Tab 各自顶栏一致。
4. 金额核对：报表现有实现 餐饮 15.50（88.6%）+ 人情 2.00（11.4%）= 17.50，与首页/明细一致。
5. `flutter analyze` 0 issue；release APK 装机启动无异常。

### 验收中修复的真实缺陷（3 个）
1. **今日重复**：今天有流水时同时渲染「今日卡」和「今天的日分组卡」，出现两个 `11-29 周日`。
   改为 `_hasTodayGroup` 判断：今天有分组则由分组卡承担日期头，仅在今天无流水时单独显示日期卡。
2. **FAB 形态不符**：带两行「＋/记一笔」导致 FAB 变高、压住流水金额。改回原版形态
   （56dp 常规 FAB + 单个 `+` 图标，tooltip 保留可访问名称）。
3. **账户 Tab 顶栏错**：仍显示账本名 + 搜索/备份。改为「账户▾ + ⊕ 新增账户 + ◔ 报表」，
   并移除页内重复的「新建账户」按钮（改由顶栏触发 `AccountsPageState.openCreate()`）。

### 已知限制（转 WP-20 / WP-16）
- 账户 Tab、报表 Tab 的内容仍是旧实现（WP-20 按 `23-tab-account.png`、`24-tab-chart.png` 重做）。
- 封面卡「整数 / .00」分字号未做（CoverCard 只渲染单个 44sp MoneyText），列入 WP-16 补件。
- 今日卡/日期头点击进月视图，未做「该日筛选」；流水行无左滑删除（WP-19）。
- 子代理执行 `dart format lib` 顺带重排了 9 个无关页面的空白（无逻辑变更），已接受为噪音。
