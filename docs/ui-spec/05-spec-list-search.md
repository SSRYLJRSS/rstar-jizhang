# 05 明细列表 / 明细详情 / 搜索 规格（P0/P1）

> **证据状态**：
> - 原版明细列表与批量态**没有有效的原版采集**。`build-cache/orig-ui/21-more-details.*` 实际是第三方应用「剪贴板与常用语」的隐私授权弹窗（`#cta_pkg_label`），`25-more-details.*` 实际是「本月预算」详情页；早期按固定坐标盲点导致跑到了别的 App，`scripts/orig_ui_capture.py` 已加前台包名校验（不匹配即产出 `*.INVALID`）。旧版 §1 结构曾按首页流水形态 + 原版组件惯例推导，**仍待真机补采再校正**；当前实现行为以下列代码与回归测试为准。
> - 搜索页（26）与筛选页（27）的原版采集有效，但页面按 v5.2 改造后已与当前实现有差异；本文件 §1/§3/§4 已按当前实现核对（`list_page.dart`、`search_page.dart`、`search_filter_page.dart`、`reimburse_page.dart` 及 `app/test/wp11a_*` / `wp11b_*`）。
> - 本文件覆盖明细列表、明细编辑入口（原「明细详情」）、全局搜索、高级筛选与报销管理页；报销桥接口径与 07 §6 保持一致。其余页面见 [03-spec-shell-home.md](03-spec-shell-home.md)、[04-spec-create.md](04-spec-create.md)、[06-spec-account-report.md](06-spec-account-report.md) 与 [07-spec-settings-admin.md](07-spec-settings-admin.md)。

## 1. 明细列表（首页「全部明细」/ 日历/各类钻取进入 `/list`）

```
AppBar：← 明细（账户流水为「明细 · 账户名」）…… 🔍搜索  🗓选月  ☑批量  ⋮（仅账户流水）
期间条：
  普通月视图：‹ 2026-11 ›（点月份标题弹 4×3 月份选择器）
  账户流水非显式窗口：本月 / 全部（ChoiceChip）
  显式窗口钻取：`YYYY-MM-DD – YYYY-MM-DD` +「清除条件」
Header 卡：收入 / 支出 / 结余 三列 +「明细 … 排序：时间 / 金额」
列表：
  时间档：按日分组卡 DayGroupCard（日期头 + 收/支合计）+ DetailListRow 行
  金额档：当前窗口全量扁平卡（大额降序；行内时间显示 `MM-dd HH:mm`）
空态：普通月「本月还没有记录」；钻取/过滤态「当前条件下没有记录」+「清除条件」
FAB：56dp「+」（批量态隐藏）
```

