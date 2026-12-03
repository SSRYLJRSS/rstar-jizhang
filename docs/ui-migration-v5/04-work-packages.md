# 04 · 执行卡 UI-00～UI-13

## 使用规则

- 一次只执行一张卡；开始下一卡前，上一卡必须达到 Done。
- “允许文件”是最大范围，不是要求全部修改。
- 所有卡都额外允许修改本卡对应 `app/test/**` 和 `docs/ui-migration-v5/10-progress.md`。
- 新文件只在确有独立责任时创建；不得为了拆分而拆分。
- 默认不提交、不 push；用户明确要求提交时才提交，且只 stage 本卡文件。
- 每卡交付：改动摘要、文件列表、测试原文结果、截图列表、未验证项、下一步。

---

## UI-00 · 基线与现状快照

**目标**：证明从哪一份代码开始，识别已有失败和未提交工作。

**允许文件**：只更新 `10-progress.md` 和 `build-cache/ui-migration-v5/UI-00/` 下的证据，不改产品代码。

**步骤**：

1. 执行并记录 `git rev-parse HEAD`、`git status --short`、当前 Flutter/Dart/Java 环境。
2. 读根 AGENTS、本包全部文档、ADR-0020/0021/0024/0027/0028/0029/0034/0035/0036/0037；按 `00-execution-contract.md` 的 ADR 对照表理解，不得套用错误编号。
3. 对 `main.dart`、`app_shell.dart`、设计组件、待改页面和 AutoPanel 建立文件清单。
4. 运行 `flutter analyze`、`flutter test`；保存完整命令和失败。失败不强行修复，先区分基线问题。
5. 能启动时从真实入口截取首页、账户、报表、记一笔、明细、设置、自动设置页的修改前状态。
6. 建立合成测试账本，禁止真实账单截图。

**Done**：基线、已有改动、已有失败、当前截图和测试命令均可复查；没有产品 diff。

---

## UI-01 · 设计令牌与公共组件

**目标**：统一 v5.2 视觉，不先逐页打补丁。

**允许文件**：

- `app/lib/src/design/tokens.dart`
- `app/lib/src/design/theme.dart`
- `app/lib/src/design/components/app_card.dart`
- `app/lib/src/design/components/category_avatar.dart`
- `app/lib/src/design/components/money_text.dart`
- `app/lib/src/design/components/empty_state.dart`
- 必要的组件测试

**步骤**：

1. 对照 `01-target-design.md` 映射现有 token，避免同义 token 重复。
2. AppCard 统一 16dp、发丝线、浅影/深无影。
3. CategoryAvatar 改正圆、无渐变、16%/10% 浅底，保持分类自身色和稳定色板。
4. 功能图标仍用中性色，不在公共组件里强行给所有图标分类色。
5. 检查 Hero、正文、12sp 刻度、金额等宽数字和长文本约束。
6. 为浅色/深色、稳定色映射、长名称和 48dp 新控件目标添加测试。

**验证**：`flutter analyze`；组件测试；首页/账户/报表/记一笔截图确认没有大面积意外换色或溢出。

**Done**：公共组件符合目标，所有调用方无新增 analyze 错误，视觉回归有证据。

---

## UI-02 · 通用弹层与双列选择器

**目标**：建立一套可复用 Sheet 行为，供分类和其他选择器使用。

**允许文件**：

- `app/lib/src/design/components/picker_sheet.dart`
- `app/lib/src/design/components/pill_tabs.dart`
- 可新增 `app/lib/src/design/components/dual_pane_picker.dart`
- `app/lib/src/l10n.dart`（仅通用选择器文案）

**步骤**：

1. 复用 `PickerSheet<T>` 已有的 safe area、28dp 顶圆角、键盘 inset、50%～90% 限高；不要引用不存在的 AppBottomSheet。
2. 新建通用双列展示 widget：左组列表、右项列表、独立 ScrollController。
3. 搜索由调用方提供结果，不在通用组件里访问 Rust。
4. 处理空搜索、无结果、长名称、选中态、返回和清除。
5. 中部内容滚动；若确需底部固定操作，扩展 `PickerSheet` 的公共接口并保持旧调用方兼容，不能假设固定底栏已经存在。
6. 提供语义标签和至少 48dp 点击目标。

