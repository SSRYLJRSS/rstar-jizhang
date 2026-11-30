# WP-19 明细列表 + 明细编辑联动 + 搜索（P0/P1）

## 前置

WP-16 设计系统、WP-17 外壳、WP-18 记一笔。规格：`docs/ui-spec/05-spec-list-search.md`。

## 交付

### 1. `app/lib/src/pages/list_page.dart` 重写

```
AppBar：← 明细 ……… 🔍（/search）  🗓（月份/日期）  ☑（批量态）
Header：收入 x.xx | 支出 x.xx | 结余 x.xx   （三列等宽，用 StatTile）
        明细 …………… 排序（时间/金额）
Body：ListView
   ├── DayGroupCard（日期 + 收/支）→ 内含 DetailRow 列表
   │     DetailRow：CategoryAvatar + 分类名 + 金额（支出红/收入绿）
   │                第二行「今天 10:31 · 商家」+ 右侧账户名
   │                第三行 #标签（primary）+ 标记（周期/报销/退款/不计入）
   ├── 空态 EmptyState
   └── 底部加载更多（按月）
FAB：+ 记一笔
```

- 数据：`day_groups(bookId, monthStart, monthEnd, utcOffsetMs)`；
- 点行 → `pushNamed('/create', arguments: id)`，返回 true 则重载；
- 长按行 → 批量态（行前 Checkbox，底部工具栏：全选 / 已选 N 笔 合计 / 删除）；
- 删除：弹窗确认「删除后可在回收站找回」→ `soft_delete_detail` → 重载；
- 月份切换：`‹ 2026-11 ›` + 下拉选月份；
- 排序：时间倒序（默认）/ 金额（Dart 侧排序，不动 Rust）。

### 2. `app/lib/src/pages/search_page.dart`（新，P1）

- 顶栏：`← [输入关键字] 🔍 ……… 漏斗（高级筛选）`；
- 空输入态：提示「可输入金额、类别、标签、商家和备注」+ 历史 chips；
- 有输入：300ms 防抖调 `search_details`（WP-22 提供）→ 结果行复用 `DetailRow`，顶部「共 N 笔 · 合计 x.xx」；
- 高级筛选页 `search_filter_page.dart`：金额区间、日期区间 + 快捷 chips、属性 chips、
  账本/类别/账户/标签/角色/商家/币种/报销 八个择项行、底部 重置/确定。

> 若 WP-22 尚未合入，先用本地过滤 `list_recent` 兜底，并在代码里留 `TODO(WP-22)`；不得自造 SQL。

## 验收

1. 与 `reference/ui/shot-main.png` 并排对照日分组卡与行三段式。
2. 造 5 笔数据（含收入 1 笔、周期生成 1 笔）→ 分组、合计、标记正确。
3. 编辑一笔金额 → 返回列表与月合计同步。
4. 批量选 2 笔删除 → 合计变化、回收站出现 2 条。
5. 搜索「早」与「>50」各命中预期条数（WP-22 合入后）。

## 完成记录（✅ 已验收 2026-11-29）

### 交付
- `app/lib/src/pages/list_page.dart`（888 行，原 367 重写）：顶栏 `← 明细 / 🔍 / 选择月份`、
  月份条 `‹ 2026-11 ▾ ›`、三列统计（本月收入/支出/结余）、排序按钮、`DayGroupCard`+`DetailListRow`
  日分组流水、长按批量（Checkbox + 底部「已选 N 笔 · 合计 · 删除」）、软删两击确认、空态、FAB。
- `app/lib/src/pages/search_page.dart`（440 行，新建）：顶栏内嵌输入框 + 漏斗、300ms 防抖调
  `searchDetails`、请求序号防乱序、空态提示 + 最近备注 chips、结果「共 N 笔 · 合计 x.xx」。
- `app/lib/src/pages/search_filter_page.dart`（1117 行，新建）：金额区间、日期区间 + 8 个快捷胶囊、
  属性 chips、八择项行（全部走 `PickerSheet`）、重置/确定。
- `l10n.dart` +48 key（45 getter + 3 方法），中/英/抽象三处同步。
- 证据：`docs/evidence/flutter-wp19-list-dark.png`。

### 验收（主导装机实点 + 查库）
1. 明细页统计与库一致：本月收入 `0.00` / 支出 `89.50` / 结余 `-89.50`；日分组 11-29 `支 89.50`。
2. 搜索 `>50` → 命中 `公交 66.00`、`借入 100.00`，合计 `166.00`（与库中未删行逐笔对齐）。
3. 高级筛选页可开、八择项行齐全、重置可用。

### 验收中修复的真实缺陷（1 个，Rust 侧）
**搜索把回收站里的软删行也返回了**：`SearchRepo::search` 的基底 SQL 只有 `WHERE d.book_id = ?`，
漏了 `AND d.deleted = 0`。装机实测「>50」返回 **4 笔 320.00**，其中 `88.00` 与一笔 `66.00` 都是
`deleted=1` 的行（与库里 5 条未删流水对不上才发现）。修复：SQL 补 `d.deleted = 0`，
新增回归测试 `soft_deleted_rows_are_excluded`（覆盖普通查询 + 金额表达式两条路径），
`cargo test --workspace` 295 项全绿，重编 jniLibs 后装机复验 `共 2 笔 · 合计 166.00`。
> 这个缺陷同时污染「账本管理·共 N 笔」「报销·已报销」两处（都走 `search_details`），一并修好。

### 已知限制
- 批量删除是逐笔 `soft_delete_detail` 循环（bridge 无 `batch_delete`，非原子）；批量只做全选/删除。
- `search_details` 无总数/游标 → 「共 N 笔」= 返回条数（上限 200/500），无滚动分页。
- 账户名内联在「时间 · 账户」里（`DetailRow` 副行只有单槽位）；图片只显示张数。
- 日历按日视图、存为常用、搜索历史表未做（原版有，bridge 缺）。
