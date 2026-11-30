// 用户可见文案集中表（WP-12；AGENTS.md §2「文案禁止散落在 UI 代码」的 Dart 侧对位）。
//
// 结构模仿 crates/rstar-core/src/i18n.rs：抽象常量类 + 中英两个 const 实现，
// 运行时按语言代码分派（"zh*" → 中文，其它 → 英文，与 Rust `Lang::from_tag` 同法）。
library;

// 仅供 stringsOf(BuildContext) 使用（Flutter 3.50+ 组件入口为 material_ui 包）
import 'package:material_ui/material_ui.dart' show BuildContext, Localizations;

/// 按 Material 本地化 locale 取文案表（App 当前固定 zh，WP-11 沿袭；
/// 改跟随系统时本函数无需变化）。
RstarStrings stringsOf(BuildContext context) =>
    RstarStrings.fromTag(Localizations.localeOf(context).languageCode);

/// 全部用户可见文案（抽象基类；中英子类编译期保证字段齐全）。
abstract class RstarStrings {
  const RstarStrings();

  // ---- 通用 ----
  String get appName; // R星记账（英文 Rstar）
  String get retry; // 重试
  String get refresh; // 刷新
  String get loadFailed; // 加载失败
  String get uncategorized; // 未分类
  String get comingSoon; // 占位页提示前缀
  String get yuan; // 元

  // ---- 首页 ----
  String get todayExpense; // 今日支出
  String get todayIncome; // 今日收入
  String get monthExpense; // 本月支出
  String get monthIncome; // 本月收入
  String get monthTransfer; // 本月转账
  String get recentTitle; // 最近明细
  String get noRecentBill; // 本月暂无账单
  String get entryDetails; // 明细
  String get entryCharts; // 图表
  String get entryAccounts; // 账户
  String get entryCategories; // 分类
  String get entryBooks; // 账本
  String get entrySettings; // 设置
  String get fabAdd; // 记一笔

  // ---- 应用外壳 / 抽屉（WP-17；规格 docs/ui-spec/03-spec-shell-home.md §1） ----
  String get tabHome; // 首页（底部导航）
  String get tabAccount; // 账户（底部导航）
  String get tabReport; // 报表（底部导航）
  String get openDrawer; // 打开抽屉（☰ 无障碍文案）
  String get selectBook; // 选择账本（▾ / 报表顶栏）
  String get globalSearch; // 全局搜索（🔍）
  String get drawerAutoBookkeeping; // 自动记账
  String get drawerCycle; // 周期记账
  String get drawerReimburse; // 报销管理
  String get drawerReceivable; // 应收应付
  String get drawerSettings; // 设置
  String get sectionData; // 数据（抽屉分组标题）
  String get drawerBackup; // 数据备份与恢复
  String get drawerImportExport; // 账单导入与导出
  String get drawerRecycle; // 回收站
  String get sectionProduct; // 产品（抽屉分组标题）
  String get drawerHelp; // 帮助与反馈
  String get searchTitle; // 全局搜索（占位页标题）
  String get homeSettingsTitle; // 首页设置（占位页标题）
  String get close; // 关闭（提示胶囊右上 ✕）
  String get todayMarker; // 今天（预算进度条刻度）

  /// 抽屉页头「已陪伴 N 天」（原版 `已陪伴2天`，N 为首次使用至今天数）。
  String daysTogether(int days);

  // ---- 首页重做（WP-17；规格 §2 ①~⑥） ----
  String get monthBalance; // 本月结余（封面卡）
  String get coverHint; // 点击封面可进入首页设置
  String get backupNotEnabled; // 尚未开启数据自动备份
  String get moreDetails; // 更多明细
  String get moreBudgets; // 更多预算
  String get monthBudget; // 本月预算
  String get budgetRemainingPerDay; // 剩余日均
  String get emptyHome; // 当前没有数据，快去添加一笔吧~

  /// 回收站提示条「回收站有 N 项待处理」。
  String recycleHasItems(int count);

  // ---- 记一笔 ----
  String get createTitle; // 记一笔
  String get editTitle; // 编辑明细
  String get kindExpense; // 支出
  String get kindIncome; // 收入
  String get kindTransfer; // 转账
  String get kindLoan; // 借贷
  String get save; // 保存
  String get groupLabel; // 分类（一级组行）
  String get categoryLabel; // 分类（二级网格）
  String get accountLabel; // 账户
  String get fromAccount; // 转出账户
  String get toAccount; // 转入账户
  String get timeLabel; // 时间
  String get remarkHint; // 备注（选填）
  String get keySign; // ±
  String get keyBackspace; // ⌫
  String get hideKeyboard; // 收起键盘（备注聚焦时退出 IME）

  // ---- 明细列表 ----
  String get detailsTitle; // 明细
  String get expenseShort; // 支
  String get incomeShort; // 收
  String get noDetails; // 本月暂无明细
  String get delete; // 删除
  String get confirmDelete; // 确认删除
  String get deleteFailed; // 删除失败
  String get weekday1; // 周一
  String get weekday2; // 周二
  String get weekday3; // 周三
  String get weekday4; // 周四
  String get weekday5; // 周五
  String get weekday6; // 周六
  String get weekday7; // 周日

  // ---- 提示消息（对齐 i18n.rs Msg） ----
  String get msgEnterAmount; // 请输入金额
  String get msgSelectAccount; // 请选择账户
  String get msgSelectTargetAccount; // 请选择转入账户
  String get msgSameAccounts; // 转出与转入账户相同
  String get msgSaveFailed; // 保存失败
  String get msgDeleteFailed; // 删除失败
  String get msgSelectCategory; // 请选择分类

  // ---- 通用表单（管理页组 WP-13） ----
  String get edit; // 编辑
  String get cancel; // 取消
  String get name; // 名称
  String get nameHint; // 输入名称…
  String get emptyList; // 暂无内容
  String get enterName; // 请输入名称

  // ---- 账户页 ----
  String get netAssets; // 净资产
  String get newAccount; // 新建账户

  /// 资产报表（账户 Tab 顶栏动作）
  String get accountReport;
  String get editAccount; // 编辑账户
  String get accountKind; // 账户类型
  String get initialBalance; // 初始余额
  String get creditLimit; // 信用额度
  String get includeInNet; // 计入净资产
  String get balanceByDetails; // 余额由明细驱动，编辑时不改余额
  String get kindCash; // 现金
  String get kindBankCard; // 储蓄卡
  String get kindCreditCard; // 信用卡
  String get kindNetAsset; // 净资产账户
  String get kindInvestment; // 投资
  String get kindStoredValue; // 储值卡
  String get kindVirtual; // 虚拟账户
  String get kindDebt; // 借款负债

  // ---- 分类页 ----
  String get newGroup; // 新建一级分类
  String get newCategory; // 新建二级分类
  String get rename; // 改名
  String get moveUp; // 上移
  String get moveDown; // 下移
  String get typeSystem; // 系统

  // ---- 账本页 ----
  String get newBook; // 新建账本
  String get monthStartDay; // 月起算日
  String get currency; // 币种
  String get currentBook; // 当前
  String get cannotDeleteCurrent; // 当前账本不可删
  String get rate; // 汇率
  String get editRate; // 改汇率

  // ---- 图表页 ----
  String get chartMonthTab; // 月
  String get chartYearTab; // 年
  String get expenseCategoryRatio; // 支出分类占比
  String get expenseTrend; // 支出趋势
  String get categoryOther; // 其它
  String get noChartData; // 暂无数据
  String get prevPeriod; // 上一区间
  String get nextPeriod; // 下一区间

  // ---- 回收站（WP-14） ----
  String get recycleTitle; // 回收站
  String get recycleDetails; // 明细
  String get recycleAccounts; // 账户
  String get recycleCategories; // 分类
  String get recycleBooks; // 账本
  String get recycleBudgets; // 预算
  String get recycleCycles; // 周期账单
  String get restore; // 恢复
  String get purge; // 彻底删除
  String get confirmPurge; // 确认彻底删除
  String get emptyRecycle; // 回收站为空

  // ---- 预算页（WP-14） ----
  String get budgetsTitle; // 预算
  String get newBudget; // 新建预算
  String get editBudget; // 编辑预算
  String get budgetTotal; // 总预算
  String get budgetSpent; // 已花
  String get budgetRemaining; // 剩余
  String get noTotalBudgetHint; // 未设总预算：按分类预算展示，不合并总额
  String get budgetOverspent; // 超支
  String get budgetBind; // 绑定
  String get budgetGroupLabel; // 预算组
  String get budgetLimit; // 限额
  String get noBudget; // 本月暂无预算

  // ---- 周期账单页（WP-14） ----
  String get cyclesTitle; // 周期账单
  String get newCycle; // 新建周期账单
  String get editCycle; // 编辑周期账单
  String get cyclePeriod; // 周期
  String get cycleName; // 名称
  String get cycleAmount; // 每期金额
  String get nextRun; // 下次执行
  String get firstRun; // 首次执行
  String get enabledLabel; // 启用
  String get pausedLabel; // 已暂停
  String get importedHistory; // 导入历史，需重建
  String get cycleGenerated; // 本次生成账单数
  String get periodDay; // 每天
  String get periodWeek; // 每周
  String get periodMonth; // 每月
  String get periodQuarter; // 每季
  String get periodYear; // 每年
  String get periodCustom; // 自定义

  /// 周期单位文案（0每天/1每周/2每月/3每季/4每年/5自定义；越界按自定义兜底）。
  String periodName(int period) => switch (period) {
    0 => periodDay,
    1 => periodWeek,
    2 => periodMonth,
    3 => periodQuarter,
    4 => periodYear,
    _ => periodCustom,
  };

  // ---- 报销页（WP-14） ----
  String get reimburseTitle; // 报销
  String get bxPending; // 待报销
  String get bxDone; // 已报销
  String get bxNone; // 未标记
  String get bxTotal; // 待报销合计
  String get noReimburse; // 暂无待报销
  String get bxToggle; // 切换报销状态

  // ---- 币种选择（WP-14 记账页） ----
  String get currencyLabel; // 币种
  String get baseCurrencyHint; // 基准币，按汇率换算
  String get convertedHint; // 换算

  // ---- 记一笔重做（WP-18） ----
  String get keyAgain; // 再记（键盘右列中）
  String get payAccount; // 付款账户
  String get receiveAccount; // 收款账户
  String get unselected; // 未选择（借贷对方）
  String get noMember; // 无成员（角色 chip）
  String get noTag; // 无标签
  String get noShop; // 无商家
  String get noDiscount; // 无优惠
  String get discountLabel; // 优惠
  String get noRefund; // 无退款
  String get refundLabel; // 退款
  String get paid; // 已付款
  String get unpaid; // 未付款
  String get received; // 已收款
  String get notReceived; // 未收款
  String get bxNot; // 非报销
  String get includeInBudgetLabel; // 计入收支和预算
  String get excludeFromBudget; // 不计入收支和预算
  String get noFee; // 无手续费/补贴
  String get feeLabel; // 手续费
  String get dueDate; // 还款日
  String get remarkTitle; // 备注（弹层标题）
  String get remarkEllipsis; // 备注…
  String get addPhoto; // 添加账单图片（相机按钮）
  String get singleAccount; // 单选（账户选择器段控）
  String get comboAccount; // 组合（账户选择器段控）
  String get calculatorTitle; // 计算器
  String get calculatorApply; // 填入金额
  String get calculatorDivideByZero; // 除数不能为 0
  String get recentRemarkTitle; // 常用备注
  String get noRecentRemark; // 暂无常用备注
  String get templates; // 模板（顶栏 ♡）
  String get tagPickerTitle; // 标签（选择器标题）
  String get memberPickerTitle; // 成员（角色选择器标题）
  String get shopPickerTitle; // 商家（选择器标题）
  String get myBooks; // 账本（选择器标题）
  String get msgSelectCounterparty; // 请选择对方账户
  String get msgNoAccount; // 还没有账户
  String get msgNoTemplate; // 模板功能待接入