- `/list` 的路由参数由 `ListDrillFilter` 解析：优先读 `arguments` Map，同时兼容 `/list?...` 查询串（`/list?accountId=...` 等）；支持 `bookId/startMs/endMs/title/detailType/groupId/categoryId/accountId/emptyDimension`。显式 `startMs/endMs` 同时大于 0 时原样交给 `dayGroupsWindow`，不按账单月反推。
- 普通月窗口由 `CalendarWindows.billingMonthAt(锚点, monthStart)` 计算；上/下月按钮以相邻账单月锚点切换，月份选择器显示年份 ‹ › + 12 个月（起算日 > 28 时锚点退到 28 日中午，避免日期溢出）。历史/钻取态按具体条件重算合计，不使用未过滤的月总计。
- 钻取态（`detailType` / 分类 / 账户 / 空值桶任一有效）的过滤与汇总口径：只累计 `countsInRegularStats == true` 的行（支出/收入取 `amount - refundCents` 净贡献，转账单列 `transferCents` 不计入收支）；钻取态下 `includeInBudget == false` 的行从列表移除，保证列表金额与汇总口径一致。普通按月浏览仍保留这些行（置灰 + 「不计入收支」标记）。
- 顶部搜索按钮进入 `/search`，返回后重载；批量按钮直接进入批量态（有数据时显示在顶栏，批量态切换为「全选/取消」）；下拉刷新重载当前窗口；加载失败显示错误与「重试」。
- **账户流水模式（WP-11a / B01 / A04）**：从账户 Tab 点账户行进入 `/list`，`arguments` 为 `{'accountId': id, 'title': 账户名}`（当前 `main.dart` 无 `onGenerateRoute`，生产入口走该 Map；查询串仅解析器兼容）。默认浏览本月，期间条可切「本月 / 全部」；全部态窗口为 `[0, 2100-01-01 UTC)` 并隐藏 🗓 选月按钮与月份条。命中条件同时匹配来源腿 `accountId` 与转账转入目标腿 `targetAccountId`；命中转入目标腿时行内标注「转入」方向。顶栏 `⋮` 提供账户完整动作：「按此账户记一笔」（经 `/create` 传 `initialAccountId` 预选该账户）、编辑账户、对账、撤销对账（已核对时显示）、标记/取消核对、信用卡年费规则（信用卡时显示）；动作成功后就地重载明细。
- **排序**：默认时间倒序（组内按 `timeMs` 降序、同值按 id 降序）；切到金额档后按当前窗口全量 `amountCents` 降序（同额按时间降序、再按 id 降序），上方显示「当前按窗口内全量金额降序排列」提示；金额档行内时间列为 `MM-dd HH:mm`。排序只在 Dart 侧完成。
- 列表按月窗口一次请求全量 `dayGroupsWindow`（无分页游标）；下拉刷新是整窗重载。搜索页分页见 §3。
- 账本主币种或钻取目标账本币种不同时，行内金额使用目标账本有效显示币种；旧非人民币待审计账本沿用只读提示。

### 1.1 明细行（`DetailListRow`，明细列表与搜索共用）

```
[40dp 分类圆标]  分类名（空 = 未分类）                    金额（支出红 -x.xx / 收入绿 +x.xx）
                 第二行：HH:mm · 备注（金额档：MM-dd HH:mm · 备注）  账户名（金额下方）
                 第三行（可选）：转入 · 待报销/已报销 · 退款 · 组合账户 · 不计入收支
                 行尾（可选）：组合账户图标（可点开分组弹层）/ 周期生成图标（fromSrc=3）
                 行下方（可选）：图片缩略条（批量态不渲染）
```

- 分类图标/颜色来自 `listCategoryStyles(bookId)` 经 `parseCategoryStyles` 解析的样式表（图标下标 / `iw7c_N` 末尾数字 / 颜色调色板匹配）；未设置或加载失败时按分类名兜底图标、按分类 id 取令牌色，不阻断列表。
- 状态标记来源：`isIncomingTransferLeg`（账户钻取命中转入目标腿）、`bxState=1/2`、`refundCents>0`、`comboGroupId>0`、`!includeInBudget`；`includeInBudget=false` 行整行置灰但普通月仍可见。系统`detailType=4` 行不可进入编辑；借贷行按 04 规则可编辑。
- 行首 Checkbox 仅在批量态出现（或 `selectable=true`）；批量态隐藏缩略条与行尾组合图标点击。
- 明细列表样式（卡片/紧凑）来自主题设置快照 `ThemeSettings.detailListStyle`，页面监听变化实时重建；紧凑样式行高与组间距降一档。
- 组合账户点击行尾图标打开组合组弹层：列分片账户/分类/备注/金额，可点分片进入编辑，或整组删除（确认后 `softDeleteCombo`）。

### 1.2 交互

