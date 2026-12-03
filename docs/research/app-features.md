# 调研报告：原 App 功能清单与界面结构（需求说明书）

> 撰写：2026-11-28 主导 agent。证据：`reference/decoded/AndroidManifest.xml`（132 activity）、
> `res/menu/*.xml`、`com/cxincx/xxjz/*` 包结构、UI dump（`reference/ui/`）。
> 优先级：P0=可用闭环必备 / P1=完整度 / P2=锦上添花；「不复刻」= 依赖外部服务或会员体系。

## 1. 一页总览

「小星记账」= 多账本、多币种、带自动记账的本地复式记账 App。
核心闭环：**记一笔（手动/自动/周期/模板）→ 明细浏览（日历/列表/搜索）→ 统计图表 → 账户余额/资产**。
主界面：底部 3 Tab（首页/账户/图表）+ 悬浮记一笔按钮 + 左抽屉（自动记账、周期账单、报销、应收应付、设置、备份/导出/回收站、反馈、VIP）。

## 2. 主界面与导航

- 底部 Tab（`main_bottom_nav_menu.xml`）：**首页** `navigation_home` / **账户** `navigation_account` / **图表** `navigation_chart`；记账按钮悬浮。
- 抽屉（`main_left_drawer_menu.xml`）：自动记账、周期账单、报销（bx）、应收应付（pre/ysyf）、设置；「数据」组：备份、导入导出、回收站；「产品」组：反馈、VIP（不复刻）。
- 快捷入口 `QuickEntryActivity`（首页可配置入口块）。

## 3. 记一笔（detail 包）

`DetailCreateActivity`：金额键盘（自绘、加减乘/报销位）、支出/收入/转账/借贷 4 型切换、二级分类选择、账户选择（含多账户分摊 multiAccounts）、币种选择 `DetailCurrencyActivity`、时间（默认当前可改）、备注（常用备注 `DetailCommonRemarkManageActivity`/`DetailRemarkSettingActivity`）、标签、商户、成员分摊、关联单 `DetailLinkActivity`、拍照/图库 `DetailPhotoActivity`、位置 `LocationEditActivity`、报销标记、预付（`PreActivity`/`PreIncomeConfirmActivity` 应收应付确认）、拆分 `DetailSplitActivity`、退款 `DetailRefundActivity`（+列表）、分期 installment、模板 `DetailTemplateCreateActivity`。编辑/批量编辑 `DetailEdit/BatchEditActivity`。

## 4. 明细模块

`DetailListActivity`（按月分组列表、日合计/月合计）、日历视图 `DetailCalendarActivity`、搜索 `SearchActivity` + 筛选器 `SearchFilterActivity`（多条件组合、常用筛选 `CommonFilterEntity`）、搜索历史（SearchHistoryEntity）、退款搜索、方案 `SchemeActivity`（Scheme=? 自定义批量方案）。

## 5. 账户模块（account 包）

列表/编辑/详情/对账 `AccountDetailCheckActivity`、账户图表 `AccountChartActivity`、排序（分组/首页）、账户类型创建 `AccountTypeCreateActivity`（8 类：现金/储蓄卡/信用卡/净资产/投资/储值卡/虚拟/借款）、银行卡选择 `AccountBankSelectActivity`、图标库 `AccountIconActivity`、余额提醒 `AccountBalanceNotifyActivity`、到期提醒 `AccountExpireNotifyActivity`、信用卡管理费 `CreditManageFeeActivity`、信用卡账单日/还款日/额度/分期、净资产（isInclude/isRecordNetAssets）。

## 6. 图表模块（chart 包）

`ChartListActivity`（月/年收支总览、分类占比饼图、趋势）→ `ChartDetailListActivity`（点入分类明细）。首页图表配置 `ChartHomeSettingActivity`、`SettingChartActivity`。ChartSummaryEntity 缓存。多账本对比（chartBooks）。

## 7. 预算（main/budget）

`BudgetActivity`/`BudgetDetailActivity`/`BudgetEditActivity`/`BudgetTransferActivity`（预算转移）；BudgetGroup/BudgetItem 两级、按分类/账户/成员组预算、月预算与剩余。

## 8. 周期账单 & 模板

CycleEntity（22 字段，见数据模型报告）：周期类型/起始结束/下次执行/手续费/暂停/错误重试；日期变更广播 `DateChangedBroadcastReceiver` 触发执行。模板 TemplateEntity + 快捷入口。

## 9. 自动记账（详见 app-autoparser.md）

设置页：`AutoSettingActivity`（总开关/通知/暂停）、`AutoConfigActivity`（分 App 开关）、`AutoCustomPkgActivity`（自定义包名）、`AutoDefaultTypeActivity`（默认分类）、`AutoAccountSettingActivity`（支付方式→账户映射）、`AutoDraftActivity`（草稿队列）、`AutoNotifySettingActivity`。悬浮窗 AutoWidget + 常驻通知 + PAUSE/CLOSE/UPDATE/SCHEME 四个广播 action。短信记账 `SmsBroadcastReceiver`（不复刻：需 SMS 权限，P2 可选）。