  // ---- 明细列表 + 搜索（WP-19；规格 docs/ui-spec/05-spec-list-search.md） ----
  String get sortLabel; // 排序
  String get sortByTime; // 时间（排序档）
  String get sortByAmount; // 金额（排序档）
  String get selectAll; // 全选（批量态）
  String get totalLabel; // 合计（批量工具栏 / 搜索结果头）
  String get deleteRecycleHint; // 删除后可在回收站找回
  String get markRefund; // 退款（明细行状态标记）
  String get markExcludeBudget; // 不计入收支（明细行状态标记）
  String get markCycle; // 周期生成（明细行行尾图标提示）
  String get emptyMonthDetails; // 本月还没有记录
  String get monthPickerTitle; // 选择月份（明细页 🗓）
  String get searchHint; // 请输入关键字（搜索框占位）
  String get searchTip; // 可输入金额、类别、标签、商家和备注
  String get searchTipFilter; // 点击右上角漏斗可进行高级筛选
  String get searchFilterTitle; // 高级筛选
  String get searchNoResult; // 没有找到相关记录
  String get clear; // 清空（关键字输入框 ✕）
  String get amountRange; // 金额区间
  String get minAmount; // 最低金额
  String get maxAmount; // 最高金额
  String get dateRange; // 日期区间
  String get startDate; // 起始日期
  String get endDate; // 截止日期
  String get all; // 全部（筛选项取值）
  String get dateThisWeek; // 本周（日期快捷）
  String get dateThisMonth; // 本月（日期快捷）
  String get dateLastMonth; // 上月（日期快捷）
  String get dateLast3Months; // 近三月（日期快捷）
  String get dateThisYear; // 本年（日期快捷）
  String get dateLast7Days; // 近7天（日期快捷）
  String get attrHasPhoto; // 有图片（属性筛选项）
  String get attrHasRefund; // 有退款（属性筛选项）
  String get attrHasDiscount; // 有优惠（属性筛选项）
  String get attrExcludeBudget; // 不计入收支（属性筛选项）
  String get attrReimbursed; // 已报销（属性筛选项）
  String get filterBook; // 账本（筛选项）
  String get filterCategory; // 类别（筛选项）
  String get filterAccount; // 账户（筛选项）
  String get filterTag; // 标签（筛选项）
  String get filterMember; // 角色（筛选项）
  String get filterShop; // 商家（筛选项）
  String get filterCurrency; // 币种（筛选项）
  String get filterBx; // 报销（筛选项）
  String get reset; // 重置（高级筛选底部）
  String get ok; // 确定（高级筛选底部）

  /// 批量工具栏「已选 N 笔」。
  String selectedSummary(int count);

  /// 搜索结果头「共 N 笔」。
  String searchResultSummary(int count);

  /// 明细行行尾图片角标「N 张图片」。
  String photoBadge(int count);

  /// 报销状态标签（0无/1待报销/2已报销；越界按未标记兜底）。
  String bxStateName(int state) => switch (state) {
    1 => bxPending,
    2 => bxDone,
    _ => bxNone,
  };

  /// 账户类型标签（口径同旧 UI `accounts::kind_label`：越界值按借款负债兜底）。
  String accountKindName(int kind) => switch (kind) {
    0 => kindCash,
    1 => kindBankCard,
    2 => kindCreditCard,
    3 => kindNetAsset,
    4 => kindInvestment,
    5 => kindStoredValue,
    6 => kindVirtual,
    _ => kindDebt,
  };

  /// 星期索引（0=周一）→ 文案（与 bridge `DayGroupDto.weekday_index` 对齐）。
  String weekday(int index) => switch (index) {
    0 => weekday1,
    1 => weekday2,
    2 => weekday3,
    3 => weekday4,
    4 => weekday5,
    5 => weekday6,
    _ => weekday7,
  };

  /// 从 BCP-47 语言标记分派（"zh*" → 中文，其它 → 英文；对齐 Rust `Lang::from_tag`：
  /// 空串/未知标记按默认中文处理）。
  static RstarStrings fromTag(String tag) {
    final t = tag.trim();
    if (t.isEmpty) return const RstarStringsZh();
    return t.toLowerCase().startsWith('zh')
        ? const RstarStringsZh()
        : const RstarStringsEn();
  }

  // ---- 账户 Tab / 报表 Tab 重做（WP-20；规格 docs/ui-spec/06-spec-account-report.md） ----
  /// 空态：还没有账户，点击右上角 + 添加。
  String get emptyAccounts;
  /// 净资产卡左下：总资产。
  String get totalAssets;
  /// 净资产卡右下：总负债。
  String get totalLiabilities;
  /// 眼睛按钮（无障碍文案）：隐藏全部金额。
  String get hideAmount;
  /// 眼睛按钮（无障碍文案）：显示全部金额。
  String get showAmount;
  /// 信用卡账户行副标题前缀「已用」（后接 已用金额 / 额度）。
  String get creditUsed;
  /// 编辑账户 Sheet 的删除入口。
  String get deleteAccount;
  /// 删除账户确认弹窗说明（可在回收站恢复）。
  String get msgDeleteAccountConfirm;
  /// 账户分组名：现金。
  String get groupCash;
  /// 账户分组名：储蓄。
  String get groupSavings;
  /// 账户分组名：信用。
  String get groupCredit;
  /// 账户分组名：投资。
  String get groupInvestment;
  /// 账户分组名：借贷。
  String get groupDebt;
  /// 账户分组名：其他。
  String get groupOther;
  /// 报表维度页签：小类（二级分类）。
  String get dimSubcategory;
  /// 报表维度页签：大类（一级分类）。
  String get dimCategory;
  /// 收入卡维度页签：类别（原版收入卡首档文案）。
  String get dimType;
  /// 环形图中心：总支出。
  String get totalExpense;
  /// 环形图中心：总收入。
  String get totalIncome;
  /// 支出卡空态：暂无支出数据。
  String get noExpenseData;
  /// 收入卡空态：暂无收入数据。
  String get noIncomeData;
  /// 支出卡提示条：所有图表均可点击查看详情。
  String get chartTipTap;
  /// 逐月支出卡标题。
  String get monthlyExpense;
  /// 横轴月份单位（中文「月」后缀；英文为空串）。
  String get monthUnit;

  /// 账户分组名（0现金/1储蓄/2信用/3投资/4借贷/其它 → 其他；越界按其他兜底）。
  String accountGroupName(int index) => switch (index) {
    0 => groupCash,
    1 => groupSavings,
    2 => groupCredit,
    3 => groupInvestment,
    4 => groupDebt,
    _ => groupOther,
  };

  /// 逐月支出横轴月份文案（`11月` / 英文 `11`，由 [monthUnit] 决定）。
  String monthLabel(int month) => '$month$monthUnit';

  /// 图例/排行被截断时的剩余条数文案：`还有 N 项`。
  String moreCount(int count);

  // ---- 账本 / 分类管理（WP-21b；规格 07-spec-settings-admin §2） ----
  /// 账本卡第三行：共 N 笔明细（N 为精确值）。
  String bookDetailCount(int count);
  /// 账本卡第三行：共 N+ 笔明细（bridge 无计数函数，超过探测上限时按 N+ 显示）。
  String bookDetailCountMore(int count);
  /// 账本编辑 Sheet 标题（新建走已有 [newBook]）。
  String get editBook;
  /// 账本编辑 Sheet 的封面字段标签。
  String get bookCover;
  /// 封面字段说明：暂用令牌色块（图片封面待 bridge 暴露 `books.icon`）。
  String get bookCoverHint;
  /// 币种字段禁用态说明（编辑账本时币种不可改，同 bridge `update_book` 语义）。
  String get currencyLocked;
  /// 新建账本币种说明：多币种语义落地前仅支持人民币。
  String get currencyRmbOnly;
  /// 已有非人民币账本的只读警告。
  String get currencyNonRmbReadOnly;
  /// 删除账本入口文案。
  String get deleteBook;
  /// 删除账本确认说明（软删 → 回收站可恢复）。
  String get msgDeleteBookConfirm;
  /// 切换账本成功提示（随后返回上一页，外壳重载数据）。
  String get msgBookSwitched;
  /// 分类管理页标题（原版「类别管理」）。
  String get categoryManage;
  /// 一级组行尾的二级分类数量。
  String categoryCount(int count);
  /// 删除一级组的确认说明（提示影响历史明细 + 可回收站恢复）。
  String get msgDeleteGroupWarn;
  /// 删除二级分类的确认说明（提示影响历史明细 + 可回收站恢复）。
  String get msgDeleteCategoryWarn;
  /// 分类编辑 Sheet 的图标字段标签。
  String get categoryIcon;
  /// 分类编辑 Sheet 的颜色字段标签。
  String get categoryColor;
  /// 分类编辑 Sheet 标题（新建走已有 [newCategory]）。
  String get editCategory;
  /// 分组编辑 Sheet 标题（新建走已有 [newGroup]）。
  String get editGroup;
  /// 表单分组标题：收支类型（周期表单的支出/收入分档）。
  String get detailTypeLabel;

  // ---- 预算页视觉重排（WP-21b；规格 07-spec §4） ----
  /// 预算详情大数标签（原版「预算剩余」）。
  String get budgetBalanceTitle;
  /// 预算详情「今日额度」标签（bridge 未提供，展示层按剩余/剩余天数推导）。
  String get budgetTodayQuota;
  /// 预算详情进度条右上「剩余 xx%」（入参已带两位小数，如 `100.00`）。
  String budgetRemainPercent(String percent);
  /// 预算详情操作按钮：转移。
  String get budgetTransfer;
  /// 预算详情操作按钮：报表（进入报表 Tab）。
  String get budgetReport;
  /// 双卡副行：日均。
  String get budgetDailyAvg;
  /// 预算转移未接入提示（bridge 无转移函数，WP-22b 补）。
  String get msgBudgetTransferSoon;

  // ---- 周期页视觉重排（WP-21b；规格 07-spec §5） ----
  /// 周期页页签：周期（区别于分期）。
  String get cycleTypeCycle;
  /// 周期页页签：分期。
  String get cycleTypeInstallment;
  /// 周期页主按钮 / 空态文案：创建任务。
  String get cycleCreateTask;
  /// 周期页空态：暂无任务。
  String get cycleEmpty;
  /// 分期页签说明（bridge 未提供分期字段，WP-22b 补）。
  String get msgInstallmentSoon;

  // ---- 报销页视觉重排（WP-21b；规格 07-spec §6） ----
  /// 已报销页签的合计标签。
  String get bxDoneTotal;
  /// 已报销页签空态。
  String get noDoneReimburse;
  /// 待报销行操作：标记已报销。
  String get bxMarkDone;
  /// 已报销行操作：取消报销（状态回落到未标记，同 bridge 状态机 2→0）。
  String get bxCancel;

