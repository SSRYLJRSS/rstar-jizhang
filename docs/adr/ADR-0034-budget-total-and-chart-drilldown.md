# ADR-0034：预算总额口径与图表明细下钻

- 状态：接受（2026-11-30）
- 相关：RP-32 / N08 / N09

## 背景

1. 预算页/首页把命中同一支出的多行 `spentCents` 相加（总预算 + 一级预算 +
   二级预算），一笔 3000 分支出会显示为 6000；无 `kind=0` 时把嵌套的分类
   限额相加同样会重复。
2. 图表子类聚合以「分类名」为 key，同名不同组会被合并；点击图表只跳明细页，
   分类与时间窗口参数被路由忽略。

## 决策

1. **已支出只聚合一次**：`list_budgets` 新增 `month_spent_cents`，对当月
   `detail_type=EXPENSE` 且 `not_include=0` 的明细直接求和，不再按预算行相加。
2. **总预算只认 kind=0**：新增 `has_total_budget`/`total_limit_cents`。
   - 有 `kind=0`：总额 = 总预算限额，已支出 = `month_spent_cents`；
   - 无 `kind=0`：**不展示合并总额**，只展示已支出，并提示「未设置总预算，
     按分类预算展示，不合并总额」。这样既不改写用户数据，也不产生假总额。
   - 是否在创建/编辑时禁止祖先+后代重叠，作为后续产品决策；本 ADR 不代替。
3. **12 个账单月桶**：继续由 Dart `CalendarWindows.lastBillingMonths` 生成
   显式窗口，`expense_trend_windows` 逐窗口聚合；月起算日非 1 时允许跨 13 个
   自然月，保证当前账单月不丢。
4. **图表 key 用 id**：`ChartCategoryDto` 增加 `group_id`/`category_id`；
   Dart 子类聚合同样以 `(group_id, category_id)` 为键，杜绝同名合并。
5. **下钻真实过滤**：图表点击把 `groupId`/`categoryId` + 当前账单月窗口传给
   `/list`；`ListPage` 据此过滤日/月行并重算合计，月份窗口取传入的
   `startMs`，不再忽略 arguments。

## 后果

- 嵌套预算场景不再重复计数；无总预算时用户看到的是真实已支出而非假总额。
- 图表合计、明细页合计与首页同窗口合计使用同一聚合口径。
- 图表下钻依赖分类 id；历史数据中分类被软删仍按 id 过滤（名称留空走「未分类」）。