1. **点行** → 进入记一笔编辑态 `/create`（`arguments` 为明细 id；账户菜单记一笔为 `{'initialAccountId': ...}`）；保存返回 `true` 后重载。系统行不可点；组合行可经行尾图标打开分组弹层。
2. **批量态**：长按行（选中该行）或点顶栏「批量」图标（清空已选）进入；`PopScope` 拦截返回键先退出批量态。顶栏显示「全选/清空 + 取消」，底栏显示摘要 `已选 N 笔 · 收入 +x.xx · 支出 -y.yy · 净额 z.zz`（只统计 `countsInRegularStats` 行、收支按扣退款净额、转账不混入）以及删除、更多按钮。
3. **批量操作「更多」弹层**（`_openBatchMore`）按三组呈现 12 项，禁用项显示原因：
   - 编辑：修改备注、加入关联、标记已核对、取消核对（二次确认）、改日期（仅改日期并保留每笔原有时分秒，经 `timesMs` 数组提交）、改分类（仅收支且同批必须同类型；先选一级组再选二级，单分类组自动选中）、改账户（仅收支且同批同类型）。
   - 结构：合并（至少 2 笔，确认后 `mergeDetails`）、复制（同账本新时间当前时刻）、拆分（仅 1 笔；两片金额均大于 0 且合计等于原单）。
   - 账本：复制到账本 / 迁移到账本（本地预检退款子单、系统行、退款、拆分/合并血缘、借贷对方成员；目标账本非人民币置灰；源账本须为人民币；组合整组随迁并先确认展开笔数；无对方借贷迁入有 live 成员的账本被拦截）。
   - 批量操作统一收尾：成功后退出批量、提示「已处理 N 笔」并重载；失败提示并重载对齐真实数据。
4. **删除**：删除前按行校验退款守卫（`fromSrc=5` 退款子单/差额行、`refundCents>0` 含退款父单），命中则提示具体原因并中止；确认弹窗正文「删除后可在回收站找回」→ 单事务 `softDeleteDetails(ids)` → 成功退出批量并重载；失败提示 `msgDeleteFailed` 后重载对齐。
5. **月份/日期筛选**：普通态 `🗓` 弹月份选择器或期间条 ‹ › 切月；钻取态显示显式窗口条与「清除条件」（回到当前账单月普通明细）。原版「按日」日历视图未在此页实现，日历使用独立 `/calendar`（见 07 §5）。
6. **空态 / 错误态**：普通空月「本月还没有记录」；钻取/过滤空态「当前条件下没有记录」+ 清除条件按钮；加载失败显示错误文案与重试。
7. **账户流水入口**：点击账户行跳 `/list` 并携带 `accountId/title`；返回账户 Tab 后重载余额。账户菜单「按此账户记一笔」返回后重载。

## 2. 明细详情（编辑入口）

原版**没有独立详情页**：点行即进入记一笔编辑态（顶栏标题「编辑明细」）。
字段、校验与保存见 [04-spec-create.md](04-spec-create.md)：回填全部字段、保存走 update（返回 `true` 触发列表刷新）、编辑页顶栏提供删除按钮（受退款守卫 / 组合整组删除约束）；跨账本编辑按 `DetailDto.bookId` 加载所属账本上下文且不切全局账本。本应用不另设独立详情路由。

## 3. 全局搜索（`/search`，WP-11b）

```
AppBar：← [搜索金额、分类、备注 ______ ✕] ……  批量（有结果时）  漏斗（高级筛选）
芯片条（有目标账本切换或筛选条件时）：每项单点 ✕ 移除并即时重查
提示态（关键词为空且无筛选条件）：
  常用筛选 chips / 最近搜索 chips + 清空 / 常用备注 chips；全为空时留白（无教学段落）
结果态：
  「共 N 笔 · 计入支出 x.xx · 计入收入 y.yy」 + 与明细列表同一套 DetailListRow
  滚动到底自动加载下一页；尾部显示加载中 / 失败重试
空结果：「没有找到相关记录」+「清除筛选」
```