  // ---- 回收站视觉重排（WP-21b；规格 07-spec §7） ----
  /// 回收站页脚说明：已删除的数据会被存放在回收站中。
  String get recycleHint;

  // ---- 设置 + 主题与显示（WP-21a；规格 07-spec-settings-admin §1/§1.1） ----
  String get settingsBooksTitle; // 账本管理（设置首屏卡片 1）
  String get settingsBooksSubtitle; // 收支类别、标签等数据管理
  String get settingsThemeTitle; // 主题与显示（卡片 2）
  String get settingsThemeSubtitle; // 界面外观、功能显示等选项
  String get settingsCreateTitle; // 记账设置（卡片 3）
  String get settingsCreateSubtitle; // 记账选项、报销、币种
  String get settingsChartTitle; // 报表与统计（卡片 4）
  String get settingsChartSubtitle; // 报表显示、每月起始日
  String get settingsNotifyTitle; // 通知与提醒（卡片 5）
  String get settingsNotifySubtitle; // 记账提醒、还款提醒
  String get settingsLockTitle; // 应用锁（卡片 6）
  String get settingsLockSubtitle; // 指纹解锁、手势解锁
  String get settingsMoreTitle; // 扩展功能（卡片 7）
  String get settingsMoreSubtitle; // 桌面小组件、URL Scheme
  String get settingsAboutTitle; // 关于（卡片 8）
  String get settingsAboutSubtitle; // 应用信息与隐私说明
  String get aboutVersion; // 版本
  String get aboutVersionName; // 版本名
  String get aboutVersionCode; // 构建号
  String get aboutPackageName; // 包名
  String get aboutVersionLoading; // 正在读取版本…
  String get aboutVersionUnavailable; // 版本信息不可用
  String get aboutPrivacyTitle; // 隐私与数据
  String get aboutPrivacyBody; // 账本数据仅保存在本机……
  String get settingsSaveFailed; // 设置项落库失败的提示（SnackBar）
  String get settingsNotWired; // 设置项尚未接线（仅落库、暂无界面效果）的副标题
  String get themeSectionAppearance; // 主题与显示 → 分组标题：主题外观
  String get themeDynamic; // 动态主题
  String get themeDynamicHint; // 跟随系统主题自动切换应用配色
  String get themeDarkMode; // 深色模式
  String get themeModeSystem; // 深色模式选项：跟随系统
  String get themeModeLight; // 深色模式选项：浅色
  String get themeModeDark; // 深色模式选项：深色
  String get themeAmountColor; // 收支配色
  String get themeAmountColorDefault; // 收支配色选项：支出红色，收入绿色
  String get themeAmountColorSwap; // 收支配色选项：支出绿色，收入红色（红涨绿跌）
  String get themeAmountColorDefaultShort; // 收支配色行右侧短标签：默认
  String get themeAmountColorSwapShort; // 收支配色行右侧短标签：红涨绿跌
  String get themeAmountFont; // 金额字体
  String get themeAmountFontBuiltin; // 金额字体选项：内置
  String get themeFontSize; // 字体大小
  String get themeFontSizeSmall; // 字体大小选项：小
  String get themeFontSizeStandard; // 字体大小选项：标准
  String get themeFontSizeLarge; // 字体大小选项：大
  String get themeSectionHomeNav; // 主题与显示 → 分组标题：首页导航
  String get themeCustomHome; // 自定义首页
  String get themeNavOrder; // 主页导航顺序
  String get themeBottomNav; // 主页底部导航栏（开关）
  String get themeSectionData; // 主题与显示 → 分组标题：数据展示
  String get themeDetailStyle; // 明细列表样式
  String get themeDetailStyleHint; // 设置明细列表的数据显示样式
  String get themeDetailStyleCard; // 明细列表样式选项：卡片
  String get themeDetailStyleCompact; // 明细列表样式选项：紧凑
  String get themeHideSystem; // 隐藏系统明细（开关）

  // ---- 自动记账（WP-23a；规格 docs/ui-spec/01-app-map.md §24） ----
  /// 页面大标题。
  String get autoTitle;
  /// 无障碍服务：已开启。
  String get autoServiceOn;
  /// 无障碍服务：未开启。
  String get autoServiceOff;
  /// 按钮：去系统设置开启。
  String get autoGoEnable;
  /// 未开启时的路径说明。
  String get autoServiceHint;
  /// 分组：支持的应用。
  String get autoAppsTitle;
  /// 分组：记账设置。
  String get autoTargetTitle;
  /// 目标账本行。
  String get autoBookTitle;
  /// 默认账户行。
  String get autoAccountTitle;
  /// 默认账户未设置时的值。
  String get autoAccountNone;
  /// 统计：今日。
  String get autoStatDay;
  /// 统计：本月。
  String get autoStatMonth;
  /// 统计：累计。
  String get autoStatTotal;
  /// 通知开关标题。
  String get autoNotifyTitle;
  /// 通知开关副标题。
  String get autoNotifySubtitle;
  /// 已保存明细标题。
  String get autoSavedTitle;
  /// 已保存明细空态。
  String get autoSavedEmpty;
  /// 隐私说明标题。
  String get autoPrivacyTitle;
  /// 隐私说明正文。
  String get autoPrivacyBody;
  /// 应用名：支付宝。
  String get autoAppAlipay;
  /// 应用名：微信。
  String get autoAppWechat;
  /// 应用名：云闪付。
  String get autoAppUnionpay;
  /// 应用名：京东。
  String get autoAppJd;
  /// 应用名：淘宝/天猫。
  String get autoAppTaobao;
  /// 应用名：美团。
  String get autoAppMeituan;
  /// 应用名：抖音。
  String get autoAppDouyin;
  /// 应用名：拼多多。
  String get autoAppPdd;
  /// 应用名：数字人民币。
  String get autoAppDcep;
  /// 应用名：网商银行。
  String get autoAppMybank;
  /// 落库策略开关：先存草稿确认后入账。
  String get autoDraftMode;
  /// 落库策略说明。
  String get autoDraftModeHint;
  /// 草稿箱标题。
  String get autoDraftBox;
  /// 草稿箱空态。
  String get autoDraftEmpty;
  /// 草稿箱：保存。
  String get autoDraftConfirm;
  /// 草稿箱：删除草稿。
  String get autoDraftDiscard;
  /// 草稿确认入账后的提示。
  String get autoDraftConfirmed;
  /// 预览悬浮窗（验收/调试）。
  String get autoPreviewPanel;

  // ---- 备份 / 导入导出（WP-23b） ----
  /// 本地备份标题。
  String get backupLocalTitle;
  /// 本地备份说明。
  String get backupLocalHint;
  /// 立即备份。
  String get backupNow;
  /// 上次备份时间前缀。
  String get backupLastAt;
  /// 从未备份。
  String get backupNever;
  /// 备份记录标题。
  String get backupListTitle;
  /// 备份列表空态。
  String get backupEmpty;
  /// 恢复备份。
  String get backupRestore;
  /// 恢复确认说明。
  String get backupRestoreConfirm;
  /// 备份另存为。
  String get backupSaveAs;
  /// 备份完成。
  String get backupDone;
  /// 恢复完成。
  String get backupRestoreDone;
  /// 备份失败。
  String get backupFailed;
  /// 恢复失败。
  String get backupRestoreFailed;
  /// 自动备份开关。
  String get backupAutoTitle;
  /// 自动备份说明。
  String get backupAutoHint;
  /// 频率：每天。
  String get backupFreqDaily;
  /// 频率：每 3 天。
  String get backupFreqEvery3Days;
  /// 频率：每周。
  String get backupFreqWeekly;
  /// 保留份数。
  String get backupKeep;
  /// 云盘分组标题。
  String get backupCloudTitle;
  /// 云盘未连接。
  String get backupCloudNotConnected;
  /// 连接阿里云盘。
  String get backupCloudConnect;
  /// 上传当前备份到云盘。
  String get backupCloudUploadNow;
  /// 从云端恢复。
  String get backupCloudRestore;
  /// 云端备份列表标题。
  String get backupCloudList;
  /// 云端备份空态。
  String get backupCloudEmpty;
  /// 断开云盘连接。
  String get backupCloudDisconnect;
  /// 自动上传开关。
  String get backupCloudAuto;
  /// 应用 client_id 输入标题。
  String get backupCloudClientId;
  String get backupCloudClientIdRequired;
  /// 应用 client_secret 输入标题。
  String get backupCloudClientSecret;
  /// client_secret 可空说明。
  String get backupCloudSecretOptional;

  /// 云盘授权：应用凭据已内置的提示。
  String get backupCloudBuiltinHint;
  /// 打开授权页。
  String get backupCloudOpenAuth;
  /// 粘贴授权码。
  String get backupCloudPasteCode;
  String get backupCloudWaitingAuth;
  String get backupCloudAuthTimeout;
  /// 授权码输入提示。
  String get backupCloudCodeHint;
  /// 云盘已连接。
  String get backupCloudConnected;
  /// 云盘操作失败。
  String get backupCloudFailed;
  /// 云盘保留份数。
  String get backupCloudKeep;
  /// 导出 CSV。
  String get exportCsvTitle;
  String get exportCsvHint;
  /// 范围：本月。
  String get exportRangeMonth;
  /// 范围：今年。
  String get exportRangeYear;
  /// 范围：全部。
  String get exportRangeAll;
  /// 导入 CSV。
  String get importCsvTitle;
  /// 导入说明。
  String get importCsvHint;
  /// 导入报告（N 笔成功 / M 行跳过）。
  String importCsvReport(int inserted, int skipped);
  /// 微信/支付宝账单暂不支持。
  String get importCsvUnsupported;
  /// 导出完成（N 笔）。
  String exportCsvDone(int rows);
  /// 导出/导入失败。
  String get importExportFailed;
}

/// 中文文案（默认：目标用户与原 App 均为中文）。
class RstarStringsZh extends RstarStrings {
  const RstarStringsZh();

  @override
  String get appName => 'R星记账';
  @override
  String get retry => '重试';
  @override
  String get refresh => '刷新';
  @override
  String get loadFailed => '加载失败';
  @override
  String get uncategorized => '未分类';
  @override
  String get comingSoon => '将在后续版本接入';
  @override
  String get yuan => '元';

  @override
  String get todayExpense => '今日支出';
  @override
  String get todayIncome => '今日收入';
  @override
  String get monthExpense => '本月支出';
  @override
  String get monthIncome => '本月收入';
  @override
  String get monthTransfer => '本月转账';
  @override
  String get recentTitle => '最近明细';
  @override
  String get noRecentBill => '本月暂无账单';
  @override
  String get entryDetails => '明细';
  @override
  String get entryCharts => '图表';
  @override
  String get entryAccounts => '账户';
  @override
  String get entryCategories => '分类';
  @override
  String get entryBooks => '账本';
  @override
  String get entrySettings => '设置';
  @override
  String get fabAdd => '记一笔';

