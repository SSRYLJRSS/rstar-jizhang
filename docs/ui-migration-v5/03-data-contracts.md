# 03 · 数据、接口、状态与统计合同

本文件是 UI 迁移中的业务防错清单。任何视觉需求都不能覆盖本文件。

## 1. 公共边界冻结

本迁移包默认只允许读取/调用现有接口：

| 能力 | 当前接口或来源 | UI 责任 |
|---|---|---|
| 当前数据库/账本 | `ensureDb()`、`listBooks()`、`switchBook()`、`insertBook()` | 展示、切换和真实新增，不改存储 |
| 首页汇总 | `homeSummaryWindow(...)` | 传同一账单月的 day/month 四个显式边界 |
| 最近记录 | 当前首页使用 `dayGroupsWindow` + Dart 固定 3 个日分组；`listRecent` 存在但首页未用 | 不伪造成 3/5/8 可配置记录数 |
| 全量窗口记录 | `dayGroupsWindow(...)` | 六维构成、日柱的展示层聚合输入 |
| 月汇总与趋势 | `chartSummary(...)`、`expenseTrendWindows(...)` | 使用显式窗口，不传 0 占位 |
| 分页明细与全量搜索合计 | `searchDetailsPage(...) -> SearchPageDto` | `rows` 为当前页；`totalCount/totalAmountCents` 为同条件全量结果 |
| 统一保存 | `saveDetailFull(input: DetailSaveInput)` | 新增/编辑/再记/草稿共用；ADR-0081 后 `DetailSaveInput` 无标签/商家/分摊金额字段，仅 `counterpartyMemberId`（借贷对方） |
| 借贷对方与成员 | `list_members`/`save_member`/`delete_member`；`DetailDto.counterpartyMemberId/Name/Deleted`；`DetailSaveInput.counterpartyMemberId` | 成员只服务借贷对方；有 live 成员账本新建/清空/切换 BORROW 必选 live 同账本成员；旧已删对方显示已删除且未改可保存；非借贷传对方 id 拒绝；组合借贷禁止（ADR-0081） |
| 迁移预检/确认（v12） | `get_migration_preview(dir)`、`confirm_migration(dir, confirm_token)`；`AppInfo.pendingMigration`；`MigrationPreviewDto.cleanup_items`/`announcement_required`/`combo_split_details` | 旧库有数据变化时根级阻塞公告列出删除/清理分类与名称（不限分摊用户）；零变化静默迁移；确认传 token |
| 旧备份恢复 | `inspect_restore_backup`/`restore_backup(...confirm_token)`、`inspect_bundle`/`confirm_rstar_restore`、`inspect_ledger_restore`/`commit_ledger_restore(...confirm_token)` | 先沙箱预检展示迁移公告，确认后 token 提交；失败/变化回滚原版本、不换库、不 bump epoch |
| 偏好 | `getConfig/setConfig` | 只存 UI 显示偏好 |
| 悬浮窗数据 | `nativePanelData(draftId)` 返回的 panel_json、分类树和 `groupName` | 原生只读和渲染 |
| 悬浮窗入账 | `nativeConfirmDraft` / `nativeDiscardDraft` → Rust | 不在 Kotlin 重写 |

`app/lib/src/rust/api.dart` 是生成边界，不是手写业务文件。不得为本任务直接编辑。

若执行者认为必须增加 Rust 聚合、分页参数、DTO 字段或新索引：停止该部分，提交 ADR、性能证据和兼容方案，等用户确认。不得先改代码再补文档。

### 1.1 已核验的真实名称速查

以下来自基线 `1e3d6646...` 的真实 Dart 包装与组件。HEAD 变化时先重新 grep；不得修改 `api.dart` 来迁就本文。