- **搜索口径**：输入 300ms 防抖后调 `searchDetailsPage(keyword, filter, limit, offset)`（单页 200 条；Rust 侧 SQL，金额表达式如 `>100`、`=88.5`、`<=50` 原样透传，Dart 不解析）；键盘搜索键立即提交并记录历史。
- **统计口径**：顶部「共 N 笔 · 计入支出 x.xx · 计入收入 y.yy」只读 `SearchPageDto.totalCount / expenseCents / incomeCents`（对全部匹配行计算、复用 regular_stat_delta，不累加当前页，也不混用 `matchedNetCents`）；翻页时合计始终取后端全量值。分页按已加载条数作 offset，按 id 去重；过期请求按序号丢弃；加载下一页失败保留已加载结果并在尾部给重试。
- **提示态**：无关键词且筛选条件为空时显示「常用筛选 / 最近搜索（带清空）/ 常用备注」chips；三组都为空时整组隐藏。最近搜索按账本最多 20 条（`SearchHistoryStore`），常用备注取前 12 条；点最近搜索/常用备注 chip 会填入关键词并立即搜索。关键词清空 `✕` 清除关键字并回到提示态或仅按当前筛选重查。
- **分类样式**：进入与换目标账本时按 `query.bookId` 调 `listCategoryStyles(bookId)`，经 `parseCategoryStyles` 解析；加载失败降级为空样式表，不阻断搜索。换账本同时重载分类样式与常用筛选，并清空批量选择。
- **筛选芯片条**：有目标账本切换（`账本：名称`）或任一筛选条件（金额区间、日期区间、分类/一级组、账户、报销态、有图片、有退款、有优惠、不计入收支）时显示在结果/空态/提示态上方（无 chip 时整组返回 null）。每个 chip 的 `✕` 单项移除并立即 `_updateQuery` 重查：移除目标账本 chip 会回到当前账本并清空分类/一级组/账户三项依赖旧账本的 id；其余 chip 只清自身条件（日期 chip 显示截止日 `_endMs - 1` 的本地日期）。
- **常用筛选**：进入/返回/换账本统一按目标查询账本 `query.bookId` 读写删（`saved_filters_<bookId>`）；点 chip 应用并保留当前关键词（过滤条件经 `SavedFilterStore.normalizeFilter` 把 `currencyId` 固定为 -1 兼容 ADR-0083 单币种 identity）；长按 chip 弹确认后按 `query.bookId` 删除，失败提示 `deleteFailed` 或通用错误。加载常用筛选失败提示 `savedFilterLoadFailed` 并清空旧账本方案；跨账本方案被误应用时提示 `savedFilterBookMismatch`。
- **结果行交互**：点击行进入编辑 `/create`（参数为明细 id，仅 `detailEditable` 行可点），返回 `true`（已保存）时重搜；长按行进批量并选中该行；点击图片缩略图进入图片查看器，返回后重搜（可增删排序）；批量态点行/Checkbox 切换选中，缩略图不可点。
- **搜索批量选择与删除**：顶栏批量图标只在结果非空时显示；批量态顶栏替换为「全选/清空 + 取消」，底栏显示已选数量 + 删除按钮；`PopScope` 拦截返回键退出批量。删除前逐行校验退款守卫（`fromSrc=5` 提示 `deleteRefundChildBlocked`，`refundCents>0` 提示 `deleteRefundedParentBlocked`），确认弹窗文案「删除选中的 N 笔搜索结果？删除后可在回收站找回」→ 单事务 `softDeleteDetails`；成功提示「已删除 N 笔明细」、退出批量并重搜；失败提示错误、**保留批量态与仍存活的选择**并重搜对齐。
- **空结果 / 清除筛选**：「没有找到相关记录」+「清除筛选」会把关键词、筛选条件与目标账本一起重置回当前账本默认态并重查；清空关键字返回提示态时也会重置批量状态。

### 3.1 高级筛选（`/search_filter` 页面，原 27-search-filter）

```
AppBar：← 高级筛选 …………… 保存筛选（书签图标）
金额区间卡：最高金额 - 最低金额（点按弹 PickerSheet 金额输入）
            行内金额倒挂红字（最低 > 最高）
日期区间：起始日期 - 截止日期（本地日历日期选择器）
          行内日期倒挂红字（起始晚于截止）
快捷日期胶囊：全部 / 今天 / 本周 / 本月 / 上月 / 近三月 / 本年 / 近7天
首屏择项卡：账本 / 分类 / 账户（行右侧当前值 + chevron；分类/账户已选时行尾显示单项 ✕）
更多条件（默认折叠，折叠行右侧显示已启用项数）：
  属性 chips：有图片 / 有退款 / 有优惠 / 不计入收支 / 已报销
  报销行：全部 / 待报销 / 已报销
底栏：重置 ｜ 确定（笔数可用时显示「查看 N 笔」）
```