  // ---- 应用外壳 / 抽屉（WP-17） ----
  @override
  String get tabHome => '首页';
  @override
  String get tabAccount => '账户';
  @override
  String get tabReport => '报表';
  @override
  String get openDrawer => '打开抽屉';
  @override
  String get selectBook => '选择账本';
  @override
  String get globalSearch => '全局搜索';
  @override
  String get drawerAutoBookkeeping => '自动记账';
  @override
  String get drawerCycle => '周期记账';
  @override
  String get drawerReimburse => '报销管理';
  @override
  String get drawerReceivable => '应收应付';
  @override
  String get drawerSettings => '设置';
  @override
  String get sectionData => '数据';
  @override
  String get drawerBackup => '数据备份与恢复';
  @override
  String get drawerImportExport => '账单导入与导出';
  @override
  String get drawerRecycle => '回收站';
  @override
  String get sectionProduct => '产品';
  @override
  String get drawerHelp => '帮助与反馈';
  @override
  String get searchTitle => '全局搜索';
  @override
  String get homeSettingsTitle => '首页设置';
  @override
  String get close => '关闭';
  @override
  String get todayMarker => '今天';
  @override
  String daysTogether(int days) => '已陪伴 $days 天';

  // ---- 首页重做（WP-17） ----
  @override
  String get monthBalance => '本月结余';
  @override
  String get coverHint => '点击封面可进入首页设置';
  @override
  String get backupNotEnabled => '尚未开启数据自动备份';
  @override
  String get moreDetails => '更多明细';
  @override
  String get moreBudgets => '更多预算';
  @override
  String get monthBudget => '本月预算';
  @override
  String get budgetRemainingPerDay => '剩余日均';
  @override
  String get emptyHome => '当前没有数据，快去添加一笔吧~';
  @override
  String recycleHasItems(int count) => '回收站有 $count 项待处理';

  @override
  String get createTitle => '记一笔';
  @override
  String get editTitle => '编辑明细';
  @override
  String get kindExpense => '支出';
  @override
  String get kindIncome => '收入';
  @override
  String get kindTransfer => '转账';
  @override
  String get kindLoan => '借贷';
  @override
  String get save => '保存';
  @override
  String get groupLabel => '分类';
  @override
  String get categoryLabel => '二级分类';
  @override
  String get accountLabel => '账户';
  @override
  String get fromAccount => '转出账户';
  @override
  String get toAccount => '转入账户';
  @override
  String get timeLabel => '时间';
  @override
  String get remarkHint => '备注（选填）';
  @override
  String get keySign => '±';
  @override
  String get keyBackspace => '⌫';
  @override
  String get hideKeyboard => '收起键盘';

  @override
  String get detailsTitle => '明细';
  @override
  String get expenseShort => '支';
  @override
  String get incomeShort => '收';
  @override
  String get noDetails => '本月暂无明细';
  @override
  String get delete => '删除';
  @override
  String get confirmDelete => '确认删除';
  @override
  String get deleteFailed => '删除失败';
  @override
  String get weekday1 => '周一';
  @override
  String get weekday2 => '周二';
  @override
  String get weekday3 => '周三';
  @override
  String get weekday4 => '周四';
  @override
  String get weekday5 => '周五';
  @override
  String get weekday6 => '周六';
  @override
  String get weekday7 => '周日';

  @override
  String get msgEnterAmount => '请输入金额';
  @override
  String get msgSelectAccount => '请选择账户';
  @override
  String get msgSelectTargetAccount => '请选择转入账户';
  @override
  String get msgSameAccounts => '转出与转入账户相同';
  @override
  String get msgSaveFailed => '保存失败';
  @override
  String get msgDeleteFailed => '删除失败';
  @override
  String get msgSelectCategory => '请选择分类';

  // ---- 通用表单（WP-13） ----
  @override
  String get edit => '编辑';
  @override
  String get cancel => '取消';
  @override
  String get name => '名称';
  @override
  String get nameHint => '输入名称…';
  @override
  String get emptyList => '暂无内容';
  @override
  String get enterName => '请输入名称';

  // ---- 账户页 ----
  @override
  String get netAssets => '净资产';
  @override
  String get newAccount => '新建账户';

  @override
  String get accountReport => '资产报表';
  @override
  String get editAccount => '编辑账户';
  @override
  String get accountKind => '账户类型';
  @override
  String get initialBalance => '初始余额';
  @override
  String get creditLimit => '信用额度';
  @override
  String get includeInNet => '计入净资产';
  @override
  String get balanceByDetails => '余额由明细驱动，编辑时不改余额';
  @override
  String get kindCash => '现金';
  @override
  String get kindBankCard => '储蓄卡';
  @override
  String get kindCreditCard => '信用卡';
  @override
  String get kindNetAsset => '净资产账户';
  @override
  String get kindInvestment => '投资';
  @override
  String get kindStoredValue => '储值卡';
  @override
  String get kindVirtual => '虚拟账户';
  @override
  String get kindDebt => '借款负债';

  // ---- 分类页 ----
  @override
  String get newGroup => '新建一级分类';
  @override
  String get newCategory => '新建二级分类';
  @override
  String get rename => '改名';
  @override
  String get moveUp => '上移';
  @override
  String get moveDown => '下移';
  @override
  String get typeSystem => '系统';

  // ---- 账本页 ----
  @override
  String get newBook => '新建账本';
  @override
  String get monthStartDay => '月起算日';
  @override
  String get currency => '币种';
  @override
  String get currentBook => '当前';
  @override
  String get cannotDeleteCurrent => '当前账本不可删';
  @override
  String get rate => '汇率';
  @override
  String get editRate => '改汇率';

  // ---- 图表页 ----
  @override
  String get chartMonthTab => '月';
  @override
  String get chartYearTab => '年';
  @override
  String get expenseCategoryRatio => '支出分类占比';
  @override
  String get expenseTrend => '支出趋势';
  @override
  String get categoryOther => '其它';
  @override
  String get noChartData => '暂无数据';
  @override
  String get prevPeriod => '上一区间';
  @override
  String get nextPeriod => '下一区间';

  // ---- 回收站（WP-14） ----
  @override
  String get recycleTitle => '回收站';
  @override
  String get recycleDetails => '明细';
  @override
  String get recycleAccounts => '账户';
  @override
  String get recycleCategories => '分类';
  @override
  String get recycleBooks => '账本';
  @override
  String get recycleBudgets => '预算';
  @override
  String get recycleCycles => '周期账单';
  @override
  String get restore => '恢复';
  @override
  String get purge => '彻底删除';
  @override
  String get confirmPurge => '确认彻底删除';
  @override
  String get emptyRecycle => '回收站为空';

  // ---- 预算页（WP-14） ----
  @override
  String get budgetsTitle => '预算';
  @override
  String get newBudget => '新建预算';
  @override
  String get editBudget => '编辑预算';
  @override
  String get budgetTotal => '总预算';
  @override
  String get budgetSpent => '已花';
  @override
  String get budgetRemaining => '剩余';
  @override
  String get noTotalBudgetHint => '未设置总预算，按分类预算展示，不合并总额';
  @override
  String get budgetOverspent => '超支';
  @override
  String get budgetBind => '绑定';
  @override
  String get budgetGroupLabel => '预算组';
  @override
  String get budgetLimit => '限额';
  @override
  String get noBudget => '本月暂无预算';

  // ---- 周期账单页（WP-14） ----
  @override
  String get cyclesTitle => '周期账单';
  @override
  String get newCycle => '新建周期账单';
  @override
  String get editCycle => '编辑周期账单';
  @override
  String get cyclePeriod => '周期';
  @override
  String get cycleName => '名称';
  @override
  String get cycleAmount => '每期金额';
  @override
  String get nextRun => '下次执行';
  @override
  String get firstRun => '首次执行';
  @override
  String get enabledLabel => '启用';
  @override
  String get pausedLabel => '已暂停';
  @override
  String get importedHistory => '导入历史，需重建';
  @override
  String get cycleGenerated => '本次生成账单数';
  @override
  String get periodDay => '每天';
  @override
  String get periodWeek => '每周';
  @override
  String get periodMonth => '每月';
  @override
  String get periodQuarter => '每季';
  @override
  String get periodYear => '每年';
  @override
  String get periodCustom => '自定义';

  // ---- 报销页（WP-14） ----
  @override
  String get reimburseTitle => '报销';
  @override
  String get bxPending => '待报销';
  @override
  String get bxDone => '已报销';
  @override
  String get bxNone => '未标记';
  @override
  String get bxTotal => '待报销合计';
  @override
  String get noReimburse => '暂无待报销';
  @override
  String get bxToggle => '切换报销状态';

  // ---- 币种选择（WP-14 记账页） ----
  @override
  String get currencyLabel => '币种';
  @override
  String get baseCurrencyHint => '基准币，按汇率换算';
  @override
  String get convertedHint => '换算';

  // ---- 记一笔重做（WP-18） ----
  @override
  String get keyAgain => '再记';
  @override
  String get payAccount => '付款账户';
  @override
  String get receiveAccount => '收款账户';
  @override
  String get unselected => '未选择';
  @override
  String get noMember => '无成员';
  @override
  String get noTag => '无标签';
  @override
  String get noShop => '无商家';
  @override
  String get noDiscount => '无优惠';
  @override
  String get discountLabel => '优惠';
  @override
  String get noRefund => '无退款';
  @override
  String get refundLabel => '退款';
  @override
  String get paid => '已付款';
  @override
  String get unpaid => '未付款';
  @override
  String get received => '已收款';
  @override
  String get notReceived => '未收款';
  @override
  String get bxNot => '非报销';
  @override
  String get includeInBudgetLabel => '计入收支和预算';
  @override
  String get excludeFromBudget => '不计入收支和预算';
  @override
  String get noFee => '无手续费/补贴';
  @override
  String get feeLabel => '手续费';
  @override
  String get dueDate => '还款日';
  @override
  String get remarkTitle => '备注';
  @override
  String get remarkEllipsis => '备注…';
  @override
  String get addPhoto => '添加账单图片';
  @override
  String get singleAccount => '单选';
  @override
  String get comboAccount => '组合';
  @override
  String get calculatorTitle => '计算器';
  @override
  String get calculatorApply => '填入金额';
  @override
  String get calculatorDivideByZero => '除数不能为 0';
  @override
  String get recentRemarkTitle => '常用备注';
  @override
  String get noRecentRemark => '暂无常用备注';
  @override
  String get templates => '模板';
  @override
  String get tagPickerTitle => '标签';
  @override
  String get memberPickerTitle => '成员';
  @override
  String get shopPickerTitle => '商家';
  @override
  String get myBooks => '账本';
  @override
  String get msgSelectCounterparty => '请选择对方账户';
  @override
  String get msgNoAccount => '还没有账户';
  @override
  String get msgNoTemplate => '模板功能待接入';

  // ---- 账户 Tab / 报表 Tab 重做（WP-20） ----
  @override
  String get emptyAccounts => '还没有账户，点击右上角 + 添加';
  @override
  String get totalAssets => '总资产';
  @override
  String get totalLiabilities => '总负债';
  @override
  String get hideAmount => '隐藏金额';
  @override
  String get showAmount => '显示金额';
  @override
  String get creditUsed => '已用';
  @override
  String get deleteAccount => '删除账户';
  @override
  String get msgDeleteAccountConfirm => '删除后可在回收站恢复';
  @override
  String get groupCash => '现金';
  @override
  String get groupSavings => '储蓄';
  @override
  String get groupCredit => '信用';
  @override
  String get groupInvestment => '投资';
  @override
  String get groupDebt => '借贷';
  @override
  String get groupOther => '其他';
  @override
  String get dimSubcategory => '小类';
  @override
  String get dimCategory => '大类';
  @override
  String get dimType => '类别';
  @override
  String get totalExpense => '总支出';
  @override
  String get totalIncome => '总收入';
  @override
  String get noExpenseData => '暂无支出数据';
  @override
  String get noIncomeData => '暂无收入数据';
  @override
  String get chartTipTap => '所有图表均可点击查看详情';
  @override
  String get monthlyExpense => '逐月支出';
  @override
  String get monthUnit => '月';
  @override
  String moreCount(int count) => '还有 $count 项';

