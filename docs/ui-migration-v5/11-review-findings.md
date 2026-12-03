# 11 · 迁移指导书独立审查发现与修改建议

> 状态：2026-12-01 已据本报告完成指导书修订；本文件保留历史审查证据，不再作为当前接口或功能事实来源。当前合同以同目录 `00～10` 修订版为准。
> 二次交叉复核另修正了 `categoryId/discard/dismiss`、`RstarAccessibilityService.java`、原生四列现状、证据路径与各卡文案权限；下文旧名称和旧描述仅为历史证据。
>
> 性质：只读审查报告。本文件**不修改**任何现有指导书；所有建议需用户确认后另行落地。
>
> 审查日期：2026-11-30。审查对象：`docs/ui-migration-v5/` 全部 12 份文档 + ADR-0037 + 根 AGENTS 改动。
>
> 核验方式：逐份通读正文，并对照真实代码（`app/lib/src/rust/api.dart`、`calendar.dart`、`main.dart`、各页面、`tokens.dart`、`picker_sheet.dart`、`AutoPanel.kt`、`docs/adr/` 全部 37 份 ADR 标题与正文）逐项核实。
>
> 严重度定义：**P0 = 执行 AI 照做会卡死、造假日接口或越权实现新功能；P1 = 事实错误但可自行纠偏；P2 = 表述不精确或结构优化。**

## 0. 总体结论

体系结构是好的：执行卡闭环、停止条件、数据合同、反模式清单、提示词分层都齐全，方向不需要推翻。

但存在**一批系统性事实错误**，集中在三类：

1. **ADR 编号张冠李戴**（把日历、分页、自动记账的决策编号全部记错）。
2. **引用了不存在的 API / 配置键 / 组件类名**（`searchDetailTotals`、`home_recent_n`、`AppBottomSheet` 等）。
3. **把未实装的占位页当成真实功能**（应收应付、帮助、首页显示设置）。

对"智力较低、严格照文档执行"的 AI，这些错误不是小瑕疵：它会找不到函数后自行编造、或把占位页当需求去实现新功能（越权）。**建议先修完 P0 再发给执行 AI。**

---

## A. P0 · 必须修正的事实错误

### A1. ADR 编号系统性错位（影响 6+ 处）

真实 ADR 主题（已逐份核对 `docs/adr/` 文件标题）：

| 编号 | 真实主题 |
|---|---|
| ADR-0020 | auto-overlay（自动悬浮窗） |
| ADR-0021 | accessibility-filter（无障碍过滤） |
| ADR-0023 | **alipan-builtin-client（阿里云盘内置客户端）** |
| ADR-0024 | overlay-category-picker（悬浮窗分类选择） |
| ADR-0026 | **opening-balance-baseline（账户期初余额基线）** |
| ADR-0027 | **local-calendar-windows（本地日历窗口 / 账单月）** |
| ADR-0028 | unified-detail-save（统一保存） |
| ADR-0029 | auto-event-identity（自动事件幂等） |
| ADR-0030 | **validated-backup-restore（备份恢复校验）** |
| ADR-0031 | **non-rmb-ledger-gate（非人民币账本门控）** |
| ADR-0032 | **cycle-host-calendar（周期宿主日历）** |
| ADR-0033 | **detail-options-persistence（明细选项持久化）** |
| ADR-0034 | budget-total-and-chart-drilldown（预算与图表钻取） |
| ADR-0035 | **pagination-and-member-shares（分页全量合计与成员分摊）** |
| ADR-0036 | release-entry-gating（release 入口门控） |

指导书中的错误引用：