| 名称 | 真实参数/返回或现状 |
|---|---|
| `homeSummaryWindow` | `bookId/dayStartMs/dayEndMs/monthStartMs/monthEndMs`；返回 `HomeSummary` |
| `listRecent` | `bookId/startMs/endMs`；Rust 截断前 50 条；当前首页未调用 |
| `dayGroupsWindow` | `bookId/startMs/endMs/year/month/utcOffsetMs`；返回 `MonthDetailDto.days -> DayGroupDto.rows` |
| `chartSummary` | `bookId/startMs/endMs/utcOffsetMs`；返回 `ChartDto` |
| `expenseTrendWindows` | `bookId/windowStarts/windowEnds`；返回 `Int64List`，只优化支出序列 |
| `searchDetailsPage` | `bookId/keyword/filter: SearchFilterDto/limit/offset`；返回 `SearchPageDto` |
| `SearchPageDto` | `rows/hasMore/totalCount/totalAmountCents`；没有收入/支出分项 |
| `saveDetailFull` | 唯一命名参数 `input: DetailSaveInput`；ADR-0081 后含 `counterpartyMemberId`（无 `tagIds/shopId/memberShares`） |
| `list_members` / `save_member` / `delete_member` | 成员 CRUD；默认标记可编辑、任意成员软删；`list_detail_members/set_detail_members` 已删除 |
| `listAccountsFull` | `bookId`；返回 `AccountsPageDto` |
| `listBooks` / `switchBook` | 账本列表 / `switchBook(bookId)` |
| `insertBook` | `name/monthStart/currencyId`；创建后自动切到新账本 |
| `getConfig` / `setConfig` | 分别是 `getConfig(key)`、`setConfig(key, value)` |
| `CalendarWindows` | `billingMonthAt/shiftBillingMonth/lastBillingMonths/civilYear` |
| `AutoPanel` | 状态名 `categoryId/accountId/targetId`；`show/dismiss/save/discard/closePicker`；服务为 `RstarAccessibilityService.java` |
| `nativePanelData` / `nativeConfirmDraft` / `nativeDiscardDraft` | 现有 JNI 名称；取消走 discard，存草稿走直接 dismiss，保存走 confirm |
| `PickerSheet<T>` | 唯一通用选择 Sheet，位于 `design/components/picker_sheet.dart` |
| `CategoryPickerSheet` | 记一笔分类选择入口，位于 `pages/create/category_picker.dart` |
| `_BookFormSheet` | `books_page.dart` 内私有账本表单；首页复用需先提取公共 widget |

## 2. 时间与账期

### 2.1 通用规则

- 时间边界使用本地日历计算，接口传整数毫秒。
- 所有窗口都是 `[startMs, endMs)`：包含起点，不包含终点。
- 禁止 `startsWith('YYYY-MM')`、按字符串月份过滤正式数据。
- 不用 UTC 日期直接代替本地账单日；跨零点、月末和月初起点必须测试。
- 当前账本与月初起点来自 `ensureDb()` 返回的 `AppInfo.bookId/monthStart`。

### 2.2 月模式

当前期间：

```text
window = CalendarWindows.billingMonthAt(anchorMs, appInfo.monthStart)
periodStart = window.startMs
periodEnd   = window.endMs
```

上一期/下一期：`CalendarWindows.shiftBillingMonth(currentWindow, dir, appInfo.monthStart)`。

逐月趋势：

- 6/12 指最近 6/12 个**账单月**。
- 用 `CalendarWindows.lastBillingMonths(currentWindow, count, appInfo.monthStart)` 生成窗口。
- 支出可复用 `expenseTrendWindows(bookId: bookId, windowStarts: windowStarts, windowEnds: windowEnds)`；收入/支出/结余并列时，对每个显式窗口调用 `chartSummary(bookId: bookId, startMs: startMs, endMs: endMs, utcOffsetMs: offset)`，不得传入年月参数或 0 占位。
- 12 个账单月可能触及 13 个自然月，这是合法结果，不得改成自然月字符串。

首页、明细、月报表、月预算都使用相同的 `TimeWindow`。

### 2.3 年模式

年度标题是自然年，因此采用：

```text
window = CalendarWindows.civilYear(anchorDate.year)
yearStart = window.startMs  // 当年 1 月 1 日 00:00 本地时间
yearEnd   = window.endMs    // 次年 1 月 1 日 00:00 本地时间（不含）
```