  // ---- 明细列表 + 搜索（WP-19） ----
  @override
  String get sortLabel => '排序';
  @override
  String get sortByTime => '时间';
  @override
  String get sortByAmount => '金额';
  @override
  String get selectAll => '全选';
  @override
  String get totalLabel => '合计';
  @override
  String get deleteRecycleHint => '删除后可在回收站找回';
  @override
  String get markRefund => '退款';
  @override
  String get markExcludeBudget => '不计入收支';
  @override
  String get markCycle => '周期生成';
  @override
  String get emptyMonthDetails => '本月还没有记录';
  @override
  String get monthPickerTitle => '选择月份';
  @override
  String get searchHint => '请输入关键字';
  @override
  String get searchTip => '可输入金额、类别、标签、商家和备注';
  @override
  String get searchTipFilter => '点击右上角漏斗可进行高级筛选';
  @override
  String get searchFilterTitle => '高级筛选';
  @override
  String get searchNoResult => '没有找到相关记录';
  @override
  String get clear => '清空';
  @override
  String get amountRange => '金额区间';
  @override
  String get minAmount => '最低金额';
  @override
  String get maxAmount => '最高金额';
  @override
  String get dateRange => '日期区间';
  @override
  String get startDate => '起始日期';
  @override
  String get endDate => '截止日期';
  @override
  String get all => '全部';
  @override
  String get dateThisWeek => '本周';
  @override
  String get dateThisMonth => '本月';
  @override
  String get dateLastMonth => '上月';
  @override
  String get dateLast3Months => '近三月';
  @override
  String get dateThisYear => '本年';
  @override
  String get dateLast7Days => '近7天';
  @override
  String get attrHasPhoto => '有图片';
  @override
  String get attrHasRefund => '有退款';
  @override
  String get attrHasDiscount => '有优惠';
  @override
  String get attrExcludeBudget => '不计入收支';
  @override
  String get attrReimbursed => '已报销';
  @override
  String get filterBook => '账本';
  @override
  String get filterCategory => '类别';
  @override
  String get filterAccount => '账户';
  @override
  String get filterTag => '标签';
  @override
  String get filterMember => '角色';
  @override
  String get filterShop => '商家';
  @override
  String get filterCurrency => '币种';
  @override
  String get filterBx => '报销';
  @override
  String get reset => '重置';
  @override
  String get ok => '确定';
  @override
  String selectedSummary(int count) => '已选 $count 笔';
  @override
  String searchResultSummary(int count) => '共 $count 笔';
  @override
  String photoBadge(int count) => '$count 张图片';

  // ---- 账本 / 分类管理（WP-21b） ----
  @override
  String bookDetailCount(int count) => '共 $count 笔明细';
  @override
  String bookDetailCountMore(int count) => '共 $count+ 笔明细';
  @override
  String get editBook => '编辑账本';
  @override
  String get bookCover => '封面';
  @override
  String get bookCoverHint => '暂用色块封面，图片封面待接入';
  @override
  String get currencyLocked => '创建后币种不可修改';
  @override
  String get currencyRmbOnly => '当前版本仅支持人民币账本';
  @override
  String get currencyNonRmbReadOnly =>
      '该账本使用非人民币币种，当前版本只读：禁止记账/导入/自动记账，数据不会丢失';
  @override
  String get deleteBook => '删除账本';
  @override
  String get msgDeleteBookConfirm => '删除后账本及其明细一起进入回收站，可在回收站恢复';
  @override
  String get msgBookSwitched => '已切换账本';
  @override
  String get categoryManage => '类别管理';
  @override
  String categoryCount(int count) => '$count 个分类';
  @override
  String get msgDeleteGroupWarn =>
      '删除后该分组与其下分类将不再出现在记账页；历史明细仍保留，可在回收站恢复';
  @override
  String get msgDeleteCategoryWarn =>
      '删除后该分类将不再出现在记账页；历史明细仍保留，可在回收站恢复';
  @override
  String get categoryIcon => '图标';
  @override
  String get categoryColor => '颜色';
  @override
  String get editCategory => '编辑分类';
  @override
  String get editGroup => '编辑分组';
  @override
  String get detailTypeLabel => '收支类型';

  // ---- 预算页视觉重排（WP-21b） ----
  @override
  String get budgetBalanceTitle => '预算剩余';
  @override
  String get budgetTodayQuota => '今日额度';
  @override
  String budgetRemainPercent(String percent) => '剩余 $percent%';
  @override
  String get budgetTransfer => '转移';
  @override
  String get budgetReport => '报表';
  @override
  String get budgetDailyAvg => '日均';
  @override
  String get msgBudgetTransferSoon => '预算转移待接入';

  // ---- 周期页视觉重排（WP-21b） ----
  @override
  String get cycleTypeCycle => '周期';
  @override
  String get cycleTypeInstallment => '分期';
  @override
  String get cycleCreateTask => '创建任务';
  @override
  String get cycleEmpty => '暂无任务';
  @override
  String get msgInstallmentSoon => '分期功能待接入';

  // ---- 报销页视觉重排（WP-21b） ----
  @override
  String get bxDoneTotal => '已报销合计';
  @override
  String get noDoneReimburse => '暂无已报销记录';
  @override
  String get bxMarkDone => '标记已报销';
  @override
  String get bxCancel => '取消报销';

  // ---- 回收站视觉重排（WP-21b） ----
  @override
  String get recycleHint => '已删除的数据会被存放在回收站中';

  // ---- 设置 + 主题与显示（WP-21a） ----
  @override
  String get settingsBooksTitle => '账本管理';
  @override
  String get settingsBooksSubtitle => '收支类别、标签等数据管理';
  @override
  String get settingsThemeTitle => '主题与显示';
  @override
  String get settingsThemeSubtitle => '界面外观、功能显示等选项';
  @override
  String get settingsCreateTitle => '记账设置';
  @override
  String get settingsCreateSubtitle => '记账选项、报销、币种';
  @override
  String get settingsChartTitle => '报表与统计';
  @override
  String get settingsChartSubtitle => '报表显示、每月起始日';
  @override
  String get settingsNotifyTitle => '通知与提醒';
  @override
  String get settingsNotifySubtitle => '记账提醒、还款提醒';
  @override
  String get settingsLockTitle => '应用锁';
  @override
  String get settingsLockSubtitle => '指纹解锁、手势解锁';
  @override
  String get settingsMoreTitle => '扩展功能';
  @override
  String get settingsMoreSubtitle => '桌面小组件、URL Scheme';
  @override
  String get settingsAboutTitle => '关于';
  @override
  String get settingsAboutSubtitle => '应用信息与隐私说明';
  @override
  String get aboutVersion => '版本';
  @override
  String get aboutVersionName => '版本名';
  @override
  String get aboutVersionCode => '构建号';
  @override
  String get aboutPackageName => '包名';
  @override
  String get aboutVersionLoading => '正在读取版本…';
  @override
  String get aboutVersionUnavailable => '版本信息不可用';
  @override
  String get aboutPrivacyTitle => '隐私与数据';
  @override
  String get aboutPrivacyBody =>
      '账本数据仅保存在本机应用目录；备份、导入导出与云同步都由你主动触发。'
      '应用不收集账本内容，也不需要联网即可记账。';
  @override
  String get settingsSaveFailed => '保存失败';
  @override
  String get settingsNotWired => '暂未接入';
  @override
  String get themeSectionAppearance => '主题外观';
  @override
  String get themeDynamic => '动态主题';
  @override
  String get themeDynamicHint => '跟随系统主题自动切换应用配色';
  @override
  String get themeDarkMode => '深色模式';
  @override
  String get themeModeSystem => '跟随系统';
  @override
  String get themeModeLight => '浅色';
  @override
  String get themeModeDark => '深色';
  @override
  String get themeAmountColor => '收支配色';
  @override
  String get themeAmountColorDefault => '支出红色，收入绿色';
  @override
  String get themeAmountColorSwap => '支出绿色，收入红色（红涨绿跌）';
  @override
  String get themeAmountColorDefaultShort => '默认';
  @override
  String get themeAmountColorSwapShort => '红涨绿跌';
  @override
  String get themeAmountFont => '金额字体';
  @override
  String get themeAmountFontBuiltin => '内置';
  @override
  String get themeFontSize => '字体大小';
  @override
  String get themeFontSizeSmall => '小';
  @override
  String get themeFontSizeStandard => '标准';
  @override
  String get themeFontSizeLarge => '大';
  @override
  String get themeSectionHomeNav => '首页导航';
  @override
  String get themeCustomHome => '自定义首页';
  @override
  String get themeNavOrder => '主页导航顺序';
  @override
  String get themeBottomNav => '主页底部导航栏';
  @override
  String get themeSectionData => '数据展示';
  @override
  String get themeDetailStyle => '明细列表样式';
  @override
  String get themeDetailStyleHint => '设置明细列表的数据显示样式';
  @override
  String get themeDetailStyleCard => '卡片';
  @override
  String get themeDetailStyleCompact => '紧凑';
  @override
  String get themeHideSystem => '隐藏系统明细';

  // ---- 自动记账（WP-23a） ----
  @override
  String get autoTitle => '自动记账';
  @override
  String get autoServiceOn => '无障碍服务已开启';
  @override
  String get autoServiceOff => '无障碍服务未开启';
  @override
  String get autoGoEnable => '去开启';
  @override
  String get autoServiceHint => '在「系统设置 → 无障碍 → 已下载的应用」中找到「R星记账」并开启，'
      '支付完成后即可自动记账。';
  @override
  String get autoAppsTitle => '支持的应用';
  @override
  String get autoTargetTitle => '记账设置';
  @override
  String get autoBookTitle => '默认账本';
  @override
  String get autoAccountTitle => '默认账户';
  @override
  String get autoAccountNone => '未设置（按支付页识别）';
  @override
  String get autoStatDay => '今日';
  @override
  String get autoStatMonth => '本月';
  @override
  String get autoStatTotal => '累计';
  @override
  String get autoNotifyTitle => '记账后通知';
  @override
  String get autoNotifySubtitle => '自动记账成功后发送系统通知';
  @override
  String get autoSavedTitle => '已保存的明细';
  @override
  String get autoSavedEmpty => '当前暂无自动识别的数据';
  @override
  String get autoPrivacyTitle => '隐私说明';
  @override
  String get autoPrivacyBody =>
      '自动记账只在本机读取支付页面的文字并写入本机账本，不上传任何数据。';
  @override
  String get autoAppAlipay => '支付宝';
  @override
  String get autoAppWechat => '微信';
  @override
  String get autoAppUnionpay => '云闪付';
  @override
  String get autoAppJd => '京东';
  @override
  String get autoAppTaobao => '淘宝/天猫';
  @override
  String get autoAppMeituan => '美团';
  @override
  String get autoAppDouyin => '抖音';
  @override
  String get autoAppPdd => '拼多多';
  @override
  String get autoAppDcep => '数字人民币';
  @override
  String get autoAppMybank => '网商银行';
  @override
  String get autoDraftMode => '先存草稿，确认后入账';
  @override
  String get autoDraftModeHint => '识别到支付后弹窗确认；关闭则识别即入账';
  @override
  String get autoDraftBox => '草稿箱';
  @override
  String get autoDraftEmpty => '暂无待确认草稿';
  @override
  String get autoDraftConfirm => '保存';
  @override
  String get autoDraftDiscard => '删除';
  @override
  String get autoDraftConfirmed => '已入账';
  @override
  String get autoPreviewPanel => '预览悬浮窗';

