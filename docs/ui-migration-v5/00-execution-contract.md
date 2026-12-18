# 00 · 执行合同与硬约束

本文件优先于执行卡中的便利性描述。任何执行者都必须逐条遵守。

## 1. 任务边界

本任务是一次**已明确授权的全项目 UI 迁移**，不是重构、数据修复或新后端项目。

允许：

- 修改 Flutter 页面、现有设计组件、主题和对应测试。
- 增加纯展示用的 Dart widget、聚合 helper、偏好解析和页面测试。
- 修改 `AutoPanel.kt` 的布局、样式、分类选择与输入状态保留。
- 为真实页面增加产品文案到 `app/lib/src/l10n.dart`，英文由现有文案所有者审核。
- 使用现有 `getConfig/setConfig` 保存 UI 偏好。

默认禁止：

- 修改 Rust 业务代码、SQL、表结构、索引、FRB DTO/函数签名、生成绑定、JNI 符号。
- 修改备份、恢复、CSV、云盘、权限、无障碍捕获、自动判重或入账业务规则。
- 新增/升级依赖、改用另一套 Material 入口、引入 Provider/Riverpod/GetX/Bloc。
- 因 UI 迁移重写 `RstarAccessibilityService.java`、FRB 生成代码或 `lib/src/rust/api.dart`。
- 修改 `reference/`、`../apk/`、`docs/maintenance/repair-plan-2026-11-30/` 或原版证据截图。

## 2. 事实与冲突优先级

按适用范围使用以下来源，不要把“视觉优先级”误用于业务规则：

1. **用户当前明确指令与已接受 ADR**：决定本次目标和授权边界。
2. **当前代码、DTO、Rust 过滤规则、迁移与真实运行结果**：决定业务可行性和数据合同。
3. **ADR-0037 + 本迁移包 + v5.2 Demo**：决定目标视觉、布局和交互。
4. **`docs/ui-spec/` 的原版实测事实**：决定页面地图、原版行为和不能误删的真实入口。
5. **历史视觉描述、旧截图、旧修复计划**：只作历史证据，不覆盖前四项。

具体裁决：

- 旧规范中的渐变页头、渐变分类圆角方块、渐变抽屉头部被 v5.2 替代。
- 原版“左侧大类/右侧小类”、搜索和完整分类能力保留；颜色与留白按 v5.2。
- Demo 的自然月模拟不得覆盖真实 `CalendarWindows.billingMonthAt` 账单月。
- Demo 没有真实能力的页面，不能据此删除 App 入口。
- 当前代码若与文档不同，先记录差异并核对提交/ADR；不得悄悄选一个版本。

## 3. 开工前的工作区保护

在 `rust-rewrite/` 执行并保存输出：

```powershell
git rev-parse HEAD
git status --short
git diff -- app/lib app/android/app/src/main/java app/test
```

规则：

1. 记录基线 commit、已有修改和未跟踪文件。
2. 对准备修改的每个文件先读当前内容；不得用旧聊天记忆覆盖磁盘。
3. 如果他人未提交修改与本卡文件重叠，停止该文件，列出冲突，不得覆盖。
4. 不执行 `git reset --hard`、`git checkout -- .`、`git clean -fd`。
5. 不删除、移动或重命名与任务无关的文件。
6. 本包基于 `1e3d6646...`；若 HEAD 不同，先重核差距，不得机械套用行号或假设 RP 尚未落地。

## 4. 每张执行卡的固定闭环

执行者必须按以下顺序，不得跳步：

1. **定位**：读本卡全部允许文件、调用方、DTO、现有测试和相关 ADR。
2. **复现**：记录当前页面/行为；能运行则保存修改前截图和测试失败。
3. **小改**：只改本卡范围；优先扩展现有组件，不新建平行设计系统。
4. **静态检查**：格式化改动文件；执行 `flutter analyze`，或 Kotlin 对应编译检查。
5. **测试**：先跑本卡测试，再跑受影响的共享测试。
6. **真实流程**：从真实入口点击，不只实例化一个孤立 widget。
7. **证据**：保存指定状态截图、测试命令和结果；未运行的写未验证。
8. **复盘**：检查 `git diff` 是否越界，更新 `10-progress.md`。
9. **停点**：完成本卡后汇报，等待下一卡指令；除非用户明确允许连续执行。

## 5. Flutter 实施约束

### 5.1 架构和状态