## 10. 数据管理

备份 `BackupService`/`BackupTipService`（自动备份提醒）、导入导出（CSV `ImportBillEntity`/`ImportTypeMapEntity`，`assets/import.csv` 为导入模板）、回收站（RecycleType/ForDetail/ForAccount/ForBook 四级软删恢复）、多账本管理 `BookManageActivity`/`BookEditActivity`/`BookCoverActivity`/`BookTemplateActivity`（账本模板）。

## 11. 商户/标签/成员/币种

ShopManage/ShopEdit/ShopGroupEdit、TagManage/TagEdit/TagGroupEdit、成员（MemberEntity 分摊/自定义金额）、币种管理（CurrencyEntity + 汇率 rate，自动汇率 auto）。

## 12. 桌面小组件（widget 包）

AppWidget/AppWidget2（快速记账入口+本月概览）、MiuiWidget/MiuiWidget2（MIUI 胶水）。配置 `AppWidgetDataSettingActivity`/`MiuiWidgetDataSettingActivity*`。P2。

## 13. 设置项总表（SettingActivity 群，386 文件的 setting 包核心）

记账设置（DetailCreate/DetailAction/DetailStyle/HomeData/ChartHome/Chart/Book/Link/CommonRemark）、自动记账群（见 §9）、报销设置 `BxSettingActivity`、功能开关 `FeatureSettingActivity`（标签/商户/成员/位置/拍照等模块开关）、主题外观（夜间模式、主题色，`color-night/` 资源）、安全（应用锁 P2）、备份、回收站、帮助 `HelpActivity`、关于 `AboutActivity`。

## 14. VIP 会员与三方（z/wxapi/ypauth 包）——**全部不复刻**

VipActivity/VipDeviceNoMatch/VipForget、PayActivity、微信登录/支付 `WXEntryActivity`/`WXPayEntryActivity`、银联认证 `YPAuthActivity`、友盟/Bugly/推送/广告。功能替代：无（重写版全功能免费本地化）。

## 15. 功能优先级矩阵（重写版执行顺序）

| 优先级 | 功能 | 数据依赖 | 对应工作包 |
|---|---|---|---|
| **P0** | 记一笔（支出/收入/转账，手动金额键盘/分类/账户/时间/备注） | details/categories/accounts/books | WP-05 |
| **P0** | 明细列表（月视图、日/月合计、编辑/删除/软删） | details | WP-06 |
| **P0** | 账户管理与余额（8 类账户、余额重算） | accounts/details | WP-07 |
| **P0** | 分类管理（两级+图标+排序） | categories | WP-07 |
| **P0** | 账本管理（多账本切换、monthStart、币种） | books/currencies | WP-07 |
| **P0** | ObjectBox 数据导入 | data.mdb | WP-02 |
| **P0** | 自动记账（微信+支付宝两主力 App 全规则） | auto_maps/details | WP-03+WP-09 |
| **P1** | 统计图表（月收支/分类占比/趋势） | details | WP-08 |
| **P1** | 搜索+筛选+常用筛选 | details | WP-06 |
| **P1** | 周期账单 | cycles | WP-10 |
| **P1** | 预算 | budgets | WP-10 |
| **P1** | 回收站（软删恢复） | deleted 标记 | WP-10 |
| **P1** | CSV 导出/导入 + 备份 | all | WP-10 |
| **P1** | 借贷（借入/借出/还款，信用卡账单日） | details/accounts | WP-10 |
| **P1** | 报销（bx 状态机） | details | WP-10 |
| **P1** | 币种与汇率（多币种明细） | currencies | WP-07 |
| **P2** | 拆分/关联单/退款/预付应收应付/分期 | details | WP-10+ |
| **P2** | 成员分摊、商户库、标签组 | members/shops/tags | WP-10+ |
| **P2** | 桌面小组件 | - | WP-10+ |
| **P2** | 短信记账、语音记账 | SMS/语音 | 不复刻（P2 可选） |
| 不复刻 | 会员/激活/微信登录支付/银联认证/友盟/Bugly/广告/云同步 | - | - |

## 16. 未确认/存疑

1. 首页（Home）具体布局元素（今日收支卡、快捷入口块、最近明细数）以 ui-main.xml dump + 截图为准（`reference/ui/shot-main.png`），WP-05 实现前对照。
2. 方案（Scheme）与关联单（DetailLink）的确切语义未深挖（P2，实现前再读 `detail/scheme`、`detail/DetailLinkActivity`）。
3. 主题色值未提取（WP-05 时从 `res/values/colors.xml` 挑主色）。