  // ---- 备份 / 导入导出（WP-23b） ----
  @override
  String get backupLocalTitle => '本地备份';
  @override
  String get backupLocalHint => '备份保存在本机，可随时恢复到当前账本';
  @override
  String get backupNow => '立即备份';
  @override
  String get backupLastAt => '上次备份';
  @override
  String get backupNever => '从未备份';
  @override
  String get backupListTitle => '备份记录';
  @override
  String get backupEmpty => '暂无备份';
  @override
  String get backupRestore => '恢复';
  @override
  String get backupRestoreConfirm =>
      '恢复将用所选备份覆盖当前数据（会先生成一份恢复前副本）。确定继续？';
  @override
  String get backupSaveAs => '另存为';
  @override
  String get backupDone => '备份完成';
  @override
  String get backupRestoreDone => '已恢复，数据已刷新';
  @override
  String get backupFailed => '备份失败';
  @override
  String get backupRestoreFailed => '恢复失败';
  @override
  String get backupAutoTitle => '自动备份';
  @override
  String get backupAutoHint => '打开应用时若已到期，会在后台自动备份';
  @override
  String get backupFreqDaily => '每天';
  @override
  String get backupFreqEvery3Days => '每 3 天';
  @override
  String get backupFreqWeekly => '每周';
  @override
  String get backupKeep => '保留份数';
  @override
  String get backupCloudTitle => '阿里云盘';
  @override
  String get backupCloudNotConnected => '未连接';
  @override
  String get backupCloudConnect => '连接阿里云盘';
  @override
  String get backupCloudUploadNow => '上传到云盘';
  @override
  String get backupCloudRestore => '从云端恢复';
  @override
  String get backupCloudList => '云端备份';
  @override
  String get backupCloudEmpty => '云端暂无备份';
  @override
  String get backupCloudDisconnect => '断开连接';
  @override
  String get backupCloudAuto => '自动上传';
  @override
  String get backupCloudClientId => 'client_id';
  @override
  String get backupCloudClientIdRequired => '请先填写 client_id';
  @override
  String get backupCloudClientSecret => 'client_secret';
  @override
  String get backupCloudSecretOptional => 'secret 可留空（PKCE 授权通常不需要）';
  @override
  String get backupCloudBuiltinHint => '应用凭据已内置，点击下方按钮登录阿里云盘完成授权即可';
  @override
  String get backupCloudOpenAuth => '打开授权页';
  @override
  @override
  String get backupCloudPasteCode => '粘贴授权码';
  @override
  String get backupCloudWaitingAuth => '请在 R星记账 内完成阿里云盘登录授权，完成后会自动返回';
  @override
  String get backupCloudAuthTimeout => '授权超时，请重试';
  @override
  String get backupCloudCodeHint => '授权完成后浏览器会显示授权码，复制后粘贴到这里';
  @override
  String get backupCloudConnected => '已连接';
  @override
  String get backupCloudFailed => '云盘操作失败';
  @override
  String get backupCloudKeep => '云端保留份数';
  @override
  String get exportCsvTitle => '导出 CSV';
  @override
  String get exportCsvHint => '导出为 CSV 文件，可保存到手机任意位置';
  @override
  String get exportRangeMonth => '本月';
  @override
  String get exportRangeYear => '今年';
  @override
  String get exportRangeAll => '全部';
  @override
  String get importCsvTitle => '导入 CSV';
  @override
  String get importCsvHint => '支持本应用导出的 14 列 CSV（可先在电脑上编辑）';
  @override
  String importCsvReport(int inserted, int skipped) => '导入成功 $inserted 笔，跳过 $skipped 行';
  @override
  String get importCsvUnsupported => '微信/支付宝账单暂不支持，请先转换为 CSV';
  @override
  String exportCsvDone(int rows) => '已导出 $rows 笔';
  @override
  String get importExportFailed => '操作失败';
}

/// 英文文案。
class RstarStringsEn extends RstarStrings {
  const RstarStringsEn();

  @override
  String get appName => 'Rstar';
  @override
  String get retry => 'Retry';
  @override
  String get refresh => 'Refresh';
  @override
  String get loadFailed => 'Load failed';
  @override
  String get uncategorized => 'Uncategorized';
  @override
  String get comingSoon => 'coming in a later release';
  @override
  String get yuan => 'CNY';

  @override
  String get todayExpense => 'Today expense';
  @override
  String get todayIncome => 'Today income';
  @override
  String get monthExpense => 'Month expense';
  @override
  String get monthIncome => 'Month income';
  @override
  String get monthTransfer => 'Month transfer';
  @override
  String get recentTitle => 'Recent';
  @override
  String get noRecentBill => 'No bills this month';
  @override
  String get entryDetails => 'Details';
  @override
  String get entryCharts => 'Charts';
  @override
  String get entryAccounts => 'Accounts';
  @override
  String get entryCategories => 'Categories';
  @override
  String get entryBooks => 'Books';
  @override
  String get entrySettings => 'Settings';
  @override
  String get fabAdd => 'New entry';

  // ---- 应用外壳 / 抽屉（WP-17） ----
  @override
  String get tabHome => 'Home';
  @override
  String get tabAccount => 'Accounts';
  @override
  String get tabReport => 'Report';
  @override
  String get openDrawer => 'Open drawer';
  @override
  String get selectBook => 'Select book';
  @override
  String get globalSearch => 'Search';
  @override
  String get drawerAutoBookkeeping => 'Auto bookkeeping';
  @override
  String get drawerCycle => 'Recurring bills';
  @override
  String get drawerReimburse => 'Reimbursement';
  @override
  String get drawerReceivable => 'Receivables';
  @override
  String get drawerSettings => 'Settings';
  @override
  String get sectionData => 'Data';
  @override
  String get drawerBackup => 'Backup & restore';
  @override
  String get drawerImportExport => 'Import & export';
  @override
  String get drawerRecycle => 'Recycle bin';
  @override
  String get sectionProduct => 'Product';
  @override
  String get drawerHelp => 'Help & feedback';
  @override
  String get searchTitle => 'Search';
  @override
  String get homeSettingsTitle => 'Home settings';
  @override
  String get close => 'Close';
  @override
  String get todayMarker => 'Today';
  @override
  String daysTogether(int days) => 'Together for $days days';

  // ---- 首页重做（WP-17） ----
  @override
  String get monthBalance => 'Balance this month';
  @override
  String get coverHint => 'Tap the cover to open home settings';
  @override
  String get backupNotEnabled => 'Auto backup is not enabled';
  @override
  String get moreDetails => 'More details';
  @override
  String get moreBudgets => 'More budgets';
  @override
  String get monthBudget => 'Budget this month';
  @override
  String get budgetRemainingPerDay => 'Left per day';
  @override
  String get emptyHome => 'No data yet. Add your first entry~';
  @override
  String recycleHasItems(int count) => 'Recycle bin has $count item(s)';

  @override
  String get createTitle => 'New entry';
  @override
  String get editTitle => 'Edit detail';
  @override
  String get kindExpense => 'Expense';
  @override
  String get kindIncome => 'Income';
  @override
  String get kindTransfer => 'Transfer';
  @override
  String get kindLoan => 'Loan';
  @override
  String get save => 'Save';
  @override
  String get groupLabel => 'Group';
  @override
  String get categoryLabel => 'Category';
  @override
  String get accountLabel => 'Account';
  @override
  String get fromAccount => 'From account';
  @override
  String get toAccount => 'To account';
  @override
  String get timeLabel => 'Time';
  @override
  String get remarkHint => 'Note (optional)';
  @override
  String get keySign => '±';
  @override
  String get keyBackspace => '⌫';
  @override
  String get hideKeyboard => 'Hide keyboard';

  @override
  String get detailsTitle => 'Details';
  @override
  String get expenseShort => 'Exp';
  @override
  String get incomeShort => 'Inc';
  @override
  String get noDetails => 'No details this month';
  @override
  String get delete => 'Delete';
  @override
  String get confirmDelete => 'Confirm delete';
  @override
  String get deleteFailed => 'Delete failed';
  @override
  String get weekday1 => 'Mon';
  @override
  String get weekday2 => 'Tue';
  @override
  String get weekday3 => 'Wed';
  @override
  String get weekday4 => 'Thu';
  @override
  String get weekday5 => 'Fri';
  @override
  String get weekday6 => 'Sat';
  @override
  String get weekday7 => 'Sun';

  @override
  String get msgEnterAmount => 'Enter an amount';
  @override
  String get msgSelectAccount => 'Select an account';
  @override
  String get msgSelectTargetAccount => 'Select the target account';
  @override
  String get msgSameAccounts => 'From and to accounts must differ';
  @override
  String get msgSaveFailed => 'Save failed';
  @override
  String get msgDeleteFailed => 'Delete failed';
  @override
  String get msgSelectCategory => 'Select a category';

  // ---- 通用表单（WP-13） ----
  @override
  String get edit => 'Edit';
  @override
  String get cancel => 'Cancel';
  @override
  String get name => 'Name';
  @override
  String get nameHint => 'Enter a name…';
  @override
  String get emptyList => 'Nothing here yet';
  @override
  String get enterName => 'Enter a name';

  // ---- 账户页 ----
  @override
  String get netAssets => 'Net assets';
  @override
  String get newAccount => 'New account';

  @override
  String get accountReport => 'Asset report';
  @override
  String get editAccount => 'Edit account';
  @override
  String get accountKind => 'Account type';
  @override
  String get initialBalance => 'Initial balance';
  @override
  String get creditLimit => 'Credit limit';
  @override
  String get includeInNet => 'Include in net assets';
  @override
  String get balanceByDetails =>
      'Balance is driven by entries; not editable here';
  @override
  String get kindCash => 'Cash';
  @override
  String get kindBankCard => 'Debit card';
  @override
  String get kindCreditCard => 'Credit card';
  @override
  String get kindNetAsset => 'Net asset';
  @override
  String get kindInvestment => 'Investment';
  @override
  String get kindStoredValue => 'Stored-value card';
  @override
  String get kindVirtual => 'Virtual';
  @override
  String get kindDebt => 'Debt';

  // ---- 分类页 ----
  @override
  String get newGroup => 'New group';
  @override
  String get newCategory => 'New subcategory';
  @override
  String get rename => 'Rename';
  @override
  String get moveUp => 'Up';
  @override
  String get moveDown => 'Down';
  @override
  String get typeSystem => 'System';

  // ---- 账本页 ----
  @override
  String get newBook => 'New book';
  @override
  String get monthStartDay => 'Month starts on';
  @override
  String get currency => 'Currency';
  @override
  String get currentBook => 'Current';
  @override
  String get cannotDeleteCurrent => 'Cannot delete current book';
  @override
  String get rate => 'Rate';
  @override
  String get editRate => 'Edit rate';