| 位置 | 现文（错） | 应改为 |
|---|---|---|
| README §3 | “ADR-0023/0028：统一 saveDetailFull” | ADR-0028（0023 是云盘客户端，与保存无关） |
| README §3 | “ADR-0026：真实账单月…月初起点 1～28” | ADR-0027；起点范围见 A9 |
| README §3 | “ADR-0029/0033：…分页、总计、查询/搜索口径” | 分页/全量合计是 ADR-0035；0033 是明细选项持久化 |
| README §3 | “ADR-0030～0033：自动草稿去重、幂等、事务确认和原生只读分类快照” | 自动相关是 ADR-0020/0021/0024/0029；0030～0033 分别是备份、非人民币门控、周期日历、明细选项，全部不对应 |
| 01 §7 | “ADR-0026/0034 的账期、预算与钻取合同” | ADR-0027/0034 |
| 04 UI-00 步骤 2 | 阅读清单 “ADR-0023/0024/0026/0028/0033/0034/0036/0037” | 改为 ADR-0020/0021/0024/0027/0028/0029/0034/0035/0036/0037 |
| 07 §5 UI-12 提示词 | “先读 ADR-0024、ADR-0030～0033” | ADR-0020/0021/0024/0029（0030～0033 与悬浮窗无关） |
| 09 §1 | “真实账期 calendar.dart + ADR-0026” | ADR-0027 |
| 09 §1 | “分页/全量合计 SearchPageDto/SearchTotalDto + ADR-0033” | ADR-0035；DTO 名见 A2 |
| 09 §1 | “自动草稿与幂等 ADR-0030～0033” | ADR-0029（及 0020/0021/0024） |
| ADR-0037 决策 5 | “月模式沿用 ADR-0026 的账单月” | ADR-0027 |

**风险**：执行 AI 被要求“先读 ADR-0030～0033 再改悬浮窗”，读到的却是备份/币种/周期决策，会得出完全错误的约束理解。

**建议**：修正全部编号，并在 README 或 00 增加一张“本包引用的 ADR → 主题”对照表（就用上表），让执行者可以自检。

### A2. `searchDetailTotals` / `SearchTotalDto` / `SearchFilterResult` 不存在

真实接口（`api.dart` 879–891 行、3088–3124 行）：

- 分页搜索：`searchDetailsPage(bookId, keyword, filter: SearchFilterDto, limit, offset)`。
- 返回 `SearchPageDto { rows, hasMore, totalCount, totalAmountCents }`——**全量合计就在这个 DTO 里**，没有独立的 totals 函数。
- 不存在 `searchDetailTotals`、`SearchTotalDto`、`SearchFilterResult` 任何一个名字。

错误出现位置：02 §4.1（“合计继续来自 searchDetailTotals”）、03 §1 表（“全量搜索合计 searchDetailTotals”）、03 §5（“SearchFilterDto + SearchFilterResult”）、04 UI-05 步骤 3、05 §2.2、09 §1/§3。

**建议**：全部改为“全量合计来自 `searchDetailsPage` 返回的 `SearchPageDto.totalCount/totalAmountCents`（ADR-0035）”；删除 `SearchFilterResult` 字样。

### A3. `home_recent_n` / `home_show_budget` 配置键不存在；首页最近记录语义也不符

核验结果：

- 全 `app/lib`  grep 无 `home_recent_n`、`home_show_budget`、`recent_n`、`show_budget`。
- 首页真实现状：`home_page.dart` 69 行 `static const int _maxDayGroups = 3`，389 行 `days.take(_maxDayGroups)`——**固定取 3 个日分组，不是可配置 3/5/8 条记录**。
- “首页显示设置”路由 `/home-settings` 是 `PlaceholderPage`（main.dart 117–118 行，仅 debug 注册）。
- 首页真实存在的 configs 键只有 `home_cover_hint_hidden`、`auto_backup`（39/42 行）。

错误出现位置：02 §2.3（“N 使用现有 home_recent_n 3/5/8”）、03 §6（“首页继续使用现有 home_show_budget、home_recent_n，不得新建同义键”）、02 §10（“主题/首页显示…预算和最近条数即时生效”）。

**风险**：这是原版 egui App 的行为被误当成当前 Flutter 现状。执行 AI 会要么编造配置键，要么把“首页显示设置”当需求实现出来——两者都越权。

**建议**：改为“首页最近记录当前为固定 3 个日分组（`_maxDayGroups`）；本次迁移保持该行为，不新增配置键；`/home-settings` 是占位页，按 ADR-0036 处理，不实现新功能”。若用户确实想要 3/5/8 可配置，那是新需求，另立卡片。

### A4. 应收应付 / 帮助 / 首页显示是占位页，不是真实功能

核验结果（main.dart 113–119 行）：`/receivable`、`/help`、`/home-settings` 全部是 `PlaceholderPage`，且仅在 `kShowUnfinishedEntries`（debug/走查构建）注册，release 无路由。

错误出现位置：