**验证**：widget test 覆盖切组、搜索、空结果、返回、状态回调、字体缩放；浅/深与 320/393 截图。

**Done**：组件无业务依赖，可被 Flutter 分类选择器复用；无页面级横向溢出。

---

## UI-03 · 外壳、首页账名下拉与抽屉

**目标**：账本上下文只在首页账名入口，抽屉不再重复摘要。

**允许文件**：

- `app/lib/src/shell/app_shell.dart`
- `app/lib/src/pages/home_page.dart`
- `app/lib/src/pages/books_page.dart`
- 可提取 `app/lib/src/pages/books/book_form_sheet.dart`
- `app/lib/src/l10n.dart`

**步骤**：

1. 保留 IndexedStack、Tab 控制器和返回策略。
2. 账名改为有 48dp 触控区的下拉按钮。
3. 菜单列真实账本、管理账本、新增账本；当前项 check。
4. 复用现有 `switchBook` / `insertBook` 与账本表单，不复制一套简化创建或切换逻辑；insertBook 成功后按现有语义自动切到新账本。
5. 账本变化后刷新首页、失效相关缓存；普通 Tab 切换不重置页面。
6. 删除抽屉账本摘要/切换入口，保留全部真实功能导航。
7. 检查最近记录仍为固定 3 个日分组、预算与汇总不变；不得新增 `home_recent_n/home_show_budget` 或实现 `/home-settings` 占位页。

**验证**：切换两个数据不同的合成账本；新增空账本；返回/切换 Tab；抽屉导航；新增失败保留输入。

**Done**：无重复账本摘要，无“同名换数据”假象；首页/预算/报表读取新账本。

---

## UI-04 · 记一笔与完整分类选择

**目标**：视觉升级，同时保持统一保存和全部草稿字段。

**允许文件**：

- `app/lib/src/pages/create_page.dart`
- `app/lib/src/pages/create/**`
- `app/lib/src/l10n.dart`（仅本页新增/调整文案）
- 通用组件仅限修复本页暴露的明确 bug

**步骤**：

1. 先记录当前 `DetailSaveInput` 全字段（含 `memberShares`）、统一保存路径，以及 `listDetailMembers/setDetailMembers` 的分摊边界。
2. 调整金额、四档、连续表单行、属性 chips、错误与键盘布局。
3. 常用分类固定 8 个 + 标题右侧“全部分类”。
4. CategoryPickerSheet 接入 UI-02 双列组件，搜索跨大类。
5. 选择返回保留金额、账户、备注、日期、标签、成员、商家和属性。
6. 保存/编辑/再记仍走 `saveDetailFull`，失败不清空；未显式修改成员时 `memberShares=null`，不得覆盖历史分摊。
7. 遵守 ADR-0035：无分摊不改、单人分摊随金额同步、多人分摊改金额由 Rust 返回 Invalid。当前 MemberPickerSheet 只有单选，必须保留错误与输入；不得自动清空/均摊/缩放，也不得声称已有多人编辑器。完整多人编辑器若确有需要，停止并另批需求。
8. 检查 IME 与自绘键盘互斥。

**验证**：四档保存、编辑、再记、跨类搜索、无结果、保存失败、返回恢复；分类 8 个；未修改成员不覆盖分摊；多人历史分摊改金额被拒绝且输入保留；320/393 浅深截图。

**Done**：字段与分摊无回归、无旁路保存、无一排 chips 代替完整分类；相关测试通过，未把单选成员器冒充多人分摊编辑器。

---

## UI-05 · 明细、搜索、筛选与批量

**目标**：统一流水视觉，保留分页、全量合计和结构化钻取基础。

**允许文件**：

- `app/lib/src/pages/list_page.dart`
- `app/lib/src/pages/search_page.dart`
- `app/lib/src/pages/search_filter_page.dart`
- `app/lib/src/design/components/day_group_card.dart`
- `app/lib/src/design/components/detail_row.dart`
- `app/lib/src/l10n.dart`（仅本卡新增/调整文案）