- 保持 `app/lib/main.dart` 当前 `material_ui` 导入与 `MaterialApp` 结构。
- 保持三 Tab 的 `IndexedStack` 与滚动状态；账本切换可以有意识地重建首页，但普通 Tab 切换不得重置。
- 页面继续使用已有局部 `StatefulWidget`。只有需要测试的纯逻辑才拆成小型 helper/widget，不建立新全局状态框架。
- 不在 `build()` 中直接发桥接请求、读配置或做全量账务聚合；在异步加载函数中完成并缓存。
- 快速切换账本/期间时使用 generation/token 丢弃过期响应，防止旧数据覆盖新页面。
- `setState` 前检查 `mounted`；控制器、焦点节点和滚动控制器在 `dispose` 释放。

### 5.2 文案与格式

- 新中文文案进入 `app/lib/src/l10n.dart`，页面通过当前 `appLanguage()` 文案对象读取。
- 英文不是机器直译占位；未审核时保留当前语言策略，不发布半成品英文。
- 金额仍为整数分；只在 UI 边界格式化；显示与输入统一走 `currency.dart`、`amount.dart` 与 `MoneyText`，只读金额恒输出纯数字（小数位取当前作用域或目标账本有效币种），不得在页面硬编码 `¥`、`s.yuan`、币种代码/单位后缀、裸 `formatCents(`/`formatMoney(` 或用旧折算组件；豁免须登记在 `docs/maintenance/currency-ui-allowlist.md` / `docs/maintenance/currency-display-allowlist.md` 并由守护测试校验。
- 产品界面不得出现 ADR/RP/UI-xx、bridge、Rust、DTO、后端未就绪、真机、假数据等工程措辞。

### 5.3 组件复用

- 卡片：`design/components/app_card.dart`。
- 弹层：`design/components/picker_sheet.dart` 的 `PickerSheet<T>`，不要另写白色圆角容器冒充同一 Sheet。
- 分类圆标：`design/components/category_avatar.dart`。
- 分类图标：`pages/create/category_icon.dart`。
- 主题：`design/theme.dart` + `design/tokens.dart`。
- 弹层已用 `PickerSheet<T>`；它已有 safe area、50%～90% 限高和键盘 inset。新选择器必须复用并只在确有需求时扩展它，不引用不存在的 `AppBottomSheet`。

### 5.4 币种作用域与单币种显示边界（ADR-0083）

- 有效显示币种由 Rust 判定，Dart 只经 `displayCurrencyForBook` 映射 `display_currency_*`；跨账本钻取/对比必须用目标书 helper，不得直接取名义 `currencyCode/currencySymbol/currencyDecimals`。
- `CurrencyScope` 挂在根 `MaterialApp.builder`，由 `CurrencySessionController` 在 ensureDb / openDb / switchBook / restore 后刷新；旧非 RMB 待审计账本只读并按 CNY 显示并给审计提示。
- 金额输入组件（`AmountInput(decimals:)`、`KeyPad allowDecimal`、`tryParseAmountText`）按 0/2 位币种驱动；0 位币种拒绝小数点。
- 只读金额恒为纯数字，唯一显示币种文字处是首页「本月结余」Hero 右上角账本币种胶囊；记账/编辑/模板/退款/组合/周期/账户/预算/筛选金额输入不提供币种轮盘、换算预览或单位后缀，UI 写入固定主币 identity（`currencyId: 0`）。新建账本仍可选币种（`CurrencyWheelPicker` 仅用于新建账本），币种管理/FX 设置保留；旧外币明细单行主币数字并归一保存，旧外币模板 legacy 提示重存；跨账本对比按有效显示币种身份提示且不换算，搜索按目标账本小数位显示。

## 6. Android 原生约束

- 只保留现有 `TYPE_ACCESSIBILITY_OVERLAY` 路线；不得改成普通 Activity 或 Flutter 页面。
- Kotlin 只解析 `nativePanelData(draftId)` 返回的 panel_json 数据、渲染和收集输入，不直接访问数据库，不计算余额，不重新实现过滤/幂等。
- 保留当前 `show/dismiss/save/discard/closePicker` 职责与 JNI 名称 `nativePanelData/nativeConfirmDraft/nativeDiscardDraft`。取消 = `nativeDiscardDraft` 后关闭；存草稿 = 直接关闭且保留既有草稿，不自造 `keepDraft/close` 业务路径。
- 分类选择继续使用已有 `categoryId`、`Cat.group`（来自 `groupName`）和 `auto_panel` SharedPreferences 常用排序；不得新造 `catId` 或另一套 id。
- 打开完整选择器、返回、旋转或服务重建时，金额、类型、账户、目标账户、备注、分类和草稿状态不得意外丢失。
- 不新增权限，不绕过系统授权，不把无障碍服务状态写成应用总开关。