- 02 §1 覆盖表把“应收应付”列为“抽屉现有入口…应收/应付、还款信息”真实能力。
- 02 §7.2 要求“应收应付保留对方、金额、还款日和说明”。
- 02 §10 要求帮助页有“真实 WebView 状态”。
- 04 UI-09 允许文件含“应收应付现有页面文件”——**该文件不存在**。
- 10-progress 页面台账把应收应付列为待验收真实页面。

**风险**：与 ADR-0036 直接冲突。执行 AI 可能为了实现“真实应收应付页”去写新业务功能，远超 UI 迁移授权。

**建议**：在 02 覆盖表和 09 增加明确的“未实装清单”：应收应付、帮助、首页显示设置当前为占位页；UI-09/UI-10 对它们**只做占位页视觉统一或原样保留**，不实现功能；release 保持无路由。04 UI-09 删除“应收应付现有页面文件”或改为“占位页（如调整样式）”。

### A5. `AppBottomSheet` 类不存在，真实类是 `PickerSheet<T>`

核验结果：`design/components/picker_sheet.dart` 16 行只有 `class PickerSheet<T> extends StatelessWidget`，全文件无 `AppBottomSheet`。

错误出现位置：00 §5.3（“弹层已用 AppBottomSheet”）、01 §3.3、04 UI-02 步骤 1、05 §2.2 测试表。

**建议**：全部改为 `PickerSheet`；若迁移中要给它加 safe area/键盘 inset 能力，写明是“扩展现有 PickerSheet”，不是“复用已有 AppBottomSheet 能力”（后者暗示能力已存在，未核实）。

### A6. 成员分摊模型描述失实，且遗漏 ADR-0035 的编辑一致性流程

核验结果：

- `DetailSaveInput.memberShares: List<MemberShareDto>?`（api.dart 2461 行）**存在**。
- `listDetailMembers(detailId)` / `setDetailMembers(detailId, shares)`（793–806 行）**存在**，注释明确“非空分摊的合计必须等于明细金额（分）”。
- ADR-0035 决策 4：编辑金额且未显式提交分摊时——单人分摊自动同步；**多人分摊返回 Invalid，必须打开成员编辑器重新确认**。

指导书问题：

- 00 §8.6 “现有模型只有成员 id”——失实，分摊金额模型存在（只是不在 `DetailDto` 行内，需按 detailId 另查）。
- 03 §4.2 “若用户以后需要‘分摊后报表’，这是新业务模型，必须另立设计和 ADR”——不准确：数据模型已有，缺的是批量读取性能（N+1 次 `listDetailMembers`）。多归属展示作为首版取舍仍然成立，但理由应改为性能与口径选择，不是“模型不存在”。
- **UI-04 完全没提 ADR-0035 的金额编辑/分摊一致性流程**。记一笔改版若动了金额提交或成员 chips 逻辑，很容易破坏“多人分摊改金额必须显式确认”的既有约束。

**建议**：
1. 修正 00 §8.6、03 §4.2 的措辞与理由。
2. UI-04 步骤与验证中增加：“编辑带多人分摊的明细金额时，保留现有 Invalid → 打开成员编辑器流程（ADR-0035）；单人分摊同步语义不变”，并在 05 增加对应回归用例。
3. 07 UI-04 相关提示词同步补充。

### A7. 搜索页“收入/支出/结余”汇总要求超出现有 API 能力

核验结果：`SearchPageDto` 只有单一 `totalAmountCents`（全量金额合计），当前 `search_page.dart` 也只显示“共 N 笔 · 合计 X”（523 行）。**任意筛选条件下，现有 API 无法给出收入/支出/结余三分量**。

02 §4.1 把“明细/搜索”合并要求“汇总卡只显示收入、支出、结余；与当前窗口和筛选一致”。对 `/list`（月窗口全量记录在 Dart 侧）可行；对搜索页（服务端分页 + 单合计）不可行——执行 AI 要么累加当前页（被 00 反模式禁止），要么改 API（被停止条件禁止），陷入死锁。

**建议**：分级表述——
- `/list` 明细页：收入/支出/结余三分量，从完整窗口记录本地计算。
- 搜索页：保持“全量笔数 + 全量合计”单合计（现状口径）；如未来要三分量，需另批 API 扩展（ADR-0035 的 WHERE 同款 COUNT/SUM 拆类型），不在本迁移内做。

---

## B. P1 · 事实错误但影响较小

### B1. `Tokens.tertiaryText` 不存在