  // ---- 图表页 ----
  @override
  String get chartMonthTab => 'Month';
  @override
  String get chartYearTab => 'Year';
  @override
  String get expenseCategoryRatio => 'Expense by category';
  @override
  String get expenseTrend => 'Expense trend';
  @override
  String get categoryOther => 'Others';
  @override
  String get noChartData => 'No data';
  @override
  String get prevPeriod => 'Previous';
  @override
  String get nextPeriod => 'Next';

  // ---- 回收站（WP-14） ----
  @override
  String get recycleTitle => 'Recycle bin';
  @override
  String get recycleDetails => 'Details';
  @override
  String get recycleAccounts => 'Accounts';
  @override
  String get recycleCategories => 'Categories';
  @override
  String get recycleBooks => 'Books';
  @override
  String get recycleBudgets => 'Budgets';
  @override
  String get recycleCycles => 'Recurring';
  @override
  String get restore => 'Restore';
  @override
  String get purge => 'Delete forever';
  @override
  String get confirmPurge => 'Confirm delete forever';
  @override
  String get emptyRecycle => 'Recycle bin is empty';

  // ---- 预算页（WP-14） ----
  @override
  String get budgetsTitle => 'Budgets';
  @override
  String get newBudget => 'New budget';
  @override
  String get editBudget => 'Edit budget';
  @override
  String get budgetTotal => 'Total budget';
  @override
  String get budgetSpent => 'Spent';
  @override
  String get budgetRemaining => 'Remaining';
  @override
  String get noTotalBudgetHint =>
      'No total budget set; category budgets are shown without a combined total.';
  @override
  String get budgetOverspent => 'Over budget';
  @override
  String get budgetBind => 'Scope';
  @override
  String get budgetGroupLabel => 'Budget group';
  @override
  String get budgetLimit => 'Limit';
  @override
  String get noBudget => 'No budgets this month';

  // ---- 周期账单页（WP-14） ----
  @override
  String get cyclesTitle => 'Recurring bills';
  @override
  String get newCycle => 'New recurring bill';
  @override
  String get editCycle => 'Edit recurring bill';
  @override
  String get cyclePeriod => 'Period';
  @override
  String get cycleName => 'Name';
  @override
  String get cycleAmount => 'Amount per period';
  @override
  String get nextRun => 'Next run';
  @override
  String get firstRun => 'First run';
  @override
  String get enabledLabel => 'Enabled';
  @override
  String get pausedLabel => 'Paused';
  @override
  String get importedHistory => 'Imported history, needs rebuild';
  @override
  String get cycleGenerated => 'Entries generated';
  @override
  String get periodDay => 'Daily';
  @override
  String get periodWeek => 'Weekly';
  @override
  String get periodMonth => 'Monthly';
  @override
  String get periodQuarter => 'Quarterly';
  @override
  String get periodYear => 'Yearly';
  @override
  String get periodCustom => 'Custom';

  // ---- 报销页（WP-14） ----
  @override
  String get reimburseTitle => 'Reimbursement';
  @override
  String get bxPending => 'Pending';
  @override
  String get bxDone => 'Reimbursed';
  @override
  String get bxNone => 'Not marked';
  @override
  String get bxTotal => 'Pending total';
  @override
  String get noReimburse => 'Nothing pending';
  @override
  String get bxToggle => 'Toggle reimbursement state';

  // ---- 币种选择（WP-14 记账页） ----
  @override
  String get currencyLabel => 'Currency';
  @override
  String get baseCurrencyHint => 'Base currency, converted by rate';
  @override
  String get convertedHint => 'Converted';

  // ---- 记一笔重做（WP-18） ----
  @override
  String get keyAgain => 'Again';
  @override
  String get payAccount => 'Payment account';
  @override
  String get receiveAccount => 'Receiving account';
  @override
  String get unselected => 'Not selected';
  @override
  String get noMember => 'No member';
  @override
  String get noTag => 'No tag';
  @override
  String get noShop => 'No merchant';
  @override
  String get noDiscount => 'No discount';
  @override
  String get discountLabel => 'Discount';
  @override
  String get noRefund => 'No refund';
  @override
  String get refundLabel => 'Refund';
  @override
  String get paid => 'Paid';
  @override
  String get unpaid => 'Unpaid';
  @override
  String get received => 'Received';
  @override
  String get notReceived => 'Not received';
  @override
  String get bxNot => 'Not reimbursable';
  @override
  String get includeInBudgetLabel => 'In budget';
  @override
  String get excludeFromBudget => 'Excluded from budget';
  @override
  String get noFee => 'No fee/subsidy';
  @override
  String get feeLabel => 'Fee';
  @override
  String get dueDate => 'Due date';
  @override
  String get remarkTitle => 'Note';
  @override
  String get remarkEllipsis => 'Note…';
  @override
  String get addPhoto => 'Add receipt photo';
  @override
  String get singleAccount => 'Single';
  @override
  String get comboAccount => 'Combine';
  @override
  String get calculatorTitle => 'Calculator';
  @override
  String get calculatorApply => 'Use amount';
  @override
  String get calculatorDivideByZero => 'Cannot divide by 0';
  @override
  String get recentRemarkTitle => 'Recent notes';
  @override
  String get noRecentRemark => 'No recent notes';
  @override
  String get templates => 'Templates';
  @override
  String get tagPickerTitle => 'Tags';
  @override
  String get memberPickerTitle => 'Members';
  @override
  String get shopPickerTitle => 'Merchants';
  @override
  String get myBooks => 'Books';
  @override
  String get msgSelectCounterparty => 'Select the counterparty account';
  @override
  String get msgNoAccount => 'No accounts yet';
  @override
  String get msgNoTemplate => 'Templates are not available yet';

  // ---- 账户 Tab / 报表 Tab 重做（WP-20） ----
  @override
  String get emptyAccounts =>
      'No accounts yet. Tap + at the top right to add one';
  @override
  String get totalAssets => 'Total assets';
  @override
  String get totalLiabilities => 'Total liabilities';
  @override
  String get hideAmount => 'Hide amounts';
  @override
  String get showAmount => 'Show amounts';
  @override
  String get creditUsed => 'Used';
  @override
  String get deleteAccount => 'Delete account';
  @override
  String get msgDeleteAccountConfirm =>
      'You can restore it from the recycle bin';
  @override
  String get groupCash => 'Cash';
  @override
  String get groupSavings => 'Savings';
  @override
  String get groupCredit => 'Credit';
  @override
  String get groupInvestment => 'Investment';
  @override
  String get groupDebt => 'Loans';
  @override
  String get groupOther => 'Other';
  @override
  String get dimSubcategory => 'Subcategory';
  @override
  String get dimCategory => 'Category';
  @override
  String get dimType => 'Category';
  @override
  String get totalExpense => 'Total expense';
  @override
  String get totalIncome => 'Total income';
  @override
  String get noExpenseData => 'No expense data';
  @override
  String get noIncomeData => 'No income data';
  @override
  String get chartTipTap => 'Tap any chart to see details';
  @override
  String get monthlyExpense => 'Monthly expense';
  @override
  String get monthUnit => '';
  @override
  String moreCount(int count) => '$count more';

  // ---- 明细列表 + 搜索（WP-19） ----
  @override
  String get sortLabel => 'Sort';
  @override
  String get sortByTime => 'Time';
  @override
  String get sortByAmount => 'Amount';
  @override
  String get selectAll => 'Select all';
  @override
  String get totalLabel => 'Total';
  @override
  String get deleteRecycleHint => 'Deleted entries can be restored from the recycle bin';
  @override
  String get markRefund => 'Refund';
  @override
  String get markExcludeBudget => 'Excluded';
  @override
  String get markCycle => 'Generated by cycle';
  @override
  String get emptyMonthDetails => 'No entries this month yet';
  @override
  String get monthPickerTitle => 'Select month';
  @override
  String get searchHint => 'Enter keywords';
  @override
  String get searchTip => 'Search by amount, category, tag, merchant and note';
  @override
  String get searchTipFilter => 'Tap the funnel at top right for advanced filters';
  @override
  String get searchFilterTitle => 'Advanced filters';
  @override
  String get searchNoResult => 'No matching entries';
  @override
  String get clear => 'Clear';
  @override
  String get amountRange => 'Amount range';
  @override
  String get minAmount => 'Min amount';
  @override
  String get maxAmount => 'Max amount';
  @override
  String get dateRange => 'Date range';
  @override
  String get startDate => 'Start date';
  @override
  String get endDate => 'End date';
  @override
  String get all => 'All';
  @override
  String get dateThisWeek => 'This week';
  @override
  String get dateThisMonth => 'This month';
  @override
  String get dateLastMonth => 'Last month';
  @override
  String get dateLast3Months => 'Last 3 months';
  @override
  String get dateThisYear => 'This year';
  @override
  String get dateLast7Days => 'Last 7 days';
  @override
  String get attrHasPhoto => 'Has photos';
  @override
  String get attrHasRefund => 'Has refund';
  @override
  String get attrHasDiscount => 'Has discount';
  @override
  String get attrExcludeBudget => 'Excluded from budget';
  @override
  String get attrReimbursed => 'Reimbursed';
  @override
  String get filterBook => 'Book';
  @override
  String get filterCategory => 'Category';
  @override
  String get filterAccount => 'Account';
  @override
  String get filterTag => 'Tag';
  @override
  String get filterMember => 'Member';
  @override
  String get filterShop => 'Merchant';
  @override
  String get filterCurrency => 'Currency';
  @override
  String get filterBx => 'Reimbursement';
  @override
  String get reset => 'Reset';
  @override
  String get ok => 'OK';
  @override
  String selectedSummary(int count) => '$count selected';
  @override
  String searchResultSummary(int count) => '$count entries';
  @override
  String photoBadge(int count) => '$count photos';

  // ---- 账本 / 分类管理（WP-21b） ----
  @override
  String bookDetailCount(int count) => '$count entries';
  @override
  String bookDetailCountMore(int count) => '$count+ entries';
  @override
  String get editBook => 'Edit book';
  @override
  String get bookCover => 'Cover';
  @override
  String get bookCoverHint => 'Color cover for now; image covers coming later';
  @override
  String get currencyLocked => 'Currency cannot be changed after creation';
  @override
  String get currencyRmbOnly => 'Only CNY ledgers are supported in this version';
  @override
  String get currencyNonRmbReadOnly =>
      'This ledger uses a non-CNY currency. It is read-only in this version: new entries, imports and auto-bookkeeping are disabled; existing data is preserved.';
  @override
  String get deleteBook => 'Delete book';
  @override
  String get msgDeleteBookConfirm =>
      'The book and its entries move to the recycle bin and can be restored';
  @override
  String get msgBookSwitched => 'Book switched';
  @override
  String get categoryManage => 'Category management';
  @override
  String categoryCount(int count) => '$count categories';
  @override
  String get msgDeleteGroupWarn =>
      'The group and its categories will no longer appear when recording. '
      'Existing entries are kept and can be restored from the recycle bin';
  @override
  String get msgDeleteCategoryWarn =>
      'The category will no longer appear when recording. '
      'Existing entries are kept and can be restored from the recycle bin';
  @override
  String get categoryIcon => 'Icon';
  @override
  String get categoryColor => 'Color';
  @override
  String get editCategory => 'Edit category';
  @override
  String get editGroup => 'Edit group';
  @override
  String get detailTypeLabel => 'Type';