**步骤**：

1. `/list` 汇总卡统一收入/支出/结余；搜索页保留真实“全量笔数 + 单一金额合计”，不强行拆成 API 不支持的三分量。
2. 流水行统一圆标、主副文本、金额账户三段式。
3. 保留分页与 `searchDetailsPage -> SearchPageDto.totalCount/totalAmountCents`，不把当前页当全量，也不调用不存在的 searchDetailTotals。
4. 保留更多→批量和长按，批量态隐藏 FAB。
5. 整理搜索首屏与更多条件，验证金额区间。
6. 扩展现有 `/list` 路由参数：保留 groupId/categoryId/startMs/endMs，增加 bookId、detailType、accountId、shopId、tagIds、memberIds 和 emptyDimension；显式 start/end 必须原样用于 dayGroupsWindow。
7. 空值桶不能用 0 冒充筛选，按数据合同在同一完整窗口记录上过滤并重算合计。

**验证**：超过一页数据、筛选合计、批量删除恢复、搜索返回、钻取来源返回、长文本和空结果。

**Done**：分页/合计/筛选无回归，报表可复用同一入口。

---

## UI-06 · 账户与资产报表

**目标**：净资产层级清晰，分组有真实 12dp 间距，不伪造历史。

**允许文件**：

- `app/lib/src/pages/accounts_page.dart`
- 资产报表所在现有页面/组件
- `app/lib/src/design/components/cover_card.dart`
- `app/lib/src/l10n.dart`（仅本卡新增/调整文案）

**步骤**：

1. 保留 `listAccountsFull` 合计和 `include_in_net` 规则。
2. Hero、眼睛掩码、分组头、账户行和类型圆标统一。
3. 可将 Stack 固定高度改为 Sliver 布局，但先保持数据加载接口。
4. 实测摘要→首组、组间均 12dp。
5. 折叠状态和 `hide_amount` 持久化不变。
6. 资产构成用真实余额；不足两个历史快照保持空态。

**验证**：零账户、现金/储蓄/信用卡、负债、长账户名、隐藏金额、折叠重启、320/393 浅深。

**Done**：合计不变、间距实测通过、无假趋势。

---

## UI-07 · 设置与自定义报表偏好

**目标**：设置分组统一，新增真实 `/report-custom`，使用现有 configs。

**允许文件**：

- `app/lib/src/pages/settings_page.dart`
- `app/lib/src/pages/theme_settings_page.dart`
- `app/lib/main.dart`
- 可新增 `app/lib/src/pages/report_custom_page.dart`
- 可新增 `app/lib/src/pages/charts/report_preferences.dart`
- `app/lib/src/l10n.dart`

**步骤**：

1. 设置按账本与记账、预算/首页/报表、数据、通用等真实能力分组。
2. 添加“自定义报表”行，只从设置进入。
3. 在 main.dart 注册 `/report-custom`，不添加齿轮到报表顶栏。
4. 按 `03-data-contracts.md` 的 key 实现读取、校验、默认和写入。
5. 开关失败恢复；年模式不覆盖预算/每日的保存值。
6. 首页最近记录固定 3 个日分组，不创建 `home_recent_n/home_show_budget`；`/home-settings` 与其他未实装设置项保留占位和 release 门控，不实现功能。

**验证**：刷新页面、重建 widget、重启进程后偏好恢复；非法值回退；返回路径正确；release 无假入口。

**Done**：所有偏好真实持久化且报表可读取，无 schema/DTO 改动。

---

## UI-08 · 月/年报表、六维构成、趋势与钻取

**目标**：完成用户验收的报表形态，所有数字可按合同复算。

**允许文件**：

- `app/lib/src/pages/charts_page.dart`
- `app/lib/src/calendar.dart`（仅新增自然年 12 个月等纯窗口 helper 与测试）
- 可新增 `app/lib/src/pages/charts/` 下纯 Dart 聚合、模型和展示 widget
- `app/lib/src/shell/app_shell.dart`（仅报表顶栏）
- `app/lib/src/pages/list_page.dart`（显式窗口、类型、六维与空值钻取）
- `app/lib/src/pages/search_page.dart` / `search_filter_page.dart`（仅确需保持全局筛选一致时）
- `app/lib/src/l10n.dart`