- 年汇总调用 `chartSummary(bookId: bookId, startMs: window.startMs, endMs: window.endMs, utcOffsetMs: offset)`。
- 上年比较读取上一自然年的同名显式窗口。
- 年度 12 个点使用当年 12 个**自然月** `[DateTime(y,m,1), DateTime(y,m+1,1))`，使点合计与年度窗口一致。
- 不把 12 个账单月拼成“2026 年”，否则可能包含上年 12 月或次年 1 月且与年度总计不一致。
- 年度界面明确按自然年；如果未来要“账本财年”，另立产品需求和 ADR。
- 年模式不显示月预算和每日支出，不把月预算乘 12。

### 2.4 每日支出

月模式内每个自然日：

```text
dayStart = 本地当天 00:00
dayEnd   = 本地次日 00:00
```

只累计 `detailType == 0`（支出）且 `includeInBudget == true` 的记录。窗口查询负责账本与软删范围，但 `dayGroupsWindow` 的明细行仍需按 `includeInBudget` 过滤。点击日期必须把同一 `dayStart/dayEnd` 传入 `/list` 的显式窗口筛选。

## 3. 收支过滤与不变量

窗口 API 负责账本、显式窗口与软删范围；对 `DetailDto` 自行聚合时，Dart 仍必须同时检查 `includeInBudget == true` 和 `detailType`（0 支出、1 收入）：

- 收入、支出进入对应汇总。
- 转账单列，不进入收入、支出、结余、构成、趋势或预算。
- 借贷与系统类不进入普通收支图表。
- 结余 = 收入 − 支出。
- 金额始终为整数分；不使用 double 累加。
- 删除、恢复、编辑、自动入账后，所有相关窗口重新读取或失效缓存。

每月必须满足：

```text
home.expense == list.month.expense == chart.month.expense == budget.expense
home.income  == list.month.income  == chart.month.income
balance      == income - expense
```

搜索页另行核对同条件的 `SearchPageDto.totalCount/totalAmountCents` 为全量结果。它没有收入/支出分项，`totalAmountCents` 不得硬套成 expense/income，也不得与上述收支等式强行比较。

若不相等，先查窗口、类型、软删、not_include 和缓存，不用 UI 强行改数字。

## 4. 三维构成聚合（ADR-0081）

### 4.1 输入

对当前月/年窗口调用 `dayGroupsWindow`，遍历返回 `MonthDetailDto.days`，再展开每个 `DayGroupDto.rows`。该接口按显式 `[startMs,endMs)` 返回完整记录，不能用分页列表的前 200/300 条代替。`year/month` 参数按接口用于结果元数据；实际过滤与分组仍以显式窗口和本地日键为准，年视图不得把该元数据误当成只取某一个月份。

为减少重复字典请求，同一账本会话缓存：

- 支出/收入分类树。
- 账户列表。

账本切换或字典编辑返回后必须失效缓存。

### 4.2 维度定义

schema v12（ADR-0081）后标签、成员分摊、商家已退场，报表只有三维：

| 维度 | 每条支出记录的归属 | 空值桶 | 占比分母 | 钻取 |
|---|---|---|---|---|
| 大类 | `groupId` 对应一级分类 | 未设置分类 | 普通支出总额 | `/list` 的 `groupId` |
| 小类 | `categoryId` 对应二级分类 | 未设置分类 | 普通支出总额 | `categoryId` |
| 账户 | `accountId` | 未设置账户 | 普通支出总额 | `accountId` |

重要：

- 不存在的标签/成员/商家维度与聚合分支不得保留或伪造；借贷/转账/系统行不进普通支出构成。
- 字典中找不到历史 id 时保留“已删除/未知项（id 不暴露在用户文案中）”桶，不静默丢弃。

### 4.3 排行、其他与百分比

1. 金额桶按金额降序；同金额按稳定 id/名称排序，保证重建后不跳动。
2. 默认取前 5，剩余合并“其他”；展开可查看全部。
3. 单归属维度占比分母为支出总额；多归属维度分母为全部归属桶之和。
4. 百分比只在分母 >0 时计算；空态显示 0 个桶，不画 0/0 环。
5. 整数百分比总和为 100。前 N−1 项正常四舍五入，最后一项吸收 `100 − 已显示项之和`；必须有边界测试，若出现负数则修正算法而不是硬截显示。
6. 排行和环图消费同一列表，不允许各自过滤。