  // ---- 预算页视觉重排（WP-21b） ----
  @override
  String get budgetBalanceTitle => 'Budget left';
  @override
  String get budgetTodayQuota => "Today's quota";
  @override
  String budgetRemainPercent(String percent) => '$percent% left';
  @override
  String get budgetTransfer => 'Transfer';
  @override
  String get budgetReport => 'Report';
  @override
  String get budgetDailyAvg => 'Daily avg';
  @override
  String get msgBudgetTransferSoon => 'Budget transfer is not available yet';

  // ---- 周期页视觉重排（WP-21b） ----
  @override
  String get cycleTypeCycle => 'Recurring';
  @override
  String get cycleTypeInstallment => 'Installments';
  @override
  String get cycleCreateTask => 'New task';
  @override
  String get cycleEmpty => 'No tasks';
  @override
  String get msgInstallmentSoon => 'Installments are not available yet';

  // ---- 报销页视觉重排（WP-21b） ----
  @override
  String get bxDoneTotal => 'Reimbursed total';
  @override
  String get noDoneReimburse => 'Nothing reimbursed yet';
  @override
  String get bxMarkDone => 'Mark reimbursed';
  @override
  String get bxCancel => 'Cancel';

  // ---- 回收站视觉重排（WP-21b） ----
  @override
  String get recycleHint => 'Deleted data is kept in the recycle bin';

  // ---- 设置 + 主题与显示（WP-21a） ----
  @override
  String get settingsBooksTitle => 'Books';
  @override
  String get settingsBooksSubtitle => 'Categories, tags and data management';
  @override
  String get settingsThemeTitle => 'Theme & display';
  @override
  String get settingsThemeSubtitle => 'Appearance and display options';
  @override
  String get settingsCreateTitle => 'Entry settings';
  @override
  String get settingsCreateSubtitle => 'Entry options, reimbursement, currency';
  @override
  String get settingsChartTitle => 'Reports & statistics';
  @override
  String get settingsChartSubtitle => 'Report display, month start day';
  @override
  String get settingsNotifyTitle => 'Notifications';
  @override
  String get settingsNotifySubtitle => 'Entry and repayment reminders';
  @override
  String get settingsLockTitle => 'App lock';
  @override
  String get settingsLockSubtitle => 'Fingerprint and gesture unlock';
  @override
  String get settingsMoreTitle => 'Extensions';
  @override
  String get settingsMoreSubtitle => 'Widgets, URL Scheme';
  @override
  String get settingsAboutTitle => 'About';
  @override
  String get settingsAboutSubtitle => 'App info and privacy';
  @override
  String get aboutVersion => 'Version';
  @override
  String get aboutVersionName => 'Version name';
  @override
  String get aboutVersionCode => 'Build number';
  @override
  String get aboutPackageName => 'Package';
  @override
  String get aboutVersionLoading => 'Reading version…';
  @override
  String get aboutVersionUnavailable => 'Version unavailable';
  @override
  String get aboutPrivacyTitle => 'Privacy & data';
  @override
  String get aboutPrivacyBody =>
      'Ledger data stays in this app local directory. Backup, import/export '
      'and cloud sync are always started by you. The app does not collect '
      'ledger contents and works offline.';
  @override
  String get settingsSaveFailed => 'Save failed';
  @override
  String get settingsNotWired => 'Not wired yet';
  @override
  String get themeSectionAppearance => 'Appearance';
  @override
  String get themeDynamic => 'Dynamic theme';
  @override
  String get themeDynamicHint => 'Adapt app colors to the system theme';
  @override
  String get themeDarkMode => 'Dark mode';
  @override
  String get themeModeSystem => 'System';
  @override
  String get themeModeLight => 'Light';
  @override
  String get themeModeDark => 'Dark';
  @override
  String get themeAmountColor => 'Amount colors';
  @override
  String get themeAmountColorDefault => 'Red expense, green income';
  @override
  String get themeAmountColorSwap => 'Green expense, red income';
  @override
  String get themeAmountColorDefaultShort => 'Default';
  @override
  String get themeAmountColorSwapShort => 'Red up, green down';
  @override
  String get themeAmountFont => 'Amount font';
  @override
  String get themeAmountFontBuiltin => 'Built-in';
  @override
  String get themeFontSize => 'Font size';
  @override
  String get themeFontSizeSmall => 'Small';
  @override
  String get themeFontSizeStandard => 'Standard';
  @override
  String get themeFontSizeLarge => 'Large';
  @override
  String get themeSectionHomeNav => 'Home navigation';
  @override
  String get themeCustomHome => 'Custom home';
  @override
  String get themeNavOrder => 'Tab order';
  @override
  String get themeBottomNav => 'Bottom navigation bar';
  @override
  String get themeSectionData => 'Data display';
  @override
  String get themeDetailStyle => 'Detail list style';
  @override
  String get themeDetailStyleHint => 'Choose how detail rows look';
  @override
  String get themeDetailStyleCard => 'Cards';
  @override
  String get themeDetailStyleCompact => 'Compact';
  @override
  String get themeHideSystem => 'Hide system entries';

  // ---- Auto bookkeeping (WP-23a) ----
  @override
  String get autoTitle => 'Auto bookkeeping';
  @override
  String get autoServiceOn => 'Accessibility service is on';
  @override
  String get autoServiceOff => 'Accessibility service is off';
  @override
  String get autoGoEnable => 'Enable';
  @override
  String get autoServiceHint =>
      'Open Settings → Accessibility → Downloaded apps, find "Rstar" and turn it on. '
      'Bills are then created automatically after payment.';
  @override
  String get autoAppsTitle => 'Supported apps';
  @override
  String get autoTargetTitle => 'Bookkeeping defaults';
  @override
  String get autoBookTitle => 'Target book';
  @override
  String get autoAccountTitle => 'Default account';
  @override
  String get autoAccountNone => 'Not set (detected from the payment page)';
  @override
  String get autoStatDay => 'Today';
  @override
  String get autoStatMonth => 'This month';
  @override
  String get autoStatTotal => 'Total';
  @override
  String get autoNotifyTitle => 'Notify after saving';
  @override
  String get autoNotifySubtitle => 'Send a system notification when a bill is saved';
  @override
  String get autoSavedTitle => 'Saved entries';
  @override
  String get autoSavedEmpty => 'No auto-detected entries yet';
  @override
  String get autoPrivacyTitle => 'Privacy';
  @override
  String get autoPrivacyBody =>
      'Auto bookkeeping reads payment page text on this device and writes to the local '
      'ledger only. Nothing is uploaded.';
  @override
  String get autoAppAlipay => 'Alipay';
  @override
  String get autoAppWechat => 'WeChat';
  @override
  String get autoAppUnionpay => 'UnionPay';
  @override
  String get autoAppJd => 'JD';
  @override
  String get autoAppTaobao => 'Taobao/Tmall';
  @override
  String get autoAppMeituan => 'Meituan';
  @override
  String get autoAppDouyin => 'Douyin';
  @override
  String get autoAppPdd => 'Pinduoduo';
  @override
  String get autoAppDcep => 'e-CNY';
  @override
  String get autoAppMybank => 'MYbank';
  @override
  String get autoDraftMode => 'Save as draft first';
  @override
  String get autoDraftModeHint =>
      'Show a confirm panel after a payment is detected; off = save directly';
  @override
  String get autoDraftBox => 'Draft box';
  @override
  String get autoDraftEmpty => 'No pending drafts';
  @override
  String get autoDraftConfirm => 'Save';
  @override
  String get autoDraftDiscard => 'Delete';
  @override
  String get autoDraftConfirmed => 'Saved to ledger';
  @override
  String get autoPreviewPanel => 'Preview floating panel';

  // ---- Backup / import-export (WP-23b) ----
  @override
  String get backupLocalTitle => 'Local backup';
  @override
  String get backupLocalHint => 'Backups stay on this device and can be restored anytime';
  @override
  String get backupNow => 'Back up now';
  @override
  String get backupLastAt => 'Last backup';
  @override
  String get backupNever => 'Never';
  @override
  String get backupListTitle => 'Backup history';
  @override
  String get backupEmpty => 'No backups yet';
  @override
  String get backupRestore => 'Restore';
  @override
  String get backupRestoreConfirm =>
      'Restoring replaces current data with the selected backup (a pre-restore copy is '
      'created first). Continue?';
  @override
  String get backupSaveAs => 'Save as';
  @override
  String get backupDone => 'Backup complete';
  @override
  String get backupRestoreDone => 'Restored. Data reloaded';
  @override
  String get backupFailed => 'Backup failed';
  @override
  String get backupRestoreFailed => 'Restore failed';
  @override
  String get backupAutoTitle => 'Auto backup';
  @override
  String get backupAutoHint => 'Backs up in the background when due at app launch';
  @override
  String get backupFreqDaily => 'Daily';
  @override
  String get backupFreqEvery3Days => 'Every 3 days';
  @override
  String get backupFreqWeekly => 'Weekly';
  @override
  String get backupKeep => 'Keep';
  @override
  String get backupCloudTitle => 'Aliyun Drive';
  @override
  String get backupCloudNotConnected => 'Not connected';
  @override
  String get backupCloudConnect => 'Connect Aliyun Drive';
  @override
  String get backupCloudUploadNow => 'Upload to cloud';
  @override
  String get backupCloudRestore => 'Restore from cloud';
  @override
  String get backupCloudList => 'Cloud backups';
  @override
  String get backupCloudEmpty => 'No cloud backups';
  @override
  String get backupCloudDisconnect => 'Disconnect';
  @override
  String get backupCloudAuto => 'Auto upload';
  @override
  String get backupCloudClientId => 'client_id';
  @override
  String get backupCloudClientIdRequired => 'Enter client_id first';
  @override
  String get backupCloudClientSecret => 'client_secret';
  @override
  String get backupCloudSecretOptional => 'secret optional (usually not needed for PKCE)';
  @override
  String get backupCloudBuiltinHint => 'App credentials are built in — just sign in to Aliyun Drive to authorize.';
  @override
  String get backupCloudOpenAuth => 'Open authorization page';
  @override
  @override
  String get backupCloudPasteCode => 'Paste authorization code';
  @override
  String get backupCloudWaitingAuth => 'Sign in to Aliyun Drive in the page that just opened; you will return here automatically';
  @override
  String get backupCloudAuthTimeout => 'Authorization timed out, please retry';
  @override
  String get backupCloudCodeHint =>
      'After authorizing, the browser shows a code. Copy and paste it here';
  @override
  String get backupCloudConnected => 'Connected';
  @override
  String get backupCloudFailed => 'Cloud operation failed';
  @override
  String get backupCloudKeep => 'Cloud copies to keep';
  @override
  String get exportCsvTitle => 'Export CSV';
  @override
  String get exportCsvHint => 'Export a CSV file to any location on your phone';
  @override
  String get exportRangeMonth => 'This month';
  @override
  String get exportRangeYear => 'This year';
  @override
  String get exportRangeAll => 'All';
  @override
  String get importCsvTitle => 'Import CSV';
  @override
  String get importCsvHint => 'Supports the 14-column CSV exported by this app';
  @override
  String importCsvReport(int inserted, int skipped) =>
      'Imported $inserted entries, skipped $skipped rows';
  @override
  String get importCsvUnsupported =>
      'WeChat/Alipay statements are not supported yet; please convert to CSV first';
  @override
  String exportCsvDone(int rows) => 'Exported $rows entries';
  @override
  String get importExportFailed => 'Operation failed';
}