## 7. 隐私与测试数据

- 文档、测试、截图和日志只使用合成账本、合成账户和合成金额。
- 不复制真实账单、支付页面、账户余额、备注、标签、导入文件、token、授权码到本目录。
- 真机截图前切换到专用测试账本；遮蔽系统通知、支付余额和第三方账号信息。
- `reference/`、`../apk/` 与原版资源是不可信只读输入，不进入上传或外部请求。

## 8. 必须停止并请示的情况

出现以下任一项，不继续“想办法绕过去”：

1. 需要新增/修改 bridge、DTO、schema、SQL、JNI、备份/CSV 合同。
2. 需要新增依赖或升级 Flutter/Dart/FRB/AGP。
3. 现有测试失败且无法证明是基线已有失败。
4. 发现会重复入账、丢账、错账期、重复计算预算或覆盖他人修改的风险。
5. 真实代码缺少本包假设的字段或函数，且无法通过现有 API 完成。
6. 需要把成员多归属展示改为 `MemberShareDto` 的真实分摊金额统计、为标签新增分摊口径，或为年度报表新增批量分摊查询。`DetailDto.memberIds` 只有 id；真实 `MemberShareDto` 需用 `listDetailMembers(detailId)` 逐笔查询，禁止用平均分摊冒充真实金额。
7. 需要伪造历史资产、备份、云同步、权限或导入导出结果才能通过视觉验收。
8. 真机出现点击穿透、无法关闭、重复窗口、草稿丢失或服务销毁后窗口残留。

停止时提交：现象、证据文件、最小复现、受影响范围、候选方案、需要用户批准的具体事项。

## 9. 明确反模式

以下结果一律退回：

- 新建 `NewApp`、`V5App`、第二套路由/主题后绕开旧 App。
- 只改首页和报表，其他页面保留旧风格。
- 把分类改成一排 chips、普通下拉框或只有前 4 个分类。
- 用自然月字符串匹配正式账单月。
- 用 Dart 对前 200/300 条记录求和冒充全量。
- 把多标签/多成员金额平均分摊，或静默丢弃“无标签/未填写”。
- 用当前账户余额生成历史净资产曲线。
- 用 `toDouble()` 参与账务聚合。
- 只用 toast 表示“已保存/已同步”，实际没有调用成功。
- 只交截图，不跑测试；或只跑测试，不检查真实页面。

## 10. 本包引用的 ADR 对照

| ADR | 真实主题 | 本包用途 |
|---|---|---|
| ADR-0020 | 自动无障碍 overlay | UI-12 窗口形态 |
| ADR-0021 | 无障碍捕获过滤 | 不得扩大捕获范围 |
| ADR-0024 | 悬浮窗分类选择 | 常用排序、草稿和选择语义 |
| ADR-0027 | 本地日历窗口 | 账单月、自然年和显式窗口 |
| ADR-0028 | 统一明细保存 | 记一笔与自动入账共用事务 |
| ADR-0029 | 自动事件身份 | 自动草稿与幂等 |
| ADR-0034 | 预算与图表钻取 | 月预算、分类预算和窗口钻取 |
| ADR-0035 | 分页全量合计与成员分摊 | SearchPageDto 合计、稳定分页、分摊保存约束 |
| ADR-0036 | release 入口门控 | 占位页不作为已实装功能 |
| ADR-0037 | v5.2 UI 迁移 | 本次视觉与选择器决策 |

不要使用错误映射：ADR-0023 是云盘客户端，ADR-0026 是账户期初余额，ADR-0030～0033 分别是备份恢复、非人民币门控、周期日历和明细选项持久化。

## 11. 名称防幻觉清单

以下名字在核验基线的当前工程中**不存在**，不得调用、创建或写成“现有能力”：

```text
searchDetailTotals、SearchTotalDto、SearchFilterResult、DetailUpsertArgs、
DetailSearchArgs、AppBottomSheet、Tokens.tertiaryText、home_recent_n、
home_show_budget、billRange、shiftMonth、scripts/build.ps1、AutoService.kt、
catId、AutoPanel.cancel/keepDraft/close
```

执行者需要任何接口、DTO、组件或配置键时，先 grep 当前代码并在 `03-data-contracts.md` 速查表核对。找不到就停止相关部分并请示，不得凭名称相似度自造。

占位页同样不是功能合同：`/receivable`、`/help`、`/home-settings` 以及设置页的记账/报表/通知/应用锁/桌面小组件与 URL Scheme 等未实装入口，只允许统一占位呈现或按 ADR-0036 隐藏，不在本迁移中实现业务功能。