### 4.4 空值桶钻取

`SearchFilterDto` 的 0 通常表示“不限制”，不能直接表达“tagIds 为空”或“shopId 为 0 且要求只看空值”；该 DTO 也没有独立的收支类型字段。因此报表不要借用全局搜索页拼凑钻取。

- 沿用当前报表 → `/list` 的入口，扩展 ListPage 的 Dart 路由参数与 `_filterMonth` 本地谓词。
- 普通有效 id 使用对应字段比较；空值桶使用显式 `emptyDimension`（`group`/`category`/`account`），不能用 0 混淆“不限制”。
- 标签/成员/商家维度与参数已删除，旧路由参数忽略。
- 所有钻取都在同一完整窗口记录上过滤，并重新计算收入/支出/结余；标题标注当前条件。
- 如果未来要求服务端分页处理超大年窗口，需另立 ADR 扩展查询合同。

## 5. 钻取合同

沿用当前 `/list` 路由。为兼容现有分类钻取，ListPage 可继续接受旧 Map key，并增加以下纯 Dart 参数（不属于 FRB DTO）：

```text
bookId        = 当前账本
startMs/endMs = 当前月、年或日的显式窗口，二者都必须 >0
title         = 用户可读条件
detailType    = 0 支出或 1 收入
groupId/categoryId/accountId = 当前有效单值桶，0 表示未指定
emptyDimension = 空字符串，或 group/category/account 之一
```

ListPage 行为：

1. 有显式 `startMs/endMs` 时必须原样调用 `dayGroupsWindow`，不能再用起点反推出账单月而丢失年/日窗口。
2. `bookId` 缺省才回退当前 `ensureDb().bookId`；有值时使用传入账本。
3. `_filterMonth` 先应用 `includeInBudget` 与 `detailType`，再应用维度和空值谓词。
4. 汇总和日小计从过滤后的完整窗口记录重算，不使用未过滤的 MonthDetailDto 总计。
5. 编辑/删除返回后使用同一查询重新加载。

全局 `SearchFilterDto + SearchPageDto` 继续服务搜索/高级筛选，不把不存在的 `type` 字段塞进去，也不新造 `DetailSearchArgs`。搜索页只有全量笔数与单一 `totalAmountCents`，不要承诺三分量汇总。

验收：

- 年度钻取仍保留完整自然年窗口。
- 月趋势点击保留对应账单月。
- 年趋势点击保留对应自然月，不要误用账单月。
- 日柱只显示对应日的支出。
- 标签/成员使用“任一命中”语义，与聚合一致。
- 返回报表后保留期间、维度、排行/占比和滚动位置。

## 6. 自定义报表偏好

只使用现有 configs。key 一经实现不得随意改名；缺失或非法值回退默认。

| key | 允许值 | 默认 |
|---|---|---|
| `ui_report_period_mode` | `month` / `year` | `month` |
| `ui_report_summary_visible` | `0` / `1` | `1` |
| `ui_report_budget_visible` | `0` / `1` | `1` |
| `ui_report_expense_visible` | `0` / `1` | `1` |
| `ui_report_trend_visible` | `0` / `1` | `1` |
| `ui_report_compare_visible` | `0` / `1` | `1` |
| `ui_report_daily_visible` | `0` / `1` | `1` |
| `ui_report_income_visible` | `0` / `1` | `1` |
| `ui_report_trend_metric` | `expense` / `income` / `balance` | `expense` |
| `ui_report_trend_chart` | `bar` / `line` | `bar` |
| `ui_report_trend_months` | `6` / `12` | `6` |
| `ui_report_breakdown_view` | `rank` / `donut` | `rank` |

规则：

- 这些是显示偏好，不是账务数据，不进入备份格式变更或账单 DTO。
- 设置页写入成功后才显示已保存；失败恢复开关并提示。
- 年模式只在 UI 隐藏预算/每日卡，不修改用户保存的开关。
- 读取可并行，写入避免并发覆盖；同一页面的开关以最后一次成功写入为准。
- 重启后恢复偏好；Demo 会话状态不算持久化证据。