01 §2.1 颜色表 Flutter 落点列写 `Tokens.tertiaryText`。`tokens.dart` 无此常量（文字色目前主要走 ColorScheme）。同表 `Tokens.expense/income` 实际是 `expenseLight/expenseDark` + `Tokens.expenseOf(context)`。

**建议**：落点列区分“现有 token（写真实名）”与“需在 tokens.dart 新登记的 token”，避免执行 AI 按名字找不到后自造字面量（违反 tokens.dart 头部纪律）。

### B2. 月初起点范围“1～28”错误

README §3 写“月初起点 1～28”。真实：`calendar.dart` 44 行 `monthStart.clamp(1, 31).clamp(1, daysInMonth(...))`；`insertBook` 注释“月起算日夹到 1..=31”；ADR-0027 为“clamp 到目标月最后一天”。

**建议**：改为“1～31，且 clamp 到目标月最后一天（ADR-0027）”。05 §2.1 期间窗口测试已含 28，建议补 29/30/31 与二月 clamp 用例。

### B3. 09 §2 原生快捷区现状描述不准确

09 写“原生快捷分类｜已有当前组、常用 12 个和‘更多’”。真实 `AutoPanel.kt`：快捷区是**扁平常用分类 chips（最近使用排序，最多 12）+「更多」**，没有“当前组”概念；完整列表是“搜索 + 按一级组展示”的单列表，不是双列。

**建议**：现状列改为“扁平常用 chips + 更多分组列表”；目标列（四列网格 + 大类切换 + 双列）不变。这影响 UI-12 的工作量估计——“大类横向切换”是新增交互，不是现有能力换皮。

### B4. 03 §1 “最近记录｜当前首页已有限量接口”表述含糊

仓库确有 `listRecent(bookId,startMs,endMs)`（api.dart 59 行，Rust 截断前 50 条），但**当前首页并未调用它**：`home_page.dart` 114 行走 `dayGroupsWindow`，再 Dart 侧 `days.take(3)` 日分组截断（见 A3）。

**建议**：写明“首页最近记录现状 = dayGroupsWindow + Dart 日分组截断（固定 3 组）；listRecent 存在但首页未用”，与 A3 的修正保持一致，避免执行者误以为存在 3/5/8 配置链路。

---

## C. P2 · 结构与防幻觉优化建议

### C1. 增加“真实接口速查表”（强烈建议）

本次审查发现的错误几乎全是“接口/键名/类名凭记忆写错”。建议在 03 开头加一张经核验的速查表，执行 AI 只允许从表里取名字：

```text
saveDetailFull(input: DetailSaveInput)            api.dart:204
homeSummaryWindow(bookId,dayStartMs,dayEndMs,monthStartMs,monthEndMs) → HomeSummary   api.dart:41
listRecent(bookId,startMs,endMs) → List<DetailDto>（Rust 截断前 50；首页当前未用）    api.dart:59
dayGroupsWindow(bookId,startMs,endMs,year,month,utcOffsetMs) → MonthDetailDto   api.dart:157
chartSummary(bookId,startMs,endMs,utcOffsetMs) → ChartDto                       api.dart:429
expenseTrendWindows(bookId,windowStarts,windowEnds) → Int64List                 api.dart:445
searchDetailsPage(bookId,keyword,filter,limit,offset) → SearchPageDto           api.dart:879
listAccountsFull(bookId) → AccountsPageDto                                      api.dart:277
listBooks() / switchBook(bookId) / insertBook(name,monthStart,currencyId)       api.dart:377–396
getConfig(key) / setConfig(key,value)                                           api.dart:845–850
listDetailMembers(detailId) / setDetailMembers(detailId,shares)                 api.dart:793–806
CalendarWindows.billingMonthAt / shiftBillingMonth / lastBillingMonths / civilYear   calendar.dart:82–118
PickerSheet<T>（唯一通用弹层）                    design/components/picker_sheet.dart:16
CategoryPickerSheet（记一笔分类弹层入口）          pages/create/category_picker.dart:30
_BookFormSheet（账本表单，私有，可提取）           pages/books_page.dart:548
```

### C2. 增加“不存在名字”负面清单（防幻觉）

在 00 或 07 总提示词中明确列出**本项目不存在、禁止调用/创建**的名字：

```text
searchDetailTotals、SearchTotalDto、SearchFilterResult、DetailUpsertArgs、
AppBottomSheet、Tokens.tertiaryText、home_recent_n、home_show_budget、
billRange、shiftMonth、scripts/build.ps1
```