- **金额区间**：两端点击弹 `_AmountSheet`（PickerSheet 内 TextField，按目标账本有效显示币种小数位键盘）；空输入表示清除该端（返回 0）；非空非法输入**保留原文**并在输入框内联 `errorText`「请输入有效金额」，不静默清零；最低金额 > 最高金额时卡内行内红字 `amountRangeInvalid` 并禁用底部应用按钮、暂停笔数查询。
- **日期区间**：起始取本地当日 0 点，截止存右开边界（次日 0 点）；回显与日期选择器 `initialDate` 均使用 `_endMs - 1`（退一天，避免偏移 +1 天）。起始日期晚于截止日期（`_startMs > _endMs - 1`）时行内红字「起始日期不能晚于截止日期」，禁用底部应用按钮并暂停笔数查询。手动选日期会把快捷档置为自定义（无胶囊选中）；快捷档按本地日历计算（本周周一起，全部为 0/0 不限制），打开时按当前起止精确匹配回显胶囊。
- **分类/账户**：分类选择器加载支出 + 收入两棵分类树；账户来自 `listAccounts`；已选行右侧显示名称与单项清除 `✕`（tooltip 清除分类筛选/清除账户筛选），只清除自身条件并触发笔数刷新，互不影响。切换账本会清空分类/账户选择与回显名并重载字典。
- **账本 `_pickBook`**：账本列表为空时懒加载 `listBooks()`（测试可注入 `loadBooks`）；加载异常不吞，弹出 `filterBooksLoadFailed` 兜底提示并提供「重试」操作再次进入选择；页面初始加载时账本列表失败则不阻断筛选页，仅金额区间退回当前作用域币种。选定账本后切换 `_bookId/_bookName`、清空分类/账户、重载字典并重新解析回显名。
- **更多条件**：按 ADR-0081 / ADR-0083，标签/商家/成员分摊/币种筛选已退场，不显示对应行；属性 chips 多选（已报销 chip 等价把报销态切为已报销），报销行选择器提供 全部/待报销/已报销。
- **重置与应用**：重置清空金额/日期快捷/属性/报销态/分类/账户但保留当前选中账本；底部按钮在加载中、错误或区间非法时禁用；笔数按 250ms 防抖调用 `searchDetailsPage(limit:1)` 的 `totalCount`（不累加页，不伪造分项），取不到时回退显示「确定」；点击回传 `SearchFilterResult`（过滤器 + 目标账本 + 目标币种 + 分类/账户回显名），取消则搜索页只重载常用筛选。
- **保存常用**：保存当前条件为常用筛选；条件全不限制时提示 `msgFilterEmpty`；名称弹窗空名内联 `msgFilterNameEmpty`；按当前目标账本 `_bookId` 存储（同名覆盖、置顶），成功/失败 toast，不改变当前筛选结果。
- 页面加载字典失败显示错误 + 重试。

### 3.2 报销管理（`/reimburse`，WP-11b；详细管理页行为见 07 §6）

- 双页签「待报销 / 已报销」；待报销走 `listWaitReimbursePage` 分页（每页 200），已报销走 `searchDetailsPage`（固定 `bxState=2`）分页；两者均滚动到底继续加载、按 id 去重、下拉刷新、失败错误态重试。
- **合计口径**：待报销合计卡取 `ReimbursePageDto.totalCents`，**不宣称已扣退款**（不显示净额提示）；已报销合计卡严格取 `SearchPageDto.matchedNetCents`，并显示口径提示「已报销净额（已扣退款）」。不要写成待报销合计已扣退款。
- 行展示分类名（未分类兜底）、`MM-dd HH:mm · 账户 · 备注`、流程状态徽标（待报销/已报销）与中性色金额；操作按钮为「标记已报销」（待报销）或「取消报销」（已报销）。
- 状态推进统一走 `nextBxState` 计算下一状态 + `setBxState` 写入（只改状态不动余额），两步同时在 try/catch 内；失败提示 `bxUpdateFailed` 且不崩溃，成功后重载。
- 点报销行进编辑 `/create`，返回后重载；空态给出真实动作（待报销「去记一笔」；已报销有待报销项时「查看待报销」切页签，否则「去记一笔」）。

## 4. bridge 需求