**步骤**：

1. 先为窗口和聚合写纯 Dart 测试，再改 UI。
2. 顶栏左右 48dp、日期 Expanded 居中；移除设置齿轮。
3. 期间 Sheet 支持月/年；月用 CalendarWindows.billingMonthAt，年用 CalendarWindows.civilYear。
4. 摘要读取当前窗口；上月/上年比较处理零分母。
5. 使用完整 `dayGroupsWindow` 聚合六维，含空值桶和多归属口径。
6. 排行/占比共享 buckets；Top 5 + 其他和 100% 有测试。
7. 趋势支持支出/收入/结余、柱/线、6/12 账单月与自然年 12 月。
8. 收支对比和收支差复用趋势数据；日柱仅月模式。
9. 应用 UI-07 偏好；所有卡关闭有设置入口。
10. 所有有效桶和日柱钻取进入 `/list`，携带 bookId、显式 startMs/endMs、detailType 和维度/空值参数；处理过期响应和有界并发。

**验证**：合成数据集、跨月/跨年、多标签/成员、无商家、负结余、零上月、快速切换、320/393 浅深、全部钻取。

**Done**：与首页、明细、预算的同窗口收入/支出/结余一致；搜索页只验收全量笔数与单合计未被当前页截断，不要求 API 不支持的收支分项。无自然月替代账单月、无分页截断、无伪历史；测试和截图齐全。

---

## UI-09 · 预算、周期与报销

**目标**：次级核心流程统一视觉，预算数据不重复计算。

**允许文件**：

- `app/lib/src/pages/budgets_page.dart`
- `app/lib/src/pages/cycles_page.dart`
- `app/lib/src/pages/reimburse_page.dart`
- `app/lib/src/design/components/budget_progress.dart`
- `app/lib/src/l10n.dart`（仅本卡新增/调整文案）

**步骤**：

1. 预算 Hero、三列统计、今天刻度、超支状态按规范。
2. 总预算与一级/二级分类预算保留现有模型和保存。
3. 验证 12 个账单月跨 13 个自然月时不漏/不重复。
4. 周期与报销只改呈现和状态，不改业务状态机；应收应付没有真实页面，不在本卡实现，交给 UI-10 仅占位视觉与门控验收。
5. 无真实动作按 ADR-0036 处理，不写假 toast。

**验证**：总/分类预算、超支、非 1 日起点、跨月、编辑/转移/结转、各流程空态。

**Done**：首页/预算/报表同窗口支出一致，流程动作无回归。

---

## UI-10 · 数据与其他次级页面

**目标**：所有真实入口都进入同一设计语言，不出现工程占位。

**允许文件**：

- `app/lib/src/pages/recycle_page.dart`
- `app/lib/src/pages/backup_page.dart`
- `app/lib/src/pages/import_export_page.dart`
- `app/lib/src/pages/cloud_page.dart`
- `app/lib/src/pages/about_page.dart`
- `app/lib/src/pages/categories_page.dart`
- `app/lib/src/pages/placeholder_page.dart`
- `app/lib/src/l10n.dart`（仅本卡新增/调整文案）
- 现有关于页面与未实装入口的占位展示；不得新增业务实现文件

**步骤**：

1. 按页面地图逐页勾选，不只改设置里看得见的页面。
2. 统一卡片、行、图标、空/加载/失败/禁用。
3. 保留真实备份、恢复、导入导出、云盘和回收站命令。
4. 核对版本、开源许可、Material 图标许可。
5. 应收应付、帮助、首页显示及设置内其他未实装项只做占位视觉/返回验收，保留 `kShowUnfinishedEntries/showUnfinished`；release 保持无入口，不实现 WebView、还款、小组件、URL Scheme 或首页配置。
6. release 执行假入口扫描。

**验证**：真实空态与失败态；危险操作确认；不触发真实外部恢复/上传的测试使用合成数据。

**Done**：页面地图全覆盖，release 无 PlaceholderPage/comingSoon/只有 toast 的入口。

---

## UI-11 · 自动记账 Flutter 设置页