并规定：执行者需要任何接口/键名时，先在 `api.dart`/对应页面 grep 确认存在，找不到就停止请示，不得自造。

### C3. 07 总提示词补读 01/02/03

总提示词目前只要求读 README/00/09/ADR-0037，视觉与数据合同靠单卡提示词补。低智力执行者可能在 UI-00 阶段就形成错误心智模型。建议总提示词阅读清单加入 01/02/03（或至少 03）。

### C4. 05 增加两条针对性测试

1. **钻取窗口保留**：`/list` 收到显式 `startMs/endMs`（年窗口/日窗口）时不得反推账单月（当前 ListPage 99–100 行正是从 startMs 反推 anchor 的旧逻辑，UI-05 要改的就是它，值得一条专门 widget/纯 Dart 测试）。
2. **多人分摊金额编辑**（见 A6）：改金额 → Invalid → 成员编辑器 → 保存成功，全链路回归。

### C5. 01 §2.3 “17.5sp”建议取整

分数 sp 在 Flutter 可行但无必要，且与“对齐现有 token”原则冲突。建议 17 或 18sp，或写明“沿用现有卡片标题 token 实测值”。

### C6. README 输入资产表路径基准统一

表内混用 `../../../ui-reference/…`（相对 docs/ui-migration-v5/）与 `docs/ui-spec/`（相对 rust-rewrite/）。建议统一为相对 `rust-rewrite/` 根的路径并注明基准，避免执行 AI 解析错目录。

### C7. 09 增加“未实装能力清单”小节

把 A4 的占位页清单、A3 的不存在配置键、B3 的原生现状差异集中登记，作为执行者“不要实现这些”的单一事实来源。

---

## D. 已核验正确、不要“顺手修正”的内容

审查中同时确认以下内容与真实代码一致，执行者不应怀疑或改动：

- `saveDetailFull(input: DetailSaveInput)`、`DetailDto` 字段清单（detailType/timeMs/amountCents/groupId/categoryId/accountId/shopId/tagIds/memberIds/includeInBudget 等）✓
- `dayGroupsWindow` 六参数签名与 `MonthDetailDto.days → DayGroupDto.rows` 结构 ✓
- `chartSummary` 显式窗口四参数、`expenseTrendWindows` 窗口数组 ✓
- `CalendarWindows` 四个函数名与本地日历语义 ✓； charts_page 当前已用 CalendarWindows（月模式）✓
- 报表钻取现状：charts_page `pushNamed('/list', arguments: Map)`，ListPage 经 ModalRoute 读 arguments——03 §5 的纯 Dart 路由参数扩展方案与现状兼容 ✓
- `/list` 路由虽注册为 `const ListPage()`，但 arguments 经 ModalRoute 传递，无需改 main.dart 路由表 ✓
- 分类八色板与 `Tokens.categoryPalette` 一致；阴影 6%（0x0F101418 ≈ 5.9%）一致 ✓
- `CategoryPickerSheet`、`_BookFormSheet`、`category_icon.dart`、`hide_amount` 键、AutoPanel 三档/55% 高度/常用 12/TYPE_ACCESSIBILITY_OVERLAY ✓
- `release_ui_test.dart` 存在；jniLibs 双 ABI（arm64-v8a/x86_64）已在仓库，05 §2.5 的 debug 构建路径可行 ✓
- v5_2 六张验收截图、Demo 与 ui-reference 资产路径全部存在 ✓
- 全部 Markdown 相对链接可解析；UI-00～UI-13 编号完整 ✓

## E. 建议修复顺序

1. **第一批（P0，发给执行 AI 前必须完成）**：A1 ADR 编号全量替换 → A2 totals 接口名 → A3/A4 占位页与配置键 → A5 PickerSheet → A6 分摊模型与 UI-04 流程 → A7 搜索汇总分级。
2. **第二批（P1）**：B1～B4 措辞修正。
3. **第三批（P2，可选但推荐）**：C1 速查表 + C2 负面清单收益最大，其余按需。

修复时注意：本包与 ADR-0037、07 提示词存在交叉引用，改一处需同步检查 README/00/01/02/03/04/05/07/09/ADR-0037 中的同名引用，避免再次出现“部分文件改了、部分没改”的不一致。