首页当前真实相关 configs 键为 `home_cover_hint_hidden` 与 `auto_backup`，均不是最近记录条数或预算显隐配置。`home_recent_n`、`home_show_budget` 在 Flutter 工程中不存在；首页最近记录固定为 3 个日分组，`/home-settings` 为占位页。本迁移不新增这些同义键、不实现首页显示设置；如用户以后需要 3/5/8 或预算显隐配置，另立需求。

## 7. 加载、缓存和竞态

每次加载生成 key：

```text
bookId + periodMode + anchor + startMs + endMs + dataRevision
```

要求：

- 切换期间/账本后递增 generation；只有最新 generation 能 `setState`。
- 旧请求失败不能覆盖新期间的成功内容。
- 加载期间不显示上一期间的数字冒充当前结果；可保留版式骨架。
- 趋势请求有界并发，建议最多 2～3 个窗口请求；不一次发出 24 个无控请求。
- 字典、窗口汇总和趋势分别缓存；记一笔/编辑/删除/恢复/自动入账后增加 dataRevision 或清空对应缓存。
- 页面 dispose 后不再更新状态。

## 8. 保存、草稿和多账本

### 8.1 记一笔

- 所有档位构造同一 `DetailSaveInput`，调用 `saveDetailFull`。
- UI 校验不能代替 Rust 校验，也不能削弱 Rust 校验。
- 保存失败保留草稿；成功后才清状态/返回。
- 再记只重置规定字段；自动草稿不绕过统一保存。
- ADR-0081：支出/收入不写任何成员关联；借贷「对方」是单选 live 同账本成员（有 live 成员必选，旧已删对方未改可保存，`counterpartyMemberId: 0` 清除）；非借贷传对方 id 拒 `MEMBER_ERR:counterparty_not_allowed:`；组合账户禁止借贷（`combo_loan_not_allowed`）；借贷带对方切非借贷仅确认后传 `Some(0)` 同步清除。旧已删对方文案用 `memberDeletedLabel(name)`。
- 跨账本转移本地预检按 `DetailDto.counterpartyMemberId` 与 Rust 同口径：BORROW 带对方（含旧删）提示 `transferMember`（`TRANSFER_ERR:unsupported_member:`）；无对方且目标账本有 live 成员提示 `transferCounterpartyRequired`；目标无 live 可迁移。

### 8.2 多账本

- 所有读取显式带当前 `bookId`，不依赖“上次打开页面”的隐式账本。
- 新账本用 `insertBook` 真实创建，初始应为空流水。
- 切账本后首页、明细、报表、预算和分类字典全部刷新。
- 账户与资产遵循当前接口的账本归属，不把另一账本静态账户复制过来。

### 8.3 自动悬浮窗

- 原生只保存当前输入状态和调用现有命令。
- 保存期间防双击；失败不关窗。
- 取消、存草稿、保存是三个不同语义，不可都映射成关闭。
- 服务/窗口重建不生成新草稿、不重复入账。

## 9. 资产趋势边界

当前余额只代表当前快照。没有真实历史快照序列时：

- 可以展示当前资产/负债构成。
- 必须隐藏历史折线或显示真实空态。
- 不以流水反推期初，不用随机数补齐，不把当前余额复制成过去 12 个月。

## 10. 数据验收最小用例

建立专用合成账本，至少包含：

1. 普通收入 8,900.00、普通支出 2,405.00，核对结余 6,495.00。
2. 月初起点非 1 日的跨月账单月。
3. 一笔转账、一笔带对方借贷、一笔无对方借贷（无 live 成员账本）、一笔软删、一笔 `not_include=true`。
4. 一笔有账户支出、一笔未设置账户支出（三维构成空值桶）。
5. 一个已软删成员被旧借贷引用，显示已删除且未改可保存。
6. 一个长名称账户。
7. 自然年首尾边界记录。
8. 超 12 个小类的大类和超过一页的明细。
9. 旧 v11 升级样本：含真实分摊、单默认全额、旧 BORROW 组合组、标签/商家/旧预算/保存筛选/模板/auto_maps，核对预检公告清单与迁移后 v12 结果。

逐页核对总量、桶量、钻取条数和恢复后的变化。任何不一致都必须回到数据合同定位。