**目标**：区分总开关与服务状态，统一设置、草稿和统计视觉。

**允许文件**：

- `app/lib/src/pages/auto_bookkeeping_page.dart`
- 自动设置页专用 Dart 展示组件
- `app/lib/src/l10n.dart`

**步骤**：

1. 先记录所有现有 JNI/bridge 调用和状态来源。
2. 按页面规格重排卡片与分组，不改自动捕获规则。
3. 默认账户 0、服务返回刷新、开关写入失败、草稿确认/删除均保留。
4. 10 个应用逐项开关和隐私说明完整。
5. 已保存明细与待确认草稿明确区分。

**验证**：服务开/关、默认账户未设置、草稿确认/取消、统计变化、重复点击、只读账本限制。

**Done**：无伪造权限/统计/保存，Flutter 设置页测试和截图通过。

---

## UI-12 · Android 原生悬浮窗

**目标**：四列多行快捷分类 + 完整双列跨类搜索，紧凑不贴边，保存语义不变。

**允许文件**：

- `app/android/app/src/main/java/com/cxincx/rstar/AutoPanel.kt`
- 可新增同包纯 UI `AutoPanelTheme.kt` / 分类选择 View helper
- 现有 Android 测试目录中的对应测试

**默认禁止**：`RstarAccessibilityService.java`、JNI 名称、Rust、panel_json schema、权限和捕获逻辑。只消费现有 `labels`；若新交互必须增加文案 key，属于 Rust/panel_json 合同变化，停止并请示，不在 Kotlin 硬编码中文绕过。

**步骤**：

1. 保存当前 `show/dismiss/save/discard/closePicker` 和 `nativePanelData/nativeConfirmDraft/nativeDiscardDraft` 基线；取消删除草稿，存草稿直接关闭，保存 confirm，三者不得混写。
2. 抽取原生色 token，映射浅色/深色，16dp 内容留白。
3. 金额表面、三档、备注和固定底部操作按规范。
4. 快捷分类使用当前组、四列、最多 12 个及现有常用排序。
5. “全部”在同面板上下文打开左组右项完整列表；搜索跨组。
6. 进入/返回/选择前后保存并恢复全部输入和草稿 id。
7. 转账账户同排；内容滚动；保存中防双击；失败不关窗。
8. 检查服务销毁、返回、掩码和重复窗口。

**验证**：Kotlin 编译/debug 构建；真机授权、IME、返回键、字体 1.0/1.3/1.5、320 等效窄屏、深色、100+ 分类、长名称、取消/存草稿/保存、失败、点击穿透、服务重启。

**Done**：真机证据通过；Demo 不代替任何一项；无业务/JNI diff。

---

## UI-13 · 全量回归与交付

**目标**：证明整体完成，而不是各卡孤立可运行。

**允许文件**：测试、交付文档；产品代码仅用于修复明确回归且需说明根因。

**步骤**：

1. 从干净合成账本走通新增→首页→明细→报表→预算→编辑→软删→恢复。
2. 覆盖全部路由、浅色/深色、320/393、字体缩放、空/加载/失败/权限。
3. 运行 `flutter analyze`、`flutter test`；根据实际改动运行 Rust/Kotlin/构建检查。
4. release 扫描占位/comingSoon/假 toast；按 `05-test-acceptance.md` §2.5 与根 AGENTS 执行真实 Flutter/Android 构建命令，不得调用不存在的 `scripts/build.ps1`。
5. 复核 git diff，无生成绑定、依赖、schema、他人文件或真实数据混入。
6. 按 `06-delivery-rollback.md` 交付，更新全部进度。

**Done**：所有发布门通过；未验证项单独列出，不把局部完成写成全量完成。

---

## 卡片间返工规则

- 后续卡暴露前序公共组件 bug：先写失败测试，最小修公共组件，再重跑所有已受影响卡。
- 后续卡发现业务合同不足：停止，不用 UI 临时逻辑绕过。
- 同一文件需要跨卡连续修改：保留前序行为测试，不用整文件覆盖。
- 返工必须记录“原卡 → 新问题 → 根因 → 修复 → 重跑范围”。