| 能力 | 现状 | 需补 / 备注 |
|---|---|---|
| 月/窗口分组（日分组 + 合计） | ✅ `dayGroupsWindow`（显式区间，DTO 已含账户名/状态/图片/组合/退款/不计入等展示字段） | 无（Batch 3 未改 FRB） |
| 单笔编辑/详情回填 | ✅ `getDetail` / `saveDetailFull`（ADR-0089） | 无 |
| 全局搜索与分页 | ✅ `searchDetailsPage(keyword, filter, limit, offset)` → `SearchPageDto(totalCount, expenseCents, incomeCents, hasMore, rows)` | 无 |
| 单笔/批量删除 | ✅ `softDeleteDetails`（单事务）/ `softDeleteCombo`（组合整组） | 退款守卫由 Dart 预检 + Rust 权威校验 |
| 批量操作 | ✅ `updateDetailsBatch`（含 `timesMs` 批量改日期保留时分）、`setDetailsRemarkBatch`、`setDetailsChecked`、`mergeDetails`、`copyDetails`、`splitDetail`、`copyDetailsToBook`、`moveDetailsToBook`、`expandTransferCombos` | 无 |
| 分类样式 | ✅ `listCategoryStyles(bookId)` | 无 |
| 搜索历史 / 常用筛选 / 最近备注 | ✅ 本地 `configs` 键（`search_history_<bookId>` / `saved_filters_<bookId>`）与 `recentRemarks` | 无新表 |
| 报销 | ✅ `listWaitReimbursePage`（`totalCents`）、`searchDetailsPage(bxState=2)`（`matchedNetCents`）、`nextBxState`、`setBxState` | 无独立 `bx_confirm` 接口，状态机即实际实现 |
| 账户流水钻取 | ✅ `/list` 路由参数 + `listAccountsFull` / 账户菜单桥接（`reconcileAccountV2`、`undoReconcile`、`setAccountChecked` 等） | 无 |

## 5. 验收（当前关键回归）

1. 明细列表：有数据月按日分组、组内时间倒序、收/支/结余到分；切「金额」档为当前窗口全量扁平大额降序，行内时间显示 `MM-dd HH:mm` 且有降序提示；`month_start` 非 1 时窗口与月份切换正确。
2. 账户流水：从账户行进入 `/list` 标题为「明细 · 账户名」、默认本月、可切全部（全部态隐藏选月）；转账转入目标腿显示「转入」并在来源/目标账户流水中均命中；顶栏菜单「按此账户记一笔」传 `initialAccountId`；对账/撤销/核对/年费动作返回后刷新。
3. 批量：进入/返回退出批量（`PopScope`）；摘要只计计入收支行并按扣退款净额；改日期保留原时分；删除先拦截退款子单/退款父单，确认后单事务软删并刷新；失败提示后保留页面可继续操作。
4. 搜索：结果头显示全量「共 N 笔 · 计入支出 · 计入收入」且不把 `matchedNetCents` 当搜索统计；300ms 防抖、金额表达式透传、滚动分页去重；分类自定义样式生效；320dp 宽不溢出。
5. 搜索筛选联动：目标账本/任意筛选 chip 可单项 `✕` 移除并即时重查（移除账本 chip 清依赖旧账本的分类/账户）；常用筛选读写删按 `query.bookId`，换账本后重载样式/常用筛选并防误用；跨账本误应用提示；保存筛选名/空条件校验。
6. 搜索批量：长按或顶栏进入批量、`PopScope` 退出；退款守卫拦截；确认后批量软删并重搜；失败保留批量态与存活选择并提示，成功后结果与计数刷新。
7. 高级筛选：截止日回显 `_endMs - 1` 且日期选择器初始日不偏移；日期倒挂红字并禁用应用、暂停笔数查询；金额输入非法保留原文并内联 `errorText`；分类/账户单项 `✕` 清除互不影响；`_pickBook` 加载账本失败有可重试提示；重置保留账本。
8. 报销：待报销合计为 `totalCents` 且不标已扣退款；已报销合计严格等于 `matchedNetCents` 并显示「已报销净额（已扣退款）」；状态推进 / 取消报销走 `nextBxState + setBxState`，失败提示且不崩；行点击进编辑返回刷新，空态动作可用。
