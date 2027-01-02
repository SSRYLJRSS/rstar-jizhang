// 用户可见文案集中表（WP-12；AGENTS.md『数据与账务』「文案集中」的 Dart 侧对位）。
//
// 结构模仿 crates/rstar-core/src/i18n.rs：抽象常量类 + 中英两个 const 实现，
// 运行时按语言代码分派（"zh*" → 中文，其它 → 英文，与 Rust `Lang::from_tag` 同法）。
library;

// 仅供 stringsOf(BuildContext) 使用（Flutter 3.50+ 组件入口为 material_ui 包）
import 'package:material_ui/material_ui.dart' show BuildContext, Localizations;

import 'rust/api.dart' show BridgeError;

/// 按 Material 本地化 locale 取文案表（根 `MaterialApp` 已由设置页
/// `configs.app_language` 或系统语言解析出 zh / en）。
RstarStrings stringsOf(BuildContext context) =>
    RstarStrings.fromTag(Localizations.localeOf(context).languageCode);

/// `.rstar` 规则备份/恢复稳定错误码 → 本地化文案；未识别码回退原文。
String backupRulesErrorText(String message, RstarStrings s) {
  if (message.contains('rules_backup_too_large')) {
    return s.backupRulesErrorTooLarge;
  }
  if (message.contains('rules_backup_too_many')) {
    return s.backupRulesErrorTooMany;
  }
  if (message.contains('rules_backup_entry_invalid')) {
    return s.backupRulesErrorEntryInvalid;
  }
  if (message.contains('rules_backup_corrupt')) {
    return s.backupRulesErrorCorrupt;
  }
  if (message.contains('rules_target_changed')) {
    return s.backupRulesErrorTargetChanged;
  }
  return message;
}

/// 图文包导入稳定码全集（与 ADR-0092 / Rust bridge 对齐）。
const Set<String> photoPackageImportErrorCodes = <String>{
  'invalid_zip',
  'encrypted_zip',
  'unsafe_path',
  'duplicate_entry',
  'file_too_large',
  'too_many_entries',
  'package_too_large',
  'compression_ratio',
  'missing_ledger',
  'multiple_ledgers',
  'missing_manifest',
  'invalid_manifest_header',
  'invalid_manifest_row',
  'row_out_of_range',
  'invalid_order',
  'duplicate_mapping',
  'missing_photo',
  'orphan_photo',
  'hash_mismatch',
  'unsupported_photo_format',
  'too_many_photos',
  'photo_too_large',
  'no_ledger_rows',
  'invalid_current_generation',
  'current_generation_changed',
  'photo_storage_error',
  'insufficient_space',
  'canceled',
  'no_current_book',
  'supplement_batch_not_found',
  'supplement_batch_modified',
  'supplement_target_has_photos',
  'supplement_not_found',
  'supplement_already_undone',
  'supplement_cross_book',
  'import_busy',
  'session_not_found',
  'invalid_export_manifest',
  'internal_error',
};

/// 图文包导出稳定码全集（与 ADR-0092 / Rust bridge 对齐）。
const Set<String> photoPackageExportErrorCodes = <String>{
  'book_not_found',
  'invalid_current_generation',
  'export_limit_exceeded',
  'no_ledger_rows',
  'exported_at_mismatch',
  'insufficient_space',
  'export_busy',
  'session_not_found',
  'canceled',
  'export_write_error',
  'internal_error',
};

String _photoErrorMessage(Object error) =>
    error is BridgeError ? error.message : '$error';

String? _photoCodeOf(Object error, String prefix) {
  final message = _photoErrorMessage(error);
  final start = message.indexOf(prefix);
  if (start < 0) return null;
  final rest = message.substring(start + prefix.length);
  final colon = rest.indexOf(':');
  final code = (colon < 0 ? rest : rest.substring(0, colon)).trim();
  if (code.isEmpty || !RegExp(r'^[a-z_]+$').hasMatch(code)) return null;
  return code;
}

/// 仅用于可展开「详情/诊断信息」的脱敏稳定码；未知码收敛到 internal_error。
///
/// 不返回原始异常文本、路径或未知 `<code>`，避免诊断区泄露底层数据。
String? photoPackageDiagnosticCode(Object error) {
  final message = _photoErrorMessage(error);
  if (message.contains('PHOTO_EXPORT_ERR:')) {
    final code = _photoCodeOf(error, 'PHOTO_EXPORT_ERR:');
    final safe = photoPackageExportErrorCodes.contains(code)
        ? code
        : 'internal_error';
    return 'PHOTO_EXPORT_ERR:$safe';
  }
  if (message.contains('PHOTO_PKG_ERR:')) {
    final code = _photoCodeOf(error, 'PHOTO_PKG_ERR:');
    final safe = photoPackageImportErrorCodes.contains(code)
        ? code
        : 'internal_error';
    return 'PHOTO_PKG_ERR:$safe';
  }
  return null;
}

/// PHOTO_PKG_ERR:<code> → 本地化日常短句；未知码走脱敏兜底。
String photoImportErrorText(Object error, RstarStrings s) {
  final code = _photoCodeOf(error, 'PHOTO_PKG_ERR:');
  if (code == null) return s.photoImportExportUnknownError;
  return s.photoImportError(code);
}

/// PHOTO_EXPORT_ERR:<code> → 本地化日常短句；未知码走脱敏兜底。
String photoExportErrorText(Object error, RstarStrings s) {
  final code = _photoCodeOf(error, 'PHOTO_EXPORT_ERR:');
  if (code == null) return s.photoImportExportUnknownError;
  return s.photoExportError(code);
}

/// 按稳定前缀分派导入/导出图文包错误文案。
String photoPackageErrorText(Object error, RstarStrings s) {
  final message = _photoErrorMessage(error);
  if (message.contains('PHOTO_EXPORT_ERR:')) {
    return photoExportErrorText(error, s);
  }
  if (message.contains('PHOTO_PKG_ERR:')) {
    return photoImportErrorText(error, s);
  }
  return s.photoImportExportUnknownError;
}

/// 撤销补图错误文案：人工改动导致保护性失败时明确「本次未撤销」。
String photoUndoErrorText(Object error, RstarStrings s) {
  if (_photoCodeOf(error, 'PHOTO_PKG_ERR:') == 'supplement_batch_modified') {
    return s.photoImportUndoProtected;
  }
  return photoImportErrorText(error, s);
}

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
  String get quickSearch; // 搜索（快捷入口）
  String get quickCalendar; // 日历（快捷入口）
  String get quickBudget; // 预算（快捷入口）
  String get quickCycle; // 周期（快捷入口）
  String get quickReimburse; // 报销（快捷入口）
  String get quickReceivable; // 应收（快捷入口）
  String get quickLinks; // 关联（快捷入口）
  String get quickBackup; // 备份（快捷入口）
  String get quickImportExport; // 导入导出（快捷入口）
  String get quickCloud; // 云盘（快捷入口）
  String get quickRecycle; // 回收站（快捷入口）
  String get quickAutoBookkeeping; // 自动记账（快捷入口）
  String get quickHomeSettings; // 首页设置（快捷入口）
  String get quickCreateSettings; // 记账设置（快捷入口）
  String get fabAdd; // 记一笔

  // ---- 应用外壳 / 抽屉（WP-17；规格见历史外壳与首页规格，内部文档已清理） ----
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
  String get preReceiveTab; // 应收页签
  String get prePayTab; // 应付页签
  String get prePendingTotal; // 待确认合计
  String get preEmptyReceive; // 应收空态
  String get preEmptyPay; // 应付空态
  String get preConfirmTitle; // 确认应收应付标题
  String get preConfirmAmount; // 确认金额
  String get preConfirmOk; // 确认入账
  String get msgPreAmountInvalid; // 确认金额非法
  String get msgPreConfirmFailed; // 确认失败
  String get batchConfirm; // 批量确认
  String selectedCount(int count); // 已选 N 笔

  /// 批量选择进度（已选 selected / total）。
  String selectedCountOf(int selected, int total);
  String get msgPreBatchConfirmHint; // 批量全额确认提示
  String get drawerSettings; // 设置
  String get sectionData; // 数据（抽屉分组标题）
  String get drawerBackup; // 数据备份与恢复
  String get drawerImportExport; // 账单导入与导出
  String get drawerRecycle; // 回收站
  String get sectionProduct; // 产品（抽屉分组标题）
  String get drawerHelp; // 帮助与反馈
  String get searchTitle; // 全局搜索（占位页标题）
  String get homeSettingsTitle; // 首页设置（占位页标题）
  String get homeSettingsHint; // 首页设置说明
  String get homeDisplaySection; // 首页设置：展示
  String get homeShowBudget; // 首页显示预算卡
  String get homeRecentDays; // 最近记录天数
  String get homeRecentLimit; // 最近记录最大条数
  String get homeRecentLimitHint; // 条数与天数同时生效
  String get homeCardOrder; // 首页卡片顺序
  String get homeQuickEntries; // 快捷入口
  String get homeQuickEmpty; // 快捷入口全部隐藏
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
  String get duplicateEntry; // 复制（编辑态）
  String get duplicateReady; // 已复制，修改后保存
  String get kindExpense; // 支出
  String get kindIncome; // 收入
  String get kindTransfer; // 转账
  String get kindLoan; // 借贷
  String get save; // 保存
  String get confirm; // 确认（键盘收起格 / 记账页主按钮）
  String get groupLabel; // 分类（一级组行）
  String get categoryLabel; // 分类（二级网格）
  String get accountLabel; // 账户
  String get fromAccount; // 转出账户
  String get toAccount; // 转入账户
  String get dateLabel; // 日期
  String get timeLabel; // 时间
  String get dateTimePickerTitle; // 选择日期时间
  String get dateTimeYearUnit; // 年
  String get dateTimeMonthUnit; // 月
  String get dateTimeDayUnit; // 日
  String get dateTimeHourUnit; // 时
  String get dateTimeMinuteUnit; // 分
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
  String get deleteRefundChildBlocked; // 退款记录请在退款管理中撤销
  String get deleteRefundedParentBlocked; // 这笔支出有退款，请先撤销退款再删除
  String get msgShareFailed; // 分享失败
  // 异常分类文案（format.dart 的 userError 使用；原始异常不直接展示）
  String get errNetwork; // 网络异常
  String get errPermission; // 权限不足
  String get errStorage; // 存储异常
  String get errGeneric; // 通用操作失败
  String get networkDisabledGeneric; // 联网总开关已关闭（通用）
  String get alipanErrorNetworkDisabled; // 联网总开关已关闭（阿里云盘专用）

  // ---- 联网控制页与功能状态（76b） ----
  String get networkControlTitle; // 联网控制（页面标题/设置入口）
  String get networkControlEntrySubtitle; // 设置页入口副标题
  String get networkMasterTitle; // 联网总开关
  String get networkMasterSubtitleOn; // 开关开启时说明
  String get networkMasterSubtitleOff; // 开关关闭时主说明
  String get networkMasterNote; // 关闭时在途请求/网页说明
  String get networkFeaturesSection; // 各功能联网状态分区标题
  String get networkFeatureFxSubtitle; // 汇率自动更新
  String get networkFeatureHolidaySubtitle; // 节假日在线数据
  String get networkFeatureUpdateSubtitle; // 检查更新与 Release 链接
  String get networkFeatureCloudSubtitle; // 阿里云盘、云备份、云恢复与照片同步
  String get networkFeatureSubscriptionSubtitle; // 规则订阅更新与链接导入
  String get networkDisabledGo; // 去联网控制
  String get holidayNetworkDisabledReason; // 总开关关时暂不能开启节假日联网

  // ---- 官方规则来源说明（77-A） ----
  /// 官方 v2 规则覆盖范围与下载路径。
  String get rulesOfficialScopeNote;

  /// 联网总开关关闭时的规则检查暂停提示。
  String get rulesNetworkPaused;

  // ---- 官方规则订阅卡、同意说明与自动更新（77-A） ----
  String get rulesOfficialCardTitle;
  String get rulesOfficialPackName;
  String get rulesOfficialNotInstalled;
  String get rulesOfficialFirstImportPending;
  String rulesOfficialInstalledVersion(String version);
  String get rulesOfficialCheckUpdate;
  String get rulesOfficialRetry;
  String get rulesOfficialSubAutoUpdate;
  String get rulesOfficialUpdating;
  String rulesOfficialUpdatedTo(String version);
  String rulesOfficialImportedVersion(String version);
  String get rulesOfficialMirrorStaleNotice;
  String get rulesOfficialHistoryTitle;
  String get rulesOfficialHistoryEmpty;
  String get rulesOfficialDetailsToggle;
  String get rulesOfficialDetailsHide;
  String get rulesOfficialSourceDetailsTitle;
  String get rulesOfficialMirrorListTitle;
  String get rulesOfficialCacheNote;
  String get rulesOfficialRequestNote;
  String get rulesOfficialRequestNoIds;
  String get rulesOfficialStorageNote;
  String get rulesOfficialDiagnosticsTitle;
  String rulesOfficialDiagnosticsErrorCode(String code);
  String rulesOfficialDiagnosticsSourceHost(String host);
  String rulesOfficialDiagnosticsVisitedHosts(String hosts);
  String rulesOfficialLastSuccess(String time);
  String get rulesOfficialStaleSourceWarning;
  String get rulesOfficialArchivesTitle;
  String rulesOfficialArchiveVersion(String version);
  String rulesOfficialArchiveSummary(int appCount, int ruleCount);
  String get rulesOfficialArchiveCurrent;
  String get rulesOfficialRestoreAction;
  String get rulesOfficialRestoreTitle;
  String rulesOfficialRestoreConfirm(String current, String target);
  String rulesOfficialRestoreDone(String version);
  String get rulesOfficialRestoredSuspendNote;
  String rulesHistoryImported(String version);
  String get rulesHistoryImportedNoVersion;
  String rulesHistoryUpdated(String version);
  String get rulesHistoryUpdatedNoVersion;
  String rulesHistoryRestored(String version);
  String get rulesHistoryRestoredNoVersion;
  String rulesHistoryFailed(String reason);
  String get rulesStateCorruptNotice;
  String get rulesErrorMirrorInconsistent;
  String get rulesErrorNetwork;
  String get rulesErrorIdSourceConflict;
  String get rulesErrorUnsupportedPack;
  String get rulesErrorInvalidPack;
  String get rulesErrorStorage;
  String get rulesErrorGeneric;

  // ---- 联网总开关关闭：汇率更新与外链（76c） ----
  String get fxErrorNetworkDisabled; // 联网总开关已关闭（汇率专用）
  String get fxNetworkDisabledBanner; // 账本管理汇率卡关闭横幅
  String get fxMasterDisabled; // 汇率状态：总开关已关闭
  String get externalLinkNetworkDisabled; // 联网总开关已关闭，未打开链接

  // ---- 联网总开关关闭：云盘/备份/恢复（76d） ----
  String get cloudNetworkDisabledBanner; // 云盘/备份页关闭横幅
  String get restoreKeptNetworkOffNotice; // 恢复后保留本机关闭
  String get restoreNetworkSaveFailedNotice; // 恢复已成功但关闭设置保存失败
  String get restoreAdoptedNetworkSettingNotice; // 恢复前读不到、采用恢复值
  String get restoreNetworkReadFailedNotice; // 恢复后读取失败保持关闭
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
  String get properties; // 属性（二级分类菜单）
  String get moveUp; // 上移
  String get moveDown; // 下移
  String get stepDown; // 数值步进：减少
  String get stepUp; // 数值步进：增加
  String get typeSystem; // 系统

  // ---- 账本页 ----
  String get newBook; // 新建账本
  String get monthStartDay; // 月起算日
  String get currency; // 币种
  String get addCurrency; // 新增币种
  String get currencyCode; // 币种代码
  String get currencyDeleteHint; // 删除币种确认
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

  /// 自定义周期天数。
  String get cycleCustomDays; // 间隔天数

  /// 工作日规则。
  String get cycleWorkday;

  /// 不限制工作日。
  String get workdayNone;

  /// 普通工作日（周一至周五）。
  String get workdayWeekday;

  /// 法定工作日（含调休补班）。
  String get workdayLegal;

  /// 法定节假日数据不可用。
  String get workdayUnavailable;

  /// 结束条件。
  String get cycleEndMode;

  /// 永不结束。
  String get endNever;

  /// 到指定日期。
  String get cycleEndsOn;

  /// 按执行次数。
  String get endCount;

  /// 结束日期。
  String get cycleEndDate;

  /// 执行次数。
  String get cycleExecuteCount;

  /// 修改调度会重置未来执行进度提示。
  String get cycleScheduleResetHint;

  /// 周期已按工作日规则顺延。
  String get cycleWorkdaySkipped;

  /// 周期执行失败。
  String get cycleError;

  /// 新建分期。
  String get newInstallment;

  /// 分期总金额。
  String get installmentTotal;

  /// 分期期数。
  String get installmentPeriods;

  /// 批量合并。
  String get batchMerge;

  /// 批量复制。
  String get batchCopy;

  /// 拆分账单。
  String get batchSplit;

  /// 批量改日期。
  String get batchChangeDate;

  /// 批量改分类。
  String get batchChangeCategory;

  /// 批量改账户。
  String get batchChangeAccount;

  /// 批量改分类/账户只支持支出与收入（转账/借贷语义不同）。
  String get batchSimpleKindsOnly;

  /// 选中明细类型不一致，需分开批量修改。
  String get batchSameTypeRequired;

  /// 账本内还没有分类（空态入口）。
  String get noCategoriesYet;

  /// 去创建分类。
  String get goCreateCategories;

  /// 从其他账本复制分类。
  String get copyCategories;

  /// 选择复制来源账本。
  String get pickSourceBook;

  /// 没有其他账本可复制。
  String get noOtherBooks;

  /// 复制分类完成（N 个组、M 个分类）。
  String copyCategoriesDone(int groups, int categories);

  /// 复制分类因重名或空白名跳过 N 项分类。
  String copyCategoriesSkipped(int skipped);

  /// 复制分类未完成（目标账本名）：已写入部分保留、可重试。
  String copyCategoriesFailed(String bookName);

  /// 复制到其他账本。
  String get copyToBook;

  /// 迁移到其他账本。
  String get moveToBook;

  /// 迁移确认（目标账本名）。
  String moveToBookHint(String name);

  /// 复制确认（目标账本名）。
  String copyToBookHint(String name);

  /// 没有其他账本。
  String get noOtherBook;

  /// 账本列表加载失败。
  String get booksLoadFailed;

  /// 跨账本转移仅支持人民币账本。
  String get transferRmbOnly;

  /// 目标账本选择器里非人民币账本的置灰原因。
  String get transferTargetNonRmb;

  /// 转移确认：将包含 N 笔明细。
  String transferCountSummary(int count);

  /// 转移确认：将包含 total 笔（其中组合 groups 组，共 members 笔）。
  String transferComboCountSummary(int total, int groups, int members);

  /// 转移失败（未知错误码与 internal 兜底）。
  String get transferFailed;

  /// 未选择要转移的明细。
  String get transferNoSelection;

  /// 未选择目标账本。
  String get transferTargetRequired;

  /// 目标账本不存在或已删除。
  String get transferTargetMissing;

  /// 源账本与目标账本相同。
  String get transferSameBook;

  /// 源账本与目标账本币种不一致。
  String get transferCurrencyMismatch;

  /// 转移涉及非人民币账本。
  String get transferNonRmb;

  /// 源明细不存在或已删除。
  String get transferSourceMissing;

  /// 源账户或分类缺失。
  String get transferSourceAssetMissing;

  /// 源数据无效。
  String get transferSourceInvalid;

  /// 选中的明细来自多个账本。
  String get transferMixedBooks;

  /// 选中的明细已删除。
  String get transferDeleted;

  /// 目标账本存在同名账户/分类/关联组。
  String get transferDuplicate;

  /// 组合账户含退款，整组不能转移。
  String get transferComboRefund;

  /// 含退款的明细不能转移。
  String get transferRefund;

  /// 拆分或合并相关的明细不能转移。
  String get transferSplitMerge;

  /// 带借贷对方的明细不能转移。
  String get transferMember;

  /// 预记明细不能转移。
  String get transferPre;

  /// 系统记录不能转移。
  String get transferSystem;

  /// 照片缺失或不可用。
  String get transferPhotoMissing;

  /// 照片路径无效。
  String get transferPhotoInvalid;

  /// 照片复制失败。
  String get transferPhotoFailed;

  /// 拆分第 N 片金额。
  String splitPartAmount(int index);

  /// 合并提示。
  String get batchMergeHint;

  /// 删除关联提示。
  String get linkDeleteHint;

  /// 从关联移出。
  String get removeFromLink;

  /// 账户扩展信息。
  String get accountExtra;

  /// 卡号。
  String get accountCardNum;

  /// 共享额度组。
  String get sharedLimitGroup;

  /// 共享额度组说明（与最大额度同用）。
  String get sharedLimitHint;
  String get sharedLimits;
  String sharedLimitCount(int count);

  /// 最大额度。
  String get maxLimit;

  /// 账户排序。
  String get accountSort;

  /// 拖动排序把手提示。
  String get accountReorderHandle;

  /// 有筛选时不能拖动排序的提示。
  String get accountReorderDisabled;

  /// 卡有效期。
  String get accountExpireDate;

  /// 卡有效期说明。
  String get accountExpireDateHint;

  /// 账单日归属：当天归本期 / 归下期。
  String get billingDayModeThis;

  /// 归下期。
  String get billingDayModeNext;

  /// 年费：累计金额 / 交易月数 / 达标进度。
  String get annualFeeTypeAmount;

  /// 交易月数。
  String get annualFeeTypeMonths;

  /// 达标进度。
  String get annualFeeProgress;

  /// 撤销对账 / 已撤销。
  String get undoReconcile;

  /// 撤销完成。
  String get undoReconcileDone;

  /// 今日信用卡提示。
  String creditBillToday(String name);

  /// 今天还款。
  String creditRepayToday(String name);

  /// 还有 N 天还款。
  String creditRepaySoon(String name, int days);

  /// 分享照片。
  String get sharePhoto;

  /// 裁剪照片。
  String get cropPhoto;

  /// 还款提醒正文 / 有效期提醒正文。
  String reminderRepayText(String name);

  /// 卡有效期提醒。
  String reminderExpiryText(String name);

  /// 还款提醒开关。
  String get remindRepay;

  /// 卡有效期提醒开关。
  String get remindExpiry;

  /// 标准 18 列单表 XLSX 导出。
  String get exportXlsxTitle;

  /// XLSX 导出说明。
  String get exportXlsxHint;

  /// 帮助页。
  String get helpTitle;

  /// 帮助简介。
  String get helpIntro;

  /// 数据说明标题/正文。
  String get helpDataTitle;

  /// 数据说明正文。
  String get helpDataBody;

  /// 备份说明标题/正文。
  String get helpBackupTitle;

  /// 备份说明正文。
  String get helpBackupBody;

  /// 导入说明标题/正文。
  String get helpImportTitle;

  /// 导入说明正文。
  String get helpImportBody;

  /// 记账默认项。
  String get createDefaultsTitle;

  /// 再记一笔时重置金额。
  String get createResetAmount;

  /// 常用备注。
  String get commonRemarks;

  /// 常用备注说明。
  String get commonRemarksHint;

  /// 添加常用备注。
  String get addRemark;

  /// 默认账单类型。
  String get defaultKind;

  /// 默认账户。
  String get defaultAccount;

  /// 自动选第一个账户。
  String get autoFirstAccount;

  /// 连同已生成账单一起删除。
  String get deleteGeneratedDetails;

  /// 提前执行。
  String get executeNow;

  /// 重试。
  String get retryCycle;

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

  // ---- 共享记账组件 ----
  /// 面板独立操作栏：存草稿。
  String get saveDraft;

  /// 共享金额键盘：退格按钮语义。
  String get keypadBackspace;

  /// 共享金额键盘：收起按钮文案。
  String get keypadCollapse;

  // ---- 记一笔重做（WP-18） ----
  String get keyAgain; // 再记（键盘右列中）
  String get payAccount; // 付款账户
  String get receiveAccount; // 收款账户
  String get unselected; // 未选择（借贷对方）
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
  String get billingDay; // 账单日
  String get repayDayTypeLabel; // 还款日方式
  String get repayFixedDay; // 固定日
  String get repayDelayed; // 账单日后延
  String get hideWhenZero; // 余额为零时隐藏
  String get showZeroBalanceAccounts; // 显示零余额账户
  String get hideZeroBalanceAccounts; // 隐藏零余额账户
  String get accountActions; // 账户操作
  String get accountChecked; // 已核对
  String get accountReconcile; // 对账
  String get accountMarkChecked; // 标记已核对
  String get accountMarkUnchecked; // 取消核对标记
  String get reconcileActualBalance; // 实际余额
  String get reconcileDone; // 已对账
  String get reconcileDiff; // 差额
  String get annualFee; // 年费
  String get annualFeeTypeFixed; // 固定年费
  String get annualFeeTypeCount; // 刷次数免年费
  String get annualFeeAmount; // 年费金额
  String get annualFeeCount; // 免年费次数
  String get annualFeeDelete; // 删除年费规则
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
  String get detailAddress; // 明细地址（占位/编辑标题与标签）
  String get memberPickerTitle; // 借贷对方选择器标题
  String get manageMembers; // 成员管理
  String get addMember; // 新建成员
  String get editMember; // 编辑成员
  String get membersPageHint; // 成员仅用于借贷对方
  String get memberPickerEmpty; // 选择器空态
  String get memberDeletedFallback; // 已删除成员名回退
  String memberDeletedLabel(String name); // 已删除成员展示（参数化）
  String get defaultMember; // 默认成员
  String get changeAvatar; // 更换头像
  String get removeAvatar; // 移除头像
  String get splitEvenly; // 平均分摊
  String get comboAccountTitle; // 组合账户（分账户金额）
  String get comboDeleteHint; // 整组删除确认
  String get msgComboAtLeastTwo; // 组合账户至少选择两个账户
  String get msgComboSumMismatch; // 各账户金额合计需等于账单金额
  String get saveAsTemplate; // 存为模板
  String get templateName; // 模板名称
  String get msgTemplateSaved; // 模板已保存
  String get msgTemplateNameRequired; // 请输入模板名称
  String get msgNoTemplates; // 暂无模板
  String get legacyForeignTemplateHint; // 旧外币模板提示（需重新保存）
  String get legacyForeignTemplateApplied; // 应用旧外币模板时提示金额未沿用
  String get membersEmpty; // 暂无成员
  String get refundTitle; // 退款
  String get addRefund; // 新增退款
  String get refundedTotal; // 已退款
  String get refundable; // 可退
  String get refundAmount; // 退款金额
  String get refundExceeds; // 退款金额超过可退金额
  String get refundDifference; // 退款差额
  String get refundDifferenceHint; // 换货补差等，可留空
  String get refundDifferenceInvalid; // 退款差额格式不正确
  String get refundAccount; // 退款账户
  String get myBooks; // 账本（选择器标题）
  String get msgSelectCounterpartyMember; // 请选择借贷对方成员
  String get counterpartyRequired; // 借贷必须选择对方
  String get counterpartyDeleted; // 对方已删除
  String get counterpartyInvalid; // 对方无效
  String get counterpartyNotAllowed; // 非借贷不能设置对方
  String get counterpartyPresent; // 借贷带对方需先清除
  String get comboLoanNotAllowed; // 组合账户禁止借贷
  String get transferCounterpartyRequired; // 转移借贷需先选择对方
  String get migrationErrPending;
  String get migrationErrConfirmationRequired;
  String get migrationErrPreviewChanged;
  String get migrationErrNotPending;
  String get migrationErrFutureVersion;
  String get migrationErrInvalidTarget;
  String get migrationErrGeneric;
  String get startupRescueBlocked;
  String get startupOpenFailed;
  String get csvLegacyRemovedColumns;
  String get csvV3Unsupported;
  String get csvErrGeneric;
  String get importErrPreflightStale;
  String get importErrSkipSelectionInvalid;
  String get importErrSkipGroupIncomplete;
  String get importErrSkipLineNotInvalid;
  String get importErrTooManyInvalidRows;
  String get importErrNoValidRows;
  String get importErrMissingItemUnresolved;
  String get importErrMissingItemChoiceInvalid;
  String get importErrMissingItemAmbiguous;
  String get importErrCreateNameDuplicate;
  String get importErrMissingItemConflict;
  String get importErrCategoryParentUnresolved;
  String get importErrTooManyMissingItems;
  String get exportErrGeneric;
  String get exportErrRefDeleted;
  String get exportErrCurrencyUnusable;
  String get exportErrCurrencySnapshotMissing;
  String get exportErrGroupMissing;
  String get exportErrLoanRoleUnresolved;
  String get exportErrRefundInconsistent;
  String get exportErrRefundComboOverlap;
  String get exportErrPhotoPackageV2Required;
  String get exportWarningTransferCategoryIgnored;
  String get exportWarningCategoryMissing;
  String get exportWarningImportKeyPlaintextOmitted;
  String get exportWarningRefundGroupOutOfScope;
  String get exportWarningLoanRoleCustom;
  String get v2ReasonRefund;
  String get v2ReasonRefundDiff;
  String get v2ReasonTargetAmount;
  String get v2ReasonCombo;
  String get v2ReasonDueDate;
  String get v2ReasonFeeIncluded;
  String get v2ReasonImportKey;
  String get v2ReasonIsReimburse;
  String get importSkippedMemberSplit;
  String get importDroppedTagsShops;
  String get memberErrGeneric;
  String get migrationDialogTitle;
  String get migrationDialogDeletedTitle;
  String get migrationDialogCleanupTitle;
  String get migrationDialogComboSplitTitle;
  String get migrationDialogLoading;
  String get migrationDialogLoadFailed;
  String get migrationDialogConfirmFailed;
  String get migrationDialogConfirm;
  String get migrationDialogExit;
  String get migrationV12Title;
  String get migrationV12Intro;
  String migrationV12IntroWithDelete(int count);
  String get migrationV12NoDeleteHeadline;
  String migrationV12DeletedTitle(int count);
  String get migrationV12DeletedHint;
  String get migrationV12CleanupNoDeleteTitle;
  String get migrationV12CleanupNoDeleteNote;
  String get migrationV12CleanupKeepTitle;
  String get migrationV12CleanupKeepNote;
  String get migrationV12ShareSummaryMembers;
  String get migrationV12ReasonLegacySplit;
  String get migrationV12ReasonCorruptShare;
  String get migrationV12ReasonComboCascade;
  String get migrationV12ReasonRefundCascade;
  String get migrationV12TagShopTitle;
  String get migrationV12TagShopBody;
  String get migrationV12BudgetTitle;
  String get migrationV12BudgetBody;
  String get migrationV12CleanupMemberSplit;
  String get migrationV12CleanupLoanCounterparty;
  String get migrationV12CleanupComboSplit;
  String get migrationV12CleanupSavedFilters;
  String get migrationV12CleanupTemplates;
  String get migrationV12CleanupAutoMaps;
  String migrationV12CleanupCount(String kind, int count, String showName);
  String get migrationV12Confirm;
  String get migrationV12Exit;
  String get migrationV12Retry;
  String get migrationV12Failed;
  String migrationDeletedReasonText(String code);
  String migrationCleanupKindText(String kind);
  String get msgNoAccount; // 还没有账户
  String get msgLocationDisabled; // 请开启定位服务
  String get msgLocationDenied; // 未获得定位权限
  String get msgNoTemplate; // 模板功能待接入

  // ---- 明细列表 + 搜索（WP-19；规格见历史列表与搜索规格，内部文档已清理） ----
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
  String get searchTip; // 可输入金额、分类和备注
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
  String get filterCategory; // 分类（筛选项）
  String get filterAccount; // 账户（筛选项）
  // 历史键：ADR-0083 后筛选页不再调用，保留兼容旧测试/文案。
  String get filterCurrency; // 币种（筛选项，历史）
  String get filterAmountRangeNote; // 金额区间币种说明（历史）
  String get filterBx; // 报销（筛选项）
  String get reset; // 重置（高级筛选底部）
  String get ok; // 确定（高级筛选底部）

  /// 批量工具栏「已选 N 笔」。
  String selectedSummary(int count);

  /// 搜索结果头「共 N 笔」。
  String searchResultSummary(int count);

  /// 明细行行尾图片角标「N 张图片」。
  String photoBadge(int count);

  /// 图片数据条数校验不通过时的只读提示。
  String get photoDataBroken;

  /// 图片查看器标题。
  String get photoViewerTitle;

  /// 图片查看器空态。
  String get photoViewerEmpty;

  /// 图片查看器顶栏：添加图片。
  String get photoViewerAdd;

  /// 图片查看器顶栏：移除图片。
  String get photoViewerDelete;

  /// 移除图片确认标题。
  String get photoViewerDeleteTitle;

  /// 移除图片确认正文（只移除引用，不删除手机文件）。
  String get photoViewerDeleteBody;

  /// 缩略条操作提示。
  String get photoViewerReorderHint;

  /// 选图来源：拍照。
  String get photoSourceCamera;

  /// 选图来源：从相册选择。
  String get photoSourceGallery;

  /// 图片写回返回 0（账单已删除/不可写）。
  String get msgPhotoUnavailable;

  /// 缩略图无障碍标签「第 index 张，共 total 张」。
  String photoPosition(int index, int total);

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

  /// 从 BCP-47 语言标记分派（空串 → 中文默认，`zh*` → 中文，其它（含未知标记）→ 英文；
  /// 对齐 Rust `Lang::from_tag`）。
  static RstarStrings fromTag(String tag) {
    final t = tag.trim();
    if (t.isEmpty) return const RstarStringsZh();
    return t.toLowerCase().startsWith('zh')
        ? const RstarStringsZh()
        : const RstarStringsEn();
  }

  // ---- 账户 Tab / 报表 Tab 重做（WP-20；规格见历史账户与报表规格，内部文档已清理） ----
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

  /// 收入卡维度页签：分类（原版收入卡首档文案）。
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

  // ---- 账本 / 分类管理（WP-21b；规格见历史设置管理页规格，内部文档已清理） ----
  /// 账本卡第三行：共 N 笔明细（N 为精确值）。
  String bookDetailCount(int count);

  /// 账本卡第三行：共 N+ 笔明细（计数以 `totalCount` 的精确值为准）。
  String bookDetailCountMore(int count);

  /// 账本编辑 Sheet 标题（新建走已有 [newBook]）。
  String get editBook;

  /// 账本编辑 Sheet 的封面字段标签。
  String get bookCover;

  /// 封面字段说明：令牌色块 + 可选 emoji 图标（`books.icon`）。
  String get bookCoverHint;

  /// 账本图标（emoji/短文本；空 = 默认）。
  String get bookIcon;

  /// 复制模板入口。
  String get copyTemplates;

  /// 复制模板说明（来源账本 → 当前账本）。
  String get copyTemplatesHint;

  /// 复制模板结果提示。
  String templatesCopied(int count);

  /// 币种字段禁用态说明（编辑账本时币种不可改，同 bridge `update_book` 语义）。
  String get currencyLocked;

  /// 新建账本币种说明：当前新建账本固定人民币基准。
  String get currencyRmbOnly;

  /// 已有非人民币账本的只读警告。
  String get currencyNonRmbReadOnly;

  /// 删除账本入口文案。
  String get deleteBook;

  /// 删除账本确认说明（软删 → 回收站可恢复）。
  String get msgDeleteBookConfirm;

  /// 切换账本成功提示（随后返回上一页，外壳重载数据）。
  String get msgBookSwitched;

  /// 分类管理页标题（术语统一为「分类」，原版叫「类别」）。
  String get categoryManage;

  /// 记一笔分类选择器右上角的「管理分类」动作。
  String get manageCategories;

  /// 分类管理右列组头：当前一级组下的二级分类数量（组名已由左列展示）。
  String categoryCount(int count);

  /// 删除一级组的确认说明（提示影响历史明细 + 可回收站恢复）。
  String get msgDeleteGroupWarn;

  /// 删除二级分类的确认说明（提示影响历史明细 + 可回收站恢复）。
  String get msgDeleteCategoryWarn;

  /// 三点菜单入口：检查当前账本全部分类的数据问题（无选中组也可用）。
  String get categoryCheck;

  /// 分类检查结果 Sheet 标题。
  String get categoryCheckTitle;

  /// 结果 Sheet 顶栏重新检查动作提示。
  String get categoryCheckRecheck;

  /// 结果 Sheet 作用域说明：当前账本全部类型。
  String get categoryCheckScope;

  /// 分类检查汇总：涉及节点数、总问题项数。
  String categoryCheckSummary(int nodeCount, int issueCount);

  /// 全选当前类型筛选下的可删除节点（跳过不可删除项）。
  String get categoryCheckSelectAllFiltered;

  /// 清空所有已选节点。
  String get clearSelection;

  /// 底部删除按钮（含全局去重后的已选节点数）。
  String categoryCheckDeleteSelected(int count);

  /// 底部已选计数说明（按节点去重）。
  String categoryCheckSelected(int count);

  /// 批量删除二次确认标题。
  String get categoryCheckConfirmTitle;

  /// 批量删除二次确认正文（组数、分类数、其中组级联子分类数）。
  String categoryCheckConfirmBody(int groups, int categories, int cascaded);

  /// 只读/已删除账本提示（只读横幅与删除拒绝提示共用）。
  String get categoryCheckStorageReadonly;

  /// 跨账本归属异常项的固定说明（只展示不可删除）。
  String get categoryCheckBookMismatchManual;

  /// 删除成功提示（实际影响行数、剩余问题项数）。
  String categoryCheckDeleted(int affected, int remaining);

  /// 分类检查内联重试按钮。
  String get categoryCheckRetry;

  /// 分类检查无问题空态文案。
  String get categoryCheckClean;

  /// 分类检查失败兜底文案。
  String get categoryCheckFailed;

  /// 检查结果已变更，需重新检查后重试。
  String get categoryCheckStale;

  /// 分类页未能取得当前账本信息时的失败提示。
  String get categoryCheckBookUnavailable;

  /// 勾选行的语义状态：已选中。
  String get categoryCheckStateSelected;

  /// 勾选行的语义状态：未选中。
  String get categoryCheckStateUnselected;

  /// 当前筛选下没有问题节点。
  String get categoryCheckNoFiltered;

  /// 一级组行：连带软删的 live 子分类数。
  String categoryCheckGroupCascade(int count);

  /// 含其它存储账本 live 子分类的一级组不可删除说明。
  String get categoryCheckGroupCrossBook;

  /// 二级分类行的父组名展示。
  String categoryCheckParentGroup(String name);

  /// 视觉空白/空名称占位。
  String get categoryCheckEmptyName;

  /// 重复聚类卡标题（一级组重名）。
  String categoryCheckDupGroupCard(String name);

  /// 重复聚类卡标题（二级分类重名）。
  String categoryCheckDupCategoryCard(String name);

  /// 异常项卡标题（非重复聚类的异常节点）。
  String get categoryCheckExceptionCard;

  /// 重复节点与聚类内其它项重名的数量说明。
  String categoryCheckDupWith(int count);

  /// 问题 1：一级组重名。
  String get categoryCheckIssueDupGroup;

  /// 问题 2：二级分类重名。
  String get categoryCheckIssueDupCategory;

  /// 问题 3：空白/视觉空白名称。
  String get categoryCheckIssueBlankLike;

  /// 问题 4：父组行不存在（孤儿）。
  String get categoryCheckIssueOrphanMissing;

  /// 问题 5：父组已软删（孤儿）。
  String get categoryCheckIssueOrphanDeleted;

  /// 问题 6：跨存储账本归属异常。
  String get categoryCheckIssueBookMismatch;

  /// 问题 7：分类与父组账单类型不一致。
  String get categoryCheckIssueTypeMismatch;

  /// 智能保留策略：保留内容最多（默认）。
  String get categoryCheckStrategyMost;

  /// 智能保留策略：保留最早。
  String get categoryCheckStrategyOldest;

  /// 智能保留策略：保留最新。
  String get categoryCheckStrategyNewest;

  /// 智能保留策略说明。
  String get categoryCheckStrategyHint;

  /// 全选待删（始终跳过每组建议保留项）。
  String get categoryCheckSelectAllPending;

  /// 重复项建议保留徽标。
  String get categoryCheckSuggestKeep;

  /// 重复项待清理徽标。
  String get categoryCheckPendingCleanup;

  /// 非保留项的轻按钮：设为保留。
  String get categoryCheckSetKeep;

  /// 某组重复项被全部勾选（0 保留）的警告。
  String get categoryCheckNoKeepWarning;

  /// 删除确认中的保留/软删/级联汇总。
  String categoryCheckConfirmRetention(int keep, int deleted, int cascaded);

  /// 节点关联的未软删明细笔数。
  String categoryCheckUsedDetails(int count);

  /// 一级组前几个子分类名预览。
  String categoryCheckSampleChildren(List<String> names, bool hasMore);

  /// 重复项相对创建时间标签：较早（id 较小）。
  String get categoryCheckCreatedOlder;

  /// 重复项相对创建时间标签：较新（id 较大）。
  String get categoryCheckCreatedNewer;

  /// 分类编辑 Sheet 的图标字段标签。
  String get categoryIcon;

  /// 分类编辑 Sheet 的颜色字段标签。
  String get categoryColor;

  /// 分类图标「未设置」选项（按分类名自动匹配图标）。
  String get categoryIconAuto;

  /// 分类图标「未设置」选项的提示。
  String get categoryIconAutoHint;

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

  /// 周期预算：空态/新建/编辑/分组/目标/周期/范围等（v7）。
  String get budgetItemEmpty;
  String get budgetItemPeriodic;
  String get newBudgetGroup;
  String get newBudgetItem;
  String get editBudgetItem;
  String get budgetUngrouped;
  String get budgetTarget;
  String get budgetTargetExpense;
  String get budgetTargetIncome;
  String get budgetTargetBalance;
  String get budgetName;
  String get budgetItemNameRequired;
  String get budgetAmount;
  String get budgetAmountRequired;
  String get budgetUsed;
  String get budgetCarry;
  String get budgetCarryOver;
  String get budgetCarryOverHint;
  String get budgetShowHome;
  String get budgetGroup;
  String get budgetScope;
  String get budgetScopeAll;
  String get budgetScopeGroup;
  String get budgetScopeCategory;
  String get budgetScopeAccount;
  String get budgetPeriodMonth;
  String get budgetPeriodYear;
  String get budgetPeriodWeek;
  String get budgetPeriodDay;
  String get budgetPeriodCustom;
  String get budgetCustomDays;
  String get budgetTransferFrom;
  String get budgetTransferTo;
  String get budgetTransferPick;

  /// 预算周期名（0月/1年/2周/3日/4自定义）。
  String budgetPeriodName(int period);

  /// 预算详情操作按钮：报表（进入报表 Tab）。
  String get budgetReport;

  /// 双卡副行：日均。
  String get budgetDailyAvg;

  /// 预算转移历史提示文案。
  String get msgBudgetTransferSoon;

  // ---- 周期页视觉重排（WP-21b；规格 07-spec §5） ----
  /// 周期页页签：周期（区别于分期）。
  String get cycleTypeCycle;

  /// 周期页页签：分期。
  String get cycleTypeInstallment;

  /// 周期页页签：亲情卡。
  String get cycleTypeFamily;
  String get newFamilyCycle;
  String get familyTarget;
  String get familyFromAccount;
  String get familyHint;
  String get familySameAccount;

  /// 周期页主按钮 / 空态文案：创建任务。
  String get cycleCreateTask;

  /// 周期页空态：暂无任务。
  String get cycleEmpty;

  /// 分期历史提示文案。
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

  // ---- 设置 + 主题与显示（WP-21a；规格见历史设置管理页规格，内部文档已清理） ----
  String get settingsBooksTitle; // 账本管理（设置首屏卡片 1）
  String get settingsBooksSubtitle; // 账本名称、图标与排序
  String get settingsCategoriesSubtitle; // 分类组与二级分类的维护入口
  String get settingsThemeTitle; // 主题与显示（卡片 2）
  String get settingsThemeSubtitle; // 界面外观、功能显示等选项
  String get settingsCreateTitle; // 记账设置（卡片 3）
  String get settingsCreateSubtitle; // 记账选项、报销、币种
  String get settingsChartTitle; // 报表与统计（卡片 4）
  String get settingsChartSubtitle; // 报表显示、每月起始日
  String get settingsNotifyTitle; // 通知与提醒（卡片 5）
  String get dailyReminderTitle; // 每日记账提醒
  String get dailyReminderSubtitle; // 每天固定时间提醒记账
  String get reminderTime; // 提醒时间
  String get reminderEnabled; // 开启每日提醒
  String get reminderScheduled; // 已设置每天提醒
  String get reminderCancelled; // 已关闭每日提醒
  String get reminderRepayTime; // 还款提醒时间
  String get reminderExpiryTime; // 卡到期提醒时间
  String get reminderCustomTitle; // 自定义提醒
  String get reminderCustomAdd; // 新增提醒
  String get reminderCustomEmpty; // 暂无自定义提醒
  String get reminderCustomName; // 提醒名称
  String get reminderCustomAlarm; // 响铃（闹钟式提醒）
  String get reminderCustomDaily; // 每天重复
  String get reminderExactTitle; // 精确提醒权限
  String get reminderExactBody; // 系统未允许精确闹钟
  String get reminderExactAction; // 去允许
  String get settingsNotifySubtitle; // 记账提醒、还款提醒
  String get settingsMembersSubtitle; // 成员管理说明
  String get settingsLinksSubtitle; // 关联说明
  String get settingsLockTitle; // 应用锁（卡片 6）
  String get settingsLockSubtitle; // 指纹解锁、手势解锁
  String get settingsMoreTitle; // 扩展功能（卡片 7）
  String get settingsMoreSubtitle; // 桌面小组件、URL Scheme
  String get settingsAboutTitle; // 关于（卡片 8）
  String get settingsAboutSubtitle; // 应用信息与隐私说明
  String get settingsDeveloperOptionsSubtitle; // 设置页开发者选项入口副标题
  String get devOptionsTitle; // 开发者选项页标题
  String get devCaptureTitle; // 真机采样通道总开关
  String get devCaptureSubtitleOff; // 真机采样通道关闭说明
  String get devCaptureSubtitleOn; // 真机采样通道开启说明
  String get devCaptureNoticeTitle; // 持续监测通知子开关
  String get devCaptureNoticeSubtitle; // 持续监测通知可用说明
  String get devCaptureNoticeNeedsMaster; // 总开关关闭时通知子开关的提示
  String get devCapturePermissionsSection; // 权限状态分组标题
  String get devCaptureAccessibilityLabel; // 无障碍服务状态行
  String get devCaptureAccessibilityRunning; // 无障碍服务运行中
  String get devCaptureAccessibilityOff; // 无障碍服务未开启
  String get devCaptureNotificationLabel; // 通知使用权状态行
  String get devCaptureNotificationOn; // 通知使用权已开启
  String get devCaptureNotificationOff; // 通知使用权未开启
  String get devCaptureOcrLabel; // 本机 OCR 状态行
  String get devCaptureOcrAvailable; // 本机 OCR 可用
  String get devCaptureOcrUnavailable; // 本机 OCR 不可用
  String get devCaptureGoSettings; // 权限状态行跳转按钮
  String get devCaptureConnectionSection; // 本机连接分组标题
  String get devCapturePortLabel; // 当前端口
  String get devCaptureCopyCommand; // 复制 adb 命令按钮
  String get devCaptureCopied; // 命令已复制提示
  String get devCaptureCopyFailed; // 命令复制失败提示
  String get devCapturePrivacyNote; // 本机连接隐私提醒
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
  String get themeSeed; // 主题色
  String get themeSeedDefault; // 主题色：默认品牌蓝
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
  String get themeFontSizeExtraSmall; // 字体大小选项：超小
  String get themeFontSizeSmall; // 字体大小选项：小
  String get themeFontSizeStandard; // 字体大小选项：标准
  String get themeFontSizeMedium; // 字体大小选项：中
  String get themeFontSizeLarge; // 字体大小选项：大
  String get themeFontSizeExtraLarge; // 字体大小选项：超大
  String get themeFontSizeFollowSystem; // 字体大小：跟随系统
  String get themeFontSizeFollowSystemHint; // 字体大小：跟随系统说明（开启时）
  String get themeFontSizeFixedHint; // 字体大小：固定档说明（关闭跟随系统时）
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
  String get themeHideSystemHint; // 系统明细说明

  // ---- 自动记账（WP-23a；规格见历史应用地图，内部文档已清理） ----
  /// 页面大标题。
  String get autoTitle;

  /// 无障碍服务：已开启。
  String get autoServiceOn;

  /// 无障碍服务：未开启。
  String get autoServiceOff;

  /// 按钮：去系统设置开启。
  String get autoGoEnable;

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

  /// 通知监听兜底：标题。
  String get autoNotifListenerTitle;

  /// 通知监听兜底：未授权。
  String get autoNotifListenerOff;

  /// 通知监听兜底：已授权但服务未连接。
  String get autoNotifListenerPending;

  /// 通知监听兜底：已连接。
  String get autoNotifListenerOn;

  /// 通知监听兜底：去授权按钮。
  String get autoNotifGoEnable;

  /// 通知监听兜底：已跳转系统设置提示。
  String get autoNotifOpened;

  /// 历史记录标题。
  String get autoSavedTitle;

  /// 历史记录空态。
  String get autoSavedEmpty;

  /// 隐私说明标题。
  String get autoPrivacyTitle;

  /// 隐私说明正文。
  String get autoPrivacyBody;

  /// 应用名：支付宝。
  String get autoAppAlipay;

  /// 应用名：微信。
  String get autoAppWechat;

  /// 应用名：京东。
  String get autoAppJd;

  /// 应用名：淘宝/天猫。
  String get autoAppTaobao;

  /// 应用名：美团。
  String get autoAppMeituan;

  /// 应用名：拼多多。
  String get autoAppPdd;

  /// 应用名：数字人民币。
  String get autoAppDcep;

  /// 应用名：云闪付。
  String get autoAppUnionpay;

  /// 应用名：抖音。
  String get autoAppDouyin;

  /// 应用名：网商银行。
  String get autoAppMybank;

  /// 落库策略开关：先存草稿确认后入账。
  String get autoDraftMode;

  /// 落库策略说明。
  String get autoDraftModeHint;

  /// 草稿箱标题。
  String get autoDraftBox;

  /// 草稿与历史记录分组标题。
  String get autoRecordsTitle;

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

  /// 无障碍已开启时的预览入口说明。
  String get autoPreviewHint;

  /// 自动记账页：运行与通知分组标题。
  String get autoRunNotificationsTitle;

  // ---- 备份 / 导入导出（WP-23b） ----
  // ---- 多币种 schema v11 升级提示（ADR-0077） ----
  /// 一次性升级提示标题。
  String get upgradeNoticeTitle;

  /// 一次性升级提示正文（升级前备份/旧版不可打开新备份/回滚丢失新写入）。
  String get upgradeNoticeBody;

  /// 一次性升级提示确认按钮。
  String get upgradeNoticeAction;

  /// 备份页常驻升级说明。
  String get backupUpgradeNotice;

  // ---- 单币种一次性提示（ADR-0083，app 层配置键） ----
  /// 单币种提示标题。
  String get singleCurrencyNoticeTitle;

  /// 单币种提示正文（owner 原句）。
  String get singleCurrencyNoticeBody;

  /// 单币种提示确认按钮。
  String get singleCurrencyNoticeAction;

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

  /// 恢复完成且本机原有的云端登录态已写回。
  String get backupRestoreCloudKept;

  /// 恢复完成但本机未连接云端，需要重新连接。
  String get backupRestoreCloudRelogin;

  /// 备份失败。
  String get backupFailed;

  /// 恢复失败。
  String get backupRestoreFailed;

  /// 创建加密备份。
  String get rstarCreate;

  /// 不加密。
  String get backupPlain;

  /// 不加密二次确认。
  String get backupPlainWarning;

  /// 加密备份徽标。
  String get backupEncryptedBadge;

  /// 未加密徽标。
  String get backupPlainBadge;

  /// 从文件恢复。
  String get backupFromFile;

  /// 从文件恢复说明。
  String get backupFromFileHint;

  /// 从文件恢复失败（非备份文件）。
  String get backupFromFileInvalid;

  /// 从文件恢复失败（读取/复制所选文件失败）。
  String get backupFromFileUnreadable;

  /// 设置备份口令标题。
  String get rstarPasswordTitle;

  /// 口令规则说明。
  String get rstarPasswordHint;

  /// 再次输入口令。
  String get rstarPasswordConfirm;

  /// 两次口令不一致。
  String get rstarPasswordMismatch;

  /// 口令过短。
  String get rstarPasswordTooShort;

  /// 输入恢复口令。
  String get rstarPasswordPrompt;

  /// 加密备份完成。
  String get rstarBackupDone;

  /// 创建加密备份失败。
  String get rstarCreateFailed;

  /// 加密备份恢复标题。
  String get rstarRestoreTitle;

  /// 恢复预检标题。
  String get rstarPreviewTitle;

  /// 整库替换确认。
  String get rstarRestoreConfirm;

  /// 加密备份恢复完成。
  String get rstarRestoreDone;

  /// 加密备份恢复失败。
  String get rstarRestoreFailed;

  /// 预检字段：明细。
  String get rstarPreviewDetails;

  /// 预检字段：照片。
  String get rstarPreviewPhotos;

  /// 预检字段：当前库。
  String get rstarPreviewTarget;

  /// 预检字段：提示。
  String get rstarPreviewWarnings;

  /// 预检：规则与订阅标签。
  String get rstarPreviewRules;

  /// 预检：备份含规则覆盖项。
  String get rstarPreviewOverridePresent;

  /// 预检：备份无规则覆盖项。
  String get rstarPreviewOverrideAbsent;

  /// 预检：订阅数标签。
  String get rstarPreviewSubscriptionCount;

  /// 预检：整体替换本机规则提示。
  String get rstarPreviewReplaceNote;

  /// 预检：旧版备份不含规则提示。
  String get rstarPreviewRulesLegacy;

  /// 整库与规则替换确认（v3/v4）。
  String get rstarRestoreConfirmWithRules;

  /// 整库替换确认（旧版 v1/v2，保留本机规则）。
  String get rstarRestoreConfirmLegacy;

  /// 自动备份无已存口令时跳过并提示。
  String get backupAutoNeedsPasswordForRules;

  /// 规则备份超限。
  String get backupRulesErrorTooLarge;

  /// 规则订阅数量超限。
  String get backupRulesErrorTooMany;

  /// 规则条目不合法。
  String get backupRulesErrorEntryInvalid;

  /// 规则或订阅数据损坏。
  String get backupRulesErrorCorrupt;

  /// 预检后本机规则已变化。
  String get backupRulesErrorTargetChanged;

  // ---- 备份密码 / 统一记录（ADR-0070） ----
  /// 备份密码行标题。
  String get backupPasswordTitle;

  /// 未设置密码：自动备份为未加密包。
  String get backupPasswordNotSet;

  /// 已设置密码（本机保存，可查看）。
  String get backupPasswordSetOnDevice;

  /// 设置密码。
  String get backupPasswordSetAction;

  /// 查看密码。
  String get backupPasswordViewAction;

  /// 清除密码。
  String get backupPasswordClearAction;

  /// 清除密码确认。
  String get backupPasswordClearConfirm;

  /// 密码硬提示（抄下密码/无法找回/旧包仍可恢复）。
  String get backupPasswordHardHint;

  /// 复制密码。
  String get backupPasswordCopy;

  /// 已复制。
  String get backupPasswordCopied;

  /// 密码已失效，请重新设置。
  String get backupPasswordInvalidHint;

  /// 设置备份密码弹窗标题。
  String get backupPasswordSetTitle;

  /// 查看备份密码弹窗标题。
  String get backupPasswordViewTitle;

  /// 设置密码必勾选：我已抄下密码。
  String get backupPasswordConfirmCopied;

  /// 已设置密码时立即备份的加密动作。
  String get backupEncryptAction;

  /// 备份密码已保存。
  String get backupPasswordSaved;

  /// 备份密码已清除。
  String get backupPasswordCleared;

  /// 自动备份加密说明。
  String get backupAutoEncryptedHint;

  /// 云端最新备份标题。
  String get cloudLatestTitle;

  /// 立即上传最新备份。
  String get cloudUploadLatest;

  /// 统一上传管线说明。
  String get cloudUploadLatestHint;

  /// 包含加密备份包开关。
  String get cloudIncludeBundle;

  /// 云端保留分池说明。
  String get cloudKeepSplitHint;

  /// 未设置密码时没有加密包可传。
  String get cloudIncludeBundleSkip;

  /// 最新加密包的实际日期。
  String cloudLatestBundleAt(String when);

  /// 退出账号。
  String get cloudLogout;

  /// 退出账号说明。
  String get cloudLogoutHint;

  /// 退出账号确认正文。
  String get cloudLogoutConfirmBody;

  /// 退出账号确认按钮。
  String get cloudLogoutConfirm;

  /// 记录来源：本机。
  String get cloudRecordLocal;

  /// 记录来源：云盘。
  String get cloudRecordCloud;

  /// 记录类型：仅账本。
  String get cloudRecordLedgerOnly;

  /// 记录类型：加密包，需要密码。
  String get cloudRecordEncrypted;

  /// 记录类型：备份包（无法低成本探测是否加密）。
  String get backupRecordBundle;

  /// 记录类型：未加密包。
  String get backupRecordPlainBundle;

  /// 记录类型：数据库快照。
  String get backupRecordDbSnapshot;

  /// 主页恢复云端 `.db`：只恢复账本，照片去云页配对恢复。
  String get cloudDbHomeRestoreHint;

  /// 云端恢复密码框：密码只保存在原手机。
  String get cloudRestorePasswordHint;

  /// 云端 `.db` 无 meta。
  String get cloudRecordNoMeta;

  /// 正在读取云端备份。
  String get cloudReading;

  /// 云端读取超时。
  String get cloudReadTimeout;

  /// 选择文件失败（带错误码时展示原因）。
  String get pickFileFailed;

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

  /// 安装包未内置云盘应用凭据。
  String get backupCloudNotConfigured;

  /// 未配置凭据的说明。
  String get backupCloudNotConfiguredHint;

  /// 连接阿里云盘。
  String get backupCloudConnect;

  /// 从云端恢复。
  String get backupCloudRestore;

  /// 云端备份列表标题。
  String get backupCloudList;

  /// 云端备份空态。
  String get backupCloudEmpty;

  /// 自动上传开关。
  String get backupCloudAuto;

  /// 云盘授权：应用凭据已内置的提示。
  String get backupCloudBuiltinHint;

  String get backupCloudWaitingAuth;
  String get backupCloudAuthTimeout;

  /// 云盘已连接。
  String get backupCloudConnected;

  /// 云盘操作失败。
  String get backupCloudFailed;

  /// 云盘保留份数。
  String get backupCloudKeep;

  /// 自动上传节奏。
  String get backupCloudUploadMode;
  String get backupCloudUploadInstant;
  String get backupCloudUploadDaily;

  /// 自动上传说明（轻量未加密快照）。
  String get backupCloudAutoHint;

  /// 导出 CSV。
  String get exportCsvTitle;
  String get exportCsvHint;
  String get exportOptionsTitle;

  /// 范围：本月。
  String get exportRangeMonth;

  /// 范围：今年。
  String get exportRangeYear;

  /// 范围：全部。
  String get exportRangeAll;
  String get exportRangeCustom;

  /// 导入 CSV。
  String get importCsvTitle;
  String get ioTabImport;
  String get ioTabExport;

  /// 导入报告（N 笔成功 / M 行跳过）。
  String importCsvReport(int inserted, int skipped);

  /// 重复导入提示标题。
  String get importDuplicateTitle;

  /// 重复导入确认按钮（用户显式选择再导一次）。
  String get importDuplicateConfirm;

  /// 最近导入批次。
  String get importBatches;

  /// 撤销导入。
  String get undoImport;

  /// 撤销导入确认。
  String get undoImportConfirm;

  /// 批次已撤销。
  String get batchUndone;

  /// 旧格式/外部账单转换提示。
  String get importCsvUnsupported;

  /// 单一标准账单导入入口（CSV / XLSX）。
  String get importStandardTitle;

  /// 单一标准账单导入说明。
  String get importStandardHint;

  /// 统一导入单入口标题，支持 ZIP、CSV 与 XLSX。
  String get ledgerPackageImportTitle;

  /// 统一导入单入口说明。
  String get ledgerPackageImportHint;

  /// 统一导入预检工作台标题。
  String get ledgerPackageWorkbenchTitle;

  /// 标准账单包概要。
  String ledgerPackageSummary(
    int accounts,
    int entries,
    int photos,
    String size,
  );

  /// 确认导入到当前账本。
  String get ledgerPackageConfirmTarget;

  /// 重复导入提示标题。
  String get ledgerPackageDuplicateTitle;

  /// 重复导入：作为新记录再导一份。
  String get ledgerPackageDuplicateNew;

  /// 重复导入：仅为已有记录补充图片。
  String get ledgerPackageDuplicateSupplement;

  /// 重复导入尚未选择处理方式。
  String get ledgerPackageDuplicateNeedsChoice;

  /// 补图模式会跳过账户清单。
  String get ledgerPackageSupplementSkipsAccounts;

  /// 转换来源摘要标题。
  String get ledgerPackageConversionTitle;

  /// 转换工具与来源类型。
  String ledgerPackageConversionLine(String toolVersion, String sourceKind);

  /// 转换来源类型的本地化名称（未知值显示为“其他来源”）。
  String ledgerPackageConversionSource(String sourceKind);

  /// 转换阶段声明的缺失字段。
  String ledgerPackageConversionMissing(List<String> fields);

  /// 转换阶段未声明缺失字段。
  String get ledgerPackageConversionNone;

  /// 转换推断与排除计数。
  String ledgerPackageConversionCounts(int inferred, int excluded);

  /// 账户清单分区标题。
  String get ledgerPackageAccountsSection;

  /// 账户清单概要。
  String ledgerPackageAccountsSummary(
    int create,
    int keep,
    int update,
    int missing,
  );

  /// 更新已有账户属性。
  String get ledgerPackageAccountUpdate;

  /// 为缺少类型的账户选择类型。
  String ledgerPackageAccountKindPrompt(String name);

  /// 仍有账户未选择类型。
  String get ledgerPackageAccountKindRequired;

  /// 账单流水分区标题。
  String get ledgerPackageLedgerSection;

  /// 账单流水概要。
  String ledgerPackageLedgerSummary(int valid, int mapping, int invalid);

  /// 仅日期行按当日零点导入的提示。
  String ledgerPackageDateOnlyHint(int count);

  /// 异常引用组跳过项。
  String ledgerPackageInvalidGroup(int index, String lines);

  /// 跳过全部异常行。
  String get ledgerPackageSkipAllInvalid;

  /// 异常行超过上限。
  String get ledgerPackageInvalidTruncated;

  /// 缺项清单标题。
  String get ledgerPackageMissingItemsTitle;

  /// 缺少大类的流水标题。
  String get ledgerPackageBlankFieldsTitle;

  /// 缺少账户的流水标题。
  String ledgerPackageBlankAccountTitle(int rows);

  /// 缺少大类的流水标题（含行数）。
  String ledgerPackageBlankGroupTitle(int rows);

  /// 缺字段项涉及的行号。
  String ledgerPackageBlankSamples(String lines);

  /// 缺字段处理：映射到已有项。
  String get ledgerPackageActionMap;

  /// 缺字段处理：新建。
  String get ledgerPackageActionCreate;

  /// 缺字段处理：跳过。
  String get ledgerPackageActionSkip;

  /// 新建项名称。
  String get ledgerPackageCreateName;

  /// 没有可映射的已有项。
  String get ledgerPackageNoExistingOptions;

  /// 确认项尚未处理完。
  String get ledgerPackageMissingUnresolved;

  /// 账单图片分区标题。
  String get ledgerPackagePhotosSection;

  /// 随包图片数量与大小。
  String ledgerPackagePhotosLine(int photos, String size);

  /// 存储空间充足。
  String ledgerPackageSpaceOk(String available, String required);

  /// 存储空间不足。
  String ledgerPackageSpaceInsufficient(String available, String required);

  /// 空间大小未知。
  String get ledgerPackageUnknownSize;

  /// 确认并开始导入。
  String get ledgerPackageSubmit;

  /// 取消导入任务。
  String get ledgerPackageCancelImport;

  /// 导入图片进度。
  String ledgerPackageProgressPhotos(int done, int total);

  /// 导入流水进度。
  String ledgerPackageProgressRows(int done, int total);

  /// 正在导入。
  String get ledgerPackageRunning;

  /// 正在取消导入。
  String get ledgerPackageCanceling;

  /// 正在完成导入。
  String get ledgerPackageFinalizing;

  /// 导入已取消。
  String get ledgerPackageCanceled;

  /// 导入完成标题。
  String get ledgerPackageResultTitle;

  /// 导入完成：账户统计。
  String ledgerPackageResultAccounts(int created, int updated, int kept);

  /// 导入完成：流水统计。
  String ledgerPackageResultEntries(int imported, int skipped);

  /// 导入完成：图片统计。
  String ledgerPackageResultPhotos(int linked, int written, int reused);

  /// 补图完成信息。
  String ledgerPackageResultSupplement(int rows, int batch);

  /// 仅账户包导入完成。
  String get ledgerPackageResultAccountsOnly;

  /// 撤销批次时保留新建账户。
  String get ledgerPackageUndoKeepsAccounts;

  /// 不支持的文件类型。
  String get ledgerPackageUnsupportedFile;

  /// 标准账单包导出入口标题。
  String get ledgerPackageExportZipTitle;

  /// 标准账单包导出入口说明。
  String get ledgerPackageExportZipHint;

  /// 导出确认标题。
  String get ledgerPackageExportConfirmTitle;

  /// 导出预检：账户数。
  String ledgerPackageExportProbeAccounts(int count);

  /// 导出预检：流水数。
  String ledgerPackageExportProbeEntries(int count);

  /// 导出预检：图片数与大小。
  String ledgerPackageExportProbePhotos(int count, String size);

  /// 导出预检：跳过图片计数。
  String ledgerPackageExportProbeSkipped(
    int missing,
    int unsupported,
    int invalid,
  );

  /// 导出预检：空间。
  String ledgerPackageExportSpace(String available, String required);

  /// 导出包隐私提示。
  String get ledgerPackageExportPrivacy;

  /// 开始导出。
  String get ledgerPackageExportAction;

  /// 正在导出。
  String get ledgerPackageExportRunning;

  /// 正在取消导出。
  String get ledgerPackageExportCanceling;

  /// 正在完成导出。
  String get ledgerPackageExportFinalizing;

  /// 导出图片进度。
  String ledgerPackageExportProgressPhotos(int done, int total);

  /// 导出流水进度。
  String ledgerPackageExportProgressRows(int done, int total);

  /// 取消导出。
  String get ledgerPackageExportCancel;

  /// 导出已取消。
  String get ledgerPackageExportCanceled;

  /// 导出完成摘要。
  String ledgerPackageExportDone(int accounts, int entries, int photos);

  /// 保存导出包。
  String get ledgerPackageExportSaveAction;

  /// 重新选择保存位置。
  String get ledgerPackageExportSaveAgain;

  /// 重新导出。
  String get ledgerPackageExportRestart;

  /// 导出包已保存。
  String get ledgerPackageExportSaved;

  /// 未保存导出包。
  String get ledgerPackageExportNotSaved;

  /// 保存导出包失败。
  String get ledgerPackageExportSaveFailed;

  /// 临时导出包保留提示。
  String get ledgerPackageExportTempKeptNote;

  /// 导出文件名。
  String ledgerPackageExportFile(String name);

  /// 导出完成标题。
  String get ledgerPackageExportResultTitle;

  /// 导出完成：跳过图片汇总。
  String ledgerPackageExportSkippedSummary(
    int missing,
    int unsupported,
    int invalid,
  );

  /// 导出完成：缺图标题。
  String ledgerPackageExportMissingTitle(int count);

  /// 导出完成：不支持图片标题。
  String ledgerPackageExportUnsupportedTitle(int count);

  /// 导出完成：无效引用标题。
  String ledgerPackageExportInvalidTitle(int count);

  /// 导出完成：跳过清单超过显示上限时的截断说明。
  String ledgerPackageExportTruncated(int shown, int total);

  /// 18 列标准字段标题。
  String get importStandardColumnsTitle;

  /// 可展开格式详情的一行副标题。
  String get importFormatDetailsSubtitle;

  /// 18 列标准字段清单。
  String get importStandardColumnsBody;

  /// 明确不随标准表往返的字段说明。
  String get importStandardNotRoundTrippedBody;

  /// 跳过行明细标题。
  String importIssuesTitle(int count);

  /// 单行失败：第 N 行：原因。
  String importIssueLine(int line, String reason);

  /// 将 CSV/XLSX 行错误稳定键映射为本地化文案；非稳定键原因原样返回。
  String csvRowIssueText(String reason);

  /// 导出完成（N 笔）。
  String exportCsvDone(int rows);

  /// 导出/导入失败。
  String get importExportFailed;

  // ---- 标准表导入预检与确认（93-P2-10） ----
  String get importPreflightTitle;
  String get importPreflightChecking;
  String get importCommitting;
  String importPreflightTargetBook(String bookName);
  String get importPreflightConfirmTarget;
  String get importFormatVersionLabel;
  String importPreflightFormat(String version);
  String importPreflightTotal(int count);
  String importPreflightValid(int count);
  String importPreflightNeedsMapping(int count);
  String importPreflightInvalid(int count);
  String importDuplicateBatch(int batchId);
  String get importAllowDuplicateAgain;
  String get importPreflightReportTitle;
  String get importCopyReport;
  String get importCopyError;
  String get importReportCopied;
  String get importCopyFailed;
  String importMissingCount(int count);
  String importBatchId(int batchId);
  String importCreatedSummary(
    int accounts,
    int groups,
    int categories,
    int members,
  );
  String get importIssuesTruncatedNotice;
  String get importSkipSectionTitle;
  String get importSkipSectionHint;
  String get importGroupKindRefund;
  String get importGroupKindCombo;
  String importGroupSummary(String kindLabel, int count, String lines);
  String get importGroupMemberSkipHint;
  String get importIssueDetails;
  String importIssueReasonDetail(String reason);
  String get importIssueReasonUnavailable;
  String get importSkipAllHint;
  String get importConfirmImport;
  String get importConfirmSkipImport;
  String get importMissingTruncatedNotice;
  String importMissingSectionTitle(int count);
  String importMissingGroupHeader(String kindLabel, int count);
  String importMissingKindName(String kind);
  String importMissingItemTitle(String kindLabel, String name);
  String importMissingTypeLabel(String type);
  String importMissingParentGroup(String name);
  String get importMissingActionMap;
  String get importMissingActionCreate;
  String get importMissingAmbiguousHint;
  String get importMissingCurrencyHint;
  String importMissingNameConflict(String groups);
  String get importConflictNameRequired;
  String get importConflictCreateNameDuplicate;
  String get importMissingCreateName;
  String get importMissingAccountType;
  String get importMissingAccountIcon;
  String get importMissingAccountDefaultsHint;
  String get importMissingIncompleteHint;
  String importMissingCandidateOrdinal(int index);
  String get importRejectedNoWrite;
  String get importRepreflight;

  // ---- 账户初始化清单与 v2 导出提示（93-P2-11） ----
  String get accountInitImportTitle;
  String get accountInitImportHint;
  String get accountInitExportTitle;
  String get accountInitExportHint;
  String get accountInitReviewTitle;
  String get accountInitChecking;
  String get accountInitApplying;
  String get accountInitExporting;
  String accountInitTargetBook(String bookName);
  String get accountInitConfirmTarget;
  String accountInitTotalCount(int count);
  String accountInitCreateCount(int count);
  String accountInitKeepCount(int count);
  String accountInitUpdateCount(int count);
  String accountInitInvalidCount(int count);
  String accountInitItemsTitle(int count);
  String accountInitItemLine(int line);
  String get accountInitActionCreate;
  String get accountInitActionKeep;
  String get accountInitActionUpdate;
  String accountInitCurrency(String code);
  String accountInitOpeningLabel(String amount);
  String accountInitLimitLabel(String amount);
  String get accountInitNone;
  String accountInitBillingDay(int day);
  String accountInitRepayDay(int day);
  String accountInitIncludeInNet(bool include);
  String get accountInitOpeningIgnored;
  String get accountInitUpdateExisting;
  String get accountInitInvalidNotice;
  String get accountInitEmptyNotice;
  String get accountInitSequentialHint;
  String get accountInitApply;
  String get accountInitResultTitle;
  String accountInitResultSummary(int created, int updated, int kept);
  String accountInitResultTotal(int total);
  String accountInitDone(int created, int updated, int kept);
  String get accountInitRejected;
  String accountInitExportDone(int accounts);
  String get accountInitExportFailed;
  String get accountInitErrVersionUnsupported;
  String get accountInitErrExportDuplicateName;
  String get accountInitErrExportForeignCurrency;
  String get accountInitErrPreflightStale;
  String get accountInitErrUpdateSelectionInvalid;
  String get accountInitErrInvalidHeader;
  String get accountInitErrInvalidUtf8;
  String get accountInitErrTooManyRows;
  String get accountInitErrInvalidCsv;
  String get accountInitErrIo;
  String get accountInitErrNameInvalid;
  String get accountInitErrDupInFile;
  String get accountInitErrTypeInvalid;
  String get accountInitErrIconTooLong;
  String get accountInitErrCurrencyInvalid;
  String get accountInitErrOpeningInvalid;
  String get accountInitErrLimitInvalid;
  String get accountInitErrBillingDateInvalid;
  String get accountInitErrRepayDateInvalid;
  String get accountInitErrFieldNotAllowed;
  String get accountInitErrIncludeInNetInvalid;
  String get accountInitErrAmbiguous;
  String get accountInitErrColumnCount;
  String get accountInitErrGeneric;
  String get exportNeedsNewRstar;
  String get exportNoticesTitle;
  String exportNoticeFormat(String version);
  String exportNoticeFile(String name);
  String get exportV2ReasonsTitle;
  String get exportV2ReasonUnknown;
  String get exportWarningsTitle;
  String exportWarningCount(int count);
  String get exportWarningUnknown;
  String get exportIssuesTruncatedNotice;
  String get exportNotReimportable;
  String get exportCopyNotice;
  String get exportNoticeCopied;

  // ---- 图文包 photo-package-v1（ADR-0092） ----
  /// 导入图文包入口。
  String get photoImportTitle;

  /// 导入图文包说明。
  String get photoImportHint;

  /// 正在预检图文包。
  String get photoImportProbing;

  /// 图文包导入确认页标题。
  String get photoImportConfirmTitle;

  /// 包内图片统计。
  String photoImportPhotosLine(int photos, String size);

  /// 匹配到的既有批次标题。
  String get photoImportTargetTitle;

  /// 既有批次文件名/导入时间/总行数。
  String photoImportTargetLine(String file, String time, int rows);

  /// 导入可用空间与所需空间。
  String photoImportSpaceLine(String available, String required);

  /// 导入隐私与 EXIF 提示。
  String get photoImportPrivacy;

  /// 作为新账单导入会产生重复明细。
  String get photoImportNewBatchNote;

  /// 补图主操作。
  String get photoImportSupplementAction;

  /// 作为新账单导入主操作。
  String get photoImportNewAction;

  /// 作为新账单导入（显式重复）。
  String get photoImportNewDuplicateAction;

  /// 补图冲突完整说明（N=conflict_rows，M=invalid_img_rows）。
  String photoSupplementConflict(int conflictRows, int invalidImgRows);

  /// 补图冲突通用兜底（无 N/M）。
  String get photoSupplementConflictFallback;

  /// 整行图片记录损坏时的位置片段。
  String get photoSupplementInvalidPosition;

  /// 有效冲突行列表标题。
  String get photoImportConflictListTitle;

  /// 仅当 conflict_rows > 200 时显示的截断提示。
  String get photoImportConflictTruncated;

  /// 单条有效冲突行。
  String photoImportConflictRowLine(int row, int photos);

  /// 正在导入。
  String get photoImportRunning;

  /// 正在取消导入。
  String get photoImportCanceling;

  /// 正在完成写入（不可取消）。
  String get photoImportFinalizing;

  /// 取消导入按钮。
  String get photoImportCancel;

  /// 导入已取消且未写入。
  String get photoImportCanceled;

  /// 轮询即时状态：已完成。
  String get photoImportDoneState;

  /// 轮询即时状态：失败。
  String get photoImportFailedState;

  /// 图片进度。
  String photoImportProgressPhotos(int done, int total);

  /// 流水进度。
  String photoImportProgressRows(int done, int total);

  /// 全部导入成功。
  String photoImportFullSuccess(int imported);

  /// 部分导入成功。
  String photoImportPartialSuccess(int imported, int skipped);

  /// 未导入任何流水。
  String photoImportNothingImported(int skipped);

  /// 导入结果标题。
  String get photoImportResultTitle;

  /// 图片挂接/新写/复用统计。
  String photoImportPhotosLinked(int linked, int written, int reused);

  /// 补图成功标题。
  String get photoImportSupplementDoneTitle;

  /// 补图成功摘要。
  String photoImportSupplementResult(int affectedRows, int linked);

  /// 补图目标批次元信息。
  String photoImportSupplementTargetMeta(String file, String time, int rows);

  /// 撤销本次补图按钮。
  String get photoImportSupplementUndoButton;

  /// 撤销补图确认（冻结）。
  String photoUndoConfirm(int affectedRows);

  /// 撤销补图结果。
  String photoImportUndoDone(
    int affectedRows,
    int removedKeys,
    int removedFiles,
  );

  /// 保护后来修改而未撤销。
  String get photoImportUndoProtected;

  /// 批次没有补图记录。
  String get photoImportUndoNoRecords;

  /// 补图记录审计标题。
  String get photoImportAuditTitle;

  /// 补图记录未撤销状态。
  String get photoImportAuditStatusActive;

  /// 补图记录已撤销时间。
  String photoImportAuditStatusUndone(String time);

  /// 补图记录时间/行数/源文件名。
  String photoImportAuditRecordLine(String time, int rows, String file);

  /// 长期入口撤销补图按钮。
  String get photoImportAuditUndoAction;

  /// 重复账单既有批次标题。
  String get photoImportDuplicateExistingTitle;

  /// 既有批次源文件名/导入时间/总行数。
  String photoImportDuplicateExistingLine(String file, String time, int rows);

  /// 为既有批次补图。
  String get photoImportDuplicateChooseSupplement;

  /// 作为新账单导入（重复）。
  String get photoImportDuplicateChooseNew;

  /// begin 竞争冲突标题。
  String get photoImportFallbackConflictTitle;

  /// 清理导入残留图片按钮。
  String get photoImportCleanupAction;

  /// 清理导入残留结果。
  String photoImportCleanupDone(int removed);

  /// 清理导入残留失败。
  String get photoImportCleanupFailed;

  /// 导入空间不足。
  String get photoImportSpaceInsufficient;

  /// 导出图文包入口。
  String get photoExportPackageTitle;

  /// 导出图文包说明。
  String get photoExportPackageHint;

  /// 正在预检导出内容。
  String get photoExportProbing;

  /// 导出确认页标题。
  String get photoExportConfirmTitle;

  /// 导出范围标题。
  String get photoExportScopeTitle;

  /// 导出范围说明。
  String get photoExportScopeBody;

  /// 导出业务流水行数。
  String photoExportRows(int rows);

  /// 导出图片引用/可放入统计。
  String photoExportPhotosSummary(int referenced, int included);

  /// 导出三类跳过统计。
  String photoExportSkippedSummary(int missing, int unsupported, int invalid);

  /// 导出可用空间/所需空间。
  String photoExportSpaceLine(String available, String required);

  /// 导出确认按钮。
  String get photoExportAction;

  /// 正在导出。
  String get photoExportRunning;

  /// 正在取消导出。
  String get photoExportCanceling;

  /// 正在完成写入（不可取消）。
  String get photoExportFinalizing;

  /// 取消导出按钮。
  String get photoExportCancel;

  /// 导出已取消且未生成文件。
  String get photoExportCanceled;

  /// 导出图片进度。
  String photoExportProgressPhotos(int done, int total);

  /// 导出流水进度。
  String photoExportProgressRows(int done, int total);

  /// 导出超限固定文案。
  String get photoExportLimitExceeded;

  /// 空账本无流水可导出。
  String get photoExportNoLedgerRows;

  /// 导出参数已过期。
  String get photoExportMismatch;

  /// 导出结果标题。
  String get photoExportResultTitle;

  /// 零图账本导出成功（冻结）。
  String get photoExportNoPhotos;

  /// 有图但全部跳过（冻结）。
  String photoExportAllSkipped(int skipped);

  /// 正常/部分包含主文案（冻结）。
  String photoExportDone(int included);

  /// 部分图片未放入提示。
  String get photoExportPartialNote;

  /// SAF/导出隐私两段式文案（冻结）。
  String get photoExportPrivacy;

  /// 未放入图片标题。
  String get photoExportSkippedSectionTitle;

  /// 缺图分组标题。
  String photoExportMissingTitle(int count);

  /// 不可打包分组标题。
  String photoExportUnsupportedTitle(int count);

  /// 损坏记录分组标题。
  String photoExportInvalidTitle(int count);

  /// 导出跳过明细整句。
  String photoExportSkipLine(
    int row,
    String position,
    String file,
    String reason,
  );

  /// 常规第 K 张片段。
  String photoExportNthPhoto(int k);

  /// 跳过项无文件名时的通用标签。
  String get photoExportUnknownFile;

  /// 导出跳过原因。
  String photoExportReason(String reason);

  /// 保存导出包按钮。
  String get photoExportSaveAction;

  /// 再选位置。
  String get photoExportSaveAgain;

  /// 重新导出。
  String get photoExportRestart;

  /// 已保存到所选位置。
  String get photoExportSaved;

  /// 没有保存文件（SAF 取消）。
  String get photoExportNotSaved;

  /// 保存失败。
  String get photoExportSaveFailed;

  /// 临时导出包保留提示。
  String get photoExportTempKeptNote;

  /// 导入导出页 Skill 分组标题。
  String get skillDownloadTitle;

  /// 账单转换 Skill 标题。
  String get skillLedgerConverterTitle;

  /// 账单转换 Skill 用途说明。
  String get skillLedgerConverterHint;

  /// 指定来源的链接尚未配置。
  String skillSourcePreparing(String source);

  /// 指定来源按钮的可访问文案。
  String skillCopySource(String source);

  /// Skill 链接复制成功提示。
  String get skillLinkCopied;

  /// Skill 链接复制失败提示。
  String get skillLinkCopyFailed;

  /// 紧凑 Skill 行的复制按钮。
  String get skillCopyLink;

  /// 自动记账页规则分组下的规则编写 Skill 标题。
  String get autoRuleSkillTitle;

  /// 规则编写 Skill 的简短用途说明。
  String get autoRuleSkillDescription;

  /// 规则编写 Skill 的版本展示。
  String autoRuleSkillVersion(String version);

  /// 复制规则编写 Skill GitHub 链接按钮。
  String get autoRuleSkillCopyGithub;

  /// 规则编写 Skill 链接复制成功提示。
  String get autoRuleSkillCopied;

  /// 规则编写 Skill 链接复制失败提示。
  String get autoRuleSkillCopyFailed;

  /// 未知图文包错误脱敏兜底。
  String get photoImportExportUnknownError;

  /// 可展开详情/诊断信息标题。
  String get photoDiagnosticsTitle;

  /// PHOTO_PKG_ERR 稳定码 → 本地化主文案。
  String photoImportError(String code);

  /// PHOTO_EXPORT_ERR 稳定码 → 本地化主文案。
  String photoExportError(String code);

  // ---- 统一账单包错误（LEDGER_PKG_ERR:<code>） ----
  String get ledgerPackageErrInvalidZip;
  String get ledgerPackageErrEncryptedZip;
  String get ledgerPackageErrUnsafePath;
  String get ledgerPackageErrDuplicateEntry;
  String get ledgerPackageErrFileTooLarge;
  String get ledgerPackageErrTooManyEntries;
  String get ledgerPackageErrPackageTooLarge;
  String get ledgerPackageErrCompressionRatio;
  String get ledgerPackageErrMissingManifest;
  String get ledgerPackageErrInvalidManifest;
  String get ledgerPackageErrInvalidPackageLayout;
  String get ledgerPackageErrPackageVersionUnsupported;
  String get ledgerPackageErrEmptyPackage;
  String get ledgerPackageErrMultipleLedgers;
  String get ledgerPackageErrInvalidPhotosHeader;
  String get ledgerPackageErrInvalidPhotosRow;
  String get ledgerPackageErrRowOutOfRange;
  String get ledgerPackageErrInvalidOrder;
  String get ledgerPackageErrDuplicateMapping;
  String get ledgerPackageErrMissingPhoto;
  String get ledgerPackageErrOrphanPhoto;
  String get ledgerPackageErrHashMismatch;
  String get ledgerPackageErrUnsupportedPhotoFormat;
  String get ledgerPackageErrTooManyPhotos;
  String get ledgerPackageErrPhotoTooLarge;
  String get ledgerPackageErrPhotoRowNotAllowed;
  String get ledgerPackageErrInvalidCurrentGeneration;
  String get ledgerPackageErrCurrentGenerationChanged;
  String get ledgerPackageErrPhotoStorageError;
  String get ledgerPackageErrPreflightStale;
  String get ledgerPackageErrAccountKindUnresolved;
  String get ledgerPackageErrBlankFieldUnresolved;
  String get ledgerPackageErrMissingItemUnresolved;
  String get ledgerPackageErrMissingItemChoiceInvalid;
  String get ledgerPackageErrMissingItemAmbiguous;
  String get ledgerPackageErrCreateNameDuplicate;
  String get ledgerPackageErrMissingItemConflict;
  String get ledgerPackageErrCategoryParentUnresolved;
  String get ledgerPackageErrTooManyMissingItems;
  String get ledgerPackageErrSkipSelectionInvalid;
  String get ledgerPackageErrSkipLineNotInvalid;
  String get ledgerPackageErrSkipGroupIncomplete;
  String get ledgerPackageErrTooManyInvalidRows;
  String get ledgerPackageErrNoValidRows;
  String get ledgerPackageErrSupplementBatchNotFound;
  String get ledgerPackageErrSupplementBatchModified;
  String get ledgerPackageErrSupplementTargetHasPhotos;
  String get ledgerPackageErrInsufficientSpace;
  String get ledgerPackageErrCanceled;
  String get ledgerPackageErrNoCurrentBook;
  String get ledgerPackageErrBookNotFound;
  String get ledgerPackageErrImportBusy;
  String get ledgerPackageErrExportBusy;
  String get ledgerPackageErrSessionNotFound;
  String get ledgerPackageErrExportLimitExceeded;
  String get ledgerPackageErrExportedAtMismatch;
  String get ledgerPackageErrExportWriteError;
  String get ledgerPackageErrInternalError;

  // ---- 3A-1 只读币种展示（历史键；旧组件已按 ADR-0083 删除，保留避免破坏兼容） ----

  /// 币种目录加载中占位文案。
  String get currencyLoading;

  /// 币种目录加载中占位语义文案。
  String get currencyLoadingSemantics;

  /// 币种目录加载失败提示。
  String get currencyDisplayLoadFailed;

  /// 重试按钮文案（币种目录）。
  String get currencyRetry;

  /// 历史键：外币折算行语义文案（旧组件已删，保留兼容）。
  String currencyConvertedSemantics(String amount, String code);

  // ---- 通用选择器（UI-02） ----
  /// 分类选择器搜索框占位。
  String get searchCategoryHint;

  /// 搜索无结果。
  String get noMatchingCategory;

  /// 清除搜索。
  String get clearSearch;

  /// 当前一级分类下还没有二级分类。
  String get noCategoriesInGroup;

  /// 新建/改名时同类型下已有同名分类。
  String get duplicateCategoryName;

  /// 在某个一级分类下新建二级分类（菜单项）。
  String newCategoryUnder(String group);

  /// 应用内总开关标题（独立于系统无障碍授权）。
  String get autoMasterSwitchTitle;

  /// 应用内总开关副标题。
  String get autoMasterSwitchSubtitle;

  /// 通知栏总开关（入口）标题。
  String get autoEntryTitle;

  /// 通知栏总开关副标题：关闭后卡片与快速入口一起消失，自动记账不受影响。
  String get autoEntrySubtitle;

  /// 通知与快捷入口分组标题。
  String get autoNotificationSectionTitle;

  /// 自动记账开关标题（第二个开关）。
  String get autoSwitchTitle;

  /// 自动记账开关副标题。
  String get autoSwitchSubtitle;

  /// 自动记账状态：运行中。
  String get autoStatusRunning;

  /// 自动记账状态：已暂停。
  String get autoStatusPaused;

  /// 自动记账状态：已关闭。
  String get autoStatusOff;

  /// 按钮：暂停自动记账。
  String get autoStatusPause;

  /// 按钮：恢复自动记账。
  String get autoStatusResume;

  /// 状态行说明：暂停只挡新识别，已有草稿仍可确认。
  String get autoStatusHint;

  /// 没有通知权限的警告。
  String get autoPermissionWarning;

  /// 通知权限警告行标题。
  String get autoNotificationPermissionTitle;

  /// 卡片渠道被关闭的警告。
  String get autoChannelWarning;

  /// 通知渠道警告行标题。
  String get autoNotificationChannelTitle;

  /// 手动关闭通知栏总开关后的弹窗标题。
  String get autoEntryOffTitle;

  /// 手动关闭通知栏总开关后的弹窗正文：建议加入系统省电/后台白名单。
  String get autoEntryOffBody;

  /// 入口为开但无障碍未连接时的提示。
  String get autoEntryNeedService;

  /// 系统无障碍授权状态标题（独立于应用内总开关）。
  String get autoServiceStateTitle;

  /// 已授权但系统尚未绑定服务。
  String get autoServiceWaiting;

  /// 打开本应用的无障碍服务详情。
  String get autoServiceOpenDetail;

  /// 自动入账统计分组标题。
  String get autoStatsTitle;

  /// 草稿箱待确认条数（N 为真实草稿数）。
  String autoDraftCount(int count);

  /// 历史记录条数（N 为真实已保存条数）。
  String autoSavedCount(int count);

  /// 设置写回失败。
  String get autoSaveFailed;

  /// 草稿确认 / 删除等操作失败。
  String get autoActionFailed;

  /// 无障碍服务未开启时不能预览悬浮窗。
  String get autoPreviewNeedService;

  /// 自动记账页的诊断入口标题。
  String get autoDiagEntry;

  /// 诊断入口副标题。
  String get autoDiagEntryHint;

  /// 诊断页标题。
  String get autoDiagTitle;

  /// 分组：系统状态。
  String get autoDiagSystemTitle;

  /// 系统状态：无障碍已启用。
  String get autoDiagAccessibilityEnabled;

  /// 系统状态：无障碍运行中。
  String get autoDiagAccessibilityRunning;

  /// 系统状态：系统工具位。
  String get autoDiagAccessibilityTool;

  /// 通用值：是。
  String get autoDiagYes;

  /// 通用值：否。
  String get autoDiagNo;

  /// 通用值：未知。
  String get autoDiagUnknown;

  /// 去系统设置。
  String get autoDiagGoSettings;

  /// 系统状态：通知使用权。
  String get autoDiagNotificationEnabled;

  /// 系统状态：通知监听连接。
  String get autoDiagNotificationConnected;

  /// 系统状态：前台保活。
  String get autoDiagKeepalive;

  /// 系统状态：重连次数。
  String get autoDiagReconnects;

  /// 保活状态：未尝试。
  String get autoDiagNotAttempted;

  /// 保活状态：成功。
  String get autoDiagSuccess;

  /// 保活状态：失败。
  String get autoDiagFailure;

  /// 分组：最近自动账单与草稿。
  String get autoDiagRecentTitle;

  /// 最近自动账单与草稿空态。
  String get autoDiagRecentEmpty;

  /// 来源：自动入账。
  String get autoDiagSourceSaved;

  /// 来源：草稿。
  String get autoDiagSourceDraft;

  /// 分组：按应用统计。
  String get autoDiagAppsTitle;

  /// 应用没有事件时的占位。
  String get autoDiagNoEvent;

  /// 应用行统计：事件数、最后时间、最后结果。
  String autoDiagAppStats(int events, String time, String result);

  /// 结果码：未识别。
  String get autoResultNotRecognized;

  /// 结果码：已入账。
  String get autoResultStored;

  /// 结果码：已建草稿。
  String get autoResultDrafted;

  /// 结果码：判重。
  String get autoResultDuplicate;

  /// 结果码：禁用。
  String get autoResultDisabled;

  /// 结果码：转账跳过。
  String get autoResultSkippedTransfer;

  /// 结果码：未知值（带原值）。
  String autoResultUnknown(int code);

  /// 导出诊断日志按钮。
  String get autoDiagExport;

  /// 导出隐私说明。
  String get autoDiagExportPrivacy;

  /// 导出成功。
  String get autoDiagExportDone;

  /// 导出失败。
  String get autoDiagExportFailed;

  /// 暂无日志。
  String get autoDiagExportNoLog;

  /// 另存未完成（取消或写入失败）。
  String get autoDiagExportSaveFailed;

  // ---- 明细 / 搜索 / 筛选（UI-05） ----
  /// 明细汇总：收入。
  String get summaryIncome;

  /// 明细汇总：支出。
  String get summaryExpense;

  /// 明细汇总：结余。
  String get summaryBalance;

  /// 批量底栏摘要：净额（收入 − 支出）。
  String get summaryNet;

  /// 顶栏「更多」菜单的无障碍文案。
  String get moreActions;

  /// 批量底栏「更多」按钮的无障碍文案。
  String get batchMoreTooltip;

  /// 批量「更多」底部弹层标题。
  String get batchActionsTitle;

  /// 批量弹层分组：编辑。
  String get batchGroupEdit;

  /// 批量弹层分组：结构与复制。
  String get batchGroupStructure;

  /// 批量弹层分组：账本。
  String get batchGroupBooks;

  /// 批量合并至少需要选 2 笔。
  String get batchMergeNeedsTwo;

  /// 批量拆分仅可选 1 笔。
  String get batchSplitNeedsOne;

  /// 「更多 → 批量管理」。
  String get batchManage;

  /// 批量工具栏：修改备注。
  String get batchSetRemark;
  String get batchLink; // 加入关联（批量）
  String get batchCheck; // 标记已核对（批量）
  String get linkTitle; // 关联
  String get newLink; // 新建关联
  String get noLinks; // 暂无关联

  /// 关联说明：只归组，不改金额或余额。
  String get linksIntro;

  /// 关联空态 / 组内空态的步骤引导。
  String get linksStep1;
  String get linksStep2;
  String get linksStep3;

  /// 去明细列表按钮。
  String get goToDetails;

  /// 新建关联后的引导弹窗。
  String get linkCreatedTitle;
  String linkCreatedHint(String name);

  /// 组内明细空态简短引导。
  String get linkDetailsEmptyHint;

  /// 批量加入关联弹窗说明（含选中笔数）。
  String batchLinkHint(int count);

  /// 钻取/筛选后没有记录。
  String get emptyFilteredDetails;

  /// 清除钻取条件。
  String get clearConditions;

  /// 搜索无结果时清除筛选。
  String get clearFilters;

  /// 搜索页「最近搜索」分组标题。
  String get recentSearchTitle;

  /// 搜索页「最近搜索（关键词历史）」分组标题。
  String get searchHistoryTitle;

  /// 常用筛选方案列表 / 保存入口。
  String get savedFilters;
  String get saveFilter;
  String get filterName;
  String get msgFilterNameEmpty;
  String get msgFilterEmpty;
  String get filterSaved;
  String get msgDeleteFilterConfirm;

  /// 筛选页「更多条件」分组标题。
  String get moreConditions;

  /// 日历页文案（F1-07：月网格 / 热力 / 当日明细）。
  String get calendarTitle;
  String get calendarNoDetails;
  String get calendarHeatmapHint;
  String get calendarBackToToday;

  /// 星期短标签（0=周一）。
  String weekdayShort(int index);

  /// 最低金额高于最高金额的行内提示。
  String get amountRangeInvalid;

  /// 筛选主按钮「查看 N 笔」。
  String applyFilterCount(int count);

  /// 首页「最近记录」分组标题。
  String get homeRecent;

  /// 首页「全部明细」链接行。
  String get homeAllDetails;

  /// 首页无总预算时的「设置本月预算」入口。
  String get homeSetBudget;

  /// 首页账名下拉的「管理账本」入口。
  String get manageBooks;

  /// 首页账名下拉的「新增账本」入口。
  String get addBook;

  // ---- 报表（UI-08） ----
  /// 期间选择 Sheet 标题。
  String get reportSelectPeriod;

  /// 期间选择 Sheet 的月份按钮（`11月` / `11`）。
  String reportMonthOnly(int month);

  /// 年模式标题（`2026年`）。
  String reportPeriodYearTitle(int year);

  /// 月模式标题（`2026年11月`）。
  String reportPeriodMonthTitle(int year, int month);

  /// 摘要：与上一期比较的前缀。
  String get reportCompareWithPrev;

  /// 摘要：上一期无支出。
  String get reportNoPrevExpense;

  /// 摘要：与上一期持平。
  String get reportSameAsPrev;

  /// 支出构成卡标题。
  String get reportExpenseBreakdown;

  /// 收入构成卡标题。
  String get reportIncomeBreakdown;

  /// 维度：账户。
  String get dimAccount;

  /// 空值桶：未设置分类。
  String get reportEmptyCategory;

  /// 空值桶：未设置账户。
  String get reportEmptyAccount;

  /// 字典缺失的历史 id 桶（不暴露 id）。
  String get reportUnknownItem;

  /// Top5 之外的合并桶。
  String get reportOther;

  /// 展开全部构成项。
  String get reportShowAll;

  /// 收起全部构成项。
  String get reportCollapse;

  /// 趋势卡标题。
  String get reportTrendTitle;

  /// 收支对比卡标题。
  String get reportCompareTitle;

  /// 当前期收支差。
  String get reportBalanceDiff;

  /// 多账本对比卡标题。
  String get reportCompareBooks;

  /// 多账本对比说明 / 选择入口（不含「币种」字样）。
  String get reportCompareBooksHint;

  /// 多账本对比有效口径不同提示（不含币种代码/符号与「币种」字样）。
  String get reportCompareMixedCurrencyNotice;

  /// 多账本对比空态。
  String get reportCompareBooksEmpty;

  /// 选择对比账本。
  String get reportCompareChoose;

  /// 本月小结标题。
  String get reportMonthNoteTitle;

  /// 本月小结占位。
  String get reportMonthNoteHint;

  /// 小结已保存。
  String get reportMonthNoteSaved;

  /// 每日支出卡标题。
  String get reportDailyTitle;

  /// 每日支出空态。
  String get reportDailyEmpty;

  /// 查看明细。
  String get reportViewDetails;

  /// 资产构成卡标题。
  String get reportAssetTitle;

  /// 资产趋势空态（没有历史快照时不伪造折线）。
  String get reportAssetTrendEmpty;

  /// 全部卡片被隐藏时的说明。
  String get reportAllHidden;

  /// 去自定义报表设置。
  String get reportGoSettings;

  /// 暂无账户。
  String get reportNoAccounts;

  /// 查看账户。
  String get reportOpenAccounts;

  // ---- 报表预设（个人 / 商家） ----
  /// 报表总标题。
  String get reportPresetTitle;

  /// 个人视角。
  String get reportPresetPersonal;

  /// 商家视角。
  String get reportPresetMerchant;

  /// 商家 KPI：销售额。
  String get merchantSales;

  /// 商家 KPI：退款额。
  String get merchantRefunds;

  /// 商家 KPI：净收入。
  String get merchantNetIncome;

  /// 商家 KPI：笔数。
  String get merchantOrders;

  /// 商家 KPI：客单价。
  String get merchantAov;

  /// 商家 KPI：退款率。
  String get merchantRefundRate;

  /// 商家 KPI：净额。
  String get merchantNet;

  /// 商家收款分类。
  String get merchantIncomeRank;

  /// 无收入数据。
  String get merchantNoIncome;

  // ---- 报表命名视图 ----
  String get reportViewsTitle;
  String get reportViewSave;
  String get reportViewName;
  String get reportViewEmpty;
  String get reportViewApplied;
  String get reportViewApply;

  // ==== ANCHOR_ABSTRACT_V5 （迁移卡在下方追加 getter；保留本行） ====

  // ---- 预算 / 周期 / 报销（UI-09） ----
  /// 预算三列：已支出。
  String get budgetSpentColumn;

  /// 预算三列：日均可用。
  String get budgetDailyAvailable;

  /// 超支提示（后接超出金额）。
  String get budgetOverspentBy;

  /// 无预算时的「设置预算」动作。
  String get budgetSetAction;

  /// 分类预算分组标题。
  String get budgetCategorySection;

  /// 没有分类预算时的说明。
  String get budgetNoCategory;

  /// 添加分类预算动作。
  String get budgetAddCategory;

  /// 本月未设置总预算的事实。
  String get budgetNoTotalYet;

  /// 本期剩余天数。
  String budgetDaysLeft(int days);

  /// 预算账期标签。
  String get budgetPeriodLabel;

  /// 通用「未设置」。
  String get notSet;

  /// 周期任务：已启用状态。
  String get cycleStatusOn;

  /// 周期任务：导入历史需重建。
  String get cycleNeedsRebuild;

  /// 周期任务：没有下次执行时间。
  String get cycleNotScheduled;

  /// 分期页签的历史说明文案。
  String get cycleNoInstallment;

  /// 报销空态：去记一笔。
  String get bxGoCreate;

  /// 报销空态：查看待报销。
  String get bxViewPending;

  // ---- 次级页面统一（UI-10） ----
  /// 占位页在未完成入口关闭时的说明（不承诺后续版本）。
  String get pageNotAvailable;

  /// 占位页返回按钮。
  String get backToPrev;

  /// 回收站：彻底删除确认正文（含对象与不可恢复后果）。
  String purgeConfirmBody(String name);

  /// 备份：备份频率行标题。
  String get backupFreqTitle;

  /// 备份：最近一次自动备份失败的原因标题。
  String get backupLastErrorTitle;

  /// 备份：备份记录中的明细笔数。
  String backupDetailCount(int count);

  /// 备份：备份文件不可恢复的标记。
  String get backupFileInvalid;

  /// 云盘：本地备份状态分组标题（与云盘状态分离）。
  String get cloudLocalTitle;

  /// 云盘：本地备份与云盘上传彼此独立的说明。
  String get cloudLocalHint;

  /// 云盘：本地备份份数。
  String cloudLocalCount(int count);

  /// 云盘：云端最新一份备份的时间。
  String get cloudLastUpload;

  /// 云盘：云盘账号行标题。
  String get cloudAccountTitle;

  /// 云盘：删除云端备份确认正文（含对象与不可恢复后果）。
  String cloudDeleteConfirmBody(String name);

  /// 云盘：打开授权页失败。
  String get cloudOpenAuthFailed;

  /// 云盘：本机没有可上传的备份。
  String get cloudNoLocalBackup;

  /// 云盘：登录已失效，需要重新登录。
  String get alipanNeedsReauth;

  /// 云盘：登录失效说明（自动同步已暂停）。
  String get alipanNeedsReauthHint;

  /// 云盘：重新登录按钮。
  String get alipanReconnect;

  /// 云盘：网络不可用（自动上传暂时失败）。
  String get cloudOffline;

  /// 仅 Wi-Fi 门控：当前在移动网络下，手动同步需要用户确认。
  String get backupWifiConfirmationRequired;

  /// 仅 Wi-Fi 门控：确认弹窗标题。
  String get backupWifiConfirmTitle;

  /// 仅 Wi-Fi 门控：确认弹窗正文。
  String get backupWifiConfirmBody;

  /// 仅 Wi-Fi 门控：确认使用流量继续。
  String get backupWifiConfirmContinue;

  /// 快速同步：云端出现新版本，需要用户二选一。
  String get backupQuickSyncConflictTitle;

  /// 快速同步：云端出现新版本说明。
  String get backupQuickSyncConflictBody;

  /// 备份密码不可用（Keystore 失效/密文缺失）：自动备份暂停，不降级明文。
  String get backupPasswordUnavailable;

  /// `.db` 恢复预检：引用/缺失照片数；缺失不阻断但必须显式提示「仅账本」。
  String backupDbPhotoPrecheck(int referenced, int missing);

  // ---- 云盘照片同步（ADR-0068） ----
  /// 照片同步分组标题。
  String get photoSyncTitle;

  /// 照片同步开关说明。
  String get photoSyncEnableHint;

  /// 已同步照片数。
  String photoSyncStatusSynced(int count);

  /// 待上传照片数。
  String photoSyncStatusPending(int count);

  /// 待删除照片数。
  String photoSyncStatusPendingDelete(int count);

  /// 上次同步时间标题。
  String get photoSyncLastAt;

  /// 从未同步。
  String get photoSyncNever;

  /// 立即同步。
  String get photoSyncNow;

  /// 正在上传。
  String get photoSyncRunning;

  /// 正在删除。
  String get photoSyncDeleting;

  /// 上传进度（已完成/总数/已传字节）。
  String photoSyncProgress(int done, int total, String bytes);

  /// 同步失败。
  String get photoSyncFailed;

  /// 离线排队提示。
  String get photoSyncOfflineQueued;

  /// 同步完成。
  String get photoSyncDone;

  /// 首次开启说明标题。
  String get photoSyncFirstTitle;

  /// 首次开启说明正文（明文上传 + 删除不可撤回）。
  String get photoSyncFirstBody;

  /// 首次开启说明同意按钮。
  String get photoSyncFirstAgree;

  /// 未连接云盘提示。
  String get photoSyncNeedConnect;

  /// 批量删除确认标题。
  String get photoSyncDeleteConfirmTitle;

  /// 批量删除确认正文（数量/占比/影响）。
  String photoSyncDeleteConfirmBody(int count, int total, String percent);

  /// 批量删除确认按钮。
  String get photoSyncDeleteConfirm;

  /// 配对恢复分组标题。
  String get photoRestoreTitle;

  /// 配对恢复说明。
  String get photoRestoreHint;

  /// v5 目录 `.rstar` 候选分类。
  String get cloudRestoreKindV5Rstar;

  /// 旧根目录 `.rstar` 候选分类。
  String get cloudRestoreKindLegacyRstar;

  /// 没有可配对恢复的账本。
  String get photoRestoreEmpty;

  /// 正在读取可恢复账本。
  String get photoRestoreLoading;

  /// 无 meta 提示。
  String get photoRestoreMetaMissing;

  /// 明细笔数。
  String photoRestoreDetails(int count);

  /// 照片张数。
  String photoRestorePhotos(int count);

  /// 数据大小。
  String photoRestoreSize(String size);

  /// 配对恢复按钮。
  String get photoRestoreButton;

  /// 配对恢复预览标题。
  String get photoRestorePreviewTitle;

  /// 配对恢复预览正文。
  String photoRestorePreviewBody(
    String name,
    int details,
    int photos,
    String size,
  );

  /// 缺图确认标题。
  String get photoRestoreMissingTitle;

  /// 缺图确认正文。
  String photoRestoreMissingBody(int count, String sample);

  /// 缺图仍恢复按钮。
  String get photoRestoreAllowMissing;

  /// 恢复进度。
  String photoRestoreProgress(String phase, int done, int total, String bytes);

  /// 正在提交恢复。
  String get photoRestoreCommitting;

  /// 恢复完成。
  String get photoRestoreDone;

  /// 恢复失败。
  String get photoRestoreFailed;

  /// 无 meta 时的恢复警告。
  String get photoRestoreMissingMetaWarning;

  /// 恢复阶段：账本。
  String get photoRestorePhaseLedger;

  /// 恢复阶段：meta。
  String get photoRestorePhaseMeta;

  /// 恢复阶段：照片。
  String get photoRestorePhasePhotos;

  /// 恢复阶段：提交。
  String get photoRestorePhaseCommit;

  /// 导入导出：导入来源分组标题。
  String get importSourceTitle;

  /// 导入导出：本应用导出的 CSV 文件（另支持支付宝账单导入）。
  String get importSourceLocalCsv;

  /// 导入导出：上次导入结果标题。
  String get importResultTitle;

  /// 导入导出：上次导入的文件名标签。
  String get importResultFile;

  /// 导入导出：导入总行数。
  String importTotalRows(int count);

  /// 导入导出：导入成功笔数。
  String importImportedRows(int count);

  /// 导入导出：导入跳过行数。
  String importSkippedRows(int count);

  /// 导入导出：跳过行暂不提供逐行清单。
  String get importRowDetailsUnavailable;

  /// 导入导出：上次导出结果标题。
  String get exportResultTitle;

  /// 导入导出：导出文件已保存。
  String exportSavedFile(String name);

  /// 导入导出：导出保存被取消。
  String get exportCancelled;

  /// 关于：开源许可入口。
  String get aboutLicenses;

  /// 关于：开源许可入口说明。
  String get aboutLicensesHint;

  /// 关于：Material 图标许可标题。
  String get aboutMaterialIcons;

  /// 关于：Material 图标许可说明（Apache License 2.0）。
  String get aboutMaterialIconsBody;

  // ---- 更新检查（A2） ----
  /// 关于页「检查更新」行标题。
  String get updateCheckTitle;

  /// 关于页「检查更新」行副标题：尚未检查。
  String get updateCheckHint;

  /// 正在检查。
  String get updateChecking;

  /// 发现新版本的弹窗标题。
  String get updateAvailableTitle;

  /// 已是最新（一句话）。
  String get updateUpToDate;

  /// 下载按钮（资产可用时）。
  String get updateDownload;

  /// 查看 Release 页按钮（资产缺失或无法确定时）。
  String get updateViewRelease;

  /// 下次提醒。
  String get updateLater;

  /// 忽略此版本。
  String get updateSkipVersion;

  /// 弹窗正文：更新不会自动安装。
  String get updateNotAutoInstalled;

  /// 关于页「自动检查更新」开关标题。
  String get updateAutoCheckTitle;

  /// 关于页「自动检查更新」开关副标题（检查点）。
  String get updateAutoCheckSubtitle;

  /// 关于页开关下方的能力边界说明。
  String get updateAutoCheckBoundary;

  /// 手动检查命中已忽略版本时的文案。
  String updateIgnoredVersion(String version);

  /// 浏览器打不开时的可复制链接提示。
  String get updateOpenFailed;

  /// 浏览器打不开时的弹窗标题。
  String get updateOpenFailedTitle;

  /// 复制链接按钮。
  String get updateCopyLink;

  /// 链接已复制提示。
  String get updateLinkCopied;

  /// 无法确定时的弹窗标题。
  String get updateUnknownTitle;

  /// 更新说明分组标题。
  String get updateNotesTitle;

  /// 设置页副标题：有新版本 vX.Y.Z。
  String updateNewVersion(String version);

  /// 弹窗里的版本行。
  String updateVersionLine(String version);

  /// 弹窗里的安装包大小行。
  String updateSizeLine(String size);

  /// 设置页副标题：上次检查：原因。
  String updateLastCheck(String reason);

  /// 原因：网络不可用。
  String get updateReasonNetwork;

  /// 原因：请求过于频繁。
  String get updateReasonRateLimited;

  /// 原因：响应异常（可能需要登录 Wi-Fi）。
  String get updateReasonBadResponse;

  /// 原因：无法识别当前版本。
  String get updateReasonVersionUnknown;

  /// 原因：联网总开关已关闭，未检查更新。
  String get updateReasonNetworkDisabled;

  // ---- 记一笔（UI-04） ----
  /// 常用分类分组标题。
  String get commonCategories;

  /// 常用分类数量。
  String get commonCategoryCount;
  String commonCategoryCountValue(int count);

  /// 全部分类（打开完整分类选择器）。
  String get allCategories;

  /// 借贷对方。
  String get counterparty;

  // ---- 设置分组 / 自定义报表（UI-07） ----
  /// 设置分组：账本与记账。
  String get settingsSectionLedger;

  /// 设置分组：报表。
  String get settingsSectionReport;

  /// 设置分组：通用。
  String get settingsSectionGeneral;

  /// 设置入口：自定义报表。
  String get settingsReportCustomTitle;

  /// 设置入口副标题：自定义报表。
  String get settingsReportCustomSubtitle;

  /// 报表卡：收支摘要。
  String get reportCardSummary;

  /// 报表卡：本月预算。
  String get reportCardBudget;

  /// 报表卡：支出构成。
  String get reportCardExpense;

  /// 报表卡：逐月趋势。
  String get reportCardTrend;

  /// 报表卡：收支对比。
  String get reportCardCompare;

  /// 报表卡：每日支出。
  String get reportCardDaily;

  /// 报表卡：收入构成。
  String get reportCardIncome;

  /// 偏好分组：默认期间。
  String get reportPeriodMode;

  /// 期间：月度。
  String get reportPeriodMonth;

  /// 期间：年度。
  String get reportPeriodYear;

  /// 趋势指标标题。
  String get reportTrendMetric;

  /// 指标：支出。
  String get reportMetricExpense;

  /// 指标：收入。
  String get reportMetricIncome;

  /// 指标：结余。
  String get reportMetricBalance;

  /// 趋势图形标题。
  String get reportTrendChart;

  /// 图形：柱状。
  String get reportChartBar;

  /// 图形：折线。
  String get reportChartLine;

  /// 趋势范围标题。
  String get reportTrendPoints;

  /// 趋势范围：最近 6 个账单月。
  String get reportMonths6;

  /// 趋势范围：最近 12 个账单月。
  String get reportMonths12;

  /// 趋势胶囊：近 6 个月（比 [reportMonths6] 短，用于图表右上角）。
  String get reportMonths6Short;

  /// 趋势胶囊：近 12 个月（比 [reportMonths12] 短，用于图表右上角）。
  String get reportMonths12Short;

  /// 构成视图标题。
  String get reportBreakdownView;

  /// 构成视图：排行。
  String get reportViewRank;

  /// 构成视图：占比。
  String get reportViewDonut;

  /// 偏好保存失败（已恢复原设置）。
  String get reportPrefSaveFailed;

  // ---- 多币种/汇率（ADR-0077） ----
  /// 汇率/币种操作失败通用文案（未知码与 internal 回退）。
  String get fxErrorGeneric;

  /// 缺少可用汇率。
  String get fxErrorRateMissing;

  /// 汇率格式或取值无效。
  String get fxErrorRateInvalid;

  /// 不支持的小数位。
  String get fxErrorDecimalsUnsupported;

  /// 已有币种不可修改小数位。
  String get fxErrorDecimalsImmutable;

  /// 金额超出可换算范围。
  String get fxErrorAmountOverflow;

  /// 币种不存在或已删除。
  String get fxErrorCurrencyNotFound;

  /// 币种已停用。
  String get fxErrorCurrencyDisabled;

  /// 人民币基准币只读。
  String get fxErrorCurrencyReadOnly;

  /// 币种代码已存在。
  String get fxErrorCurrencyExists;

  /// 币种信息不合法。
  String get fxErrorCurrencyInvalid;

  /// 账本不存在或已删除。
  String get fxErrorBookNotFound;

  /// 旧非人民币账本待审计只读。
  String get fxErrorLegacyAuditPending;

  /// 自托管地址无效。
  String get fxErrorInvalidUrl;

  /// 开启联网汇率前需先同意隐私说明。
  String get fxErrorConsentRequired;

  /// 隐私同意版本不受支持。
  String get fxErrorConsentVersion;

  /// 网络请求失败。
  String get fxErrorNetwork;

  /// 汇率源名称：基准币。
  String get fxRateSourceBase;

  /// 汇率源名称：手动。
  String get fxRateSourceManual;

  /// 汇率源名称：Frankfurter。
  String get fxRateSourceFrankfurter;

  /// 汇率源名称：欧洲央行。
  String get fxRateSourceEcb;

  /// 汇率源名称：交叉汇率（双汇率腿经 CNY 合成）。
  String get fxRateSourceCross;

  /// 汇率源名称：旧版镜像。
  String get fxRateSourceLegacy;

  /// 汇率源名称：未知来源。
  String get fxRateSourceUnknown;

  /// 编辑币种对话框标题。
  String get fxCurrencyEditTitle;

  /// 币种符号标签。
  String get fxCurrencySymbol;

  /// 小数位标签。
  String get fxCurrencyDecimals;

  /// 小数位可选范围说明。
  String get fxCurrencyDecimalsHint;

  /// 启用开关标签。
  String get fxCurrencyEnabled;

  /// 自动更新汇率开关标签。
  String get fxCurrencyAuto;

  /// 排序输入标签。
  String get fxCurrencySort;

  /// 排序输入说明。
  String get fxCurrencySortHint;

  /// 代码格式错误。
  String get fxCurrencyInvalidCode;

  /// 名称格式错误。
  String get fxCurrencyInvalidName;

  /// 符号格式错误。
  String get fxCurrencyInvalidSymbol;

  /// 排序格式错误。
  String get fxCurrencyInvalidSort;

  /// 手动汇率格式错误。
  String get fxCurrencyInvalidRate;

  /// 编辑币种时小数位不可修改的说明。
  String get fxCurrencyDecimalsImmutable;

  /// 新增币种已落库但后续步骤失败时，小数位已锁定的说明。
  String get fxCurrencySavedDecimalsLocked;

  /// 旧币种小数位未知的审计提示。
  String get fxCurrencyDecimalsUnknownHint;

  /// 旧币种小数位未知短标签。
  String get fxCurrencyDecimalsUnknownBadge;

  /// 币种停用短标签。
  String get fxCurrencyDisabledBadge;

  /// 人民币只读标签。
  String get fxCurrencyReadOnly;

  /// 未设置汇率提示。
  String get fxCurrencyNoRate;

  /// 手动汇率输入标签。
  String get fxManualRate;

  /// 手动汇率输入说明。
  String get fxManualRateHint;

  /// 清除手动汇率按钮。
  String get fxClearManualRate;

  /// 手动汇率已清除提示。
  String get fxManualCleared;

  /// 联网汇率设置区标题。
  String get fxSettingsTitle;

  /// 开启联网汇率开关。
  String get fxEnabled;

  /// 隐私同意对话框标题。
  String get fxConsentTitle;

  /// 隐私同意说明正文。
  String get fxConsentBody;

  /// 同意并开启按钮。
  String get fxConsentAgree;

  /// 自托管地址输入标签。
  String get fxSelfHostUrl;

  /// 自托管地址输入说明。
  String get fxSelfHostHint;

  /// 汇率源顺序标签。
  String get fxSourceOrder;

  /// 最近同步标签。
  String get fxLastSync;

  /// 尚未同步提示。
  String get fxNeverSynced;

  /// 汇率已过期标签。
  String get fxRateExpired;

  /// 立即刷新按钮。
  String get fxRefreshNow;

  /// 同步币种目录按钮。
  String get fxSyncCatalog;

  /// 离线引导文案。
  String get fxOfflineGuide;

  /// 刷新成功提示。
  String get fxSyncSuccess;

  /// 没有可更新外币提示。
  String get fxNoRateCurrencies;

  /// 联网汇率已关闭提示。
  String get fxDisabled;

  /// 目录同步结果文案。
  String fxCatalogMerged(int inserted, int updated, int skipped);

  /// 币种轮盘标题。
  String get fxWheelTitle;

  /// 轮盘分组：常用。
  String get fxWheelGroupCommon;

  /// 轮盘分组：最近。
  String get fxWheelGroupRecent;

  /// 轮盘分组：全部。
  String get fxWheelGroupAll;

  /// 轮盘全部组搜索提示。
  String get fxWheelSearchHint;

  /// 轮盘最近分组空态。
  String get fxWheelRecentEmpty;

  /// 轮盘无可用币种空态。
  String get fxWheelEmpty;

  /// 非 CNY 主币账本轮盘暂不可选 CNY 的轻提示。
  String get fxWheelCnyUnavailable;

  /// 轮盘确认按钮。
  String get fxWheelConfirm;

  /// 换算预览汇率日期前缀。
  String get fxRateLabel;

  /// 换算预览估算标记。
  String get fxRateEstimated;

  /// 换算错误条上的手动汇率入口。
  String get fxManualRateAction;

  /// 来源标识 → 展示名（空串返回空串；未知来源回退通用标签）。
  String fxSourceLabel(String source) => switch (source.trim().toLowerCase()) {
    '' => '',
    'base' => fxRateSourceBase,
    'manual' => fxRateSourceManual,
    'frankfurter' => fxRateSourceFrankfurter,
    'ecb' => fxRateSourceEcb,
    'cross' => fxRateSourceCross,
    'legacy_x1000' || 'legacy_invalid' => fxRateSourceLegacy,
    _ => fxRateSourceUnknown,
  };

  /// 币种元信息行（符号+代码 · 小数位）。
  String fxCurrencyMeta(String symbol, String code, int decimals) {
    final unit = symbol.isEmpty ? code : '$symbol $code';
    return '$unit · $decimals';
  }

  /// 汇率展示行：`1 CODE = rate CNY`。
  String fxRateLine(String code, String rate) => '1 $code = $rate CNY';

  // ---- 自动记账规则管理（ADR-0082 / 事项 61 M3） ----
  /// 自动记账页：系统授权与诊断分组标题。
  String get autoSystemStatusTitle;

  /// 自动记账页：规则管理入口标题。
  String get autoRulesEntry;

  /// 自动记账页：规则与支持应用分组标题。
  String get autoRulesSectionTitle;

  /// 自动记账页：规则管理入口说明。
  String get autoRulesEntrySummary;

  /// 规则管理页标题。
  String get autoRulesTitle;

  /// 底部页签：应用。
  String get autoRulesTabApps;

  /// 底部页签：订阅。
  String get autoRulesTabSubscriptions;

  /// 应用页签：已安装分组。
  String get autoRulesInstalledSection;

  /// 应用页签：未检测到安装分组。
  String get autoRulesNotInstalledSection;

  /// 未检测组行尾标签。
  String get autoRulesNotInstalledTag;

  /// 应用行副标题：场景总数与已启用场景数。
  String autoRulesSceneSummary(int total, int enabled);

  /// 已装检测失败横幅。
  String get autoRulesInstalledCheckFailed;

  /// 候选超过 50 个时截断提示。
  String get autoRulesAppsTruncated;

  /// 应用页签空态。
  String get autoRulesEmpty;

  /// 无可用活动规则时的说明。
  String get autoRulesNoneAvailable;

  /// 无可用活动规则时说明系统开关、覆盖与规则包的关系。
  String get autoRulesNoneAvailableDetail;

  /// 无规则应用行副标题。
  String get autoRulesNoRuleSummary;

  /// 无规则状态打开订阅页签的操作。
  String get autoRulesOpenSubscriptions;

  /// 无启用规则时提示存在已停用订阅。
  String autoRulesNoActiveBannerDisabled(int count);

  /// 未检测到安装分组的包可见性说明。
  String get autoRulesUndetectedHint;

  /// 应用行副标题：启用订阅的全部场景均已关闭。
  String autoRulesAllScenesDisabled(String sourceName);

  /// 应用总体已暂停时的副标题前缀。
  String autoRulesAppPaused(String detail);

  /// 应用已暂停且没有可用规则。
  String get autoRulesAppPausedNoRules;

  /// 应用行副标题：部分客户端处于暂停状态。
  String get autoRulesAppPartialDisabled;

  /// 单来源应用行副标题：场景总数、已启用场景数与来源名。
  String autoRulesSingleSourceSummary(
    int total,
    int enabled,
    String sourceName,
  );

  /// 多来源应用行副标题：来源数与已启用场景数。
  String autoRulesMultiSourceSummary(int sources, int enabledScenes);

  /// 详情页：部分客户端已关闭时的统一生效说明。
  String get autoRulesPartialDisabledDetail;

  /// 详情页：无启用规则空态。
  String get autoRulesNoRuleDetailEmpty;

  /// 详情页：前往订阅页添规则的按钮。
  String get autoRulesGoSubscriptions;

  /// 详情页：查看对应订阅。
  String get autoRulesViewSubscription;

  /// 详情页：优先来源自动回退说明。
  String get autoRulesPriorityFallbackNote;

  /// 详情页：原优先来源不可用时的回退提示。
  String autoRulesSourceUnavailableFallback(String sourceName);

  /// 详情页：优先来源已不在目录中时的回退提示。
  String get autoRulesSourceUnavailableUnknown;

  /// 详情页：来源与当前已装版本适配。
  String get autoRulesSourceVersionMatched;

  /// 详情页：来源版本等待确认。
  String get autoRulesSourceVersionPending;

  /// 详情页：来源与当前版本不匹配，但忽略版本限制后可选。
  String get autoRulesSourceVersionIncompatibleHint;

  /// 详情页：更具体来源偏好仍然有效并遮蔽当前前缀槽位。
  String autoRulesSourceShadowedValid(String clientName, String sourceName);

  /// 详情页：更具体来源偏好已失效。
  String autoRulesSourceShadowedStale(String clientName);

  /// 详情页：清除有效的遮蔽偏好。
  String get autoRulesClearShadowing;

  /// 详情页：清除失效的遮蔽偏好。
  String get autoRulesClearStaleShadowing;

  /// 详情页：多包或前缀族客户端版本待确认（带参考版本）。
  String autoRulesVersionUnverified(String reference);

  /// 详情页：多包或前缀族客户端版本待确认（无参考版本）。
  String get autoRulesVersionUnverifiedNoRef;

  /// 客户端名：淘宝。
  String get autoClientTaobao;

  /// 客户端名：天猫。
  String get autoClientTmall;

  /// 客户端名：美团。
  String get autoClientMeituan;

  /// 客户端名：大众点评。
  String get autoClientDianping;

  /// 客户端名：美团（其余客户端）。
  String get autoClientMeituanOther;

  /// 客户端名：京东金融。
  String get autoClientJdJr;

  /// 客户端名：京东外卖。
  String get autoClientJdWaimai;

  /// 客户端名：抖音（其余客户端）。
  String get autoClientDouyinOther;

  /// 客户端名：某应用的其他客户端。
  String autoClientOtherApps(String appName);

  /// 覆盖文件部分内容未生效提示。
  String autoRulesOverridesWarning(String detail);

  /// 覆盖写回失败。
  String get autoRulesOverridesWriteFailed;

  /// 覆盖文件超过 256 KiB 上限。
  String get autoRulesOverridesTooLarge;

  /// 详情页：场景分组标题。
  String get autoRulesScenesTitle;

  /// 详情页：应用在自动记账页被关闭提示。
  String get autoRulesAppDisabledHint;

  /// 详情页：去开启按钮。
  String get autoRulesGoEnable;

  /// 详情页：忽略应用版本限制标题。
  String get autoRulesIgnoreVersion;

  /// 详情页：忽略版本副标题（已知当前版本）。
  String autoRulesIgnoreVersionHint(String constraint, String version);

  /// 详情页：忽略版本副标题（当前版本未知）。
  String autoRulesIgnoreVersionHintUnknown(String constraint);

  /// 详情页：忽略版本副标题（当前规则无版本限制）。
  String get autoRulesIgnoreVersionHintNone;

  /// 详情页：规则版本已忽略标记。
  String get autoRulesVersionIgnored;

  /// 详情页：单条规则版本行。
  String autoRulesVersionLine(String ruleId, String constraint);

  /// 详情页：订阅场景别名技术详情。
  String autoRulesAliases(String aliases);

  /// 方式名：无障碍。
  String get autoRulesModeA11y;

  /// 方式名：通知监听。
  String get autoRulesModeNotice;

  /// 方式名：截图 OCR。
  String get autoRulesModeOcr;

  /// 版本摘要：无版本限制。
  String get ruleVersionNone;

  /// 版本摘要：按版本码匹配。
  String get ruleVersionCodes;

  /// 详情页：版本规则卡标题。
  String get autoRulesVersionGroupTitle;

  /// 详情页：版本规则自动选择行。
  String get autoRulesVersionGroupAuto;

  /// 详情页：手选已失效回退自动提示。
  String get autoRulesVersionGroupFallback;

  /// 详情页：忽略版本时版本规则不生效提示。
  String get autoRulesVersionGroupIgnoreNote;

  /// 详情页：已装应用版本未知提示。
  String get autoRulesVersionGroupUnknownHint;

  /// 版本组摘要：版本码范围。
  String autoRulesVersionGroupCodesRange(int? min, int? max);

  /// 版本组摘要：版本码列表。
  String autoRulesVersionGroupCodesAny(String list);

  /// 版本组摘要：排除版本码列表。
  String autoRulesVersionGroupExcludeCodes(String list);

  // ---- 多来源 + 版本组两层选择（77-B，ADR-0100 覆盖层） ----
  String get autoRulesSourceTitle;
  String get autoRulesSourceSubtitle;
  String get autoRulesSourceAuto;
  String get autoRulesSourceAutoHint;
  String autoRulesSourceVersion(int version);
  String autoRulesSourceAuthor(String author);
  String get autoRulesSourceStatusEnabled;
  String get autoRulesSourceStatusDisabled;
  String get autoRulesSourceStatusInvalid;
  String get autoRulesSourceVersionAvailable;
  String get autoRulesSourceVersionUnavailable;
  String get autoRulesSourceVersionUnknown;
  String autoRulesSourceConflict(int count);
  String get autoRulesSourceFallback;
  String get autoRulesSourceWriteFailed;
  String get autoRulesSourceWarning;
  String get autoRulesSourceDetailsToggle;
  String get autoRulesSourceDetailsHide;
  String autoRulesSourceInternalId(String packId);
  String get autoRulesSourceBackupNote;

  /// 详情页：第三方来源胶囊。
  String get autoRulesSourceThirdPartyTag;

  /// 详情页：来源更新时间（已格式化时间）。
  String autoRulesSourceUpdatedAt(String time);

  /// 详情页：场景仅剩最后一种启用方式提示。
  String get autoRulesSceneKeepOneMode;

  /// 详情页：场景只有一种识别方式时的柔和说明。
  String get autoRulesSceneSingleMode;

  /// 详情页：多源时场景分组标题（带当前显示来源名）。
  String autoRulesScenesCurrentSource(String sourceName);

  /// 详情页：版本适配分组标题。
  String get autoRulesVersionSectionTitle;

  /// ---- 内置场景名（catalog::SCENES 的 name_key） ----
  String get autoSceneWechatPaySuccess;
  String get autoSceneWechatReceive;
  String get autoSceneWechatRedPacketReceive;
  String get autoSceneWechatRedPacketSend;
  String get autoSceneWechatTransfer;
  String get autoSceneWechatBillDetail;
  String get autoSceneWechatMerchantTransfer;
  String get autoSceneAlipayPaySuccess;
  String get autoSceneAlipayTransfer;
  String get autoSceneAlipayBillDetail;
  String get autoSceneAlipayReceive;
  String get autoSceneAlipayOcrDetail;
  String get autoSceneJdPaySuccess;
  String get autoSceneJdBillDetail;
  String get autoSceneJdReceive;
  String get autoSceneMeituanBillDetail;
  String get autoSceneMeituanReceive;
  String get autoSceneTaobaoPaySuccess;
  String get autoSceneDouyinPaySuccess;
  String get autoSceneDouyinBillDetail;
  String get autoSceneDouyinReceive;
  String get autoScenePddBillDetail;
  String get autoSceneDcepPaySuccess;
  String get autoSceneDcepBillDetail;
  String get autoSceneUnionpayPaySuccess;
  String get autoSceneUnionpayBillDetail;
  String get autoSceneMybankPaySuccess;
  String get autoSceneMybankTransfer;
  String get autoSceneMybankBillDetail;

  /// 从文件导入按钮。
  String get autoSubImportFile;

  /// 从链接导入按钮。
  String get autoSubImportLink;

  /// 订阅页总开关关闭横幅。
  String get autoSubNetworkDisabledBanner;

  /// 订阅空态标题。
  String get autoSubEmpty;

  /// 已导入订阅分组标题。
  String get autoSubSectionImported;

  /// 订阅状态：启用中。
  String get autoSubStatusEnabled;

  /// 订阅状态：已停用。
  String get autoSubStatusDisabled;

  /// 订阅状态：更新中。
  String get autoSubStatusUpdating;

  /// 订阅状态：上次更新失败原因。
  String autoSubStatusLastError(String reason);

  /// 文件来源显示。
  String autoSubSourceFile(String fileName);

  /// 订阅版本号。
  String autoSubVersion(String version);

  /// 文件导入确认摘要。
  String autoSubSummaryLine(String version, int apps, int rules);

  /// 来源：文件导入。
  String get autoSubOriginFile;

  /// 溢出菜单：检查更新。
  String get autoSubMenuCheckUpdate;

  /// 溢出菜单：重命名。
  String get autoSubMenuRename;

  /// 溢出菜单：删除。
  String get autoSubMenuDelete;

  /// 重命名对话框标题。
  String get autoSubRenameTitle;

  /// 名称输入字段标签。
  String get autoSubNameLabel;

  /// 名称输入提示。
  String get autoSubNameHint;

  /// 链接导入：名称（可选）。
  String get autoSubLinkNameLabel;

  /// 链接导入：名称留空提示。
  String get autoSubLinkNameHint;

  /// 链接导入：订阅链接标签。
  String get autoSubLinkUrlLabel;

  /// 链接导入：订阅链接提示。
  String get autoSubLinkUrlHint;

  /// 链接格式错误。
  String get autoSubInvalidUrl;

  /// 名称非法。
  String get autoSubInvalidName;

  /// 重复 id 确认标题。
  String get autoSubDuplicateTitle;

  /// 重复 id 确认正文（当前版本 N）。
  String autoSubDuplicateConfirm(int version);

  /// 导入按钮。
  String get autoSubImportAction;

  /// 导入中。
  String get autoSubImporting;

  /// 删除订阅对话框标题。
  String get autoSubDeleteTitle;

  /// 删除订阅确认正文。
  String get autoSubDeleteConfirm;

  /// 删除损坏订阅文件确认正文。
  String get autoSubCorruptDeleteConfirm;

  /// 损坏订阅标签。
  String get autoSubCorrupt;

  /// 损坏订阅提示。
  String get autoSubCorruptHint;

  /// 检查更新结果：已是最新。
  String get autoSubCheckUpdateUpToDate;

  /// 导入成功提示。
  String get autoSubImported;

  /// 更新成功提示。
  String get autoSubUpdated;

  /// 更新失败提示（保留旧订阅）。
  String get autoSubUpdateFailed;

  /// 文件订阅首次更新确认标题。
  String get autoSubFileUpdateConfirmTitle;

  /// 文件订阅首次更新确认正文。
  String autoSubFileUpdateConfirmBody(String host);

  /// 更新包换更新地址确认标题。
  String get autoSubAnchorChangeTitle;

  /// 更新包换更新地址确认正文。
  String autoSubAnchorChangeBody(String oldHost, String newHost);

  /// 无锚点且包内更新地址无效提示。
  String get autoSubUpdateInvalidUrl;

  /// 订阅重载警告。
  String autoSubWarnings(String detail);

  /// 作者行。
  String autoSubAuthor(String author);

  /// 支持链接行。
  String autoSubSupport(String uri);

  /// 复制脱敏链接按钮。
  String get autoSubCopyRedacted;

  /// 已复制提示。
  String get autoSubCopied;

  /// 订阅错误：文件超过 1 MB。
  String get autoSubErrorFileTooLarge;

  /// 订阅错误：订阅数量达上限。
  String get autoSubErrorTooMany;

  /// 订阅错误：规则/订阅总大小超限。
  String get autoSubErrorStorageLimit;

  /// 订阅错误：联网总开关关闭。
  String get autoSubErrorNetworkDisabled;

  /// 订阅错误：网络。
  String get autoSubErrorNetwork;

  /// 订阅错误：超时。
  String get autoSubErrorTimeout;

  /// 订阅错误：非法 UTF-8。
  String get autoSubErrorInvalidUtf8;

  /// 订阅错误：非法 JSON。
  String get autoSubErrorInvalidJson;

  /// 订阅错误：JSON5 不支持。
  String get autoSubErrorJson5;

  /// 订阅错误：压缩包不支持。
  String get autoSubErrorZip;

  /// 订阅错误：schema 不支持。
  String get autoSubErrorUnsupportedSchema;

  /// 订阅错误：minEngine 过高。
  String get autoSubErrorMinEngine;

  /// 订阅错误：v2 规则包要求更高版本引擎。
  String get autoSubErrorMinEngineRequired;

  /// 订阅错误：重复 id。
  String get autoSubErrorDuplicateId;

  /// 订阅错误：版本未前进。
  String get autoSubErrorVersionNotAdvanced;

  /// 订阅错误：存储失败。
  String get autoSubErrorStorage;

  /// 订阅错误：存储冲突。
  String get autoSubErrorConflict;

  /// 订阅错误：规则特性不支持。
  String get autoSubErrorUnsupportedFeature;

  /// 订阅错误：场景非法。
  String get autoSubErrorInvalidScene;

  /// 订阅错误：规则数量超限。
  String get autoSubErrorTooManyRules;

  /// 订阅错误：更新包 id 不一致。
  String get autoSubErrorIdMismatch;

  /// 订阅错误：名称非法。
  String get autoSubErrorInvalidName;

  /// 订阅错误：官方 id 被其他来源占用。
  String get autoSubErrorOfficialIdConflict;

  /// 订阅错误：非官方订阅不允许归档恢复。
  String get autoSubErrorOfficialArchiveNotAllowed;

  /// 订阅错误：归档旧版不存在。
  String get autoSubErrorArchiveNotFound;

  /// 订阅错误：归档旧版损坏。
  String get autoSubErrorArchiveCorrupt;

  /// 跨来源同 id 重复提示。
  String get autoSubDuplicateCrossSource;

  /// 导入官方 id 但来源非白名单冲突提示。
  String get autoSubOfficialConflict;

  /// 来源优先偏好不进备份说明。
  String get autoSubSourcePriorityBackupNote;

  /// 订阅错误：订阅不存在。
  String get autoSubErrorNotFound;

  /// 订阅错误：通用兜底。
  String get autoSubErrorGeneric;

  /// 从本地文件导入菜单项。
  String get autoSubImportFileLocal;

  /// 订阅行摘要：版本、应用数、规则数。
  String autoSubRowSummary(int version, int apps, int rules);

  /// 订阅上次更新时间前缀。
  String autoSubLastUpdate(String time);

  /// 订阅尚未更新。
  String get autoSubNeverUpdated;

  /// 检查更新失败短标签。
  String get autoSubCheckFailedShort;

  /// 官方订阅标签。
  String get autoSubOfficialTag;

  /// 第三方订阅标签。
  String get autoSubThirdPartyTag;

  /// 停用订阅标签。
  String get autoSubDisabledTag;

  /// 列表紧凑检查按钮短文案。
  String get autoSubCheckShort;

  /// 官方 rstar.official 被其他来源占用的冲突提示。
  String get autoSubConflictDeleteHint;

  /// 导入方式选择表标题。
  String get autoSubImportSheetTitle;

  /// 联网关闭短标签。
  String get autoSubNetworkOffShort;

  /// 去联网控制按钮。
  String get autoSubGoNetworkControl;

  /// 订阅二级页启用开关。
  String get autoSubDetailEnable;

  /// 订阅二级页启用开关副标题。
  String get autoSubDetailEnableSubtitle;

  /// 订阅二级页自动更新开关副标题。
  String get autoSubDetailAutoUpdateSubtitle;

  /// 订阅二级页适用应用场景数。
  String autoSubDetailSceneCount(int count);

  /// 订阅二级页适用应用分区。
  String get autoSubDetailAppsSection;

  /// 订阅二级页来源与记录分区。
  String get autoSubDetailSourceSection;

  /// 损坏订阅只显示原因提示。
  String get autoSubDetailCorruptOnly;

  /// 订阅未覆盖任何应用。
  String get autoSubDetailNoApps;

  /// 官方更新记录折叠入口。
  String get autoSubDetailHistoryToggle;

  /// 官方历史版本归档折叠入口。
  String get autoSubDetailArchivesToggle;

  /// 订阅二级页立即检查更新按钮。
  String get autoSubDetailCheckNow;

  /// 联网关闭时不能检查更新说明。
  String get autoSubDetailCheckOffline;

  // ---- Batch 3 预登记文案（3-Pre：WP-09 / WP-10 / WP-11a / WP-11b / WP-12a / WP-12b） ----

  // -- WP-09：数据库救援页（A17）与首页截断提示（UX-03） --
  /// 救援页标题。
  String get rescuePageTitle;

  /// 救援页副标题说明。
  String get rescueSubtitle;

  /// 阻塞原因：损坏候选或未完成换库。
  String get rescueReasonCorruptCandidate;

  /// 阻塞原因：回滚未完成标记。
  String get rescueReasonRollbackIncomplete;

  /// 阻塞原因：规则状态待救援。
  String get rescueReasonRulesBlocked;

  /// 存在未完成恢复日志的提示。
  String get rescueJournalPendingNotice;

  /// 已存在隔离目录的提示。
  String get rescueQuarantinePresentNotice;

  /// 候选脱敏展示提示（不含绝对路径）。
  String get rescuePrivacyRedactedHint;

  /// 救援步骤：校验。
  String get rescueStepVerify;

  /// 救援步骤：预览计数与摘要。
  String get rescueStepPreview;

  /// 救援步骤：二次确认恢复。
  String get rescueStepConfirm;

  /// 救援步骤：清理损坏现场。
  String get rescueStepCleanup;

  /// 可用候选列表标题。
  String get rescueCandidatesTitle;

  /// 候选列表空态。
  String get rescueCandidatesEmpty;

  /// 候选来源：恢复日志回滚副本。
  String get rescueSourceJournalRollback;

  /// 候选来源：恢复日志工作副本。
  String get rescueSourceJournalWork;

  /// 候选来源：数据库回滚副本。
  String get rescueSourceDbRollback;

  /// 候选来源：v12 升级安全副本。
  String get rescueSourceV12Safety;

  /// 候选来源：v13 升级安全副本。
  String get rescueSourceV13Safety;

  /// 候选来源：恢复前安全副本。
  String get rescueSourceRestoreSafety;

  /// 候选来源：备份安全副本。
  String get rescueSourceBackupSafety;

  /// 候选来源：未知或兜底。
  String get rescueSourceUnknown;

  /// 候选元数据摘要（大小与修改时间，脱敏）。
  String rescueCandidateMeta(String size, String modified);

  /// 触发候选只读校验按钮。
  String get rescueVerifyAction;

  /// 正在校验候选副本提示。
  String get rescueVerifying;

  /// 候选校验失败提示。
  String get rescueVerifyFailed;

  /// 校验预览区标题。
  String get rescuePreviewTitle;

  /// quick_check 完整性通过。
  String get rescuePreviewQuickCheckOk;

  /// quick_check 完整性未通过。
  String get rescuePreviewQuickCheckFailed;

  /// 候选 schema 版本摘要。
  String rescuePreviewSchema(int version);

  /// 候选需在沙箱升级至目标版本提示。
  String rescuePreviewUpgradeRequired(int from, int to);

  /// 候选账本与明细脱敏计数。
  String rescuePreviewCounts(int books, int details);

  /// 候选 SHA-256 前缀指纹。
  String rescuePreviewFingerprint(String prefix);

  /// 二次确认恢复弹窗标题。
  String get rescueRestoreConfirmTitle;

  /// 二次确认恢复弹窗正文。
  String get rescueRestoreConfirmBody;

  /// 执行恢复按钮。
  String get rescueRestoreAction;

  /// 正在恢复提示。
  String get rescueRestoring;

  /// 恢复成功提示。
  String get rescueRestoreDone;

  /// 恢复失败提示。
  String get rescueRestoreFailed;

  /// 恢复完成后进入账本按钮。
  String get rescueContinueToApp;

  /// 清理损坏现场标题。
  String get rescueCleanupTitle;

  /// 清理或保留现场说明。
  String get rescueCleanupHint;

  /// 清理损坏现场按钮。
  String get rescueCleanupAction;

  /// 取消清理并保留现场按钮。
  String get rescueCleanupKeepAction;

  /// 确认清理弹窗标题。
  String get rescueCleanupConfirmTitle;

  /// 确认清理弹窗正文。
  String get rescueCleanupConfirmBody;

  /// 清理成功提示。
  String get rescueCleanupDone;

  /// 已保留现场提示。
  String get rescueCleanupKept;

  /// 清理失败提示。
  String get rescueCleanupFailed;

  /// 放弃救援并清理现场按钮。
  String get rescueAbandonAction;

  /// 确认放弃救援弹窗标题。
  String get rescueAbandonConfirmTitle;

  /// 确认放弃救援弹窗正文。
  String get rescueAbandonConfirmBody;

  /// 规则恢复阻塞指引标题。
  String get rescueRulesGuideTitle;

  /// 规则恢复阻塞指引正文。
  String get rescueRulesGuideBody;

  /// 正在扫描救援信息提示。
  String get rescueLoading;

  /// 扫描救援信息失败提示。
  String get rescueLoadFailed;

  /// RESCUE_ERR:corrupt_candidate 文案。
  String get rescueErrCorruptCandidate;

  /// RESCUE_ERR:rollback_incomplete 文案。
  String get rescueErrRollbackIncomplete;

  /// RESCUE_ERR:rules_rescue_blocked 文案。
  String get rescueErrRulesBlocked;

  /// 救援页普通 IO 错误兜底。
  String get rescueErrGenericIo;

  /// 首页截断日剩余笔数提示（UX-03）。
  String homeDayMoreEntries(int count);

  // -- WP-10：记一笔全链条、模板、退款、成员与计算器 --
  /// 跨账本编辑顶部账本提示（A08）。
  String createCrossBookBadge(String name);

  /// 跨账本只读审计本提示（A08）。
  String get createCrossBookReadonlyHint;

  /// 编辑单笔明细禁用组合账户提示（A09）。
  String get createComboLockedForSingle;

  /// 编辑已有组合禁用单账户切换提示（A09）。
  String get createSingleLockedForCombo;

  /// 新建态组合底栏改回单账户按钮（A09）。
  String get comboRevertToSingle;

  /// 组合分片金额须大于 0 校验。
  String get comboPartAmountMustPositive;

  /// 模板项目在当前账本缺失或重名置空提示（A06）。
  String templateMappingZeroedHint(String missing);

  /// 模板金额无法沿用置 0 提示（A06）。
  String get templateMappingAmountZeroedHint;

  /// 默认账户按账本独立保存说明（A15）。
  String get defaultAccountPerBookHint;

  /// 加载默认账户设置失败提示。
  String get defaultAccountLoadFailed;

  /// 保存默认账户设置失败提示。
  String get defaultAccountSaveFailed;

  /// 离开记一笔未保存丢弃确认标题（B05）。
  String get createDiscardTitle;

  /// 离开记一笔未保存丢弃确认正文（B05）。
  String get createDiscardBody;

  /// 继续编辑按钮（B05）。
  String get createKeepEditing;

  /// 放弃更改按钮（B05）。
  String get createDiscardAction;

  /// 再记保存成功 Toast（B08）。
  String get entrySavedToast;

  /// 转账隐藏优惠行说明（B09）。
  String get transferPreferentialHiddenHint;

  /// 历史带优惠转账只读说明（B09）。
  String get transferPreferentialLegacyReadonly;

  /// 非支出档隐藏报销提示。
  String get incomeBxHiddenHint;

  /// 历史收入带报销状态编辑说明。
  String get incomeBxLegacyHint;

  /// 记一笔待报销挂账提示胶囊（新建待报销支出时金额区下方可见，点按切回非报销）。
  String get createPendingReimburseBanner;

  /// 报销/退款互斥：已有退款的支出不能设为待报销。
  String get bxRefundPendingBlocked;

  /// 报销/退款互斥：待报销支出不能新增退款。
  String get bxPendingRefundBlocked;

  /// 借贷还款日清除按钮。
  String get loanDueDateClear;

  /// 转账错误槽：请选择转出账户。
  String get msgSelectSourceAccount;

  /// 计算器除零错误。
  String get calcErrDivideByZero;

  /// 计算器表达式非法错误。
  String get calcErrInvalidExpression;

  /// 计算器结果越界错误。
  String get calcErrOverflow;

  /// 计算器清空键无障碍标签（C）。
  String get calcClearKey;

  /// 金额弹窗非法输入报错。
  String get amountInputInvalid;

  /// 金额须大于 0 报错。
  String get amountMustBePositive;

  /// 定位按钮 tooltip。
  String get locateTooltip;

  /// 定位失败提示。
  String get locationFailed;

  /// 照片缺失占位提示。
  String get photoMissingPlaceholder;

  /// 编辑态顶栏删除按钮 tooltip。
  String get editEntryDeleteTooltip;

  /// 成员名称不能为空报错。
  String get memberNameEmpty;

  /// 保存成员失败提示。
  String get memberSaveFailed;

  /// 加载成员失败提示。
  String get memberLoadFailed;

  /// 加载模板失败提示。
  String get templateLoadFailed;

  /// 保存退款失败提示。
  String get refundSaveFailed;

  /// 撤销退款失败提示。
  String get refundDeleteFailed;

  // -- WP-11a：账户即流水、明细批量与回收站 6 档原子批量 --
  /// 账户页入口：查看明细（B01）。
  String get accountViewEntries;

  /// 账户页入口：按此账户记一笔（B01）。
  String get accountAddEntryHere;

  /// 转账转入目标腿方向标识（A04）。
  String get transferIncomingLeg;

  /// 信用卡跨月还款日倒计时提醒。
  String creditRepayNextMonthSoon(String name, int days);

  /// 清空共享额度组按钮（A12）。
  String get sharedLimitClear;

  /// 已清空共享额度组提示（A12）。
  String get sharedLimitCleared;

  /// 共享/信用额度禁止负数报错。
  String get maxLimitNegativeError;

  /// 对账实际余额格式非法报错。
  String get reconcileBalanceInvalid;

  /// 明细按全量金额降序排列提示（B06）。
  String get detailSortAmountFlatHint;

  /// 批量取消核对动作（B10）。
  String get batchUncheck;

  /// 批量取消核对确认文案。
  String batchUncheckConfirm(int count);

  /// 批量取消核对成功 Toast。
  String batchUncheckDone(int count);

  /// 批量改日期保留原时分说明（B10）。
  String get batchChangeDateKeepTimeHint;

  /// 批量改日期成功 Toast。
  String batchChangeDateDone(int count);

  /// 通用批量处理成功 Toast。
  String batchOperationDone(int count);

  /// 批量更新关联组失败提示。
  String get batchLinkUpdateFailed;

  /// 加载明细列表失败提示。
  String get listQueryFailed;

  /// 回收站分类页签说明（含大类与小类）。
  String get recycleTabCategoriesDesc;

  /// 回收站预算页签说明（含预算组与预算项）。
  String get recycleTabBudgetsDesc;

  /// 回收站批量恢复（scope = 0）。
  String get recycleBatchRestore;

  /// 回收站批量彻底删除（scope = 0）。
  String get recycleBatchPurge;

  /// 回收站清空当前页签（scope = 1）。
  String get recycleClearCurrentTab;

  /// 回收站清空全回收站（scope = 2）。
  String get recycleClearAll;

  /// 清空当前页签确认标题。
  String recycleClearTabConfirmTitle(String tab);

  /// 清空当前页签确认正文。
  String recycleClearTabConfirmBody(String tab, int count);

  /// 清空全回收站二次确认标题。
  String get recycleClearAllConfirmTitle;

  /// 清空全回收站二次确认正文（含当前账本回收项与全局已删账本）。
  String recycleClearAllConfirmBody(int bookItems, int deletedBooks);

  /// 批量恢复成功（含连带组合分片数）。
  String recycleBatchRestored(int affected, int extra);

  /// 批量恢复成功（无连带分片）。
  String recycleBatchRestoredSimple(int affected);

  /// 批量彻底删除成功。
  String recycleBatchPurged(int affected);

  /// 整批失败已全部回滚提示（All-or-Nothing）。
  String recycleBatchFailedAllRolledBack(String reason);

  /// 组合账单整组恢复提示。
  String get recycleComboRestoreHint;

  /// 退款父单仍在回收站提示（A11）。
  String get recycleRefundParentDeletedHint;

  /// 回收站单项/批量彻底删除通用确认标题。
  String get recycleActionPurgeConfirmTitle;

  // -- WP-11b：搜索净收支、筛选芯片条与报销 --
  /// 搜索结果净支出标注（A05）。
  String get searchCountedExpense;

  /// 搜索结果净收入标注（A05）。
  String get searchCountedIncome;

  /// 筛选芯片条目标账本前缀。
  String filterBookChipPrefix(String name);

  /// 筛选芯片单项移除无障碍标签。
  String removeFilterChipTooltip(String label);

  /// 高级筛选日期倒挂报错。
  String get dateRangeInvalid;

  /// 清除分类筛选单项按钮。
  String get clearCategoryFilter;

  /// 清除账户筛选单项按钮。
  String get clearAccountFilter;

  /// 搜索结果批量删除确认。
  String searchBatchDeleteConfirm(int count);

  /// 搜索结果批量删除成功提示。
  String searchBatchDeleteDone(int count);

  /// 常用筛选跨账本错误。
  String get savedFilterBookMismatch;

  /// 加载常用筛选失败提示。
  String get savedFilterLoadFailed;

  /// 筛选页加载账本列表失败提示。
  String get filterBooksLoadFailed;

  /// 报销页已报销净额标注（bx_state=2，A05）。
  String get bxDoneNetHint;

  /// 报销页待报销净额标注（A05）。
  String get bxPendingNetHint;

  /// 更新报销状态失败提示。
  String get bxUpdateFailed;

  /// 加载报销记录失败提示。
  String get bxLoadFailed;

  // -- WP-12a：日历休班、节假日隐私（A16）、周期与提醒权限 --
  /// 日历格法定休息日后缀（calendar_page:643 `' 休'`）。
  String get calendarDayRestSuffix;

  /// 日历格调休工作日后缀（calendar_page:643 `' 班'`）。
  String get calendarDayWorkSuffix;

  /// 日历页补记 FAB tooltip。
  String get calendarAddEntry;

  /// 日历明细加载失败提示。
  String get calendarLoadFailed;

  /// 节假日联网开关标题（A16）。
  String get holidayOnlineTitle;

  /// 节假日联网开关副标题（关闭仅用缓存零外联）。
  String get holidayOnlineSubtitle;

  /// 节假日联网关闭时状态说明。
  String get holidayOnlineOffHint;

  /// 节假日联网同意弹窗标题。
  String get holidayOnlineConsentTitle;

  /// 节假日联网同意弹窗正文（含请求域名与用途）。
  String get holidayOnlineConsentBody;

  /// 节假日联网同意并开启按钮。
  String get holidayOnlineConsentAgree;

  /// 周期页缺节假日缓存暂停横幅（A16，唯一归属 CyclesPage）。
  String cycleHolidaySkippedBanner(String years);

  /// 缺缓存横幅操作按钮。
  String get cycleHolidaySkippedAction;

  /// 节假日缓存恢复后补跑完成提示。
  String cycleHolidayBackfillDone(int count);

  /// 存量脏周期一键对齐按钮（A10）。
  String get cycleAlignAction;

  /// 一键对齐保持历史说明（A10）。
  String get cycleAlignKeepHistoryHint;

  /// 一键对齐成功提示。
  String cycleAlignDone(int count);

  /// 闪电提前执行确认标题（B10）。
  String get cycleRunNowConfirmTitle;

  /// 闪电提前执行确认正文（B10）。
  String cycleRunNowConfirmBody(String name);

  /// 闪电提前执行确认按钮。
  String get cycleRunNowConfirmAction;

  /// 周期表单校验：名称为空。
  String get cycleNameRequired;

  /// 周期表单校验：金额须大于 0。
  String get cycleAmountMustPositive;

  /// 周期表单校验：间隔天数非法。
  String get cycleCustomDaysInvalid;

  /// 周期表单校验：结束日期早于开始日期。
  String get cycleEndDateBeforeStart;

  /// 周期表单校验：分期期数非法。
  String get cycleInstallmentPeriodsInvalid;

  /// 提醒通知权限标题。
  String get reminderNotifPermTitle;

  /// 提醒通知权限申请说明。
  String get reminderNotifPermRationale;

  /// 提醒通知权限被拒提示。
  String get reminderNotifPermDenied;

  /// 跳转系统设置开启权限按钮。
  String get reminderGoSettings;

  /// 删除自定义提醒确认标题（B10）。
  String get reminderCustomDeleteTitle;

  /// 删除自定义提醒确认正文（B10）。
  String reminderCustomDeleteBody(String name);

  /// 加载提醒状态失败提示。
  String get reminderLoadFailed;

  /// 保存提醒失败提示。
  String get reminderSaveFailed;

  // -- WP-12b：预算、分类、首页迁移（B07）、导出备份（A14）与自动记账（A07/B10） --
  /// 月度预算翻月：上一月。
  String get budgetPrevMonth;

  /// 月度预算翻月：下一月。
  String get budgetNextMonth;

  /// 编辑预算组操作。
  String get budgetGroupEdit;

  /// 删除预算组操作。
  String get budgetGroupDelete;

  /// 删除预算组确认正文。
  String budgetGroupDeleteConfirm(String name);

  /// 预算组名称不能为空校验。
  String get budgetGroupNameRequired;

  /// 预算金额须大于 0 校验。
  String get budgetAmountMustPositive;

  /// 预算自定义周期天数非法校验。
  String get budgetCustomDaysInvalid;

  /// 加载预算详情失败提示。
  String get budgetLoadFailed;

  /// 账本名称不能为空校验。
  String get bookNameRequired;

  /// 账本月起算日非法校验。
  String get bookMonthStartInvalid;

  /// 重命名一级分类大类操作。
  String get categoryGroupRename;

  /// 分类大类名称不能为空校验。
  String get categoryGroupNameRequired;

  /// 加载分类失败提示。
  String get categoryLoadFailed;

  /// 首页快捷入口升级迁移一次性提示（B07）。
  String get homeQuickMigratedHint;

  /// 首页快捷入口数量上限说明。
  String homeQuickMaxHint(int max);

  /// 首页快捷入口已达上限提示。
  String homeQuickLimitReached(int max);

  /// 导出「本月」副标题（本地起止日期，A14）。
  String exportRangeMonthSubtitle(String start, String end);

  /// 备份恢复取消提示。
  String get backupRestoreCancelled;

  /// SAF 另存备份失败提示。
  String get backupSaveFailed;

  /// 备份/恢复写盘前存储空间不足提示。
  String get storageSpaceInsufficient;

  /// 自动记账目标账本已软删横幅（A07）。
  String get autoTargetBookDeletedBanner;

  /// 自动记账重新选择目标账本按钮（A07）。
  String get autoTargetBookReselect;

  /// 自动记账草稿丢弃确认标题（B10）。
  String get autoDraftDiscardTitle;

  /// 自动记账草稿丢弃确认正文（B10）。
  String get autoDraftDiscardBody;

  /// 自动记账草稿丢弃确认按钮（B10）。
  String get autoDraftDiscardAction;

  /// 自动记账草稿编辑并确认按钮（B10）。
  String get autoDraftEditAndConfirm;
  // ---- WP-15 B03：应用语言选择与英文审校补充 ----
  /// 设置页「语言」入口标题。
  String get settingsLanguageTitle;

  /// 语言选项：跟随系统。
  String get languageOptionSystem;

  /// 语言选项：中文。
  String get languageOptionChinese;

  /// 语言选项：英文。
  String get languageOptionEnglish;

  /// 语言选择说明（含 Android 13 原生通知语言边界）。
  String get settingsLanguageHint;

  /// 按 `configs.app_language` 取值映射选项标签（未知值按跟随系统）。
  String appLanguageLabel(String value) => switch (value) {
    'zh' => languageOptionChinese,
    'en' => languageOptionEnglish,
    _ => languageOptionSystem,
  };

  /// 图表坐标轴金额刻度（数值缩量，不是币种单位）。
  String chartAxisAmount(int yuan);

  /// 自定义周期预算周期文案（如「自定义 7 天」/「Custom · 7 days」）。
  String budgetPeriodCustomDays(String base, int days);

  /// 应收应付确认金额行（含合计）。
  String preConfirmAmountWithTotal(String amount, String total);
  // ---- 悬浮记账面板（89-3：自动/快速统一 UI 与结果码） ----
  /// 自动记账面板标题。
  String get recordPanelAutoTitle;

  /// 快速记账面板标题。
  String get recordPanelQuickTitle;

  /// 关闭面板（按钮/遮罩无障碍文案）。
  String get recordPanelClose;

  /// 面板金额输入框无障碍标签。
  String get recordPanelAmountLabel;

  /// 自动面板分类区未选占位。
  String get recordPanelAutoChooseCategory;

  /// 快速面板分类区未选占位。
  String get recordPanelQuickChooseCategory;

  /// 照片区标题。
  String get recordPanelPhotos;

  /// 添加照片无障碍文案。
  String get recordPanelPhotoAdd;

  /// 删除照片无障碍文案。
  String get recordPanelPhotoDelete;

  /// 照片数量上限提示。
  String get recordPanelPhotoLimit;

  /// 无法打开相机或相册。
  String get recordPanelPhotoUnavailable;

  /// 照片为空或无法读取。
  String get recordPanelPhotoEmpty;

  /// 照片过大。
  String get recordPanelPhotoTooLarge;

  /// 照片处理失败。
  String get recordPanelPhotoFailed;

  /// 照片处理中/在途取图提示。
  String get recordPanelPhotoBusy;

  /// 存草稿丢弃备注/照片改动确认文案。
  String get recordPanelSaveDraftConfirm;

  /// 保存中状态文案。
  String get recordPanelSaving;

  /// 命令被宿主拒绝/未完成。
  String get recordPanelActionFailed;

  /// 保存结果未知：只允许关闭，不要重试。
  String get recordPanelResultUnknown;

  /// 面板 payload 无效。
  String get recordPanelInvalidPayload;

  /// 面板协议/payload 版本不兼容。
  String get recordPanelVersionMismatch;

  /// 面板无法打开（失败态标题）。
  String get recordPanelOpenFailedTitle;

  /// 自动确认结果码 0（成功）。
  String get recordPanelAutoResultOk;

  /// 自动确认结果码 1。
  String get recordPanelAutoResultFailed;

  /// 自动确认结果码 2。
  String get recordPanelAutoResultBookCurrencyMismatch;

  /// 自动确认结果码 3。
  String get recordPanelAutoResultCurrencyUnavailable;

  /// 快速记账结果码 0（成功）。
  String get recordPanelQuickResultOk;

  /// 快速记账结果码 1。
  String get recordPanelQuickResultAmount;

  /// 快速记账结果码 2。
  String get recordPanelQuickResultBook;

  /// 快速记账结果码 3。
  String get recordPanelQuickResultRefs;

  /// 快速记账结果码 4。
  String get recordPanelQuickResultCategory;

  /// 快速记账结果码 5。
  String get recordPanelQuickResultTransfer;

  /// 快速记账结果码 6。
  String get recordPanelQuickResultStorage;

  /// 快速记账结果码 7。
  String get recordPanelQuickResultParam;

  /// 自动确认结果码 → 文案（未知码回落结果未知）。
  String recordPanelAutoResultText(int code) => switch (code) {
    0 => recordPanelAutoResultOk,
    1 => recordPanelAutoResultFailed,
    2 => recordPanelAutoResultBookCurrencyMismatch,
    3 => recordPanelAutoResultCurrencyUnavailable,
    _ => recordPanelResultUnknown,
  };

  /// 快速记账结果码 → 文案（未知码回落结果未知）。
  String recordPanelQuickResultText(int code) => switch (code) {
    0 => recordPanelQuickResultOk,
    1 => recordPanelQuickResultAmount,
    2 => recordPanelQuickResultBook,
    3 => recordPanelQuickResultRefs,
    4 => recordPanelQuickResultCategory,
    5 => recordPanelQuickResultTransfer,
    6 => recordPanelQuickResultStorage,
    7 => recordPanelQuickResultParam,
    _ => recordPanelResultUnknown,
  };

  // ---- `.rstar` v5 选域恢复、错误码与云上传确认（ADR-0112） ----
  /// 备份包照片数超限。
  String get backupErrorTooManyPhotos;

  /// 备份包条目数超限。
  String get backupErrorTooManyEntries;

  /// 单张照片超过大小上限。
  String get backupErrorPhotoTooLarge;

  /// 账本快照超过大小上限。
  String get backupErrorDbTooLarge;

  /// 清单超过大小上限。
  String get backupErrorManifestTooLarge;

  /// 压缩比异常。
  String get backupErrorCompressionRatio;

  /// 备份包展开预算溢出。
  String get backupErrorPackageOverflow;

  /// ZIP 结构非法。
  String get backupErrorInvalidZip;

  /// 加密方式不支持。
  String get backupErrorUnsupportedEncryption;

  /// 备份口令错误。
  String get backupErrorWrongPassword;

  /// 包内条目路径布局非法。
  String get backupErrorInvalidPackageLayout;

  /// 包内存在重复条目。
  String get backupErrorDuplicateEntry;

  /// 包内路径不安全。
  String get backupErrorUnsafePath;

  /// 包格式版本不受支持。
  String get backupErrorPackageVersionUnsupported;

  /// 备份清单不合法。
  String get backupErrorInvalidManifest;

  /// 包内文件或共享照片校验失败。
  String get backupErrorChecksumMismatch;

  /// 包内加密方式不一致。
  String get backupErrorEncryptionModeMismatch;

  /// 设置段超过大小上限。
  String get backupErrorSettingsTooLarge;

  /// 建包时缺少引用照片。
  String get backupErrorPhotoMissing;

  /// 账本金额汇总溢出。
  String get backupErrorLedgerSummaryOverflow;

  /// 设置内容非法。
  String get backupErrorInvalidSettings;

  /// 设置段混入账本或本机排除键。
  String get backupErrorSettingsInvalidCategory;

  /// 恢复域选择非法。
  String get backupErrorInvalidDomainSelection;

  /// 照片模式不支持该操作。
  String get backupErrorInvalidPhotosMode;

  /// 共享照片清单不合法。
  String get backupErrorInvalidPhotoManifest;

  /// 恢复票据不存在或已失效。
  String get backupErrorRestoreTicketInvalid;

  /// 恢复票据已过期。
  String get backupErrorRestoreTicketExpired;

  /// 恢复日志版本不受支持。
  String get backupErrorRestoreJournalUnsupported;

  /// 规则或订阅重载失败。
  String get backupErrorRulesReloadFailed;

  /// 设置恢复缺少可用目标库。
  String get backupErrorSettingsRestoreNoTarget;

  /// 无已存口令时明文云上传风险确认标题。
  String get cloudPlainUploadRiskTitle;

  /// 无已存口令时明文云上传风险确认正文。
  String get cloudPlainUploadRiskBody;

  /// 无已存口令时明文云上传风险确认按钮。
  String get cloudPlainUploadRiskConfirm;

  /// 无口令且未确认时自动上传跳过提示。
  String get cloudPlainUploadNeedsPassword;

  /// 未确认明文风险而拒绝上传时的提示。
  String get cloudPlainUploadAckRequired;

  /// 明文风险弹窗：先去设密码的后果说明。
  String get cloudPlainUploadGoPasswordHint;

  /// 明文风险弹窗：明文上传的一次性确认说明。
  String get cloudPlainUploadRiskConfirmHint;

  /// WebDAV 地址非法。
  String get webdavErrorInvalidEndpoint;

  /// WebDAV 仅支持 HTTPS。
  String get webdavErrorInsecureEndpoint;

  /// WebDAV 用户名/应用密码无效。
  String get webdavErrorInvalidCredentials;

  /// WebDAV 登录失败。
  String get webdavErrorAuthFailed;

  /// WebDAV 拒绝访问。
  String get webdavErrorForbidden;

  /// WebDAV 文件不存在。
  String get webdavErrorNotFound;

  /// WebDAV 服务器证书指纹未信任。
  String get webdavErrorCertUntrusted;

  /// WebDAV 服务器证书指纹已轮换。
  String get webdavErrorCertRotated;

  /// WebDAV 服务器证书已过期。
  String get webdavErrorCertExpired;

  /// WebDAV 服务器证书尚未生效。
  String get webdavErrorCertNotYetValid;

  /// WebDAV 证书指纹格式非法。
  String get webdavErrorCertInvalid;

  /// WebDAV 跨源重定向被拒绝。
  String get webdavErrorCrossOriginRedirect;

  /// WebDAV HTTPS→HTTP 降级重定向被拒绝。
  String get webdavErrorInsecureRedirect;

  /// WebDAV 重定向超过上限。
  String get webdavErrorTooManyRedirects;

  /// WebDAV 建连超时。
  String get webdavErrorConnectTimeout;

  /// WebDAV 数据流空闲超时。
  String get webdavErrorIdleTimeout;

  /// WebDAV 网络异常。
  String get webdavErrorNetwork;

  /// WebDAV TLS 握手失败。
  String get webdavErrorTlsFailed;

  /// WebDAV PROPFIND 响应超过 4 MiB。
  String get webdavErrorPropfindTooLarge;

  /// WebDAV XML 响应无法解析。
  String get webdavErrorInvalidXml;

  /// WebDAV 目标已存在。
  String get webdavErrorConflict;

  /// WebDAV 服务器限流/繁忙。
  String get webdavErrorThrottled;

  /// WebDAV Range 断点无效。
  String get webdavErrorRange;

  /// WebDAV 写入/下载校验失败。
  String get webdavErrorVerifyFailed;

  /// WebDAV HTTP 请求失败。
  String get webdavErrorHttp;

  /// WebDAV 服务器不支持所需操作。
  String get webdavErrorUnsupported;

  /// WebDAV 凭据槽暂时不可用。
  String get webdavErrorCredentialUnavailable;

  /// WebDAV 凭据无法读取。
  String get webdavErrorCredentialInvalid;

  /// WebDAV 凭据/指纹保存失败。
  String get webdavErrorCredentialSaveFailed;

  /// WebDAV 响应不符合协议。
  String get webdavErrorProtocol;

  /// 确认更新 WebDAV 自签证书指纹（UI 入口文案）。
  String get webdavCertificateConfirmUpdate;

  /// WebDAV 预设：坚果云。
  String get webdavPresetNutstore;

  /// WebDAV 预设：自定义。
  String get webdavPresetCustom;

  /// v5 选域弹窗标题。
  String get rstarSelectDomainsTitle;

  /// v5 选域说明（upsert / 不迁库）。
  String get rstarV5SelectionHint;

  /// 恢复域：账本。
  String get rstarDomainLedger;

  /// 恢复域：设置。
  String get rstarDomainSettings;

  /// 恢复域：规则与订阅。
  String get rstarDomainRules;

  /// 恢复域：照片。
  String get rstarDomainPhotos;

  /// 恢复缺图弹窗标题。
  String get rstarPhotoMissingTitle;

  /// 恢复缺图弹窗正文（数量 + 键清单）。
  String rstarPhotoMissingBody(int count, String keys);

  /// 恢复缺图：确认允许缺失继续。
  String get rstarPhotoMissingAllow;

  /// 恢复缺图：改选同时恢复照片后重试。
  String get rstarPhotoMissingSelectPhotos;

  /// 恢复缺图错误摘要（数量 + 键清单）。
  String rstarPhotoMissingSummary(int count, String keys);

  // ---- B4 备份与同步主页 / 自动策略 / 云目标 / 安全弹窗 ----
  String get backupSyncTitle;
  String get settingsBackupSubtitle;
  String get backupHelpTitle;
  String get backupOverviewOk;
  String get backupOverviewOff;
  String get backupOverviewNever;
  String backupLastSummary(String detail, String time);
  String get backupContentSummary;
  String get backupTargetsTitle;
  String get backupTargetLocal;
  String backupTargetLocalSub(int count);
  String get backupTargetAlipan;
  String get backupTargetWebdav;
  String backupCloudEntryConnected(String time);
  String get backupCloudEntryReauth;
  String get backupWebdavNotConfigured;
  String backupPhotoBrief(int synced, int pending, String mode);
  String get backupPolicyTitle;
  String backupPolicySummary(
    String interval,
    String retention,
    String password,
  );
  String backupRetentionCountShort(int count);
  String backupRetentionDaysShort(int days);
  String get backupPasswordSetShort;
  String get backupPasswordNotSetShort;
  String get backupRecentTitle;
  String get backupHistoryAll;
  String get backupFilterAll;
  String get backupFilterLocal;
  String get backupFilterAlipan;
  String get backupFilterWebdav;
  String get backupTagLocal;
  String get backupTagAlipan;
  String get backupTagWebdav;
  String get backupTagLocked;
  String get backupTagLegacyDb;
  String get backupLock;
  String get backupUnlock;
  String get backupDeleteAction;
  String get backupLockedToast;
  String get backupUnlockedToast;
  String get backupCloudEmptiedHint;
  String get backupManage;

  String get backupAutoPageTitle;
  String get backupAutoEnableTitle;
  String get backupAutoEnableHint;
  String get backupIntervalTitle;
  String backupIntervalHourLabel(int hours);
  String backupIntervalDayLabel(int days);
  String get backupQuickSyncTitle;
  String get backupQuickSyncHint;
  String get backupWifiOnlyTitle;
  String get backupWifiOnlyHint;
  String get backupWifiOnlyShort;
  String get backupAnyNetworkShort;
  String get backupDeviceNameTitle;
  String get backupDeviceNameHint;
  String get backupDeviceNameEditTitle;
  String get backupDeviceNameEditHint;
  String get backupDeviceNameSaved;
  String get backupRetentionSectionTitle;
  String get backupRetentionModeCount;
  String get backupRetentionModeDays;
  String backupRetentionCountChip(int count);
  String backupRetentionDayChip(int days);
  String backupRetentionHintCount(int count);
  String backupRetentionHintDays(int days);
  String get backupRetentionFloorHint;
  String get backupPasswordManageTitle;
  String get backupPasswordManageAction;

  String get cloudTargetsTitle;
  String get cloudAlipanSectionTitle;
  String get cloudWebdavSectionTitle;
  String get cloudPhotoSectionTitle;
  String get webdavServerUrlLabel;
  String get webdavServerUrlHint;
  String get webdavRootFolderLabel;
  String get webdavUsernameLabel;
  String get webdavAppPasswordLabel;
  String get webdavNutstoreTip;
  String get webdavCertTile;
  String get webdavCertNone;
  String webdavCertTrusted(String hostPort);
  String get webdavTestConnection;
  String get webdavSaveEnable;
  String get webdavSaved;
  String get webdavTestOk;
  String get webdavCertFirstTitle;
  String webdavCertFirstBody(
    String hostPort,
    String validity,
    String fingerprint,
  );
  String get webdavCertRotateTitle;
  String webdavCertRotateBody(String hostPort);
  String get webdavCertOldFp;
  String get webdavCertNewFp;
  String get webdavCertTrustAction;
  String get webdavCertCancelRecommended;
  String get cloudConnectedTitle;
  String get cloudKeystoreProtected;
  String cloudV5Dir(String root);
  String get cloudReauthCardTitle;
  String get cloudReauthCardBody;
  String get cloudReauthReconnect;
  String get cloudPhotoCardTitle;
  String get cloudPhotoCardHint;
  String cloudPhotoBriefSynced(int synced, int pending);
  String get cloudUploadNow;

  String get quickSyncDialogTitle;
  String quickSyncDialogBody(String target, String device, String time);
  String get quickSyncBulletRestore;
  String get quickSyncBulletKeep;
  String get quickSyncRestoreAction;
  String get quickSyncKeepLocalAction;
  String get quickSyncLaterAction;
  String get quickSyncRestoring;
  String get quickSyncRestoreFailed;
  String get quickSyncTargetAlipan;
  String get quickSyncTargetWebdav;
  String backupWifiConfirmBodyTarget(String target);
  String get backupWifiConfirmOnceHint;
  String get cloudPlainUploadGoPassword;
  String get backupPackageDetectedTitle;
  String get backupPackageDetectedBody;
  String get backupGoImportExport;
  String get ledgerBackupDetectedTitle;
  String get ledgerBackupDetectedBody;
  String get ledgerGoBackup;
  String get rstarPhotoExternalPairHint;
  String rstarRestoreSelectedCount(int count);
  String rstarDomainLedgerSub(int count);
  String get rstarDomainSettingsSub;
  String rstarDomainRulesSub(int subscriptions);
  String get rstarDomainPhotosSub;
}

enum _LedgerConversionSource {
  legacyRstarCsv,
  legacyXlsx6,
  wechat,
  alipay,
  meituan,
  jd,
  bank,
  xiaoxing,
  qianji,
  shayu,
  shouji,
  rstarV2,
  genericCsv,
  genericXlsx,
  genericZip,
  alipan,
  other,
}

_LedgerConversionSource _ledgerConversionSourceOf(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'legacy_rstar_csv':
      return _LedgerConversionSource.legacyRstarCsv;
    case 'legacy_xlsx6':
      return _LedgerConversionSource.legacyXlsx6;
    case 'wechat':
    case 'wechat_pay':
      return _LedgerConversionSource.wechat;
    case 'alipay':
      return _LedgerConversionSource.alipay;
    case 'meituan':
      return _LedgerConversionSource.meituan;
    case 'jd':
      return _LedgerConversionSource.jd;
    case 'bank':
      return _LedgerConversionSource.bank;
    case 'xiaoxing':
      return _LedgerConversionSource.xiaoxing;
    case 'qianji':
      return _LedgerConversionSource.qianji;
    case 'shayu':
      return _LedgerConversionSource.shayu;
    case 'shouji':
      return _LedgerConversionSource.shouji;
    case 'rstar_v2':
      return _LedgerConversionSource.rstarV2;
    case 'generic_csv':
    case 'csv':
      return _LedgerConversionSource.genericCsv;
    case 'generic_xlsx':
    case 'xlsx':
      return _LedgerConversionSource.genericXlsx;
    case 'generic_zip':
    case 'zip':
    case 'generic':
      return _LedgerConversionSource.genericZip;
    case 'alipan':
    case 'aliyun_drive':
      return _LedgerConversionSource.alipan;
    default:
      return _LedgerConversionSource.other;
  }
}

enum _LedgerConversionField {
  category,
  group,
  account,
  accountOpening,
  accountType,
  accountLimit,
  accountIcon,
  accountCurrency,
  date,
  time,
  amount,
  currency,
  counterparty,
  note,
  member,
  type,
  photo,
  refund,
  orderId,
  balance,
  other,
}

_LedgerConversionField _ledgerConversionFieldOf(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'category':
    case 'category_name':
      return _LedgerConversionField.category;
    case 'group':
    case 'category_group':
    case 'group_name':
      return _LedgerConversionField.group;
    case 'account':
    case 'account_name':
      return _LedgerConversionField.account;
    case 'account_opening':
    case 'account_opening_balance':
    case 'opening_balance':
      return _LedgerConversionField.accountOpening;
    case 'account_type':
      return _LedgerConversionField.accountType;
    case 'account_limit':
    case 'credit_limit':
      return _LedgerConversionField.accountLimit;
    case 'account_icon':
      return _LedgerConversionField.accountIcon;
    case 'account_currency':
      return _LedgerConversionField.accountCurrency;
    case 'date':
      return _LedgerConversionField.date;
    case 'time':
      return _LedgerConversionField.time;
    case 'amount':
      return _LedgerConversionField.amount;
    case 'currency':
      return _LedgerConversionField.currency;
    case 'counterparty':
    case 'target_account':
      return _LedgerConversionField.counterparty;
    case 'note':
    case 'memo':
    case 'remark':
      return _LedgerConversionField.note;
    case 'member':
    case 'member_name':
      return _LedgerConversionField.member;
    case 'type':
    case 'direction':
      return _LedgerConversionField.type;
    case 'photo':
    case 'photos':
    case 'image':
    case 'images':
      return _LedgerConversionField.photo;
    case 'refund':
    case 'refund_status':
      return _LedgerConversionField.refund;
    case 'order_id':
    case 'order_no':
      return _LedgerConversionField.orderId;
    case 'balance':
      return _LedgerConversionField.balance;
    default:
      return _LedgerConversionField.other;
  }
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
  String get quickSearch => '搜索';
  @override
  String get quickCalendar => '日历';
  @override
  String get quickBudget => '预算';
  @override
  String get quickCycle => '周期';
  @override
  String get quickReimburse => '报销';
  @override
  String get quickReceivable => '应收';
  @override
  String get quickLinks => '关联';
  @override
  String get quickBackup => '备份';
  @override
  String get quickImportExport => '导入导出';
  @override
  String get quickCloud => '云盘';
  @override
  String get quickRecycle => '回收站';
  @override
  String get quickAutoBookkeeping => '自动记账';
  @override
  String get quickHomeSettings => '首页设置';
  @override
  String get quickCreateSettings => '记账设置';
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
  String get preReceiveTab => '应收';
  @override
  String get prePayTab => '应付';
  @override
  String get prePendingTotal => '待确认合计';
  @override
  String get preEmptyReceive => '暂无待收款项';
  @override
  String get preEmptyPay => '暂无待付款项';
  @override
  String get preConfirmTitle => '确认应收应付';
  @override
  String get preConfirmAmount => '确认金额';
  @override
  String get preConfirmOk => '确认入账';
  @override
  String get msgPreAmountInvalid => '确认金额需大于 0 且不超过待确认金额';
  @override
  String get msgPreConfirmFailed => '确认失败';
  @override
  String get batchConfirm => '批量确认';
  @override
  String selectedCount(int count) => '已选 $count 笔';
  @override
  String selectedCountOf(int selected, int total) => '已选 $selected/$total';
  @override
  String get msgPreBatchConfirmHint => '将对选中的待确认账单按全额确认，确定继续吗？';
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
  String get homeSettingsHint => '只调整首页展示顺序与开关，不改动任何账单数据。';
  @override
  String get homeDisplaySection => '展示';
  @override
  String get homeShowBudget => '显示预算卡';
  @override
  String get homeRecentDays => '最近记录天数';
  @override
  String get homeRecentLimit => '最近记录最大条数';
  @override
  String get homeRecentLimitHint => '与天数同时生效，默认 6 条';
  @override
  String get homeCardOrder => '卡片顺序';
  @override
  String get homeQuickEntries => '快捷入口';
  @override
  String get homeQuickEmpty => '快捷入口已全部隐藏';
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
  String get duplicateEntry => '复制';
  @override
  String get duplicateReady => '已复制，修改后保存即可';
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
  String get confirm => '确认';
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
  String get dateLabel => '日期';
  @override
  String get timeLabel => '时间';
  @override
  String get dateTimePickerTitle => '选择日期时间';
  @override
  String get dateTimeYearUnit => '年';
  @override
  String get dateTimeMonthUnit => '月';
  @override
  String get dateTimeDayUnit => '日';
  @override
  String get dateTimeHourUnit => '时';
  @override
  String get dateTimeMinuteUnit => '分';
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
  String get deleteRefundChildBlocked => '退款记录请在退款管理中撤销';
  @override
  String get deleteRefundedParentBlocked => '这笔支出有退款，请先撤销退款再删除';
  @override
  String get msgShareFailed => '分享失败';
  @override
  String get errNetwork => '网络异常，请检查网络后重试';
  @override
  String get errPermission => '权限不足，无法完成此操作';
  @override
  String get errStorage => '存储异常，请重试';
  @override
  String get errGeneric => '操作失败，请重试';
  @override
  String get networkDisabledGeneric => '联网总开关已关闭。如需联网，请到「设置 → 联网控制」开启。';
  @override
  String get alipanErrorNetworkDisabled =>
      '联网总开关已关闭，暂不能连接阿里云盘。可在「设置 → 联网控制」开启。';

  // ---- 联网控制页与功能状态（76b） ----
  @override
  String get networkControlTitle => '联网控制';
  @override
  String get networkControlEntrySubtitle => '统一管理联网功能';
  @override
  String get networkMasterTitle => '联网总开关';
  @override
  String get networkMasterSubtitleOn =>
      '应用会按各功能设置访问网络。本地记账、本地备份、本地恢复与导入导出不受影响。';
  @override
  String get networkMasterSubtitleOff => '之后不再发起新的网络请求。';
  @override
  String get networkMasterNote => '已经发出的请求或已打开的授权网页可能继续到结束。';
  @override
  String get networkFeaturesSection => '各功能联网状态';
  @override
  String get networkFeatureFxSubtitle => '汇率自动更新';
  @override
  String get networkFeatureHolidaySubtitle => '节假日在线数据';
  @override
  String get networkFeatureUpdateSubtitle => '检查更新与 Release 链接';
  @override
  String get networkFeatureCloudSubtitle => '阿里云盘、云备份、云恢复与照片同步';
  @override
  String get networkFeatureSubscriptionSubtitle => '规则订阅更新与链接导入';
  @override
  String get networkDisabledGo => '去联网控制';
  @override
  String get holidayNetworkDisabledReason => '联网总开关已关闭，暂不能开启节假日联网。';

  // ---- 官方规则来源说明（77-A） ----
  @override
  String get rulesOfficialScopeNote =>
      '官方 v2 规则覆盖 4 个应用 / 15 个场景 / 41 条规则，下载路径为 /rules-feed/v2/；联网总开关关闭时不会发起规则请求。';
  @override
  String get rulesNetworkPaused => '联网总开关已关闭，规则检查已暂停，不会发起请求或推进重试。';

  // ---- 官方规则订阅卡、同意说明与自动更新（77-A） ----
  @override
  String get rulesOfficialCardTitle => '官方规则订阅';
  @override
  String get rulesOfficialPackName => 'Rstar 官方规则';
  @override
  String get rulesOfficialNotInstalled => '未安装官方规则，需联网同意下载官方规则后才能自动记账。';
  @override
  String get rulesOfficialFirstImportPending => '官方规则下载尚未完成，联网后将按计划自动重试。';
  @override
  String rulesOfficialInstalledVersion(String version) => '已安装版本 $version';
  @override
  String get rulesOfficialCheckUpdate => '检查更新';
  @override
  String get rulesOfficialRetry => '重试';
  @override
  String get rulesOfficialSubAutoUpdate => '自动更新这个订阅';
  @override
  String get rulesOfficialUpdating => '正在检查更新…';
  @override
  String rulesOfficialUpdatedTo(String version) => '已更新到版本 $version';
  @override
  String rulesOfficialImportedVersion(String version) => '已导入版本 $version';
  @override
  String get rulesOfficialMirrorStaleNotice => '镜像尚未同步到当前版本';
  @override
  String get rulesOfficialHistoryTitle => '更新记录';
  @override
  String get rulesOfficialHistoryEmpty => '暂无更新记录';
  @override
  String get rulesOfficialDetailsToggle => '查看来源与隐私细节';
  @override
  String get rulesOfficialDetailsHide => '收起来源与隐私细节';
  @override
  String get rulesOfficialSourceDetailsTitle => '来源与隐私细节';
  @override
  String get rulesOfficialMirrorListTitle => '按顺序尝试以下 4 个下载服务（不隐藏镜像）：';
  @override
  String get rulesOfficialCacheNote =>
      '镜像可能缓存约 12 小时，不承诺即时更新；自动检查约每 24 小时一次（前台启动/恢复触发，也可手动检查），失败保留本地 last-good 并自动重试。';
  @override
  String get rulesOfficialRequestNote =>
      '规则抓取只发送 GET 请求；应用显式设置的请求头只有固定 User-Agent 与 Accept。';
  @override
  String get rulesOfficialRequestNoIds =>
      '不带 App 版本、设备/安装 ID、账户、Cookie、Authorization、Referer 或条件请求头；第三方服务能看到你的 IP 地址、请求时间与这个固定标识。';
  @override
  String get rulesOfficialStorageNote =>
      '规则包与更新状态保存在 App 私有目录，不读取账单、账户或截图，也不会发送这些内容。';
  @override
  String get rulesOfficialDiagnosticsTitle => '详情/诊断信息';
  @override
  String rulesOfficialDiagnosticsErrorCode(String code) => '错误码：$code';
  @override
  String rulesOfficialDiagnosticsSourceHost(String host) => '采纳来源：$host';
  @override
  String rulesOfficialDiagnosticsVisitedHosts(String hosts) => '访问过的镜像：$hosts';
  @override
  String rulesOfficialLastSuccess(String time) => '最近成功：$time';
  @override
  String get rulesOfficialStaleSourceWarning =>
      '当前官方规则标识被其他来源占用；请删除旧订阅后重新添加官方规则。';
  @override
  String get rulesOfficialArchivesTitle => '历史版本';
  @override
  String rulesOfficialArchiveVersion(String version) => '版本 $version';
  @override
  String rulesOfficialArchiveSummary(int appCount, int ruleCount) =>
      '$appCount 个应用 · $ruleCount 条规则';
  @override
  String get rulesOfficialArchiveCurrent => '当前版本';
  @override
  String get rulesOfficialRestoreAction => '恢复此版本';
  @override
  String get rulesOfficialRestoreTitle => '恢复官方规则旧版';
  @override
  String rulesOfficialRestoreConfirm(String current, String target) =>
      '将把官方规则从版本 $current 恢复到版本 $target；已下载规则、订阅开关、覆盖和版本选择会保留。恢复后官方订阅自动更新会默认暂停；重新开启后，下次检查会把旧版换回远端最新版。';
  @override
  String rulesOfficialRestoreDone(String version) => '已恢复到版本 $version';
  @override
  String get rulesOfficialRestoredSuspendNote => '恢复旧版后已暂停官方订阅自动更新；可在上方开关重新开启。';
  @override
  String rulesHistoryImported(String version) => '已导入版本 $version';
  @override
  String get rulesHistoryImportedNoVersion => '已导入官方规则';
  @override
  String rulesHistoryUpdated(String version) => '已更新到版本 $version';
  @override
  String get rulesHistoryUpdatedNoVersion => '已更新官方规则';
  @override
  String rulesHistoryRestored(String version) => '已恢复版本 $version';
  @override
  String get rulesHistoryRestoredNoVersion => '已恢复官方规则';
  @override
  String rulesHistoryFailed(String reason) => '未更新：$reason';
  @override
  String get rulesStateCorruptNotice => '规则更新状态文件已损坏，已回落默认设置。';
  @override
  String get rulesErrorMirrorInconsistent => '官方规则来源不一致，已保留当前规则，可稍后重试';
  @override
  String get rulesErrorNetwork => '网络不可用，已保留当前规则，可稍后重试';
  @override
  String get rulesErrorIdSourceConflict => '已有同名的非官方订阅，未覆盖；请删除旧订阅后重新添加官方规则';
  @override
  String get rulesErrorUnsupportedPack => '当前 App 版本暂不支持这个官方规则包';
  @override
  String get rulesErrorInvalidPack => '官方规则包格式无效，已保留当前规则';
  @override
  String get rulesErrorStorage => '保存规则更新状态失败，请稍后重试';
  @override
  String get rulesErrorGeneric => '检查未完成，已保留当前规则，可稍后重试';

  // ---- 联网总开关关闭：汇率更新与外链（76c） ----
  @override
  String get fxErrorNetworkDisabled => '联网总开关已关闭，暂不能更新汇率。可在「设置 → 联网控制」开启。';
  @override
  String get fxNetworkDisabledBanner => '联网总开关已关闭，汇率暂不会自动更新。';
  @override
  String get fxMasterDisabled => '联网总开关已关闭';
  @override
  String get externalLinkNetworkDisabled => '联网总开关已关闭，未打开链接。可在「设置 → 联网控制」开启。';

  // ---- 联网总开关关闭：云盘/备份/恢复（76d） ----
  @override
  String get cloudNetworkDisabledBanner =>
      '联网总开关已关闭，云备份与照片同步暂不可用；本地备份、本地恢复与导入导出仍可用。';
  @override
  String get restoreKeptNetworkOffNotice =>
      '已恢复备份；为保护隐私，联网总开关保持关闭。如需开启请到「设置 → 联网控制」。';
  @override
  String get restoreNetworkSaveFailedNotice =>
      '已恢复备份，但未能保存联网关闭设置；本次会继续保持关闭。重启后若联网恢复，请到「设置 → 联网控制」再次关闭。';
  @override
  String get restoreAdoptedNetworkSettingNotice =>
      '未能读取本机设置，已采用备份中的联网开关状态。可在「设置 → 联网控制」调整。';
  @override
  String get restoreNetworkReadFailedNotice =>
      '未能确认联网设置，已保持关闭；可在「设置 → 联网控制」调整。';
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
  String get properties => '属性';
  @override
  String get moveUp => '上移';
  @override
  String get moveDown => '下移';
  @override
  String get stepDown => '减少';
  @override
  String get stepUp => '增加';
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
  String get addCurrency => '新增币种';
  @override
  String get currencyCode => '代码';
  @override
  String get currencyDeleteHint => '删除后不可恢复；仍被账本、账户或明细使用时会被拒绝。';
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
  @override
  String get cycleCustomDays => '间隔天数';
  @override
  String get cycleWorkday => '工作日';
  @override
  String get workdayNone => '不限制';
  @override
  String get workdayWeekday => '周一至周五';
  @override
  String get workdayLegal => '法定工作日';
  @override
  String get workdayUnavailable => '法定节假日数据不可用，请联网后重试';
  @override
  String get cycleEndMode => '结束条件';
  @override
  String get endNever => '永不结束';
  @override
  String get cycleEndsOn => '到指定日期';
  @override
  String get endCount => '按执行次数';
  @override
  String get cycleEndDate => '结束日期';
  @override
  String get cycleExecuteCount => '执行次数';
  @override
  String get cycleScheduleResetHint => '修改周期/首次执行/结束条件会重置未来进度';
  @override
  String get cycleWorkdaySkipped => '法定节假日数据不可用，已跳过工作日周期';
  @override
  String get cycleError => '执行失败';
  @override
  String get newInstallment => '新建分期';
  @override
  String get installmentTotal => '分期总额';
  @override
  String get installmentPeriods => '分期期数';
  @override
  String get batchMerge => '合并';
  @override
  String get batchCopy => '复制';
  @override
  String get batchSplit => '拆分';
  @override
  String get batchChangeDate => '改日期';
  @override
  String get batchChangeCategory => '改分类';
  @override
  String get batchChangeAccount => '改账户';
  @override
  String get batchSimpleKindsOnly => '转账/借贷请逐笔修改';
  @override
  String get batchSameTypeRequired => '请选择同一类型的明细（支出或收入）';
  @override
  String get noCategoriesYet => '当前账本还没有分类';
  @override
  String get goCreateCategories => '创建分类';
  @override
  String get copyCategories => '复制分类';
  @override
  String get pickSourceBook => '选择来源账本';
  @override
  String get noOtherBooks => '没有其他账本可复制';
  @override
  String copyCategoriesDone(int groups, int categories) =>
      '已复制 $groups 个分类组、$categories 个分类';
  @override
  String copyCategoriesSkipped(int skipped) => '已跳过 $skipped 项重名或空白分类';
  @override
  String copyCategoriesFailed(String bookName) =>
      '复制分类未完成，已写入的部分会保留；可重试，若持续失败请查看诊断日志（目标账本：$bookName）';
  @override
  String get copyToBook => '复制到其他账本';
  @override
  String get moveToBook => '迁移到其他账本';
  @override
  String moveToBookHint(String name) =>
      '迁移会把这些明细从当前账本移到「$name」，原账本不再保留。目标账本缺少的账户、分类会自动创建；组合账户整组一起处理；拆分、合并、退款、预记和系统记录不能转移；带借贷对方的明细不能转移，无对方的借贷在目标账本有成员时需先选择对方。';
  @override
  String copyToBookHint(String name) =>
      '复制会把这些明细复制到「$name」，原账本保持不变。目标账本缺少的账户、分类会自动创建；组合账户整组一起处理；拆分、合并、退款、预记和系统记录不能转移；带借贷对方的明细不能转移，无对方的借贷在目标账本有成员时需先选择对方。';
  @override
  String get noOtherBook => '没有其他账本可接收';
  @override
  String get booksLoadFailed => '账本列表加载失败，请重试';
  @override
  String get transferRmbOnly => '仅支持人民币账本之间的转移';
  @override
  String get transferTargetNonRmb => '目标账本不是人民币账本，不能转入';
  @override
  String transferCountSummary(int count) => '将包含 $count 笔明细。';
  @override
  String transferComboCountSummary(int total, int groups, int members) =>
      '将包含 $total 笔明细（其中组合 $groups 组，共 $members 笔）。';
  @override
  String get transferFailed => '转移失败，请重试';
  @override
  String get transferNoSelection => '请先选择要转移的明细';
  @override
  String get transferTargetRequired => '请选择目标账本';
  @override
  String get transferTargetMissing => '目标账本不存在或已删除';
  @override
  String get transferSameBook => '源账本与目标账本相同';
  @override
  String get transferCurrencyMismatch => '两个账本的币种不一致';
  @override
  String get transferNonRmb => '仅支持人民币账本之间的转移';
  @override
  String get transferSourceMissing => '源明细不存在或已删除';
  @override
  String get transferSourceAssetMissing => '源账户或分类缺失';
  @override
  String get transferSourceInvalid => '源数据无效，无法转移';
  @override
  String get transferMixedBooks => '选中的明细来自多个账本';
  @override
  String get transferDeleted => '选中的明细已删除';
  @override
  String get transferDuplicate => '目标账本存在同名项，无法转移';
  @override
  String get transferComboRefund => '组合账户含退款，整组不能转移';
  @override
  String get transferRefund => '含退款的明细不能转移';
  @override
  String get transferSplitMerge => '拆分或合并相关的明细不能转移';
  @override
  String get transferMember => '带借贷对方的明细不能转移';
  @override
  String get transferPre => '预记明细不能转移';
  @override
  String get transferSystem => '系统记录不能转移';
  @override
  String get transferPhotoMissing => '照片文件缺失或不可用';
  @override
  String get transferPhotoInvalid => '照片路径无效，无法转移';
  @override
  String get transferPhotoFailed => '照片复制失败，请重试';
  @override
  String splitPartAmount(int index) => '第 $index 片金额';
  @override
  String get batchMergeHint => '仅支持同账户、同币种、同类型的支出/收入，合计金额不变';
  @override
  String get linkDeleteHint => '删除关联后，组内明细会保留并变为未关联';
  @override
  String get removeFromLink => '从关联移出';
  @override
  String get accountExtra => '账户扩展信息';
  @override
  String get accountCardNum => '卡号';
  @override
  String get sharedLimitGroup => '共享额度组';
  @override
  String get sharedLimitHint => '同一额度组的多张卡共用一个总额度';
  @override
  String get sharedLimits => '共享额度';
  @override
  String sharedLimitCount(int count) => '$count 个账户共用';
  @override
  String get maxLimit => '最大额度';
  @override
  String get accountSort => '排序';
  @override
  String get accountReorderHandle => '拖动排序';
  @override
  String get accountReorderDisabled => '显示全部账户后才能拖动排序';
  @override
  String get accountExpireDate => '卡有效期';
  @override
  String get accountExpireDateHint => '用于卡片到期提醒';
  @override
  String get billingDayModeThis => '账单日当天归本期';
  @override
  String get billingDayModeNext => '账单日当天归下期';
  @override
  String get annualFeeTypeAmount => '累计金额免';
  @override
  String get annualFeeTypeMonths => '交易月数免';
  @override
  String get annualFeeProgress => '达标进度';
  @override
  String get undoReconcile => '撤销对账';
  @override
  String get undoReconcileDone => '已撤销最近一次对账';
  @override
  String creditBillToday(String name) => '$name · 今天是账单日';
  @override
  String creditRepayToday(String name) => '$name · 今天还款';
  @override
  String creditRepaySoon(String name, int days) => '$name · $days 天后还款';
  @override
  String get sharePhoto => '分享照片';
  @override
  String get cropPhoto => '裁剪';
  @override
  String reminderRepayText(String name) => '$name 今天还款';
  @override
  String reminderExpiryText(String name) => '$name 即将到期';
  @override
  String get remindRepay => '信用卡还款日提醒';
  @override
  String get remindExpiry => '卡有效期提醒';
  @override
  String get exportXlsxTitle => '导出标准 XLSX';
  @override
  String get exportXlsxHint => '18 列标准表，可重新导入';
  @override
  String get helpTitle => '帮助';
  @override
  String get helpIntro => 'R星记账把数据保存在本机 SQLite，离线也能完整记账。';
  @override
  String get helpDataTitle => '数据保存在哪里';
  @override
  String get helpDataBody => '所有账本、明细和照片都在应用私有目录；卸载应用会一并删除，卸载前请先备份。';
  @override
  String get helpBackupTitle => '备份与恢复';
  @override
  String get helpBackupBody =>
      '在「备份」页生成 .rstar 包：有口令为 v3 加密包，无口令（需确认）为 v4 明文包；v3/v4 会同时备份并恢复规则覆盖与订阅，旧版备份恢复时保留本机规则，高级 auto_rules.ini 与系统备份不包含规则。自动备份需要先设置备份口令（否则跳过）。恢复会整体替换账本、照片与规则（.db 快照只替换账本），并先创建安全副本。';
  @override
  String get helpImportTitle => '导入与导出';
  @override
  String get helpImportBody =>
      'CSV 与 XLSX 均使用 18 列标准单表（XLSX 工作表名「账单」），可无损导出并重新导入。微信、支付宝及旧版 14 列/六表文件请先使用转换工具转换为标准 18 列格式后再导入。';
  @override
  String get createDefaultsTitle => '记账默认项';
  @override
  String get createResetAmount => '「再记一笔」时清空金额';
  @override
  String get commonRemarks => '常用备注';
  @override
  String get commonRemarksHint => '这些备注会与最近备注一起出现在备注弹层中。';
  @override
  String get addRemark => '添加备注';
  @override
  String get defaultKind => '默认账单类型';
  @override
  String get defaultAccount => '默认账户';
  @override
  String get autoFirstAccount => '自动选择第一个账户';
  @override
  String get deleteGeneratedDetails => '连同已生成账单删除';
  @override
  String get executeNow => '提前执行';
  @override
  String get retryCycle => '重试';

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
  String get saveDraft => '存草稿';
  @override
  String get keypadBackspace => '退格';
  @override
  String get keypadCollapse => '收起';
  @override
  String get keyAgain => '再记';
  @override
  String get payAccount => '付款账户';
  @override
  String get receiveAccount => '收款账户';
  @override
  String get unselected => '未选择';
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
  String get billingDay => '账单日';
  @override
  String get repayDayTypeLabel => '还款日方式';
  @override
  String get repayFixedDay => '固定日';
  @override
  String get repayDelayed => '账单日后延';
  @override
  String get hideWhenZero => '余额为零时隐藏';
  @override
  String get showZeroBalanceAccounts => '显示零余额账户';
  @override
  String get hideZeroBalanceAccounts => '隐藏零余额账户';
  @override
  String get accountActions => '账户操作';
  @override
  String get accountChecked => '已核对';
  @override
  String get accountReconcile => '对账';
  @override
  String get accountMarkChecked => '标记已核对';
  @override
  String get accountMarkUnchecked => '取消核对标记';
  @override
  String get reconcileActualBalance => '实际余额';
  @override
  String get reconcileDone => '已对账';
  @override
  String get reconcileDiff => '差额';
  @override
  String get annualFee => '年费';
  @override
  String get annualFeeTypeFixed => '固定年费';
  @override
  String get annualFeeTypeCount => '刷次数免年费';
  @override
  String get annualFeeAmount => '年费金额';
  @override
  String get annualFeeCount => '免年费次数';
  @override
  String get annualFeeDelete => '删除年费规则';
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
  String get detailAddress => '地址';
  @override
  String get memberPickerTitle => '选择借贷对方';
  @override
  String get manageMembers => '成员管理';
  @override
  String get addMember => '新建成员';
  @override
  String get editMember => '编辑成员';
  @override
  String get membersPageHint => '成员仅用于借贷对方';
  @override
  String get memberPickerEmpty => '暂无可用成员';
  @override
  String get memberDeletedFallback => '已删除成员';
  @override
  String memberDeletedLabel(String name) {
    final trimmed = name.trim();
    return trimmed.isEmpty ? memberDeletedFallback : '$trimmed（已删除）';
  }

  @override
  String get defaultMember => '默认成员';
  @override
  String get changeAvatar => '更换头像';
  @override
  String get removeAvatar => '移除头像';
  @override
  String get splitEvenly => '平均分摊';
  @override
  String get comboAccountTitle => '组合账户';
  @override
  String get comboDeleteHint => '整组记账及其各分账户明细将一起删除，确定继续吗？';
  @override
  String get msgComboAtLeastTwo => '组合账户至少选择两个账户';
  @override
  String get msgComboSumMismatch => '各账户金额合计需等于账单金额';
  @override
  String get saveAsTemplate => '存为模板';
  @override
  String get templateName => '模板名称';
  @override
  String get msgTemplateSaved => '模板已保存';
  @override
  String get msgTemplateNameRequired => '请输入模板名称';
  @override
  String get msgNoTemplates => '暂无模板';
  @override
  String get legacyForeignTemplateHint => '旧外币模板，需重新保存';
  @override
  String get legacyForeignTemplateApplied => '旧外币模板的金额不再沿用，请按当前账本金额重新填写';
  @override
  String get membersEmpty => '暂无成员；新建后可在借贷时选择为对方';
  @override
  String get refundTitle => '退款';
  @override
  String get addRefund => '新增退款';
  @override
  String get refundedTotal => '已退款';
  @override
  String get refundable => '可退';
  @override
  String get refundAmount => '退款金额';
  @override
  String get refundExceeds => '退款金额超过可退金额';
  @override
  String get refundDifference => '退款差额';
  @override
  String get refundDifferenceHint => '换货补差等，可留空';
  @override
  String get refundDifferenceInvalid => '退款差额格式不正确';
  @override
  String get refundAccount => '退款账户';
  @override
  String get myBooks => '账本';
  @override
  String get msgSelectCounterpartyMember => '请选择借贷对方';
  @override
  String get counterpartyRequired => '借贷必须选择对方成员';
  @override
  String get counterpartyDeleted => '所选对方成员已删除';
  @override
  String get counterpartyInvalid => '所选对方成员无效';
  @override
  String get counterpartyNotAllowed => '只有借贷可以设置对方成员';
  @override
  String get counterpartyPresent => '请先清除借贷对方再切换类型';
  @override
  String get comboLoanNotAllowed => '组合账户不支持借贷';
  @override
  String get transferCounterpartyRequired => '目标账本有成员时，借贷需先选择对方';
  @override
  String get migrationErrPending => '数据待确认升级，请先完成升级';
  @override
  String get migrationErrConfirmationRequired => '需要先确认升级，请重新预览';
  @override
  String get migrationErrPreviewChanged => '数据已发生变化，请重新预览后再确认';
  @override
  String get migrationErrNotPending => '当前没有待确认的升级';
  @override
  String get migrationErrFutureVersion => '数据来自更高版本的 App，无法打开';
  @override
  String get migrationErrInvalidTarget => '无法执行该升级操作';
  @override
  String get migrationErrGeneric => '数据升级失败，请重试';
  @override
  String get startupRescueBlocked => '检测到未完成的恢复或损坏的数据文件，已停止打开以保护现场';
  @override
  String get startupOpenFailed => '打开数据库失败，请重试';
  @override
  String get csvLegacyRemovedColumns => '旧版 CSV 的角色/标签/商家列包含数据，当前版本不再支持';
  @override
  String get csvV3Unsupported => '当前版本不支持 CSV v3，请用当前版本重新导出后再导入';
  @override
  String get csvErrGeneric => 'CSV 文件不受支持';
  @override
  String get importErrPreflightStale => '文件已变化，请重新预检后再确认';
  @override
  String get importErrSkipSelectionInvalid => '跳过行选择无效，请重新预检后确认';
  @override
  String get importErrSkipGroupIncomplete => '退款组或组合组需要整组跳过，请重新选择';
  @override
  String get importErrSkipLineNotInvalid => '所选行不能跳过，请只选择有问题的行';
  @override
  String get importErrTooManyInvalidRows => '待跳过的行超过 200 行，请修正文件或拆分后再试';
  @override
  String get importErrNoValidRows => '没有可以导入的有效行，请检查文件内容';
  @override
  String get importErrMissingItemUnresolved =>
      '还有缺失项未确认映射或新建，请补全缺项选择，或改用确认建项导入';
  @override
  String get importErrMissingItemChoiceInvalid => '缺项选择无效，请重新选择现有项或检查新建信息';
  @override
  String get importErrMissingItemAmbiguous => '有多个同名项，请明确选择一个现有项';
  @override
  String get importErrCreateNameDuplicate => '新建名称与现有项重名或所属分类不一致，请改用其他名称';
  @override
  String get importErrMissingItemConflict => '同名小类新建冲突，请给其中一个改用不同名称或映射到现有小类';
  @override
  String get importErrCategoryParentUnresolved => '小类所属大类未确定，请先选择或新建对应大类';
  @override
  String get importErrTooManyMissingItems => '待处理的缺项超过 200 个，请先补齐或拆分文件后再试';
  @override
  String get exportErrGeneric => '导出被阻止，请检查数据后重试';
  @override
  String get exportErrRefDeleted => '有账户、分类或成员已被删除或不存在，请先恢复或修正流水后再导出';
  @override
  String get exportErrCurrencyUnusable =>
      '有币种已停用或设置不支持导出，请启用币种或改用 0 或 2 位小数的币种';
  @override
  String get exportErrCurrencySnapshotMissing =>
      '外币金额或汇率快照缺失或不正确，请修正该行币种或补齐原币金额与汇率';
  @override
  String get exportErrGroupMissing => '部分支出或收入缺少分类大类，请先补全分类';
  @override
  String get exportErrLoanRoleUnresolved => '无法确定借贷方向，请先设置借贷方向或修正分类';
  @override
  String get exportErrRefundInconsistent => '退款数据不一致，请先修复退款记录';
  @override
  String get exportErrRefundComboOverlap => '该行既属于组合支付又涉及退款，请先移除组合归属或处理退款后再导出';
  @override
  String get exportErrPhotoPackageV2Required =>
      '当前内容需新版格式，暂不能带图片导出，请改用 CSV/XLSX 或整库备份';
  @override
  String get exportWarningTransferCategoryIgnored => '转账行的分类已忽略';
  @override
  String get exportWarningCategoryMissing => '部分行未填小类，仍可继续导出';
  @override
  String get exportWarningImportKeyPlaintextOmitted => '旧版去重键未导出，避免泄露订单号';
  @override
  String get exportWarningRefundGroupOutOfScope => '部分退款组因父单不在所选时间范围而未导出';
  @override
  String get exportWarningLoanRoleCustom => '自定义借贷分类会按新版格式保存借贷方向';
  @override
  String get v2ReasonRefund => '含退款数据，文件将使用新版格式';
  @override
  String get v2ReasonRefundDiff => '含退款差额，文件将使用新版格式';
  @override
  String get v2ReasonTargetAmount => '含转账或借贷双方金额，文件将使用新版格式';
  @override
  String get v2ReasonCombo => '含组合支付，文件将使用新版格式';
  @override
  String get v2ReasonDueDate => '含还款到期日，文件将使用新版格式';
  @override
  String get v2ReasonFeeIncluded => '含手续费计入金额，文件将使用新版格式';
  @override
  String get v2ReasonImportKey => '含新版去重键，文件将使用新版格式';
  @override
  String get v2ReasonIsReimburse => '含报销标记差异，文件将使用新版格式';
  @override
  String get importSkippedMemberSplit => '已跳过旧成员分摊记录';
  @override
  String get importDroppedTagsShops => '已丢弃旧标签/商家数据';
  @override
  String get memberErrGeneric => '成员操作失败';
  @override
  String get migrationDialogTitle => '数据升级确认';
  @override
  String get migrationDialogDeletedTitle => '将被删除的记录';
  @override
  String get migrationDialogCleanupTitle => '将被清理的数据';
  @override
  String get migrationDialogComboSplitTitle => '将拆分的组合记账';
  @override
  String get migrationDialogLoading => '正在生成升级预览…';
  @override
  String get migrationDialogLoadFailed => '无法加载升级预览';
  @override
  String get migrationDialogConfirmFailed => '确认升级失败';
  @override
  String get migrationDialogConfirm => '确认升级';
  @override
  String get migrationDialogExit => '暂不升级，退出';
  @override
  String get migrationV12Title => '数据升级确认';
  @override
  String get migrationV12Intro =>
      '本次升级不可逆，升级后旧版 App 无法打开。本次升级不会删除任何账单明细，只会清理旧功能的关联与设置，现有账单保持不变。';
  @override
  String migrationV12IntroWithDelete(int count) =>
      '本次升级不可逆，升级后旧版 App 无法打开。本次升级将删除 $count 笔账单明细，删除后不可恢复；其余仅清理旧功能关联，不删除账单。';
  @override
  String get migrationV12NoDeleteHeadline => '不会删除任何账单明细';
  @override
  String migrationV12DeletedTitle(int count) => '将删除 $count 笔账单明细';
  @override
  String get migrationV12DeletedHint =>
      '若需保留请先截图/导出；删除后不可恢复（旧成员分摊记录不再支持，照片文件不删除）。';
  @override
  String get migrationV12CleanupNoDeleteTitle => '会被清理的旧功能关联';
  @override
  String get migrationV12CleanupNoDeleteNote => '以下仅清理旧功能关联与设置，不会删除任何账单明细。';
  @override
  String get migrationV12CleanupKeepTitle => '其余关联清理（不删除账单）';
  @override
  String get migrationV12CleanupKeepNote => '这些关联清理不删除账单。';
  @override
  String get migrationV12ShareSummaryMembers => '成员分摊';
  @override
  String get migrationV12ReasonLegacySplit => '旧成员分摊记录';
  @override
  String get migrationV12ReasonCorruptShare => '损坏的成员分摊记录';
  @override
  String get migrationV12ReasonComboCascade => '组合同组连带删除';
  @override
  String get migrationV12ReasonRefundCascade => '退款子单连带删除';
  @override
  String get migrationV12TagShopTitle => '标签与商家';
  @override
  String get migrationV12TagShopBody =>
      '标签、商家及其分组和明细关联将被清理（关联清理，账单保留）；用户自建空分组也计入。';
  @override
  String get migrationV12BudgetTitle => '旧预算隐藏范围';
  @override
  String get migrationV12BudgetBody =>
      '预算项的旧版成员/标签/商家隐藏范围将被清理（项设置清理，账单保留），只保留分类/账户维度。';
  @override
  String get migrationV12CleanupMemberSplit => '成员分摊关联（关联清理，账单保留）';
  @override
  String get migrationV12CleanupLoanCounterparty => '借贷对方（关联清理，账单保留）';
  @override
  String get migrationV12CleanupComboSplit => '组合记账组已拆分（账单保留）';
  @override
  String get migrationV12CleanupSavedFilters => '保存的筛选';
  @override
  String get migrationV12CleanupTemplates => '模板';
  @override
  String get migrationV12CleanupAutoMaps => '自动映射';
  @override
  String migrationV12CleanupCount(String kind, int count, String showName) {
    final unit = _migrationV12CleanupUnit(kind);
    return showName.isEmpty ? '共 $count $unit' : '共 $count $unit · $showName';
  }

  String _migrationV12CleanupUnit(String kind) {
    switch (kind) {
      case 'member_split_links_cleaned':
      case 'loan_counterparties_cleared':
      case 'detail_tag_links_removed':
      case 'detail_shop_fields_cleared':
        return '条关联';
      default:
        return '项设置';
    }
  }

  @override
  String get migrationV12Confirm => '我已了解，继续升级';
  @override
  String get migrationV12Exit => '暂不升级，退出';
  @override
  String get migrationV12Retry => '重试';
  @override
  String get migrationV12Failed => '升级失败，请重试';
  @override
  String migrationDeletedReasonText(String code) {
    switch (code) {
      case 'legacy_split':
        return migrationV12ReasonLegacySplit;
      case 'corrupt_share':
        return migrationV12ReasonCorruptShare;
      case 'combo_cascade':
        return migrationV12ReasonComboCascade;
      case 'refund_cascade':
        return migrationV12ReasonRefundCascade;
      default:
        return '旧版记录';
    }
  }

  @override
  String migrationCleanupKindText(String kind) {
    switch (kind) {
      case 'non_borrow_split_records_deleted':
        return '旧成员分摊记录';
      case 'loan_counterparties_cleared':
        return migrationV12CleanupLoanCounterparty;
      case 'member_split_links_cleaned':
        return migrationV12CleanupMemberSplit;
      case 'combo_groups_split_cleared':
        return migrationV12CleanupComboSplit;
      case 'tags_removed':
        return '删除标签';
      case 'tag_groups_removed':
        return '删除标签分组';
      case 'detail_tag_links_removed':
        return '删除明细标签关联（关联清理，账单保留）';
      case 'shops_removed':
        return '删除商家';
      case 'shop_groups_removed':
        return '删除商家分组';
      case 'detail_shop_fields_cleared':
        return '清除明细商家字段（关联清理，账单保留）';
      case 'budget_items_scope_cleaned':
        return '清理预算范围旧字段';
      case 'saved_filter_fields_cleaned':
        return migrationV12CleanupSavedFilters;
      case 'template_fields_cleaned':
        return migrationV12CleanupTemplates;
      case 'auto_maps_removed':
        return migrationV12CleanupAutoMaps;
      default:
        return kind;
    }
  }

  @override
  String get msgNoAccount => '还没有账户';
  @override
  String get msgLocationDisabled => '请开启定位服务';
  @override
  String get msgLocationDenied => '未获得定位权限';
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
  String get dimType => '分类';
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
  String get searchHint => '搜索金额、分类、备注';
  @override
  String get searchTip => '可输入金额、分类和备注';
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
  String get filterCategory => '分类';
  @override
  String get filterAccount => '账户';
  @override
  String get filterCurrency => '币种';
  @override
  String get filterAmountRangeNote => '金额区间按当前账本有效币种；币种筛选仍按明细原币种过滤';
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
  @override
  String get photoDataBroken => '该账单图片数据异常，暂不支持调整';
  @override
  String get photoViewerTitle => '图片';
  @override
  String get photoViewerEmpty => '没有图片';
  @override
  String get photoViewerAdd => '添加图片';
  @override
  String get photoViewerDelete => '移除图片';
  @override
  String get photoViewerDeleteTitle => '从账单移除这张图片？';
  @override
  String get photoViewerDeleteBody => '只从账单移除，不删除手机里的文件。';
  @override
  String get photoViewerReorderHint => '点击切换大图，长按拖动排序';
  @override
  String get photoSourceCamera => '拍照';
  @override
  String get photoSourceGallery => '从相册选择';
  @override
  String get msgPhotoUnavailable => '账单已删除或不可写';
  @override
  String photoPosition(int index, int total) => '第 $index 张，共 $total 张';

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
  String get bookIcon => '账本图标';
  @override
  String get copyTemplates => '复制模板';
  @override
  String get copyTemplatesHint => '从其他账本复制模板到当前账本';
  @override
  String templatesCopied(int count) => '已复制 $count 个模板';
  @override
  String get currencyLocked => '创建后币种不可修改';
  @override
  String get currencyRmbOnly => '当前版本仅支持人民币账本';
  @override
  String get currencyNonRmbReadOnly => '该旧非人民币账本待币种审计：当前只读，并按人民币（CNY）显示';
  @override
  String get deleteBook => '删除账本';
  @override
  String get msgDeleteBookConfirm => '删除后账本及其明细一起进入回收站，可在回收站恢复';
  @override
  String get msgBookSwitched => '已切换账本';
  @override
  String get categoryManage => '分类管理';
  @override
  String get manageCategories => '管理分类';
  @override
  String categoryCount(int count) => '$count 个分类';
  @override
  String get msgDeleteGroupWarn => '删除后该分组与其下分类将不再出现在记账页；历史明细仍保留，可在回收站恢复';
  @override
  String get msgDeleteCategoryWarn => '删除后该分类将不再出现在记账页；历史明细仍保留，可在回收站恢复';
  @override
  String get categoryCheck => '检查分类';
  @override
  String get categoryCheckTitle => '检查分类';
  @override
  String get categoryCheckRecheck => '重新检查';
  @override
  String get categoryCheckScope => '当前账本 · 全部类型';
  @override
  String categoryCheckSummary(int nodeCount, int issueCount) =>
      '涉及 $nodeCount 个节点，共 $issueCount 项问题';
  @override
  String get categoryCheckSelectAllFiltered => '全选当前筛选';
  @override
  String get clearSelection => '清空';
  @override
  String categoryCheckSelected(int count) => '已选 $count 项（按节点去重）';
  @override
  String categoryCheckDeleteSelected(int count) => '删除所选（$count）';
  @override
  String get categoryCheckConfirmTitle => '删除所选分类？';
  @override
  String categoryCheckConfirmBody(int groups, int categories, int cascaded) =>
      '将删除 $groups 个一级组、$categories 个二级分类（其中 $cascaded 个为组级联子分类）。'
      '一级组会连带软删名下子分类；历史明细保留，分类不再可选；'
      '本次删除行均存储于当前账本，回收站中组与其子分类需分别恢复。'
      '孤儿分类恢复后若父组仍已删除或不存在，仍可能不可见并再次被检查出；'
      '归属异常且存储于其它账本的项不支持在此删除，不参与本批操作。';
  @override
  String get categoryCheckStorageReadonly => '存储账本只读/已删除';
  @override
  String get categoryCheckBookMismatchManual => '跨账本归属异常：需手工/专项迁移修复，不在本卡删除';
  @override
  String categoryCheckDeleted(int affected, int remaining) =>
      '已删除 $affected 个分类，剩余 $remaining 项问题';
  @override
  String get categoryCheckRetry => '重试';
  @override
  String get categoryCheckClean => '分类状态良好，未发现问题';
  @override
  String get categoryCheckFailed => '检查失败';
  @override
  String get categoryCheckStale => '检查结果已变化，请重新检查后重试';
  @override
  String get categoryCheckBookUnavailable => '无法获取当前账本，请稍后重试';
  @override
  String get categoryCheckStateSelected => '已选中';
  @override
  String get categoryCheckStateUnselected => '未选中';
  @override
  String get categoryCheckNoFiltered => '当前筛选下没有问题项';
  @override
  String categoryCheckGroupCascade(int count) => '连带 $count 个二级分类';
  @override
  String get categoryCheckGroupCrossBook => '含其它存储账本子分类，不可删除';
  @override
  String categoryCheckParentGroup(String name) => '所属大类：$name';
  @override
  String get categoryCheckEmptyName => '（空名称）';
  @override
  String categoryCheckDupGroupCard(String name) => '重复一级组「$name」';
  @override
  String categoryCheckDupCategoryCard(String name) => '重复分类「$name」';
  @override
  String get categoryCheckExceptionCard => '异常项';
  @override
  String categoryCheckDupWith(int count) => '与另 $count 项重名';
  @override
  String get categoryCheckIssueDupGroup => '一级组重名';
  @override
  String get categoryCheckIssueDupCategory => '分类重名';
  @override
  String get categoryCheckIssueBlankLike => '空白名称';
  @override
  String get categoryCheckIssueOrphanMissing => '父组不存在';
  @override
  String get categoryCheckIssueOrphanDeleted => '父组已删除';
  @override
  String get categoryCheckIssueBookMismatch => '跨账本归属异常';
  @override
  String get categoryCheckIssueTypeMismatch => '类型不一致';
  @override
  String get categoryCheckStrategyMost => '保留内容最多';
  @override
  String get categoryCheckStrategyOldest => '保留最早';
  @override
  String get categoryCheckStrategyNewest => '保留最新';
  @override
  String get categoryCheckStrategyHint => '智能保留：每组自动留 1 条，只勾多余项';
  @override
  String get categoryCheckSelectAllPending => '全选待删';
  @override
  String get categoryCheckSuggestKeep => '建议保留';
  @override
  String get categoryCheckPendingCleanup => '待清理';
  @override
  String get categoryCheckSetKeep => '设为保留';
  @override
  String get categoryCheckNoKeepWarning => '该组无保留项，将全部软删';
  @override
  String categoryCheckConfirmRetention(int keep, int deleted, int cascaded) =>
      '将保留 $keep 个、软删 $deleted 个重复项（含级联子类 $cascaded 个）、历史账单不受影响';
  @override
  String categoryCheckUsedDetails(int count) => '关联 $count 笔账单';
  @override
  String categoryCheckSampleChildren(List<String> names, bool hasMore) =>
      '含：${names.join('、')}${hasMore ? ' 等' : ''}';
  @override
  String get categoryCheckCreatedOlder => '创建较早';
  @override
  String get categoryCheckCreatedNewer => '创建较新';
  @override
  String get categoryIcon => '图标';
  @override
  String get categoryColor => '颜色';
  @override
  String get categoryIconAuto => '未设置（按分类名自动匹配）';
  @override
  String get categoryIconAutoHint => '未设置时按分类名匹配图标';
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
  String get budgetItemEmpty => '还没有周期预算';
  @override
  String get budgetItemPeriodic => '周期预算';
  @override
  String get newBudgetGroup => '新建预算分组';
  @override
  String get newBudgetItem => '新建周期预算';
  @override
  String get editBudgetItem => '编辑周期预算';
  @override
  String get budgetUngrouped => '未分组';
  @override
  String get budgetTarget => '目标类型';
  @override
  String get budgetTargetExpense => '支出预算';
  @override
  String get budgetTargetIncome => '收入目标';
  @override
  String get budgetTargetBalance => '结余目标';
  @override
  String get budgetName => '预算名称';
  @override
  String get budgetItemNameRequired => '请填写预算名称';
  @override
  String get budgetAmount => '预算金额';
  @override
  String get budgetAmountRequired => '请填写有效金额';
  @override
  String get budgetUsed => '已用';
  @override
  String get budgetCarry => '结转';
  @override
  String get budgetCarryOver => '自动结转';
  @override
  String get budgetCarryOverHint => '仅支出预算；剩余/超支结转到下一期';
  @override
  String get budgetShowHome => '首页显示';
  @override
  String get budgetGroup => '所属分组';
  @override
  String get budgetScope => '关联范围';
  @override
  String get budgetScopeAll => '全部';
  @override
  String get budgetScopeGroup => '一级分类';
  @override
  String get budgetScopeCategory => '二级分类';
  @override
  String get budgetScopeAccount => '账户';
  @override
  String get budgetPeriodMonth => '月';
  @override
  String get budgetPeriodYear => '年';
  @override
  String get budgetPeriodWeek => '周';
  @override
  String get budgetPeriodDay => '日';
  @override
  String get budgetPeriodCustom => '自定义';
  @override
  String get budgetCustomDays => '自定义天数';
  @override
  String get budgetTransferFrom => '转出预算';
  @override
  String get budgetTransferTo => '转入预算';
  @override
  String get budgetTransferPick => '请选择不同的转出/转入预算';
  @override
  String budgetPeriodName(int period) => switch (period) {
    1 => '年',
    2 => '周',
    3 => '日',
    4 => '自定义',
    _ => '月',
  };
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
  String get cycleTypeFamily => '亲情卡';
  @override
  String get newFamilyCycle => '新建亲情卡';
  @override
  String get familyTarget => '目标余额';
  @override
  String get familyFromAccount => '补差来源账户';
  @override
  String get familyHint => '每期只把亲情卡余额补到目标值：低于目标从来源账户转入，高于目标转回来源账户。';
  @override
  String get familySameAccount => '亲情卡与来源账户不能相同';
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
  String get settingsBooksSubtitle => '账本的名称、图标与排序';
  @override
  String get settingsCategoriesSubtitle => '分类组与二级分类的增删改、排序与图标';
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
  String get dailyReminderTitle => '每日记账提醒';
  @override
  String get dailyReminderSubtitle => '每天固定时间提醒记账';
  @override
  String get reminderTime => '提醒时间';
  @override
  String get reminderEnabled => '开启每日提醒';
  @override
  String get reminderScheduled => '已设置每天提醒';
  @override
  String get reminderCancelled => '已关闭每日提醒';
  @override
  String get reminderRepayTime => '还款提醒时间';
  @override
  String get reminderExpiryTime => '卡到期提醒时间';
  @override
  String get reminderCustomTitle => '自定义提醒';
  @override
  String get reminderCustomAdd => '新增提醒';
  @override
  String get reminderCustomEmpty => '暂无自定义提醒';
  @override
  String get reminderCustomName => '提醒名称';
  @override
  String get reminderCustomAlarm => '响铃（闹钟式提醒）';
  @override
  String get reminderCustomDaily => '每天重复';
  @override
  String get reminderExactTitle => '精确提醒权限';
  @override
  String get reminderExactBody => '系统尚未允许「精确闹钟」，提醒可能延后几分钟；允许后按所选分钟触发。';
  @override
  String get reminderExactAction => '去允许';
  @override
  String get settingsNotifySubtitle => '记账提醒、还款提醒';
  @override
  String get settingsMembersSubtitle => '管理借贷往来对象（对方）';
  @override
  String get settingsLinksSubtitle => '把多笔明细关联成一组，便于合并查看与批量操作';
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
  String get settingsDeveloperOptionsSubtitle => '真机采样与本地调试';
  @override
  String get devOptionsTitle => '开发者选项';
  @override
  String get devCaptureTitle => '真机采样通道';
  @override
  String get devCaptureSubtitleOff => '默认关闭；开启后仅在本机回环监听';
  @override
  String get devCaptureSubtitleOn => '已开启；重启应用后自动关闭';
  @override
  String get devCaptureNoticeTitle => '持续监测通知';
  @override
  String get devCaptureNoticeSubtitle => '把其他应用的新通知记入通道事件';
  @override
  String get devCaptureNoticeNeedsMaster => '需先开启真机采样通道';
  @override
  String get devCapturePermissionsSection => '权限状态';
  @override
  String get devCaptureAccessibilityLabel => '无障碍服务';
  @override
  String get devCaptureAccessibilityRunning => '运行中';
  @override
  String get devCaptureAccessibilityOff => '未开启';
  @override
  String get devCaptureNotificationLabel => '通知使用权';
  @override
  String get devCaptureNotificationOn => '已开启';
  @override
  String get devCaptureNotificationOff => '未开启';
  @override
  String get devCaptureOcrLabel => '本机 OCR';
  @override
  String get devCaptureOcrAvailable => '可用';
  @override
  String get devCaptureOcrUnavailable => '本机暂不支持 OCR';
  @override
  String get devCaptureGoSettings => '去开启';
  @override
  String get devCaptureConnectionSection => '本机连接';
  @override
  String get devCapturePortLabel => '当前端口';
  @override
  String get devCaptureCopyCommand => '复制命令';
  @override
  String get devCaptureCopied => '已复制命令';
  @override
  String get devCaptureCopyFailed => '复制失败，请长按命令手动复制';
  @override
  String get devCapturePrivacyNote => '仅限本机 USB 调试，用完请关闭开关。';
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
      '应用打开时会查询最新版本号（启动、回到前台或检查点），'
      '不发送账本内容、账户、金额或设备标识。';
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
  String get themeSeed => '主题色';
  @override
  String get themeSeedDefault => '默认品牌蓝';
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
  String get themeFontSizeExtraSmall => '超小';
  @override
  String get themeFontSizeSmall => '小';
  @override
  String get themeFontSizeStandard => '标准';
  @override
  String get themeFontSizeMedium => '中';
  @override
  String get themeFontSizeLarge => '大';
  @override
  String get themeFontSizeExtraLarge => '超大';
  @override
  String get themeFontSizeFollowSystem => '跟随系统';
  @override
  String get themeFontSizeFollowSystemHint => '字体会跟随系统设置，固定档滑块不生效';
  @override
  String get themeFontSizeFixedHint => '使用上方固定档位字号';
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
  @override
  String get themeHideSystemHint => '自动生成的余额变更、退款冲正等系统行只在明细列表隐藏，不删除、不影响统计';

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
  String get autoNotifySubtitle => '入账成功后发送系统通知';
  @override
  String get autoNotifListenerTitle => '通知监听兜底';
  @override
  String get autoNotifListenerOff => '未授权';
  @override
  String get autoNotifListenerPending => '已授权，等待系统连接';
  @override
  String get autoNotifListenerOn => '已连接：可从支付通知识别账单';
  @override
  String get autoNotifGoEnable => '去授权';
  @override
  String get autoNotifOpened => '请在系统设置中勾选「R星记账」，返回后自动刷新';
  @override
  String get autoSavedTitle => '历史记录';
  @override
  String get autoSavedEmpty => '暂无历史记录';
  @override
  String get autoPrivacyTitle => '隐私说明';
  @override
  String get autoPrivacyBody =>
      '自动记账只在本机读取支付页面和通知，写入本机账本；自动记账本身不会上传账本，'
      '云盘备份由你另行开启。联网功能可在「设置 → 联网控制」统一关闭。\n'
      '应用会在启动、回前台和检查点时向 GitHub 查询版本，可能经镜像代理；'
      '不发送账本内容、账户、金额或设备标识。\n'
      '锁屏通知不显示金额。';
  @override
  String get autoAppAlipay => '支付宝';
  @override
  String get autoAppWechat => '微信';
  @override
  String get autoAppJd => '京东';
  @override
  String get autoAppTaobao => '淘宝/天猫';
  @override
  String get autoAppMeituan => '美团';
  @override
  String get autoAppPdd => '拼多多';
  @override
  String get autoAppDcep => '数字人民币';
  @override
  String get autoAppUnionpay => '云闪付';
  @override
  String get autoAppDouyin => '抖音';
  @override
  String get autoAppMybank => '网商银行';
  @override
  String get autoDraftMode => '先存草稿';
  @override
  String get autoDraftModeHint => '识别后先确认；关闭则直接入账';
  @override
  String get autoDraftBox => '草稿箱';
  @override
  String get autoRecordsTitle => '记录与草稿';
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
  @override
  String get autoPreviewHint => '点击在屏幕上预览记账卡片';
  @override
  String get autoRunNotificationsTitle => '运行与通知';

  // ---- 备份 / 导入导出（WP-23b） ----
  @override
  String get upgradeNoticeTitle => '数据升级提示';
  @override
  String get upgradeNoticeBody =>
      '本次更新已完成多币种账本数据升级。升级后旧版本无法打开新备份；回滚到旧版本会丢失升级后的新写入。建议先在备份页创建一份备份。';
  @override
  String get upgradeNoticeAction => '知道了';
  @override
  String get singleCurrencyNoticeTitle => '提示';
  @override
  String get singleCurrencyNoticeBody => '虽然现在支持多个货币，但一个账本只能用一个货币';
  @override
  String get singleCurrencyNoticeAction => '知道了';
  @override
  String get backupUpgradeNotice =>
      '升级提示：升级前请先备份；新版 .rstar 备份为 v3（加密）/v4（明文）并包含规则与订阅，旧版本无法打开新备份；回滚到旧版本会丢失升级后的新写入；自动备份需先设置备份口令。';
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
      '恢复将用所选备份覆盖当前账本与照片（会先生成一份恢复前副本）；.db 快照不包含规则，本机规则设置保持不变。确定继续？';
  @override
  String get backupSaveAs => '另存为';
  @override
  String get backupDone => '备份完成';
  @override
  String get backupRestoreDone => '已恢复，数据已刷新';
  @override
  String get backupRestoreCloudKept => '已恢复，云端登录态已保留';
  @override
  String get backupRestoreCloudRelogin => '已恢复；已退出阿里云盘，请到云端备份重新连接';
  @override
  String get backupFailed => '备份失败';
  @override
  String get backupRestoreFailed => '恢复失败';
  @override
  String get rstarCreate => '设置密码并备份';
  @override
  String get backupPlain => '不加密';
  @override
  String get backupPlainWarning =>
      '未加密包会包含规则覆盖与订阅（订阅来源 URL/更新地址等为明文），任何拿到文件的人可读取；自动备份无口令时不会生成该包';
  @override
  String get backupEncryptedBadge => '已加密';
  @override
  String get backupPlainBadge => '未加密';
  @override
  String get backupFromFile => '从文件恢复';
  @override
  String get backupFromFileHint => '选择手机里的 .rstar 或旧版 .db 备份';
  @override
  String get backupFromFileInvalid => '所选文件不是可识别的备份';
  @override
  String get backupFromFileUnreadable => '无法读取所选文件';
  @override
  String get rstarPasswordTitle => '设置备份口令';
  @override
  String get rstarPasswordHint => '至少 8 个字符；请自行保存，丢失无法找回';
  @override
  String get rstarPasswordConfirm => '再次输入口令';
  @override
  String get rstarPasswordMismatch => '两次口令不一致';
  @override
  String get rstarPasswordTooShort => '口令至少 8 个字符';
  @override
  String get rstarPasswordPrompt => '输入备份口令';
  @override
  String get rstarBackupDone => '加密备份已创建';
  @override
  String get rstarCreateFailed => '创建加密备份失败';
  @override
  String get rstarRestoreTitle => '备份恢复';
  @override
  String get rstarPreviewTitle => '恢复预检';
  @override
  String get rstarRestoreConfirm => '整库替换：当前账本与照片代都会被包内内容替换，先创建安全副本。确定继续？';
  @override
  String get rstarRestoreDone => '已恢复备份，数据已刷新';
  @override
  String get rstarRestoreFailed => '备份恢复失败';
  @override
  String get rstarPreviewDetails => '明细';
  @override
  String get rstarPreviewPhotos => '照片';
  @override
  String get rstarPreviewTarget => '当前库';
  @override
  String get rstarPreviewWarnings => '提示';
  @override
  String get rstarPreviewRules => '规则与订阅';
  @override
  String get rstarPreviewOverridePresent => '覆盖项：有';
  @override
  String get rstarPreviewOverrideAbsent => '覆盖项：无';
  @override
  String get rstarPreviewSubscriptionCount => '订阅数';
  @override
  String get rstarPreviewReplaceNote => '（将整体替换本机规则设置）';
  @override
  String get rstarPreviewRulesLegacy => '规则与订阅：此旧版备份不含规则与订阅（恢复时保留本机规则设置）';
  @override
  String get rstarRestoreConfirmWithRules =>
      '整库与规则替换：规则与订阅也会一起恢复——当前账本、照片、规则覆盖与订阅设置都会被此备份整体替换（不会合并）。本机有而备份没有的订阅会被移除；备份中停用的订阅恢复后仍停用；高级 auto_rules.ini 不受影响。恢复前会创建安全副本。确定继续？';
  @override
  String get rstarRestoreConfirmLegacy =>
      '整库替换：当前账本与照片会被此备份替换；此旧版备份不含规则与订阅，本机规则设置保持不变。恢复前会创建安全副本。确定继续？';
  @override
  String get backupAutoNeedsPasswordForRules => '自动备份需要设置备份口令（否则规则与订阅不会随备份保存）';
  @override
  String get backupRulesErrorTooLarge => '备份中的规则或订阅超过大小上限';
  @override
  String get backupRulesErrorTooMany => '备份中的订阅数量超过上限';
  @override
  String get backupRulesErrorEntryInvalid => '备份中的规则条目不合法';
  @override
  String get backupRulesErrorCorrupt => '备份中的规则或订阅数据已损坏';
  @override
  String get backupRulesErrorTargetChanged => '预检后本机规则已变化，请重新预检';
  @override
  String get backupPasswordTitle => '备份密码';
  @override
  String get backupPasswordNotSet => '未设置：自动备份会跳过（需先设置口令）';
  @override
  String get backupPasswordSetOnDevice => '已设置（本机保存，可查看）';
  @override
  String get backupPasswordSetAction => '设置';
  @override
  String get backupPasswordViewAction => '查看';
  @override
  String get backupPasswordClearAction => '清除';
  @override
  String get backupPasswordClearConfirm =>
      '清除后，自动备份会跳过，不再生成新包；已生成的加密备份仍需要原密码才能打开。';
  @override
  String get backupPasswordHardHint =>
      '清除应用数据或卸载前，请先抄下备份密码；忘记密码无法找回，云端加密备份将无法打开。旧的无密码备份仍可恢复。';
  @override
  String get backupPasswordCopy => '复制';
  @override
  String get backupPasswordCopied => '已复制';
  @override
  String get backupPasswordInvalidHint => '备份密码已失效，请重新设置';
  @override
  String get backupPasswordSetTitle => '设置备份密码';
  @override
  String get backupPasswordViewTitle => '查看备份密码';
  @override
  String get backupPasswordConfirmCopied => '我已抄下密码；忘记密码无法找回，清除应用数据或卸载前必须先抄下';
  @override
  String get backupEncryptAction => '加密备份';
  @override
  String get backupPasswordSaved => '备份密码已保存';
  @override
  String get backupPasswordCleared => '已清除备份密码';
  @override
  String get backupAutoEncryptedHint =>
      '设置密码后自动备份为 v3 加密包；未设置密码时自动备份跳过，不会生成明文包（手动「立即备份」仍可选择不加密）。';
  @override
  String get cloudLatestTitle => '云端最新备份';
  @override
  String get cloudUploadLatest => '立即上传最新备份';
  @override
  String get cloudUploadLatestHint =>
      '会在临时目录现打一份最新备份包（.rstar）并上传到云端 v5/；已设置备份密码时自动加密，未设置密码时按明文上传。';
  @override
  String get cloudIncludeBundle => '包含加密备份包';
  @override
  String get cloudKeepSplitHint => '数据库快照与加密备份包分别保留';
  @override
  String get cloudIncludeBundleSkip => '未设置备份密码，没有加密包可上传。';
  @override
  String cloudLatestBundleAt(String when) => '最新加密包：$when';
  @override
  String get cloudLogout => '退出账号';
  @override
  String get cloudLogoutHint => '清除本机登录信息；云端备份不会被删除';
  @override
  String get cloudLogoutConfirmBody =>
      '将清除本机保存的阿里云盘登录信息；云端的备份不会被删除。下次使用需要重新登录。';
  @override
  String get cloudLogoutConfirm => '退出账号';
  @override
  String get cloudRecordLocal => '本机';
  @override
  String get cloudRecordCloud => '云盘';
  @override
  String get cloudRecordLedgerOnly => '仅账本';
  @override
  String get cloudRecordEncrypted => '加密 · 需要密码';
  @override
  String get backupRecordBundle => '备份包';
  @override
  String get backupRecordPlainBundle => '未加密包';
  @override
  String get backupRecordDbSnapshot => '数据库快照';
  @override
  String get cloudDbHomeRestoreHint =>
      '这里只恢复账本（不含照片）；要连同照片一起恢复，请到阿里云盘页用「账本与照片恢复」。';
  @override
  String get cloudRestorePasswordHint => '密码只保存在原手机；换机后需手动输入。忘记密码无法找回。';
  @override
  String get cloudRecordNoMeta => '无 meta';
  @override
  String get cloudReading => '正在读取云端备份…';
  @override
  String get cloudReadTimeout => '云端读取超时';
  @override
  String get pickFileFailed => '读取所选文件失败';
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
  String get backupCloudNotConfigured => '未配置应用凭据';
  @override
  String get backupCloudNotConfiguredHint =>
      '此安装包没有内置阿里云盘应用凭据，云备份不可用；请安装正式发布包。';
  @override
  String get backupCloudConnect => '连接阿里云盘';
  @override
  String get backupCloudRestore => '从云端恢复';
  @override
  String get backupCloudList => '云端备份';
  @override
  String get backupCloudEmpty => '云端暂无备份';
  @override
  String get backupCloudAuto => '自动上传';
  @override
  String get backupCloudBuiltinHint => '应用凭据已内置，点击下方按钮登录阿里云盘完成授权即可';
  @override
  String get backupCloudWaitingAuth => '请在 R星记账 内完成阿里云盘登录授权，完成后会自动返回';
  @override
  String get backupCloudAuthTimeout => '授权超时，请重试';
  @override
  String get backupCloudConnected => '已连接';
  @override
  String get backupCloudFailed => '云盘操作失败';
  @override
  String get backupCloudKeep => '云端保留份数';
  @override
  String get backupCloudUploadMode => '上传节奏';
  @override
  String get backupCloudUploadInstant => '即时（每笔账后）';
  @override
  String get backupCloudUploadDaily => '每日一次';
  @override
  String get backupCloudAutoHint =>
      '按下面的节奏自动上传备份包（.rstar）到云端 v5/；已设置备份密码时自动加密，未设置密码时以明文上传。';
  @override
  String get exportCsvTitle => '导出 CSV';
  @override
  String get exportCsvHint => '导出为 CSV 文件，可保存到手机任意位置';
  @override
  String get exportOptionsTitle => '导出内容';
  @override
  String get exportRangeMonth => '本月';
  @override
  String get exportRangeYear => '今年';
  @override
  String get exportRangeAll => '全部';
  @override
  String get exportRangeCustom => '自定义日期';
  @override
  String get importCsvTitle => '导入 CSV';
  @override
  String get ioTabImport => '导入';
  @override
  String get ioTabExport => '导出';
  @override
  String importCsvReport(int inserted, int skipped) =>
      '导入成功 $inserted 笔，跳过 $skipped 行';
  @override
  String get importDuplicateTitle => '该文件已导入过';
  @override
  String get importDuplicateConfirm => '仍要导入';
  @override
  String get importBatches => '最近导入';
  @override
  String get undoImport => '撤销导入';
  @override
  String get undoImportConfirm =>
      '撤销会删除该批次导入的明细（含其拆分/合并派生行），余额自动重算；本次新建的账户会保留，不会删除。';
  @override
  String get batchUndone => '已撤销';
  @override
  String get importCsvUnsupported => '微信、支付宝、旧版账单请先转换';
  @override
  String get importStandardTitle => '导入标准账单（CSV / XLSX）';
  @override
  String get importStandardHint => '18 列 CSV / XLSX，可重新导入';
  @override
  String get ledgerPackageImportTitle => '导入标准账单包（ZIP）';
  @override
  String get ledgerPackageImportHint => '一次导入账户、账单和图片；也支持直接导入旧版账单与表格';
  @override
  String get ledgerPackageWorkbenchTitle => '统一预检工作台';
  @override
  String ledgerPackageSummary(
    int accounts,
    int entries,
    int photos,
    String size,
  ) => '标准账单包 · 账户 $accounts · 账单 $entries · 图片 $photos ($size)';
  @override
  String get ledgerPackageConfirmTarget => '我已确认导入到此账本';
  @override
  String get ledgerPackageDuplicateTitle => '发现相同账单的导入记录';
  @override
  String get ledgerPackageDuplicateNew => '作为新记录再导一份';
  @override
  String get ledgerPackageDuplicateSupplement => '仅为已有记录补充图片';
  @override
  String get ledgerPackageDuplicateNeedsChoice => '请选择作为新记录导入或仅补充图片';
  @override
  String get ledgerPackageSupplementSkipsAccounts => '补图模式不会修改账户清单';
  @override
  String get ledgerPackageConversionTitle => '转换来源说明';
  @override
  String ledgerPackageConversionLine(String toolVersion, String sourceKind) =>
      '转换工具 $toolVersion · 来源 ${ledgerPackageConversionSource(sourceKind)}';
  @override
  String ledgerPackageConversionSource(String sourceKind) =>
      switch (_ledgerConversionSourceOf(sourceKind)) {
        _LedgerConversionSource.legacyRstarCsv => '旧版 R星 CSV',
        _LedgerConversionSource.legacyXlsx6 => '旧版 R星 Excel',
        _LedgerConversionSource.wechat => '微信支付',
        _LedgerConversionSource.alipay => '支付宝',
        _LedgerConversionSource.meituan => '美团',
        _LedgerConversionSource.jd => '京东',
        _LedgerConversionSource.bank => '银行对账单',
        _LedgerConversionSource.xiaoxing => '小星记账',
        _LedgerConversionSource.qianji => '钱迹',
        _LedgerConversionSource.shayu => '鲨鱼记账',
        _LedgerConversionSource.shouji => '随手记',
        _LedgerConversionSource.rstarV2 => 'R星标准账单',
        _LedgerConversionSource.genericCsv => '通用 CSV 文件',
        _LedgerConversionSource.genericXlsx => '通用 Excel 文件',
        _LedgerConversionSource.genericZip => '通用压缩包',
        _LedgerConversionSource.alipan => '阿里云盘',
        _LedgerConversionSource.other => '其他来源',
      };
  @override
  String ledgerPackageConversionMissing(List<String> fields) {
    final words = <String>[];
    for (final field in fields) {
      final text = ledgerPackageConversionField(field);
      if (!words.contains(text)) words.add(text);
    }
    return words.isEmpty
        ? ledgerPackageConversionNone
        : '缺失字段：${words.join('、')}';
  }

  String ledgerPackageConversionField(String field) =>
      switch (_ledgerConversionFieldOf(field)) {
        _LedgerConversionField.category => '分类',
        _LedgerConversionField.group => '大类',
        _LedgerConversionField.account => '账户',
        _LedgerConversionField.accountOpening => '账户期初',
        _LedgerConversionField.accountType => '账户类型',
        _LedgerConversionField.accountLimit => '信用额度',
        _LedgerConversionField.accountIcon => '账户图标',
        _LedgerConversionField.accountCurrency => '账户币种',
        _LedgerConversionField.date => '日期',
        _LedgerConversionField.time => '时间',
        _LedgerConversionField.amount => '金额',
        _LedgerConversionField.currency => '币种',
        _LedgerConversionField.counterparty => '对方账户',
        _LedgerConversionField.note => '备注',
        _LedgerConversionField.member => '成员',
        _LedgerConversionField.type => '收支类型',
        _LedgerConversionField.photo => '图片',
        _LedgerConversionField.refund => '退款',
        _LedgerConversionField.orderId => '订单号',
        _LedgerConversionField.balance => '余额',
        _LedgerConversionField.other => '其他字段',
      };
  @override
  String get ledgerPackageConversionNone => '未声明缺失字段';
  @override
  String ledgerPackageConversionCounts(int inferred, int excluded) =>
      '按规则归一 $inferred 项 · 排除 $excluded 行';
  @override
  String get ledgerPackageAccountsSection => '账户清单';
  @override
  String ledgerPackageAccountsSummary(
    int create,
    int keep,
    int update,
    int missing,
  ) => '新建 $create · 已有保持 $keep · 可更新 $update · 待选类型 $missing';
  @override
  String get ledgerPackageAccountUpdate => '更新此账户的属性';
  @override
  String ledgerPackageAccountKindPrompt(String name) => '为账户「$name」选择类型';
  @override
  String get ledgerPackageAccountKindRequired => '请先为所有缺少类型的账户选择类型';
  @override
  String get ledgerPackageLedgerSection => '账单流水';
  @override
  String ledgerPackageLedgerSummary(int valid, int mapping, int invalid) =>
      '可导入 $valid · 缺项待确认 $mapping · 异常行 $invalid';
  @override
  String ledgerPackageDateOnlyHint(int count) =>
      '$count 条记录无具体时间，将按当日 00:00 导入';
  @override
  String ledgerPackageInvalidGroup(int index, String lines) =>
      '第 $index 组关联行需一起跳过（行：$lines）';
  @override
  String get ledgerPackageSkipAllInvalid => '跳过全部异常行';
  @override
  String get ledgerPackageInvalidTruncated => '异常行超过 200 条，无法一次导入，请修正文件后重试';
  @override
  String get ledgerPackageMissingItemsTitle => '缺失的分类、账户或成员';
  @override
  String get ledgerPackageBlankFieldsTitle => '缺少字段的流水';
  @override
  String ledgerPackageBlankAccountTitle(int rows) => '缺少账户的流水（$rows 行）';
  @override
  String ledgerPackageBlankGroupTitle(int rows) => '缺少大类的流水（$rows 行）';
  @override
  String ledgerPackageBlankSamples(String lines) => '涉及行：$lines';
  @override
  String get ledgerPackageActionMap => '映射到已有项';
  @override
  String get ledgerPackageActionCreate => '新建';
  @override
  String get ledgerPackageActionSkip => '跳过';
  @override
  String get ledgerPackageCreateName => '新建名称';
  @override
  String get ledgerPackageNoExistingOptions => '当前没有可映射的已有项，请选择新建或跳过';
  @override
  String get ledgerPackageMissingUnresolved => '请先处理全部缺项';
  @override
  String get ledgerPackagePhotosSection => '账单图片';
  @override
  String ledgerPackagePhotosLine(int photos, String size) =>
      '随包 $photos 张 · 占用 $size';
  @override
  String ledgerPackageSpaceOk(String available, String required) =>
      '存储空间充足（可用 $available，需要 $required）';
  @override
  String ledgerPackageSpaceInsufficient(String available, String required) =>
      '存储空间不足（可用 $available，需要 $required）';
  @override
  String get ledgerPackageUnknownSize => '未知';
  @override
  String get ledgerPackageSubmit => '确认并开始导入';
  @override
  String get ledgerPackageCancelImport => '取消导入';
  @override
  String ledgerPackageProgressPhotos(int done, int total) =>
      '图片已处理 $done / $total 张';
  @override
  String ledgerPackageProgressRows(int done, int total) =>
      '流水已处理 $done / $total 行';
  @override
  String get ledgerPackageRunning => '正在导入…';
  @override
  String get ledgerPackageCanceling => '正在取消…';
  @override
  String get ledgerPackageFinalizing => '正在完成写入，不能取消';
  @override
  String get ledgerPackageCanceled => '导入已取消，没有写入任何内容';
  @override
  String get ledgerPackageResultTitle => '导入完成';
  @override
  String ledgerPackageResultAccounts(int created, int updated, int kept) =>
      '账户：新建 $created · 更新 $updated · 保持 $kept';
  @override
  String ledgerPackageResultEntries(int imported, int skipped) =>
      '流水：导入 $imported · 跳过 $skipped';
  @override
  String ledgerPackageResultPhotos(int linked, int written, int reused) =>
      '图片：关联 $linked · 写入 $written · 复用 $reused';
  @override
  String ledgerPackageResultSupplement(int rows, int batch) =>
      '补图：涉及 $rows 行 · 目标批次 $batch';
  @override
  String get ledgerPackageResultAccountsOnly => '仅导入账户，没有流水';
  @override
  String get ledgerPackageUndoKeepsAccounts => '撤销批次会删除导入的流水和图片关联，但保留本次新建的账户';
  @override
  String get ledgerPackageUnsupportedFile =>
      '暂不支持此文件格式，请选择标准账单包（ZIP）、CSV 或 XLSX 文件';
  @override
  String get ledgerPackageExportZipTitle => '导出标准账单包（ZIP）';
  @override
  String get ledgerPackageExportZipHint => '完整包含账户、账单和图片，可一键重新导入';
  @override
  String get ledgerPackageExportConfirmTitle => '确认导出标准账单包';
  @override
  String ledgerPackageExportProbeAccounts(int count) => '账户：$count';
  @override
  String ledgerPackageExportProbeEntries(int count) => '流水：$count';
  @override
  String ledgerPackageExportProbePhotos(int count, String size) =>
      '图片：$count 张（$size）';
  @override
  String ledgerPackageExportProbeSkipped(
    int missing,
    int unsupported,
    int invalid,
  ) => '将跳过：缺图 $missing · 不支持 $unsupported · 无效引用 $invalid';
  @override
  String ledgerPackageExportSpace(String available, String required) =>
      '可用 $available · 需要 $required';
  @override
  String get ledgerPackageExportPrivacy => '只保存到你选择的位置，App 不会自动上传这个导出包。';
  @override
  String get ledgerPackageExportAction => '导出标准账单包';
  @override
  String get ledgerPackageExportRunning => '正在导出标准账单包…';
  @override
  String get ledgerPackageExportCanceling => '正在取消导出…';
  @override
  String get ledgerPackageExportFinalizing => '正在完成写入，不能取消';
  @override
  String ledgerPackageExportProgressPhotos(int done, int total) =>
      '图片已处理 $done / $total 张';
  @override
  String ledgerPackageExportProgressRows(int done, int total) =>
      '流水已处理 $done / $total 行';
  @override
  String get ledgerPackageExportCancel => '取消导出';
  @override
  String get ledgerPackageExportCanceled => '已取消导出，没有生成文件';
  @override
  String ledgerPackageExportDone(int accounts, int entries, int photos) =>
      '导出完成：账户 $accounts · 流水 $entries · 图片 $photos';
  @override
  String get ledgerPackageExportSaveAction => '保存导出包';
  @override
  String get ledgerPackageExportSaveAgain => '重新选择保存位置';
  @override
  String get ledgerPackageExportRestart => '重新导出';
  @override
  String get ledgerPackageExportSaved => '已保存到所选位置';
  @override
  String get ledgerPackageExportNotSaved => '没有保存文件';
  @override
  String get ledgerPackageExportSaveFailed => '保存失败，请重新选择位置或重新导出';
  @override
  String get ledgerPackageExportTempKeptNote => '临时导出包会保留到离开本页或重新导出';
  @override
  String ledgerPackageExportFile(String name) => '导出文件：$name';
  @override
  String get ledgerPackageExportResultTitle => '导出完成';
  @override
  String ledgerPackageExportSkippedSummary(
    int missing,
    int unsupported,
    int invalid,
  ) => '跳过图片：缺图 $missing · 不支持 $unsupported · 无效引用 $invalid';
  @override
  String ledgerPackageExportMissingTitle(int count) => '缺图（$count）';
  @override
  String ledgerPackageExportUnsupportedTitle(int count) => '不支持打包（$count）';
  @override
  String ledgerPackageExportInvalidTitle(int count) => '无效引用（$count）';
  @override
  String ledgerPackageExportTruncated(int shown, int total) =>
      '仅显示前 $shown 条，共 $total 条';
  @override
  String get importStandardColumnsTitle => '标准表列（18 列）';
  @override
  String get importFormatDetailsSubtitle => '字段清单与不随表导出的内容';
  @override
  String get importStandardColumnsBody =>
      '类型、日期、大类、小类、金额、账户、对方账户、报销、不计收支、不计预算、收付状态、借贷对方、备注、币种、优惠、手续费、原币金额、汇率x1000';
  @override
  String get importStandardNotRoundTrippedBody =>
      '照片、退款子单、系统对账和拆分/合并关系不随标准表往返；保存这些内容请用 .rstar 备份或图文包。';
  @override
  String importIssuesTitle(int count) => '跳过行明细（$count）';
  @override
  String importIssueLine(int line, String reason) => '第 $line 行：$reason';
  @override
  String csvRowIssueText(String reason) {
    switch (reason) {
      // 标准 18 列导入错误码（tabular_import.rs）
      case 'column_count':
        return '列数不正确（必须为 18 列）';
      case 'type_invalid':
        return '类型无效（仅支持支出/收入/转账/借贷/应付款/应收款）';
      case 'invalid_type':
        return '类型值无效';
      case 'date_invalid':
        return '日期格式无效（需 YYYY-MM-DD HH:MM 或 YYYY-MM-DD HH:MM:SS）';
      case 'invalid_date':
        return '日期无效';
      case 'group_required':
        return '缺少大类';
      case 'group_ambiguous':
        return '大类存在重名，无法唯一匹配';
      case 'group_not_found':
        return '未找到对应大类（不会自动新建）';
      case 'category_not_allowed':
        return '该类型不支持填写小类';
      case 'category_ambiguous':
        return '小类存在重名，无法唯一匹配';
      case 'category_not_found':
        return '未找到对应小类（不会自动新建）';
      case 'account_required':
        return '缺少账户';
      case 'account_ambiguous':
        return '账户存在重名，无法唯一匹配';
      case 'account_not_found':
        return '未找到对应账户（不会自动新建）';
      case 'target_account_required':
        return '转账缺少对方账户';
      case 'target_account_ambiguous':
        return '对方账户存在重名，无法唯一匹配';
      case 'target_account_not_found':
        return '未找到对应对方账户（不会自动新建）';
      case 'target_account_same':
        return '转账账户与对方账户不能相同';
      case 'target_account_not_allowed':
        return '该类型不支持填写对方账户';
      case 'bx_invalid':
        return '报销状态无效（仅支持 0/1/2 或对应文案）';
      case 'bx_not_allowed':
        return '该类型不支持报销状态';
      case 'not_include_invalid':
        return '不计收支标记无效';
      case 'budget_exclude_invalid':
        return '不计预算标记无效';
      case 'paid_invalid':
        return '收付状态无效';
      case 'invalid_paid_state':
        return '收付状态无效';
      case 'paid_not_allowed':
        return '该类型不支持收付状态';
      case 'paid_state_not_allowed':
        return '该行不支持收付状态';
      case 'member_ambiguous':
        return '借贷对方成员存在重名，无法唯一匹配';
      case 'member_not_found':
        return '未找到对应借贷对方成员（不会自动新建）';
      case 'member_not_allowed':
        return '该类型不支持填写借贷对方';
      case 'remark_invalid':
        return '备注超出长度限制或含非法字符';
      case 'preferential_invalid':
        return '优惠金额无效或超出范围';
      case 'preferential_not_allowed':
        return '该类型不支持填写优惠金额';
      case 'fee_invalid':
        return '手续费无效或超出范围';
      case 'fee_not_allowed':
        return '该类型不支持填写手续费';
      case 'currency_ambiguous':
        return '币种代码或名称在当前库存在重名';
      case 'foreign_row_invalid':
        return '外币快照行或普通行币种列不完整/不一致';
      // 币种/金额/汇率稳定码（标准导入与历史兼容共用）
      case 'csv_currency_unknown':
        return '未知币种';
      case 'csv_currency_disabled':
        return '币种已停用';
      case 'csv_currency_decimals_unsupported':
        return '不支持该币种的小数位（仅支持 0 或 2 位）';
      case 'csv_v1_foreign_currency':
        return 'v1 文件不支持外币行';
      case 'csv_amount_overflow':
        return '金额无法解析或超出范围';
      case 'csv_v2_source_base_unknown':
        return '无法确定来源账本主币（缺少基准行）';
      case 'csv_v2_source_base_mismatch':
        return '来源账本主币与当前账本不一致';
      case 'csv_v2_base_row_invalid':
        return '基准行金额或汇率列不一致';
      case 'csv_v2_foreign_row_invalid':
        return '外币行字段不完整或不一致';
      case 'csv_v2_rate_invalid':
        return '汇率列无效';
      case 'csv_v2_rate_mismatch':
        return '汇率与金额不一致';
      case 'csv_v2_rate_underflow':
        return '外币金额无法恢复有效汇率';
      case 'v2_loan_role_invalid':
        return '借贷方向无效';
      case 'v2_due_date_not_allowed':
        return '该行不能填写到期还款日';
      case 'v2_target_amount_not_allowed':
        return '该行不能填写对方金额';
      case 'v2_fee_included_invalid':
        return '手续费含入标记无效';
      case 'v2_is_reimburse_invalid':
        return '是否报销仅允许留空、是或否';
      case 'skip_group_member':
        return '随整组跳过';
      default:
        return reason;
    }
  }

  @override
  String exportCsvDone(int rows) => '已导出 $rows 笔';
  @override
  String get importExportFailed => '操作失败';
  @override
  String get importPreflightTitle => '导入预检';
  @override
  String get importPreflightChecking => '正在检查文件';
  @override
  String get importCommitting => '正在导入';
  @override
  String importPreflightTargetBook(String bookName) => '将导入到：$bookName';
  @override
  String get importPreflightConfirmTarget => '我已确认导入到这个账本';
  @override
  String get importFormatVersionLabel => '格式版本';
  @override
  String importPreflightFormat(String version) => switch (version) {
    'v1' => '标准表 v1',
    'v2' => '标准表 v2',
    _ => version,
  };
  @override
  String importPreflightTotal(int count) => '总行数：$count 行';
  @override
  String importPreflightValid(int count) => '可直接导入：$count 行';
  @override
  String importPreflightNeedsMapping(int count) => '待确认缺项：$count 行';
  @override
  String importPreflightInvalid(int count) => '问题行：$count 行';
  @override
  String importDuplicateBatch(int batchId) => '此文件已导入过（批次 #$batchId）';
  @override
  String get importAllowDuplicateAgain => '仍要再导入一次';
  @override
  String get importPreflightReportTitle => '导入预检报告';
  @override
  String get importCopyReport => '复制报告';
  @override
  String get importCopyError => '复制错误';
  @override
  String get importReportCopied => '已复制报告';
  @override
  String get importCopyFailed => '复制失败，请重试';
  @override
  String importMissingCount(int count) => '缺失项：$count 项';
  @override
  String importBatchId(int batchId) => '批次 #$batchId';
  @override
  String importCreatedSummary(
    int accounts,
    int groups,
    int categories,
    int members,
  ) {
    final parts = <String>[
      if (accounts > 0) '账户 $accounts',
      if (groups > 0) '大类 $groups',
      if (categories > 0) '小类 $categories',
      if (members > 0) '成员 $members',
    ];
    return parts.isEmpty ? '' : '本次新建：${parts.join('、')}';
  }

  @override
  String get importIssuesTruncatedNotice =>
      '待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入';
  @override
  String get importSkipSectionTitle => '问题行与整组跳过';
  @override
  String get importSkipSectionHint => '勾选要跳过的行或整组；不勾选则整张拒绝';
  @override
  String get importGroupKindRefund => '退款组';
  @override
  String get importGroupKindCombo => '组合组';
  @override
  String importGroupSummary(String kindLabel, int count, String lines) =>
      '$kindLabel，共 $count 行：第 $lines 行';
  @override
  String get importGroupMemberSkipHint => '组内其余行（含仅缺项的行）会随整组一起跳过';
  @override
  String get importIssueDetails => '详情';
  @override
  String importIssueReasonDetail(String reason) => '说明：$reason';
  @override
  String get importIssueReasonUnavailable => '暂无说明';
  @override
  String get importSkipAllHint => '请取消导入或确认跳过全部坏行/整组';
  @override
  String get importConfirmImport => '确认导入';
  @override
  String get importConfirmSkipImport => '确认跳过并导入';
  @override
  String get importMissingTruncatedNotice => '需要处理的缺失项超过 200，请先处理或整张拒绝导入';
  @override
  String importMissingSectionTitle(int count) => '需要处理的缺失项（$count）';
  @override
  String importMissingGroupHeader(String kindLabel, int count) =>
      '$kindLabel（$count）';
  @override
  String importMissingKindName(String kind) => switch (kind) {
    'account' => '账户',
    'group' => '大类',
    'category' => '小类',
    'member' => '成员',
    'currency' => '币种',
    _ => kind,
  };
  @override
  String importMissingItemTitle(String kindLabel, String name) =>
      '$kindLabel：$name';
  @override
  String importMissingTypeLabel(String type) => '类型：$type';
  @override
  String importMissingParentGroup(String name) => '归属大类：$name';
  @override
  String get importMissingActionMap => '映射到现有';
  @override
  String get importMissingActionCreate => '按默认属性新建';
  @override
  String get importMissingAmbiguousHint => '存在重名，请选一个现有项';
  @override
  String get importMissingCurrencyHint => '币种只能映射到现有项；没有可选项时请先到币种管理补建再重试';
  @override
  String importMissingNameConflict(String groups) {
    final list = groups.trim();
    if (list.isEmpty) return '与其它大类下的小类同名，请改用不同名称';
    return '与其它大类下的小类同名（涉及：$list），请改用不同名称';
  }

  @override
  String get importConflictNameRequired => '请改用与原来不同的名称';
  @override
  String get importConflictCreateNameDuplicate => '这一批里还有同名的新建小类，请换一个名字';
  @override
  String get importMissingCreateName => '新建名称';
  @override
  String get importMissingAccountType => '账户类型';
  @override
  String get importMissingAccountIcon => '图标（选填）';
  @override
  String get importMissingAccountDefaultsHint => '默认期初 0、主币种、排在账户末尾';
  @override
  String get importMissingIncompleteHint => '请先处理全部缺失项';
  @override
  String importMissingCandidateOrdinal(int index) => '候选 $index';
  @override
  String get importRejectedNoWrite => '导入未完成，未写入任何数据';
  @override
  String get importRepreflight => '重新预检';
  @override
  String get accountInitImportTitle => '导入账户初始化清单';
  @override
  String get accountInitImportHint => '建立账户类型、期初与信用卡额度';
  @override
  String get accountInitExportTitle => '导出账户初始化清单';
  @override
  String get accountInitExportHint => '按清单格式导出当前账本账户';
  @override
  String get accountInitReviewTitle => '账户初始化审阅';
  @override
  String get accountInitChecking => '正在检查账户清单';
  @override
  String get accountInitApplying => '正在应用账户清单';
  @override
  String get accountInitExporting => '正在导出账户清单';
  @override
  String accountInitTargetBook(String bookName) => '将应用到：$bookName';
  @override
  String get accountInitConfirmTarget => '我已确认应用到当前账本';
  @override
  String accountInitTotalCount(int count) => '总账户数：$count 个';
  @override
  String accountInitCreateCount(int count) => '新建：$count 个';
  @override
  String accountInitKeepCount(int count) => '保持不动：$count 个';
  @override
  String accountInitUpdateCount(int count) => '可更新：$count 个';
  @override
  String accountInitInvalidCount(int count) => '问题行：$count 行';
  @override
  String accountInitItemsTitle(int count) => '账户清单（$count）';
  @override
  String accountInitItemLine(int line) => '第 $line 行';
  @override
  String get accountInitActionCreate => '新建';
  @override
  String get accountInitActionKeep => '保持不动';
  @override
  String get accountInitActionUpdate => '可更新';
  @override
  String accountInitCurrency(String code) => '币种：$code';
  @override
  String accountInitOpeningLabel(String amount) => '期初：$amount';
  @override
  String accountInitLimitLabel(String amount) => '信用卡额度：$amount';
  @override
  String get accountInitNone => '无';
  @override
  String accountInitBillingDay(int day) => day <= 0 ? '账单日：无' : '账单日：$day';
  @override
  String accountInitRepayDay(int day) => day <= 0 ? '还款日：无' : '还款日：$day';
  @override
  String accountInitIncludeInNet(bool include) =>
      '计入净资产：${include ? '是' : '否'}';
  @override
  String get accountInitOpeningIgnored => '已有账户：期初不修改';
  @override
  String get accountInitUpdateExisting => '更新此账户属性';
  @override
  String get accountInitInvalidNotice => '清单有错误，修正源文件后重新导入';
  @override
  String get accountInitEmptyNotice => '清单里没有账户，无法导入';
  @override
  String get accountInitSequentialHint =>
      '先导入账户初始化清单，再导入标准流水；账户清单单独提交，不会和流水合并在一起';
  @override
  String get accountInitApply => '确认应用账户';
  @override
  String get accountInitResultTitle => '账户初始化已完成';
  @override
  String accountInitResultSummary(int created, int updated, int kept) =>
      '新建 $created，更新 $updated，保持不动 $kept';
  @override
  String accountInitResultTotal(int total) => '清单共 $total 个账户';
  @override
  String accountInitDone(int created, int updated, int kept) =>
      '账户清单已应用：新建 $created，更新 $updated，保持不动 $kept';
  @override
  String get accountInitRejected => '清单有错误，未写入任何账户';
  @override
  String accountInitExportDone(int accounts) => '已导出 $accounts 个账户';
  @override
  String get accountInitExportFailed => '导出账户清单失败，请重试';
  @override
  String get accountInitErrVersionUnsupported => '此文件需要新版 Rstar，请升级后再导入';
  @override
  String get accountInitErrExportDuplicateName => '有同名存活账户，请先到账户管理改名或合并后再导出';
  @override
  String get accountInitErrExportForeignCurrency =>
      '有非账本主币的存活账户，请先到账户管理删除或停用后再导出';
  @override
  String get accountInitErrPreflightStale => '文件已变化，请重新预检后再确认';
  @override
  String get accountInitErrUpdateSelectionInvalid => '更新选择已无效，请重新预检后再确认';
  @override
  String get accountInitErrInvalidHeader => '清单表头或格式不正确，请使用账户初始化清单模板';
  @override
  String get accountInitErrInvalidUtf8 => '文件不是有效的 UTF-8 文本';
  @override
  String get accountInitErrTooManyRows => '清单账户行数超过上限，请拆分后分批导入';
  @override
  String get accountInitErrInvalidCsv => '文件不是有效的 CSV 文本';
  @override
  String get accountInitErrIo => '无法读取文件，请检查文件是否仍可访问';
  @override
  String get accountInitErrNameInvalid => '账户名称无效（不能为空或包含非法字符）';
  @override
  String get accountInitErrDupInFile => '清单里有重复的账户名称，请改名或删除重复行';
  @override
  String get accountInitErrTypeInvalid => '账户类型无效，请使用模板里的中文类型';
  @override
  String get accountInitErrIconTooLong => '账户图标太长（最多 64 个字符）';
  @override
  String get accountInitErrCurrencyInvalid => '币种必须是当前账本的主币';
  @override
  String get accountInitErrOpeningInvalid => '期初余额格式或数值无效';
  @override
  String get accountInitErrLimitInvalid => '信用卡额度无效';
  @override
  String get accountInitErrBillingDateInvalid => '账单日无效（应为 0 或 1 到 31）';
  @override
  String get accountInitErrRepayDateInvalid => '还款日无效（应为 0 或 1 到 31）';
  @override
  String get accountInitErrFieldNotAllowed => '该账户类型不支持填写这项属性';
  @override
  String get accountInitErrIncludeInNetInvalid => '“计入净资产”只能填是、否或留空';
  @override
  String get accountInitErrAmbiguous => '账本里有多个同名存活账户，请先改名或合并';
  @override
  String get accountInitErrColumnCount => '列数与模板不一致';
  @override
  String get accountInitErrGeneric => '账户初始化失败，请检查清单后重试';
  @override
  String get exportNeedsNewRstar => '此文件需新版 Rstar';
  @override
  String get exportNoticesTitle => '导出提示';
  @override
  String exportNoticeFormat(String version) => '格式版本：$version';
  @override
  String exportNoticeFile(String name) => '文件：$name';
  @override
  String get exportV2ReasonsTitle => '使用新版格式的原因';
  @override
  String get exportV2ReasonUnknown => '含新版格式专属内容，文件将使用新版格式';
  @override
  String get exportWarningsTitle => '提示事项';
  @override
  String exportWarningCount(int count) => '影响 $count 行/组';
  @override
  String get exportWarningUnknown => '有部分内容可能无法完整保留，请留意';
  @override
  String get exportIssuesTruncatedNotice => '还有更多提示未显示';
  @override
  String get exportNotReimportable => '此文件可能无法完整重导';
  @override
  String get exportCopyNotice => '复制提示';
  @override
  String get exportNoticeCopied => '已复制提示';

  @override
  String get photoImportTitle => '导入带图片的账单包（ZIP）';
  @override
  String get photoImportHint => '账单和图片，可补图到已有账单';
  @override
  String get photoImportProbing => '正在检查图文包…';
  @override
  String get photoImportConfirmTitle => '确认导入图文包';
  @override
  String photoImportPhotosLine(int photos, String size) =>
      '包内图片：$photos 张（解压约 $size）';
  @override
  String get photoImportTargetTitle => '匹配到既有账单批次';
  @override
  String photoImportTargetLine(String file, String time, int rows) =>
      '源文件：$file · 导入时间：$time · 总行数：$rows 行';
  @override
  String photoImportSpaceLine(String available, String required) =>
      '可用空间：$available · 需要：$required';
  @override
  String get photoImportPrivacy =>
      '图片会保存在本机；如果已开启云盘照片同步，可能按现有设置上传。导入前可在设置中检查同步开关。包内图片可能含 EXIF/GPS 信息，App 不会自动移除。';
  @override
  String get photoImportNewBatchNote => '作为新账单导入会新增一批明细，可能产生重复账目。';
  @override
  String get photoImportSupplementAction => '补图到该批次';
  @override
  String get photoImportNewAction => '导入为新账单';
  @override
  String get photoImportNewDuplicateAction => '作为新账单导入（新增重复明细）';
  @override
  String photoSupplementConflict(int conflictRows, int invalidImgRows) =>
      '其中 $conflictRows 行已有图片，$invalidImgRows 行图片记录异常（无法读取图片记录），本包不能用于补图，可取消或作为新账单导入。';
  @override
  String get photoSupplementConflictFallback =>
      '目标账单已有图片或图片记录异常，本包不能用于补图；可取消或作为新账单导入。';
  @override
  String get photoSupplementInvalidPosition => '位置未知（图片记录损坏）';
  @override
  String get photoImportConflictListTitle => '已有图片的冲突行';
  @override
  String get photoImportConflictTruncated => '仅列前 200 行';
  @override
  String photoImportConflictRowLine(int row, int photos) =>
      '第 $row 行 · 已有 $photos 张图片';
  @override
  String get photoImportRunning => '正在导入图文包…';
  @override
  String get photoImportCanceling => '正在取消…';
  @override
  String get photoImportFinalizing => '正在完成写入，不能取消';
  @override
  String get photoImportCancel => '取消导入';
  @override
  String get photoImportCanceled => '已取消导入，未写入任何改动';
  @override
  String get photoImportDoneState => '已完成';
  @override
  String get photoImportFailedState => '失败';
  @override
  String photoImportProgressPhotos(int done, int total) =>
      '处理图片 $done/$total 张';
  @override
  String photoImportProgressRows(int done, int total) => '处理流水 $done/$total 行';
  @override
  String photoImportFullSuccess(int imported) => '导入成功：$imported 条流水';
  @override
  String photoImportPartialSuccess(int imported, int skipped) =>
      '部分导入成功：$imported 条，跳过 $skipped 行';
  @override
  String photoImportNothingImported(int skipped) => '未导入任何流水：跳过 $skipped 行';
  @override
  String get photoImportResultTitle => '导入结果';
  @override
  String photoImportPhotosLinked(int linked, int written, int reused) =>
      '图片：挂接 $linked 张（新写入 $written，复用 $reused）';
  @override
  String get photoImportSupplementDoneTitle => '补图完成';
  @override
  String photoImportSupplementResult(int affectedRows, int linked) =>
      '已为 $affectedRows 行补上图片，共挂接 $linked 张';
  @override
  String photoImportSupplementTargetMeta(String file, String time, int rows) =>
      '目标批次：$file · $time · $rows 行';
  @override
  String get photoImportSupplementUndoButton => '撤销本次补图';
  @override
  String photoUndoConfirm(int affectedRows) =>
      '会移除本次补上的 $affectedRows 行图片；未被其他记录引用的图片文件会从 App 删除；撤销记录会保留供审计。';
  @override
  String photoImportUndoDone(
    int affectedRows,
    int removedKeys,
    int removedFiles,
  ) =>
      '已撤销补图：影响 $affectedRows 行，移除 $removedKeys 个图片引用，删除 $removedFiles 个无引用图片文件';
  @override
  String get photoImportUndoProtected => '为保护你后来修改的内容，本次未撤销';
  @override
  String get photoImportUndoNoRecords => '该批次没有补图记录';
  @override
  String get photoImportAuditTitle => '补图记录';
  @override
  String get photoImportAuditStatusActive => '未撤销';
  @override
  String photoImportAuditStatusUndone(String time) => '已撤销于 $time';
  @override
  String photoImportAuditRecordLine(String time, int rows, String file) =>
      '$time · 影响 $rows 行 · $file';
  @override
  String get photoImportAuditUndoAction => '撤销这次补图';
  @override
  String get photoImportDuplicateExistingTitle => '该账单已导入过';
  @override
  String photoImportDuplicateExistingLine(String file, String time, int rows) =>
      '既有批次：$file · $time · 共 $rows 行';
  @override
  String get photoImportDuplicateChooseSupplement => '为既有批次补图';
  @override
  String get photoImportDuplicateChooseNew => '作为新账单导入（新增重复明细）';
  @override
  String get photoImportFallbackConflictTitle => '无法补图';
  @override
  String get photoImportCleanupAction => '清理导入残留图片';
  @override
  String photoImportCleanupDone(int removed) => '已清理 $removed 个导入残留';
  @override
  String get photoImportCleanupFailed => '清理导入残留失败，请稍后重试';
  @override
  String get photoImportSpaceInsufficient => '可用空间不足，无法导入这个图文包';

  @override
  String get photoExportPackageTitle => '导出带图片的账单包（ZIP）';
  @override
  String get photoExportPackageHint => '账单和图片，可再次导入';
  @override
  String get photoExportProbing => '正在检查可导出内容…';
  @override
  String get photoExportConfirmTitle => '确认导出图文包';
  @override
  String get photoExportScopeTitle => '导出范围';
  @override
  String get photoExportScopeBody => '当前账本全部业务流水（不含回收站、系统对账行和退款系统行）';
  @override
  String photoExportRows(int rows) => '业务流水：$rows 条';
  @override
  String photoExportPhotosSummary(int referenced, int included) =>
      '图片引用：$referenced 张 · 可放入：$included 张';
  @override
  String photoExportSkippedSummary(int missing, int unsupported, int invalid) =>
      '跳过：缺图 $missing · 不可打包 $unsupported · 记录损坏 $invalid';
  @override
  String photoExportSpaceLine(String available, String required) =>
      '导出临时卷可用：$available · 需要：$required';
  @override
  String get photoExportAction => '导出图文包';
  @override
  String get photoExportRunning => '正在导出图文包…';
  @override
  String get photoExportCanceling => '正在取消…';
  @override
  String get photoExportFinalizing => '正在完成写入，不能取消';
  @override
  String get photoExportCancel => '取消导出';
  @override
  String get photoExportCanceled => '已取消导出，没有生成文件';
  @override
  String photoExportProgressPhotos(int done, int total) =>
      '处理图片 $done/$total 张';
  @override
  String photoExportProgressRows(int done, int total) => '处理流水 $done/$total 行';
  @override
  String get photoExportLimitExceeded =>
      '导出内容超过单包上限：清单超过 1 MiB、跳过项超过 5,000，或整包行数/字节超限，没有生成文件。请减少账目或先补回缺失图片后重试；可用 .rstar 备份保存超限账本。';
  @override
  String get photoExportNoLedgerRows => '无业务流水可导出';
  @override
  String get photoExportMismatch => '导出参数已过期，请重新导出';
  @override
  String get photoExportResultTitle => '导出结果';
  @override
  String get photoExportNoPhotos => '账单已导出（这本账没有图片）';
  @override
  String photoExportAllSkipped(int skipped) =>
      '账单已导出，图片 0 张，有 $skipped 张未放入（查看原因）';
  @override
  String photoExportDone(int included) => '账单已导出（放入 $included 张图片）';
  @override
  String get photoExportPartialNote => '部分图片未放入，原因见上';
  @override
  String get photoExportPrivacy =>
      'App 不会自动上传这个导出包；你选择保存到网盘或同步文件夹时，该位置可能按对应服务设置上传/备份。只想保留在本机请选本地文件夹。';
  @override
  String get photoExportSkippedSectionTitle => '未放入的图片';
  @override
  String photoExportMissingTitle(int count) => '缺图（$count）';
  @override
  String photoExportUnsupportedTitle(int count) => '不可打包（$count）';
  @override
  String photoExportInvalidTitle(int count) => '图片记录损坏（$count）';
  @override
  String photoExportSkipLine(
    int row,
    String position,
    String file,
    String reason,
  ) => '导出的第 $row 条流水 · $position · $file · $reason';
  @override
  String photoExportNthPhoto(int k) => '第 $k 张';
  @override
  String get photoExportUnknownFile => '图片';
  @override
  String photoExportReason(String reason) => switch (reason) {
    'missing_file' => '文件缺失',
    'unsupported_format' => '格式不支持',
    'photo_too_large' => '这张图片超过 8 MB，未放入导出包',
    'read_error' => '无法读取图片',
    'invalid_img_json' => '图片记录损坏',
    _ => '无法放入导出包',
  };
  @override
  String get photoExportSaveAction => '保存导出包';
  @override
  String get photoExportSaveAgain => '再选位置';
  @override
  String get photoExportRestart => '重新导出';
  @override
  String get photoExportSaved => '已保存到所选位置';
  @override
  String get photoExportNotSaved => '没有保存文件';
  @override
  String get photoExportSaveFailed => '保存失败，请再选位置或重新导出';
  @override
  String get photoExportTempKeptNote => '临时导出包会保留到离开本页或重新导出';
  @override
  String get skillDownloadTitle => '账单转换助手';
  @override
  String get skillLedgerConverterTitle => '账单转换 Skill';
  @override
  String get skillLedgerConverterHint => '用 AI 助手把其他软件导出的账单和图片整理成一键导入 ZIP 包';
  @override
  String skillSourcePreparing(String source) => '$source 链接准备中';
  @override
  String skillCopySource(String source) => '复制 $source 链接';
  @override
  String get skillLinkCopied => '链接已复制';
  @override
  String get skillLinkCopyFailed => '复制失败，请重试';
  @override
  String get skillCopyLink => '复制链接';
  @override
  String get autoRuleSkillTitle => '自动记账规则 Skill';
  @override
  String get autoRuleSkillDescription => '复制 GitHub 链接发给 AI 助手，就能帮你编写和检查自动记账规则';
  @override
  String autoRuleSkillVersion(String version) => '版本 $version';
  @override
  String get autoRuleSkillCopyGithub => '复制 GitHub 链接';
  @override
  String get autoRuleSkillCopied => 'GitHub 链接已复制';
  @override
  String get autoRuleSkillCopyFailed => '复制失败，请重试';
  @override
  String get photoImportExportUnknownError => '导出/导入失败，请稍后重试';
  @override
  String get photoDiagnosticsTitle => '详情/诊断信息';

  @override
  String photoImportError(String code) => switch (code) {
    'invalid_zip' => '这个文件不是有效的 ZIP 图文包',
    'encrypted_zip' => '不支持加密的 ZIP 图文包',
    'unsafe_path' => '包内包含不安全的路径，无法导入',
    'duplicate_entry' => '包内存在重复条目，无法导入',
    'file_too_large' => '包内文件超过大小上限',
    'too_many_entries' => '包内条目过多，超过导入上限',
    'package_too_large' => '图文包超过大小上限',
    'compression_ratio' => '包内图片压缩比例异常，已拒绝导入',
    'missing_ledger' => '包内缺少账单表',
    'multiple_ledgers' => '包内只能有一份账单表',
    'missing_manifest' => '包内缺少图片清单',
    'invalid_manifest_header' => '图片清单的表头不正确',
    'invalid_manifest_row' => '图片清单中有无法识别的行',
    'row_out_of_range' => '图片清单引用了不存在的账单行',
    'invalid_order' => '图片顺序不正确',
    'duplicate_mapping' => '图片清单中有重复映射',
    'missing_photo' => '包内缺少图片清单列出的图片',
    'orphan_photo' => '包内有未被账单引用的图片',
    'hash_mismatch' => '图片内容与清单校验不一致',
    'unsupported_photo_format' => '包含不支持的图片格式（仅支持 JPEG、PNG、WebP）',
    'too_many_photos' => '图片数量超过单包上限',
    'photo_too_large' => '这张图片超过 8 MB，无法导入',
    'no_ledger_rows' => '账单表没有可导入的流水',
    'invalid_current_generation' => '当前照片目录状态异常，请先打开账本后重试',
    'current_generation_changed' => '照片目录已切换，请重试导入',
    'photo_storage_error' => '保存图片失败，请检查存储空间后重试',
    'insufficient_space' => '可用空间不足，无法导入这个图文包',
    'canceled' => '已取消导入',
    'no_current_book' => '请先打开一个账本',
    'supplement_batch_not_found' => '补图要求账单文件与之前导入的原文件完全一致；重新转换/导出后的同名表可能无法补图',
    'supplement_batch_modified' => '目标批次已被改动，无法安全补图',
    'supplement_target_has_photos' => photoSupplementConflictFallback,
    'supplement_not_found' => '找不到这次补图记录',
    'supplement_already_undone' => '这次补图已经撤销',
    'supplement_cross_book' => '该补图记录属于其他账本，请切换到原账本后重试',
    'import_busy' => '已有图文包正在导入，请稍后再试',
    'session_not_found' => '导入会话不存在或已过期，请重试',
    'invalid_export_manifest' => '包内的导出清单格式不正确',
    'internal_error' => '导入失败，请稍后重试',
    _ => photoImportExportUnknownError,
  };

  @override
  String photoExportError(String code) => switch (code) {
    'book_not_found' => '找不到当前账本',
    'invalid_current_generation' => '当前照片目录状态异常，无法导出图片',
    'export_limit_exceeded' => photoExportLimitExceeded,
    'no_ledger_rows' => photoExportNoLedgerRows,
    'exported_at_mismatch' => photoExportMismatch,
    'insufficient_space' => '可用空间不足，无法生成导出包',
    'export_busy' => '已有图文包正在导出，请稍后再试',
    'session_not_found' => '导出会话不存在或已过期，请重新导出',
    'canceled' => '已取消导出',
    'export_write_error' => '写入导出包失败，请检查可用空间后重试',
    'internal_error' => '导出失败，请稍后重试',
    _ => photoImportExportUnknownError,
  };

  @override
  String get ledgerPackageErrInvalidZip => '这个文件不是有效的 ZIP 压缩包，无法导入';
  @override
  String get ledgerPackageErrEncryptedZip => '不支持带密码的 ZIP 压缩包';
  @override
  String get ledgerPackageErrUnsafePath => '包内包含不安全的路径，无法导入';
  @override
  String get ledgerPackageErrDuplicateEntry => '包内存在重复的文件条目，无法导入';
  @override
  String get ledgerPackageErrFileTooLarge => '包内文件超过大小上限';
  @override
  String get ledgerPackageErrTooManyEntries => '包内文件数量超过上限';
  @override
  String get ledgerPackageErrPackageTooLarge => '整个包超过大小上限';
  @override
  String get ledgerPackageErrCompressionRatio => '包内图片压缩比例异常，已拒绝导入';
  @override
  String get ledgerPackageErrMissingManifest => '这不是有效的 R星标准账单包，请确认压缩包来源';
  @override
  String get ledgerPackageErrInvalidManifest => '包内说明文件格式不正确';
  @override
  String get ledgerPackageErrInvalidPackageLayout => '包内文件结构不符合要求';
  @override
  String get ledgerPackageErrPackageVersionUnsupported =>
      '这个包由更高版本生成，请升级到最新版 R星记账后再导入';
  @override
  String get ledgerPackageErrEmptyPackage => '包内没有可导入的账户或流水';
  @override
  String get ledgerPackageErrMultipleLedgers => '包内只能包含一份流水表';
  @override
  String get ledgerPackageErrInvalidPhotosHeader => '图片清单的表头不正确';
  @override
  String get ledgerPackageErrInvalidPhotosRow => '图片清单中有无法识别的行';
  @override
  String get ledgerPackageErrRowOutOfRange => '图片清单引用了不存在的流水行';
  @override
  String get ledgerPackageErrInvalidOrder => '图片顺序不正确';
  @override
  String get ledgerPackageErrDuplicateMapping => '图片清单中有重复的对应关系';
  @override
  String get ledgerPackageErrMissingPhoto => '包内缺少清单中列出的图片';
  @override
  String get ledgerPackageErrOrphanPhoto => '包内有未在清单中使用的图片';
  @override
  String get ledgerPackageErrHashMismatch => '图片内容与清单中的校验值不一致';
  @override
  String get ledgerPackageErrUnsupportedPhotoFormat =>
      '包含不支持的图片格式（仅支持 JPEG、PNG、WebP）';
  @override
  String get ledgerPackageErrTooManyPhotos => '图片数量超过单包上限';
  @override
  String get ledgerPackageErrPhotoTooLarge => '这张图片超过 8 MB，无法导入';
  @override
  String get ledgerPackageErrPhotoRowNotAllowed => '该流水行不允许附带图片';
  @override
  String get ledgerPackageErrInvalidCurrentGeneration => '当前照片目录状态异常，请稍后重试';
  @override
  String get ledgerPackageErrCurrentGenerationChanged => '照片目录已切换，请重新导入';
  @override
  String get ledgerPackageErrPhotoStorageError => '保存图片失败，请检查存储空间后重试';
  @override
  String get ledgerPackageErrPreflightStale => '包文件已变化，请重新检查后再导入';
  @override
  String get ledgerPackageErrAccountKindUnresolved => '请为缺少类型的账户选择类型';
  @override
  String get ledgerPackageErrBlankFieldUnresolved => '请先处理缺少分类或账户的流水';
  @override
  String get ledgerPackageErrMissingItemUnresolved => '请先处理缺少的分类、账户或成员';
  @override
  String get ledgerPackageErrMissingItemChoiceInvalid => '缺项处理选项无效，请重新选择';
  @override
  String get ledgerPackageErrMissingItemAmbiguous => '有多项名称相近，请重新确认';
  @override
  String get ledgerPackageErrCreateNameDuplicate => '新建名称与已有项重名，请更换名称';
  @override
  String get ledgerPackageErrMissingItemConflict => '缺项处理方式相互冲突，请重新选择';
  @override
  String get ledgerPackageErrCategoryParentUnresolved => '请先确定缺少小类的所属大类';
  @override
  String get ledgerPackageErrTooManyMissingItems => '缺少的项过多，请先整理后再导入';
  @override
  String get ledgerPackageErrSkipSelectionInvalid => '跳过行的选择无效，请重新选择';
  @override
  String get ledgerPackageErrSkipLineNotInvalid => '只能跳过有问题的行，请重新选择';
  @override
  String get ledgerPackageErrSkipGroupIncomplete => '相关行需要一起跳过，请重新选择';
  @override
  String get ledgerPackageErrTooManyInvalidRows => '有问题的行过多，无法一次导入';
  @override
  String get ledgerPackageErrNoValidRows => '没有可导入的有效流水';
  @override
  String get ledgerPackageErrSupplementBatchNotFound => '找不到与原文件一致的导入批次，无法补图';
  @override
  String get ledgerPackageErrSupplementBatchModified => '目标批次已被改动，无法安全补图';
  @override
  String get ledgerPackageErrSupplementTargetHasPhotos => '目标批次已有图片，不能覆盖补图';
  @override
  String get ledgerPackageErrInsufficientSpace => '可用空间不足，请清理后重试';
  @override
  String get ledgerPackageErrCanceled => '已取消';
  @override
  String get ledgerPackageErrNoCurrentBook => '请先打开一个账本';
  @override
  String get ledgerPackageErrBookNotFound => '找不到当前账本';
  @override
  String get ledgerPackageErrImportBusy => '已有导入任务进行中，请稍后再试';
  @override
  String get ledgerPackageErrExportBusy => '已有导出任务进行中，请稍后再试';
  @override
  String get ledgerPackageErrSessionNotFound => '任务不存在或已过期，请重试';
  @override
  String get ledgerPackageErrExportLimitExceeded =>
      '导出内容超过单包上限，没有生成文件。请减少账目或先补回缺失图片后重试';
  @override
  String get ledgerPackageErrExportedAtMismatch => '导出参数已过期，请重新导出';
  @override
  String get ledgerPackageErrExportWriteError => '写入导出包失败，请检查可用空间后重试';
  @override
  String get ledgerPackageErrInternalError => '导入或导出失败，请稍后重试';

  @override
  String get currencyLoading => '加载币种…';
  @override
  String get currencyLoadingSemantics => '正在加载币种';
  @override
  String get currencyDisplayLoadFailed => '币种加载失败';
  @override
  String get currencyRetry => '重试';
  @override
  String currencyConvertedSemantics(String amount, String code) =>
      '折合 $amount $code';
  // ---- 通用选择器（UI-02） ----
  @override
  String get searchCategoryHint => '搜索分类';
  @override
  String get noMatchingCategory => '没有匹配分类';
  @override
  String get clearSearch => '清除搜索';
  @override
  String get noCategoriesInGroup => '还没有分类';
  @override
  String get duplicateCategoryName => '已有同名分类';
  @override
  String newCategoryUnder(String group) => '在「$group」下新建二级分类';

  @override
  String get autoMasterSwitchTitle => '应用内总开关';
  @override
  String get autoMasterSwitchSubtitle => '关闭后不再识别和记录支付';
  @override
  String get autoEntryTitle => '通知栏总开关';
  @override
  String get autoEntrySubtitle => '隐藏通知栏卡片和快捷入口\n不影响自动记账';
  @override
  String get autoNotificationSectionTitle => '通知与快捷入口';
  @override
  String get autoSwitchTitle => '自动记账';
  @override
  String get autoSwitchSubtitle => '关闭后不再识别和记录支付';
  @override
  String get autoStatusRunning => '运行中';
  @override
  String get autoStatusPaused => '已暂停';
  @override
  String get autoStatusOff => '已关闭';
  @override
  String get autoStatusPause => '暂停';
  @override
  String get autoStatusResume => '恢复';
  @override
  String get autoStatusHint => '暂停只停止新识别，草稿仍可确认';
  @override
  String get autoPermissionWarning => '未授权 · 点按去开启';
  @override
  String get autoNotificationPermissionTitle => '通知权限';
  @override
  String get autoChannelWarning => '已关闭 · 点按去开启';
  @override
  String get autoNotificationChannelTitle => '通知渠道';
  @override
  String get autoEntryOffTitle => '通知栏卡片已关闭';
  @override
  String get autoEntryOffBody =>
      '自动记账仍会继续工作，但系统在内存紧张时可能回收后台服务。'
      '建议在「设置 → 应用 → R星记账 → 省电策略/自启动」里允许它后台运行。';
  @override
  String get autoEntryNeedService => '开启无障碍服务后卡片才会出现';
  @override
  String get autoServiceStateTitle => '系统无障碍服务';
  @override
  String get autoServiceWaiting => '已授权，等待系统连接服务（返回桌面再进入应用通常即可）';
  @override
  String get autoServiceOpenDetail => '打开无障碍服务详情';
  @override
  String get autoStatsTitle => '自动入账统计';
  @override
  String autoDraftCount(int count) => '$count 条待确认';
  @override
  String autoSavedCount(int count) => '$count 条记录';
  @override
  String get autoSaveFailed => '设置未保存，请重试';
  @override
  String get autoActionFailed => '操作未完成，请重试';
  @override
  String get autoPreviewNeedService => '开启无障碍服务后才能预览';
  @override
  String get autoDiagEntry => '诊断';
  @override
  String get autoDiagEntryHint => '系统状态、应用结果与日志';
  @override
  String get autoDiagTitle => '自动记账诊断';
  @override
  String get autoDiagSystemTitle => '系统状态';
  @override
  String get autoDiagAccessibilityEnabled => '无障碍：已启用';
  @override
  String get autoDiagAccessibilityRunning => '无障碍：运行中';
  @override
  String get autoDiagAccessibilityTool => '无障碍：系统工具位';
  @override
  String get autoDiagYes => '是';
  @override
  String get autoDiagNo => '否';
  @override
  String get autoDiagUnknown => '未知';
  @override
  String get autoDiagGoSettings => '去设置';
  @override
  String get autoDiagNotificationEnabled => '通知使用权';
  @override
  String get autoDiagNotificationConnected => '监听连接';
  @override
  String get autoDiagKeepalive => '前台保活';
  @override
  String get autoDiagReconnects => '重连次数';
  @override
  String get autoDiagNotAttempted => '未尝试';
  @override
  String get autoDiagSuccess => '成功';
  @override
  String get autoDiagFailure => '失败';
  @override
  String get autoDiagRecentTitle => '最近自动账单与草稿';
  @override
  String get autoDiagRecentEmpty => '暂无自动账单或草稿';
  @override
  String get autoDiagSourceSaved => '自动';
  @override
  String get autoDiagSourceDraft => '草稿';
  @override
  String get autoDiagAppsTitle => '按应用统计';
  @override
  String get autoDiagNoEvent => '—';
  @override
  String autoDiagAppStats(int events, String time, String result) =>
      '事件 $events · 最近 $time · 结果 $result';
  @override
  String get autoResultNotRecognized => '未识别';
  @override
  String get autoResultStored => '已入账';
  @override
  String get autoResultDrafted => '已建草稿';
  @override
  String get autoResultDuplicate => '判重';
  @override
  String get autoResultDisabled => '禁用';
  @override
  String get autoResultSkippedTransfer => '转账跳过';
  @override
  String autoResultUnknown(int code) => '未知结果码（$code）';
  @override
  String get autoDiagExport => '导出诊断日志';
  @override
  String get autoDiagExportPrivacy => '日志只含包名、计数、结果码与关键词命中，不含页面文本';
  @override
  String get autoDiagExportDone => '诊断日志已导出';
  @override
  String get autoDiagExportFailed => '导出失败，请重试';
  @override
  String get autoDiagExportNoLog => '暂无日志';
  @override
  String get autoDiagExportSaveFailed => '保存未完成';

  @override
  String get summaryIncome => '收入';
  @override
  String get summaryExpense => '支出';
  @override
  String get summaryBalance => '结余';
  @override
  String get summaryNet => '净额';
  @override
  String get moreActions => '更多';
  @override
  String get batchMoreTooltip => '更多';
  @override
  String get batchActionsTitle => '批量操作';
  @override
  String get batchGroupEdit => '编辑';
  @override
  String get batchGroupStructure => '结构与复制';
  @override
  String get batchGroupBooks => '账本';
  @override
  String get batchMergeNeedsTwo => '至少选 2 笔';
  @override
  String get batchSplitNeedsOne => '仅可选 1 笔';
  @override
  String get batchManage => '批量管理';
  @override
  String get batchSetRemark => '修改备注';
  @override
  String get batchLink => '加入关联';
  @override
  String get batchCheck => '标记已核对';
  @override
  String get linkTitle => '关联';
  @override
  String get newLink => '新建关联';
  @override
  String get noLinks => '暂无关联';
  @override
  String get linksIntro => '关联只是把几笔账目归到同一个组名，不改变金额或余额';
  @override
  String get linksStep1 => '① 去「明细列表」勾选几笔账目';
  @override
  String get linksStep2 => '② 点「加入关联」';
  @override
  String get linksStep3 => '③ 选已有组或新建组';
  @override
  String get goToDetails => '去明细列表';
  @override
  String get linkCreatedTitle => '已创建关联';
  @override
  String linkCreatedHint(String name) =>
      '已创建「$name」。到明细列表勾选账目后点「加入关联」，选这个组就能加进去。';
  @override
  String get linkDetailsEmptyHint => '这个组里还没有账目。到明细列表勾选账目后点「加入关联」，选这个组就能加进去。';
  @override
  String batchLinkHint(int count) => '选择已有分组，或输入名称新建一个，选中的 $count 笔账目会加入该分组';
  @override
  String get emptyFilteredDetails => '当前条件下没有记录';
  @override
  String get clearConditions => '清除条件';
  @override
  String get clearFilters => '清除筛选';
  @override
  String get recentSearchTitle => '最近备注';
  @override
  String get searchHistoryTitle => '最近搜索';
  @override
  String get savedFilters => '常用筛选';
  @override
  String get saveFilter => '保存筛选';
  @override
  String get filterName => '方案名称';
  @override
  String get msgFilterNameEmpty => '请输入方案名称';
  @override
  String get msgFilterEmpty => '请先设置筛选条件';
  @override
  String get filterSaved => '筛选方案已保存';
  @override
  String get msgDeleteFilterConfirm => '删除该筛选方案？';
  @override
  String get moreConditions => '更多条件';
  @override
  String get amountRangeInvalid => '最低金额不能高于最高金额';
  @override
  String applyFilterCount(int count) => '查看 $count 笔';
  @override
  String get calendarTitle => '日历';
  @override
  String get calendarNoDetails => '当天没有记录';
  @override
  String get calendarHeatmapHint => '颜色越深支出越多';
  @override
  String get calendarBackToToday => '回到今天';
  @override
  String weekdayShort(int index) =>
      const <String>['一', '二', '三', '四', '五', '六', '日'][index.clamp(0, 6)];

  @override
  String get homeRecent => '最近记录';
  @override
  String get homeAllDetails => '全部明细';
  @override
  String get homeSetBudget => '设置本月预算';
  @override
  String get manageBooks => '管理账本';
  @override
  String get addBook => '新增账本';

  // ---- 报表（UI-08） ----
  @override
  String get reportSelectPeriod => '选择期间';
  @override
  String reportMonthOnly(int month) => '$month月';
  @override
  String reportPeriodYearTitle(int year) => '$year年';
  @override
  String reportPeriodMonthTitle(int year, int month) => '$year年$month月';
  @override
  String get reportCompareWithPrev => '较上期';
  @override
  String get reportNoPrevExpense => '上期无支出';
  @override
  String get reportSameAsPrev => '与上期持平';
  @override
  String get reportExpenseBreakdown => '支出构成';
  @override
  String get reportIncomeBreakdown => '收入构成';
  @override
  String get dimAccount => '账户';
  @override
  String get reportEmptyCategory => '未设置分类';
  @override
  String get reportEmptyAccount => '未设置账户';
  @override
  String get reportUnknownItem => '已删除或未知项';
  @override
  String get reportOther => '其他';
  @override
  String get reportShowAll => '展开全部';
  @override
  String get reportCollapse => '收起';
  @override
  String get reportTrendTitle => '逐月趋势';
  @override
  String get reportCompareTitle => '收支对比';
  @override
  String get reportCompareBooks => '多账本对比';
  @override
  String get reportCompareBooksHint => '选择账本后按各自口径分别展示（不跨账本相加）';
  @override
  String get reportCompareMixedCurrencyNotice => '所选账本口径不同，数字不可直接比较';
  @override
  String get reportCompareBooksEmpty => '没有可对比的其他账本';
  @override
  String get reportCompareChoose => '选择账本';
  @override
  String get reportMonthNoteTitle => '本月小结';
  @override
  String get reportMonthNoteHint => '写几句这个月的收支感受…';
  @override
  String get reportMonthNoteSaved => '小结已保存';
  @override
  String get reportBalanceDiff => '收支差';
  @override
  String get reportDailyTitle => '每日支出';
  @override
  String get reportDailyEmpty => '本月暂无支出';
  @override
  String get reportViewDetails => '查看明细';
  @override
  String get reportAssetTitle => '资产构成';
  @override
  String get reportAssetTrendEmpty => '暂无可用的资产趋势';
  @override
  String get reportAllHidden => '已在自定义报表中隐藏全部卡片';
  @override
  String get reportGoSettings => '去设置';
  @override
  String get reportNoAccounts => '暂无账户';
  @override
  String get reportOpenAccounts => '查看账户';
  @override
  String get reportPresetTitle => '报表视角';
  @override
  String get reportPresetPersonal => '个人';
  @override
  String get reportPresetMerchant => '商家';
  @override
  String get merchantSales => '销售额';
  @override
  String get merchantRefunds => '退款额';
  @override
  String get merchantNetIncome => '净收入';
  @override
  String get merchantOrders => '笔数';
  @override
  String get merchantAov => '客单价';
  @override
  String get merchantRefundRate => '退款率';
  @override
  String get merchantNet => '净额';
  @override
  String get merchantIncomeRank => '收款分类';
  @override
  String get merchantNoIncome => '本期没有收入笔数';
  @override
  String get reportViewsTitle => '命名视图';
  @override
  String get reportViewSave => '保存当前视图';
  @override
  String get reportViewName => '视图名称';
  @override
  String get reportViewEmpty => '还没有命名视图；保存后可在设置里一键切换';
  @override
  String get reportViewApplied => '已应用视图';
  @override
  String get reportViewApply => '应用';

  // ==== ANCHOR_ZH_V5 （迁移卡在下方追加中文实现；保留本行） ====

  @override
  String get budgetSpentColumn => '已支出';
  @override
  String get budgetDailyAvailable => '日均可用';
  @override
  String get budgetOverspentBy => '已超出预算';
  @override
  String get budgetSetAction => '设置预算';
  @override
  String get budgetCategorySection => '分类预算';
  @override
  String get budgetNoCategory => '还没有分类预算';
  @override
  String get budgetAddCategory => '添加分类预算';
  @override
  String get budgetNoTotalYet => '本月还没有总预算';
  @override
  String budgetDaysLeft(int days) => '本期还剩 $days 天';
  @override
  String get budgetPeriodLabel => '账期';
  @override
  String get notSet => '未设置';
  @override
  String get cycleStatusOn => '已启用';
  @override
  String get cycleNeedsRebuild => '需重建';
  @override
  String get cycleNotScheduled => '未排定';
  @override
  String get cycleNoInstallment => '暂不支持分期计划';
  @override
  String get bxGoCreate => '去记一笔';
  @override
  String get bxViewPending => '查看待报销';

  @override
  String get pageNotAvailable => '当前版本暂未提供此功能';
  @override
  String get backToPrev => '返回';
  @override
  String purgeConfirmBody(String name) => '「$name」将被永久删除，且无法恢复。';
  @override
  String get backupFreqTitle => '备份频率';
  @override
  String get backupLastErrorTitle => '上次备份失败';
  @override
  String backupDetailCount(int count) => '$count 笔';
  @override
  String get backupFileInvalid => '文件不可用';
  @override
  String get cloudLocalTitle => '本地备份状态';
  @override
  String get cloudLocalHint => '本地备份与云盘上传彼此独立，一方成功不代表另一方已完成';
  @override
  String cloudLocalCount(int count) => '$count 份';
  @override
  String get cloudLastUpload => '云端最新备份';
  @override
  String get cloudAccountTitle => '云盘账号';
  @override
  String cloudDeleteConfirmBody(String name) => '云端备份「$name」将被删除，本应用无法撤回。';
  @override
  String get cloudOpenAuthFailed => '无法打开授权页';
  @override
  String get cloudNoLocalBackup => '本机没有可上传的备份';
  @override
  String get alipanNeedsReauth => '需要重新登录阿里云盘';
  @override
  String get alipanNeedsReauthHint => '登录状态已失效，自动同步已暂停；重新登录后恢复。';
  @override
  String get alipanReconnect => '重新登录';
  @override
  String get cloudOffline => '网络不可用';
  @override
  String get backupWifiConfirmationRequired => '当前在移动网络下，继续同步需要确认';
  @override
  String get backupWifiConfirmTitle => '当前为移动网络';
  @override
  String get backupWifiConfirmBody =>
      '已开启「仅 Wi-Fi 连接时云备份」，当前未连接免费 Wi-Fi。继续本次手动操作将消耗移动流量。';
  @override
  String get backupWifiConfirmContinue => '仍要上传';
  @override
  String get backupQuickSyncConflictTitle => '云端有新的备份';
  @override
  String get backupQuickSyncConflictBody => '云端备份与本机上次同步版本不同，请选择恢复云端或保留本机覆盖。';
  @override
  String get backupPasswordUnavailable => '备份密码不可用，请重新设置';
  @override
  String backupDbPhotoPrecheck(int referenced, int missing) =>
      '引用 $referenced 张照片，缺失 $missing 张；仅恢复账本，缺失照片不会自动补齐。';
  @override
  String get photoSyncTitle => '照片同步';
  @override
  String get photoSyncEnableHint => '被账单引用的照片会增量上传到阿里云盘';
  @override
  String photoSyncStatusSynced(int count) => '已同步 $count 张';
  @override
  String photoSyncStatusPending(int count) => '待传 $count 张';
  @override
  String photoSyncStatusPendingDelete(int count) => '待删 $count 张';
  @override
  String get photoSyncLastAt => '上次同步';
  @override
  String get photoSyncNever => '从未同步';
  @override
  String get photoSyncNow => '立即同步';
  @override
  String get photoSyncRunning => '正在上传';
  @override
  String get photoSyncDeleting => '正在删除';
  @override
  String photoSyncProgress(int done, int total, String bytes) =>
      '已传 $done/$total · $bytes';
  @override
  String get photoSyncFailed => '同步失败';
  @override
  String get photoSyncOfflineQueued => '当前离线，已排队，联网后继续';
  @override
  String get photoSyncDone => '照片同步完成';
  @override
  String get photoSyncFirstTitle => '开启照片同步';
  @override
  String get photoSyncFirstBody =>
      '照片会以明文上传到你的阿里云盘。从账单删除或解绑照片后，下次同步会删除云端对应文件；删除后本应用无法撤回，较早账本恢复时这些图片可能为空。其他账单仍引用的照片不会删除。';
  @override
  String get photoSyncFirstAgree => '同意并开启';
  @override
  String get photoSyncNeedConnect => '请先连接阿里云盘';
  @override
  String get photoSyncDeleteConfirmTitle => '确认删除云端照片';
  @override
  String photoSyncDeleteConfirmBody(int count, int total, String percent) =>
      '本轮将删除云端 $count 张照片（占已同步 $total 张的 $percent）。删除后本应用无法撤回；其他账单仍引用的照片不会删除。';
  @override
  String get photoSyncDeleteConfirm => '确认删除';
  @override
  String get photoRestoreTitle => '账本与照片恢复';
  @override
  String get photoRestoreHint =>
      '从云端取回整本账本（含全部明细）和照片；会整体替换本机账本与照片，恢复前校验哈希与引用集合。';
  @override
  String get cloudRestoreKindV5Rstar => 'v5 备份包';
  @override
  String get cloudRestoreKindLegacyRstar => '旧版备份包';
  @override
  String get photoRestoreEmpty => '云端没有可恢复的账本';
  @override
  String get photoRestoreLoading => '正在读取可恢复账本…';
  @override
  String get photoRestoreMetaMissing => '无 meta：照片状态未知';
  @override
  String photoRestoreDetails(int count) => '明细 $count 笔';
  @override
  String photoRestorePhotos(int count) => '照片 $count 张';
  @override
  String photoRestoreSize(String size) => '大小 $size';
  @override
  String get photoRestoreButton => '恢复';
  @override
  String get photoRestorePreviewTitle => '确认账本与照片恢复';
  @override
  String photoRestorePreviewBody(
    String name,
    int details,
    int photos,
    String size,
  ) =>
      '账本「$name」\n明细 $details 笔 · 照片 $photos 张 · $size\n恢复会整体替换本机账本与照片，并重建同步索引。';
  @override
  String get photoRestoreMissingTitle => '云端缺少照片';
  @override
  String photoRestoreMissingBody(int count, String sample) =>
      '云端缺少 $count 张被引用的照片：$sample。继续恢复会留下缺图，是否继续？';
  @override
  String get photoRestoreAllowMissing => '仍然恢复';
  @override
  String photoRestoreProgress(
    String phase,
    int done,
    int total,
    String bytes,
  ) => '恢复中：$phase $done/$total · $bytes';
  @override
  String get photoRestoreCommitting => '正在切换账本与照片…';
  @override
  String get photoRestoreDone => '恢复完成，已重建同步索引';
  @override
  String get photoRestoreFailed => '恢复失败';
  @override
  String get photoRestoreMissingMetaWarning =>
      '该账本没有 meta，照片状态未知；恢复后首轮只上传、不删除。';
  @override
  String get photoRestorePhaseLedger => '账本';
  @override
  String get photoRestorePhaseMeta => 'meta';
  @override
  String get photoRestorePhasePhotos => '照片';
  @override
  String get photoRestorePhaseCommit => '提交';
  @override
  String get importSourceTitle => '导入来源';
  @override
  String get importSourceLocalCsv => '本应用导出的 CSV 文件';
  @override
  String get importResultTitle => '上次导入结果';
  @override
  String get importResultFile => '文件';
  @override
  String importTotalRows(int count) => '共 $count 行';
  @override
  String importImportedRows(int count) => '成功 $count 笔';
  @override
  String importSkippedRows(int count) => '跳过 $count 行';
  @override
  String get importRowDetailsUnavailable => '目前只统计跳过行数，不提供逐行清单';
  @override
  String get exportResultTitle => '上次导出结果';
  @override
  String exportSavedFile(String name) => '已保存：$name';
  @override
  String get exportCancelled => '已取消保存';
  @override
  String get aboutLicenses => '开源许可';
  @override
  String get aboutLicensesHint => '查看随应用分发的第三方组件许可';
  @override
  String get aboutMaterialIcons => 'Material 图标许可';
  @override
  String get aboutMaterialIconsBody =>
      '本应用使用 Material Icons 图标，按 Apache License 2.0 授权使用。';

  // ---- 更新检查（A2） ----
  @override
  String get updateCheckTitle => '检查更新';
  @override
  String get updateCheckHint => '查询 GitHub 上的最新版本';
  @override
  String get updateChecking => '正在检查…';
  @override
  String get updateAvailableTitle => '发现新版本';
  @override
  String get updateUpToDate => '已是最新版本';
  @override
  String get updateDownload => '打开下载页';
  @override
  String get updateViewRelease => '查看 Release 页';
  @override
  String get updateLater => '下次提醒';
  @override
  String get updateSkipVersion => '忽略此版本';
  @override
  String get updateNotAutoInstalled => '更新不会自动安装，你可以稍后再处理。';
  @override
  String get updateAutoCheckTitle => '自动检查更新';
  @override
  String get updateAutoCheckSubtitle => '每天 09:00 与 16:00 检查；仅在应用打开时';
  @override
  String get updateAutoCheckBoundary =>
      '自动检查只在应用打开时进行（每天 09:00 与 16:00 两个检查点）；'
      '错过的检查会在下次打开时补查。';
  @override
  String updateIgnoredVersion(String version) => '已忽略 $version';
  @override
  String get updateOpenFailed => '未能打开浏览器，可复制以下链接：';
  @override
  String get updateOpenFailedTitle => '无法打开浏览器';
  @override
  String get updateCopyLink => '复制链接';
  @override
  String get updateLinkCopied => '链接已复制';
  @override
  String get updateUnknownTitle => '无法确定最新版本';
  @override
  String get updateNotesTitle => '更新说明';
  @override
  String updateNewVersion(String version) => '有新版本 $version';
  @override
  String updateVersionLine(String version) => '版本 $version';
  @override
  String updateSizeLine(String size) => '安装包大小：$size';
  @override
  String updateLastCheck(String reason) => '上次检查：$reason';
  @override
  String get updateReasonNetwork => '网络不可用';
  @override
  String get updateReasonRateLimited => '请求过于频繁';
  @override
  String get updateReasonBadResponse => '响应异常（可能需要登录 Wi-Fi）';
  @override
  String get updateReasonVersionUnknown => '无法识别当前版本';
  @override
  String get updateReasonNetworkDisabled => '联网总开关已关闭，未检查更新。可在「设置 → 联网控制」开启。';

  @override
  String get commonCategories => '常用分类';
  @override
  String get commonCategoryCount => '常用分类数量';
  @override
  String commonCategoryCountValue(int count) => '$count 个';
  @override
  String get allCategories => '全部分类';
  @override
  String get counterparty => '对方';

  @override
  String get settingsSectionLedger => '账本与记账';
  @override
  String get settingsSectionReport => '报表';
  @override
  String get settingsSectionGeneral => '通用';
  @override
  String get settingsReportCustomTitle => '自定义报表';
  @override
  String get settingsReportCustomSubtitle => '选择报表卡片与默认视图';
  @override
  String get reportCardSummary => '收支摘要';
  @override
  String get reportCardBudget => '本月预算';
  @override
  String get reportCardExpense => '支出构成';
  @override
  String get reportCardTrend => '逐月趋势';
  @override
  String get reportCardCompare => '收支对比';
  @override
  String get reportCardDaily => '每日支出';
  @override
  String get reportCardIncome => '收入构成';
  @override
  String get reportPeriodMode => '默认期间';
  @override
  String get reportPeriodMonth => '月度';
  @override
  String get reportPeriodYear => '年度';
  @override
  String get reportTrendMetric => '趋势指标';
  @override
  String get reportMetricExpense => '支出';
  @override
  String get reportMetricIncome => '收入';
  @override
  String get reportMetricBalance => '结余';
  @override
  String get reportTrendChart => '趋势图形';
  @override
  String get reportChartBar => '柱状';
  @override
  String get reportChartLine => '折线';
  @override
  String get reportTrendPoints => '趋势范围';
  @override
  String get reportMonths6 => '最近 6 个账单月';
  @override
  String get reportMonths12 => '最近 12 个账单月';
  @override
  String get reportMonths6Short => '近6个月';
  @override
  String get reportMonths12Short => '近12个月';
  @override
  String get reportBreakdownView => '构成视图';
  @override
  String get reportViewRank => '排行';
  @override
  String get reportViewDonut => '占比';
  @override
  String get reportPrefSaveFailed => '保存失败，已恢复原设置';

  @override
  String get fxErrorGeneric => '操作失败，请重试';
  @override
  String get fxErrorRateMissing => '缺少可用汇率，请手动设置汇率或联网刷新';
  @override
  String get fxErrorRateInvalid => '汇率格式或取值无效';
  @override
  String get fxErrorDecimalsUnsupported => '该币种不支持当前小数位设置（仅支持 0 或 2 位）';
  @override
  String get fxErrorDecimalsImmutable => '已有币种的小数位创建后不可修改';
  @override
  String get fxErrorAmountOverflow => '金额超出可换算范围';
  @override
  String get fxErrorCurrencyNotFound => '币种不存在或已删除';
  @override
  String get fxErrorCurrencyDisabled => '该币种已停用';
  @override
  String get fxErrorCurrencyReadOnly => '人民币为只读基准币，不可修改';
  @override
  String get fxErrorCurrencyExists => '币种代码已存在';
  @override
  String get fxErrorCurrencyInvalid => '币种信息不完整或格式无效';
  @override
  String get fxErrorBookNotFound => '账本不存在或已删除';
  @override
  String get fxErrorLegacyAuditPending => '该旧非人民币账本待币种审计，当前只读';
  @override
  String get fxErrorInvalidUrl => '自托管地址无效：仅支持 HTTPS 基础地址，且不能包含查询参数或片段';
  @override
  String get fxErrorConsentRequired => '请先同意联网汇率隐私说明后再开启';
  @override
  String get fxErrorConsentVersion => '隐私同意版本不受支持';
  @override
  String get fxErrorNetwork => '网络请求失败，请检查网络或稍后重试';

  @override
  String get fxRateSourceBase => '基准币';
  @override
  String get fxRateSourceManual => '手动';
  @override
  String get fxRateSourceFrankfurter => 'Frankfurter';
  @override
  String get fxRateSourceEcb => 'ECB';
  @override
  String get fxRateSourceCross => '交叉';
  @override
  String get fxRateSourceLegacy => '旧版';
  @override
  String get fxRateSourceUnknown => '未知来源';

  @override
  String get fxCurrencyEditTitle => '编辑币种';
  @override
  String get fxCurrencySymbol => '符号';
  @override
  String get fxCurrencyDecimals => '小数位';
  @override
  String get fxCurrencyDecimalsHint => '仅支持 0 或 2 位小数；3 位小数币种暂不支持';
  @override
  String get fxCurrencyEnabled => '启用';
  @override
  String get fxCurrencyAuto => '自动更新汇率';
  @override
  String get fxCurrencySort => '排序';
  @override
  String get fxCurrencySortHint => '数值越小越靠前；编辑时 0 表示保持现有排序';
  @override
  String get fxCurrencyInvalidCode => '代码须为 3 位大写字母';
  @override
  String get fxCurrencyInvalidName => '名称不能为空且不超过 32 个字符';
  @override
  String get fxCurrencyInvalidSymbol => '符号不能超过 4 个字符';
  @override
  String get fxCurrencyInvalidSort => '排序须为非负整数';
  @override
  String get fxCurrencyInvalidRate => '请输入有效汇率，例如 7.1234';
  @override
  String get fxCurrencyDecimalsImmutable => '已有币种创建后不可修改小数位';
  @override
  String get fxCurrencySavedDecimalsLocked => '币种已创建，小数位不可再修改';
  @override
  String get fxCurrencyDecimalsUnknownHint =>
      '旧币种无法确认真实小数位，不能用于新选择或新记账，仅可编辑元数据';
  @override
  String get fxCurrencyDecimalsUnknownBadge => '小数位未知';
  @override
  String get fxCurrencyDisabledBadge => '已停用';
  @override
  String get fxCurrencyReadOnly => '只读';
  @override
  String get fxCurrencyNoRate => '未设置汇率';
  @override
  String get fxManualRate => '手动汇率（1 单位 = CNY）';
  @override
  String get fxManualRateHint => '留空表示不修改；仅可输入数字与小数点';
  @override
  String get fxClearManualRate => '清除手动汇率';
  @override
  String get fxManualCleared => '已清除手动汇率';
  @override
  String get fxSettingsTitle => '联网汇率';
  @override
  String get fxEnabled => '开启联网汇率';
  @override
  String get fxConsentTitle => '隐私同意';
  @override
  String get fxConsentBody =>
      '联网汇率仅向汇率源发送所选币种代码，不会上传账本、金额或个人信息。来源：Frankfurter 与欧洲央行（ECB）。之后可随时在「设置 → 账本管理」里关闭或重新开启。';
  @override
  String get fxConsentAgree => '同意并开启';
  @override
  String get fxSelfHostUrl => '自托管汇率地址（可选）';
  @override
  String get fxSelfHostHint => '仅支持 https:// 基础地址，留空使用官方源';
  @override
  String get fxSourceOrder => '汇率源顺序';
  @override
  String get fxLastSync => '最近同步';
  @override
  String get fxNeverSynced => '尚未同步';
  @override
  String get fxRateExpired => '已过期';
  @override
  String get fxRefreshNow => '立即刷新';
  @override
  String get fxSyncCatalog => '同步币种目录';
  @override
  String get fxOfflineGuide => '离线或无法联网时仍可手动设置各币种汇率；联网恢复后会自动更新。';
  @override
  String get fxSyncSuccess => '汇率已刷新';
  @override
  String get fxNoRateCurrencies => '没有需要更新的外币';
  @override
  String get fxDisabled => '联网汇率已关闭';
  @override
  String fxCatalogMerged(int inserted, int updated, int skipped) =>
      '目录已同步：新增 $inserted，补全 $updated，跳过 $skipped';
  @override
  String get fxWheelTitle => '选择币种';
  @override
  String get fxWheelGroupCommon => '常用';
  @override
  String get fxWheelGroupRecent => '最近';
  @override
  String get fxWheelGroupAll => '全部';
  @override
  String get fxWheelSearchHint => '搜索币种代码或名称';
  @override
  String get fxWheelRecentEmpty => '暂无最近使用的币种';
  @override
  String get fxWheelEmpty => '没有可用币种';
  @override
  String get fxWheelCnyUnavailable => '非 CNY 主币账本暂不可选 CNY';
  @override
  String get fxWheelConfirm => '确定';
  @override
  String get fxRateLabel => '汇率';
  @override
  String get fxRateEstimated => '估算';
  @override
  String get fxManualRateAction => '手动设置汇率';

  // ---- 自动记账规则管理（ADR-0082 / 事项 61 M3） ----
  @override
  String get autoSystemStatusTitle => '系统授权与诊断';
  @override
  String get autoRulesEntry => '规则管理';
  @override
  String get autoRulesSectionTitle => '规则与支持应用';
  @override
  String get autoRulesEntrySummary => '应用规则、订阅与逐应用开关';
  @override
  String get autoRulesTitle => '自动记账规则管理';
  @override
  String get autoRulesTabApps => '应用';
  @override
  String get autoRulesTabSubscriptions => '订阅';
  @override
  String get autoRulesInstalledSection => '已安装';
  @override
  String get autoRulesNotInstalledSection => '未检测到安装';
  @override
  String get autoRulesNotInstalledTag => '未检测';
  @override
  String autoRulesSceneSummary(int total, int enabled) =>
      '$total 个场景 · 已启用 $enabled 个';
  @override
  String get autoRulesInstalledCheckFailed => '无法检测安装状态，请重试';
  @override
  String get autoRulesAppsTruncated => '应用数量超过 50 个，仅检测前 50 个';
  @override
  String get autoRulesEmpty => '暂无可管理的应用';
  @override
  String get autoRulesNoneAvailable => '当前没有可用规则，不会自动生成账单';
  @override
  String get autoRulesNoneAvailableDetail =>
      '系统采集开关只控制采集，自定义覆盖不会提供规则；请到订阅页导入规则包或获取官方规则。';
  @override
  String get autoRulesNoRuleSummary => '暂无可用规则';
  @override
  String get autoRulesOpenSubscriptions => '打开订阅';
  @override
  String autoRulesNoActiveBannerDisabled(int count) =>
      '你有 $count 个已停用订阅，可在订阅页重新启用';
  @override
  String get autoRulesUndetectedHint => '部分应用可能未授权可见，不代表未安装';
  @override
  String autoRulesAllScenesDisabled(String sourceName) =>
      '已关闭全部场景 · $sourceName';
  @override
  String autoRulesAppPaused(String detail) => '已暂停自动记账 · $detail';
  @override
  String get autoRulesAppPausedNoRules => '已暂停自动记账 · 暂无可用规则';
  @override
  String get autoRulesAppPartialDisabled => '部分客户端已暂停 · 切换开关将统一生效';
  @override
  String autoRulesSingleSourceSummary(
    int total,
    int enabled,
    String sourceName,
  ) => enabled > 0 && enabled < total
      ? '已启用 $enabled/$total 个场景 · $sourceName'
      : '$total 个场景 · $sourceName';
  @override
  String autoRulesMultiSourceSummary(int sources, int enabledScenes) =>
      '$sources 个来源 · 已启用 $enabledScenes 个场景';
  @override
  String get autoRulesPartialDisabledDetail => '部分客户端已关闭，切换开关将统一生效';
  @override
  String get autoRulesNoRuleDetailEmpty => '暂无适用于该应用的规则';
  @override
  String get autoRulesGoSubscriptions => '去订阅页添加规则';
  @override
  String get autoRulesViewSubscription => '查看订阅';
  @override
  String get autoRulesPriorityFallbackNote => '优先使用所选来源，匹配不到时自动回退其他已启用来源';
  @override
  String autoRulesSourceUnavailableFallback(String sourceName) =>
      '原优先来源 $sourceName 当前不可用，已自动回退。';
  @override
  String get autoRulesSourceUnavailableUnknown => '此前选择的优先来源当前不可用，已改用其他来源';
  @override
  String get autoRulesSourceVersionMatched => '版本已适配';
  @override
  String get autoRulesSourceVersionPending => '版本待确认';
  @override
  String get autoRulesSourceVersionIncompatibleHint => '版本不匹配';
  @override
  String autoRulesSourceShadowedValid(String clientName, String sourceName) =>
      '「$clientName」已单独优先使用「$sourceName」，不受此处默认设置影响';
  @override
  String autoRulesSourceShadowedStale(String clientName) =>
      '「$clientName」的单独来源设置已失效，当前按自动顺序生效';
  @override
  String get autoRulesClearShadowing => '清除单独设置';
  @override
  String get autoRulesClearStaleShadowing => '清除失效设置';
  @override
  String autoRulesVersionUnverified(String reference) =>
      '当前客户端版本待确认（参考已检测版本 $reference）';
  @override
  String get autoRulesVersionUnverifiedNoRef => '当前客户端版本待确认（未获取到已检测版本）';
  @override
  String get autoClientTaobao => '淘宝';
  @override
  String get autoClientTmall => '天猫';
  @override
  String get autoClientMeituan => '美团';
  @override
  String get autoClientDianping => '大众点评';
  @override
  String get autoClientMeituanOther => '美团（其余客户端）';
  @override
  String get autoClientJdJr => '京东金融';
  @override
  String get autoClientJdWaimai => '京东外卖';
  @override
  String get autoClientDouyinOther => '抖音（其余客户端）';
  @override
  String autoClientOtherApps(String appName) => '$appName（其余客户端）';
  @override
  String autoRulesOverridesWarning(String detail) => '覆盖文件部分内容未生效（$detail）';
  @override
  String get autoRulesOverridesWriteFailed => '保存失败，已恢复原设置';
  @override
  String get autoRulesOverridesTooLarge => '覆盖文件超过 256 KB 上限，无法保存';
  @override
  String get autoRulesScenesTitle => '场景';
  @override
  String get autoRulesAppDisabledHint => '已关闭该应用的自动记账，以下规则暂不生效';
  @override
  String get autoRulesGoEnable => '去开启';
  @override
  String get autoRulesIgnoreVersion => '忽略应用版本限制';
  @override
  String autoRulesIgnoreVersionHint(String constraint, String version) =>
      '规则适配 $constraint，当前 $version';
  @override
  String autoRulesIgnoreVersionHintUnknown(String constraint) =>
      '规则适配 $constraint，当前版本未知';
  @override
  String get autoRulesIgnoreVersionHintNone => '当前规则无版本限制';
  @override
  String get autoRulesVersionIgnored => '已忽略';
  @override
  String autoRulesVersionLine(String ruleId, String constraint) =>
      '规则 $ruleId：$constraint';
  @override
  String autoRulesAliases(String aliases) => '另见：$aliases';
  @override
  String get autoRulesModeA11y => '无障碍';
  @override
  String get autoRulesModeNotice => '通知监听';
  @override
  String get autoRulesModeOcr => '截图 OCR';
  @override
  String get ruleVersionNone => '无版本限制';
  @override
  String get ruleVersionCodes => '按版本码匹配';
  @override
  String get autoRulesVersionGroupTitle => '版本规则';
  @override
  String get autoRulesVersionGroupAuto => '自动选择';
  @override
  String get autoRulesVersionGroupFallback => '手动选择已失效，当前按自动匹配';
  @override
  String get autoRulesVersionGroupIgnoreNote => '已忽略应用版本限制，版本规则不生效';
  @override
  String get autoRulesVersionGroupUnknownHint => '未检测到应用版本，手动选择的规则仍跳过版本校验';
  @override
  String autoRulesVersionGroupCodesRange(int? min, int? max) {
    if (min != null && max != null) return '版本码 $min–$max';
    if (min != null) return '版本码 ≥$min';
    if (max != null) return '版本码 ≤$max';
    return '版本码';
  }

  @override
  String autoRulesVersionGroupCodesAny(String list) => '版本码 $list';
  @override
  String autoRulesVersionGroupExcludeCodes(String list) => '排除版本码 $list';

  // ---- 多来源 + 版本组两层选择（77-B，ADR-0100 覆盖层） ----
  @override
  String get autoRulesSourceTitle => '规则来源';
  @override
  String get autoRulesSourceSubtitle => '同一应用可由多个订阅提供规则；优先来源只影响尝试顺序，不改变版本组选择。';
  @override
  String get autoRulesSourceAuto => '自动（按订阅顺序）';
  @override
  String get autoRulesSourceAutoHint => '按订阅导入时间与规则包标识依次尝试';
  @override
  String autoRulesSourceVersion(int version) => 'v$version';
  @override
  String autoRulesSourceAuthor(String author) => '作者：$author';
  @override
  String get autoRulesSourceStatusEnabled => '已启用';
  @override
  String get autoRulesSourceStatusDisabled => '已停用';
  @override
  String get autoRulesSourceStatusInvalid => '无效';
  @override
  String get autoRulesSourceVersionAvailable => '当前已安装版本可用';
  @override
  String get autoRulesSourceVersionUnavailable => '当前已安装版本不适用';
  @override
  String get autoRulesSourceVersionUnknown => '未检测到已安装版本';
  @override
  String autoRulesSourceConflict(int count) =>
      '检测到 $count 个可用于当前版本的规则来源；可在此选择优先来源。';
  @override
  String get autoRulesSourceFallback => '之前选择的来源当前不可用，已按自动顺序回退。';
  @override
  String get autoRulesSourceWriteFailed => '来源选择保存失败，请重试';
  @override
  String get autoRulesSourceWarning => '来源选择配置无法读取，已按自动顺序尝试';
  @override
  String get autoRulesSourceDetailsToggle => '查看来源内部标识';
  @override
  String get autoRulesSourceDetailsHide => '收起来源内部标识';
  @override
  String autoRulesSourceInternalId(String packId) => '规则包标识：$packId';
  @override
  String get autoRulesSourceBackupNote => '来源优先选择只保存在本机，不进备份；换机或恢复备份后按自动顺序尝试。';
  @override
  String get autoRulesSourceThirdPartyTag => '第三方';
  @override
  String autoRulesSourceUpdatedAt(String time) => '更新于 $time';
  @override
  String get autoRulesSceneKeepOneMode => '至少保留一项';
  @override
  String get autoRulesSceneSingleMode => '单一方式';
  @override
  String autoRulesScenesCurrentSource(String sourceName) =>
      '场景 · 当前显示：$sourceName';
  @override
  String get autoRulesVersionSectionTitle => '版本适配';

  @override
  String get autoSceneWechatPaySuccess => '支付成功';
  @override
  String get autoSceneWechatReceive => '收款到账';
  @override
  String get autoSceneWechatRedPacketReceive => '收红包';
  @override
  String get autoSceneWechatRedPacketSend => '发红包';
  @override
  String get autoSceneWechatTransfer => '转账与提现';
  @override
  String get autoSceneWechatBillDetail => '账单详情';
  @override
  String get autoSceneWechatMerchantTransfer => '商家转账';
  @override
  String get autoSceneAlipayPaySuccess => '支付成功';
  @override
  String get autoSceneAlipayTransfer => '转账与提现';
  @override
  String get autoSceneAlipayBillDetail => '账单详情';
  @override
  String get autoSceneAlipayReceive => '收款到账';
  @override
  String get autoSceneAlipayOcrDetail => '账单详情 / 支付成功（截图）';
  @override
  String get autoSceneJdPaySuccess => '支付成功';
  @override
  String get autoSceneJdBillDetail => '账单详情';
  @override
  String get autoSceneJdReceive => '收款到账';
  @override
  String get autoSceneMeituanBillDetail => '账单详情';
  @override
  String get autoSceneMeituanReceive => '收款到账';
  @override
  String get autoSceneTaobaoPaySuccess => '支付成功';
  @override
  String get autoSceneDouyinPaySuccess => '支付成功';
  @override
  String get autoSceneDouyinBillDetail => '账单详情';
  @override
  String get autoSceneDouyinReceive => '收款到账';
  @override
  String get autoScenePddBillDetail => '账单详情';
  @override
  String get autoSceneDcepPaySuccess => '支付成功';
  @override
  String get autoSceneDcepBillDetail => '账单详情';
  @override
  String get autoSceneUnionpayPaySuccess => '支付成功';
  @override
  String get autoSceneUnionpayBillDetail => '账单详情';
  @override
  String get autoSceneMybankPaySuccess => '支付成功';
  @override
  String get autoSceneMybankTransfer => '转账与提现';
  @override
  String get autoSceneMybankBillDetail => '账单详情';
  @override
  String get autoSubImportFile => '从文件导入';
  @override
  String get autoSubImportLink => '从链接导入';
  @override
  String get autoSubNetworkDisabledBanner => '联网总开关已关闭，订阅暂不会更新；本地导入仍可用。';
  @override
  String get autoSubEmpty => '还没有订阅';
  @override
  String get autoSubSectionImported => '已导入订阅';
  @override
  String get autoSubStatusEnabled => '启用中';
  @override
  String get autoSubStatusDisabled => '已停用';
  @override
  String get autoSubStatusUpdating => '更新中…';
  @override
  String autoSubStatusLastError(String reason) => '上次更新失败：$reason';
  @override
  String autoSubSourceFile(String fileName) => '本地文件（$fileName）';
  @override
  String autoSubVersion(String version) => '版本 $version';
  @override
  String autoSubSummaryLine(String version, int apps, int rules) =>
      '版本 $version · $apps 个应用 / $rules 条规则';
  @override
  String get autoSubOriginFile => '来源：文件导入';
  @override
  String get autoSubMenuCheckUpdate => '检查更新';
  @override
  String get autoSubMenuRename => '重命名';
  @override
  String get autoSubMenuDelete => '删除';
  @override
  String get autoSubRenameTitle => '重命名订阅';
  @override
  String get autoSubNameLabel => '名称';
  @override
  String get autoSubNameHint => '不超过 40 个字符';
  @override
  String get autoSubLinkNameLabel => '名称（可选）';
  @override
  String get autoSubLinkNameHint => '留空使用规则包内名称';
  @override
  String get autoSubLinkUrlLabel => '订阅链接（仅 https://）';
  @override
  String get autoSubLinkUrlHint => 'https://…';
  @override
  String get autoSubInvalidUrl => '请输入有效的 https:// 链接';
  @override
  String get autoSubInvalidName => '名称不能为空且不超过 40 个字符';
  @override
  String get autoSubDuplicateTitle => '已存在同一订阅';
  @override
  String autoSubDuplicateConfirm(int version) =>
      '已存在同一订阅（当前版本 $version），是否用新文件更新？';
  @override
  String get autoSubImportAction => '导入';
  @override
  String get autoSubImporting => '导入中…';
  @override
  String get autoSubDeleteTitle => '删除订阅';
  @override
  String get autoSubDeleteConfirm =>
      '删除这个订阅会移除它提供的规则；你为场景保存的开关设置会保留。系统采集开关和自定义覆盖不会生成规则。';
  @override
  String get autoSubCorruptDeleteConfirm => '删除这个损坏的订阅文件？删除后不会保留任何内容。';
  @override
  String get autoSubCorrupt => '文件损坏';
  @override
  String get autoSubCorruptHint => '需删除重导';
  @override
  String get autoSubCheckUpdateUpToDate => '已是最新';
  @override
  String get autoSubImported => '已导入';
  @override
  String get autoSubUpdated => '已更新';
  @override
  String get autoSubUpdateFailed => '更新失败，已保留当前订阅';
  @override
  String get autoSubFileUpdateConfirmTitle => '确认更新地址';
  @override
  String autoSubFileUpdateConfirmBody(String host) =>
      '该订阅由文件导入，更新地址来自规则包，将访问 $host，是否继续？';
  @override
  String get autoSubAnchorChangeTitle => '确认新的更新地址';
  @override
  String autoSubAnchorChangeBody(String oldHost, String newHost) =>
      '新订阅包将更新地址从 $oldHost 改为 $newHost，是否继续并切换？';
  @override
  String get autoSubUpdateInvalidUrl => '订阅包更新地址无效，可重新导入';
  @override
  String autoSubWarnings(String detail) => '部分订阅内容未生效：$detail';
  @override
  String autoSubAuthor(String author) => '作者：$author';
  @override
  String autoSubSupport(String uri) => '支持：$uri';
  @override
  String get autoSubCopyRedacted => '复制脱敏链接';
  @override
  String get autoSubCopied => '已复制';
  @override
  String get autoSubErrorFileTooLarge => '文件超过 1 MB';
  @override
  String get autoSubErrorTooMany => '订阅数量已达 64 个上限';
  @override
  String get autoSubErrorStorageLimit => '规则/订阅总大小超过 16 MB 上限';
  @override
  String get autoSubErrorNetworkDisabled => '联网总开关已关闭，暂不能更新订阅。可在「设置 → 联网控制」开启。';
  @override
  String get autoSubErrorNetwork => '无法获取订阅，请检查网络或链接';
  @override
  String get autoSubErrorTimeout => '请求超时，请检查网络后重试';
  @override
  String get autoSubErrorInvalidUtf8 => '文件不是有效的 UTF-8 文本';
  @override
  String get autoSubErrorInvalidJson => '不是有效的严格 JSON';
  @override
  String get autoSubErrorJson5 => '只支持严格 JSON：请去掉注释/单引号/尾逗号/无引号键';
  @override
  String get autoSubErrorZip => '不支持压缩包，请解压或提供订阅 JSON 直链';
  @override
  String get autoSubErrorUnsupportedSchema => '不支持的规则包 schema';
  @override
  String get autoSubErrorMinEngine => '规则包需要更高版本的 R星引擎';
  @override
  String get autoSubErrorMinEngineRequired => '此规则包需要更新版本的引擎，请升级应用后再导入';
  @override
  String get autoSubErrorDuplicateId => '已存在同一个订阅';
  @override
  String get autoSubErrorVersionNotAdvanced => '新版本号未高于当前版本';
  @override
  String get autoSubErrorStorage => '保存失败，请重试';
  @override
  String get autoSubErrorConflict => '订阅存储冲突，请重试';
  @override
  String get autoSubErrorUnsupportedFeature => '规则包使用了暂不支持的规则特性';
  @override
  String get autoSubErrorInvalidScene => '规则引用了未声明的场景';
  @override
  String get autoSubErrorTooManyRules => '规则包超出规则数量上限';
  @override
  String get autoSubErrorIdMismatch => '更新包与当前订阅不是同一个规则包';
  @override
  String get autoSubErrorInvalidName => '名称不能为空且不超过 40 个字符';
  @override
  String get autoSubErrorNotFound => '订阅不存在';
  @override
  String get autoSubErrorOfficialIdConflict => '官方规则标识与当前来源冲突，请先删除旧订阅';
  @override
  String get autoSubErrorOfficialArchiveNotAllowed => '只能恢复官方规则的历史版本';
  @override
  String get autoSubErrorArchiveNotFound => '找不到这个历史版本，可能已被清理';
  @override
  String get autoSubErrorArchiveCorrupt => '这个历史版本已损坏，无法恢复';
  @override
  String get autoSubDuplicateCrossSource =>
      '已有相同标识的订阅来自其他来源，不能跨来源覆盖；请先删除旧订阅再重新添加。';
  @override
  String get autoSubOfficialConflict => '官方规则标识已被其他来源的订阅占用，请先删除旧订阅再重新添加官方规则。';
  @override
  String get autoSubSourcePriorityBackupNote =>
      '来源优先选择只保存在本机，不进备份；换机或恢复备份后按自动顺序尝试。';
  @override
  String get autoSubErrorGeneric => '操作失败，请重试';
  @override
  String get autoSubImportFileLocal => '从本地文件导入';
  @override
  String autoSubRowSummary(int version, int apps, int rules) =>
      'v$version · $apps 个应用 · $rules 条规则';
  @override
  String autoSubLastUpdate(String time) => '上次 $time';
  @override
  String get autoSubNeverUpdated => '尚未更新';
  @override
  String get autoSubCheckFailedShort => '更新失败';
  @override
  String get autoSubOfficialTag => '官方';
  @override
  String get autoSubThirdPartyTag => '第三方';
  @override
  String get autoSubDisabledTag => '已停用';
  @override
  String get autoSubCheckShort => '检查';
  @override
  String get autoSubConflictDeleteHint => '来源异常，请查看详情删除';
  @override
  String get autoSubImportSheetTitle => '导入订阅';
  @override
  String get autoSubNetworkOffShort => '已关闭联网';
  @override
  String get autoSubGoNetworkControl => '去联网控制';
  @override
  String get autoSubDetailEnable => '启用这个订阅';
  @override
  String get autoSubDetailEnableSubtitle => '关闭后该订阅规则暂不生效';
  @override
  String get autoSubDetailAutoUpdateSubtitle => '允许联网，每 24 小时自动检查更新';
  @override
  String autoSubDetailSceneCount(int count) => '$count 个场景';
  @override
  String get autoSubDetailAppsSection => '适用应用';
  @override
  String get autoSubDetailSourceSection => '来源与记录';
  @override
  String get autoSubDetailCorruptOnly => '损坏订阅仅显示原因，请删除后重新导入';
  @override
  String get autoSubDetailNoApps => '暂未覆盖任何应用';
  @override
  String get autoSubDetailHistoryToggle => '更新记录';
  @override
  String get autoSubDetailArchivesToggle => '历史版本';
  @override
  String get autoSubDetailCheckNow => '立即检查更新';
  @override
  String get autoSubDetailCheckOffline => '已关闭联网，无法检查更新';

  // ---- Batch 3 预登记文案（3-Pre：WP-09 / WP-10 / WP-11a / WP-11b / WP-12a / WP-12b） ----

  // -- WP-09：数据库救援页（A17）与首页截断提示（UX-03） --
  @override
  String get rescuePageTitle => '数据库救援';
  @override
  String get rescueSubtitle => '检测到启动异常，已暂停进入账本以保护现有数据';
  @override
  String get rescueReasonCorruptCandidate => '检测到未完成的换库或损坏的数据文件，请选择安全副本校验后恢复';
  @override
  String get rescueReasonRollbackIncomplete =>
      '检测到回滚未完成标记（.rollback-incomplete），请勿直接覆盖数据并选择安全副本救援';
  @override
  String get rescueReasonRulesBlocked => '自动记账规则状态处于待救援阻塞态，请先完成规则与数据救援';
  @override
  String get rescueJournalPendingNotice => '检测到未完成的恢复日志，已优先列出日志指向的候选副本';
  @override
  String get rescueQuarantinePresentNotice => '已存在隔离目录，恢复时将保留现有隔离内容';
  @override
  String get rescuePrivacyRedactedHint => '出于隐私与安全考虑，仅展示脱敏元数据与指纹，不显示本机绝对路径';
  @override
  String get rescueStepVerify => '校验';
  @override
  String get rescueStepPreview => '预览';
  @override
  String get rescueStepConfirm => '确认恢复';
  @override
  String get rescueStepCleanup => '清理现场';
  @override
  String get rescueCandidatesTitle => '可用安全副本';
  @override
  String get rescueCandidatesEmpty => '未找到可用的安全副本，请保留现场并从外部备份恢复';
  @override
  String get rescueSourceJournalRollback => '恢复日志回滚副本';
  @override
  String get rescueSourceJournalWork => '恢复日志工作副本';
  @override
  String get rescueSourceDbRollback => '数据库回滚副本';
  @override
  String get rescueSourceV12Safety => 'v12 升级安全副本';
  @override
  String get rescueSourceV13Safety => 'v13 升级安全副本';
  @override
  String get rescueSourceRestoreSafety => '恢复前安全副本';
  @override
  String get rescueSourceBackupSafety => '备份安全副本';
  @override
  String get rescueSourceUnknown => '其他安全副本';
  @override
  String rescueCandidateMeta(String size, String modified) =>
      '大小 $size · 修改于 $modified';
  @override
  String get rescueVerifyAction => '校验此副本';
  @override
  String get rescueVerifying => '正在只读校验候选副本…';
  @override
  String get rescueVerifyFailed => '候选副本校验未通过';
  @override
  String get rescuePreviewTitle => '校验结果与摘要';
  @override
  String get rescuePreviewQuickCheckOk => '完整性检查（quick_check）：通过';
  @override
  String get rescuePreviewQuickCheckFailed => '完整性检查（quick_check）：未通过';
  @override
  String rescuePreviewSchema(int version) => '当前结构版本：v$version';
  @override
  String rescuePreviewUpgradeRequired(int from, int to) =>
      '换入前将自动从 v$from 安全升级至 v$to';
  @override
  String rescuePreviewCounts(int books, int details) =>
      '账本 $books 个 · 明细 $details 笔';
  @override
  String rescuePreviewFingerprint(String prefix) => 'SHA-256 指纹：$prefix';
  @override
  String get rescueRestoreConfirmTitle => '确认恢复此副本';
  @override
  String get rescueRestoreConfirmBody => '将把当前异常库隔离保留，并换入已校验的安全副本。确定继续？';
  @override
  String get rescueRestoreAction => '确认恢复';
  @override
  String get rescueRestoring => '正在隔离原库并恢复安全副本…';
  @override
  String get rescueRestoreDone => '安全副本已恢复，点击继续进入账本';
  @override
  String get rescueRestoreFailed => '恢复失败，已尝试保留原现场';
  @override
  String get rescueContinueToApp => '进入账本';
  @override
  String get rescueCleanupTitle => '清理损坏现场';
  @override
  String get rescueCleanupHint => '恢复已成功。你可以清理隔离的损坏现场，或取消并暂留以备排查';
  @override
  String get rescueCleanupAction => '清理现场';
  @override
  String get rescueCleanupKeepAction => '取消并保留';
  @override
  String get rescueCleanupConfirmTitle => '确认清理损坏现场';
  @override
  String get rescueCleanupConfirmBody => '清理后已隔离的损坏文件将无法再用于排查或回滚，确定继续？';
  @override
  String get rescueCleanupDone => '已清理损坏现场';
  @override
  String get rescueCleanupKept => '已保留现场文件';
  @override
  String get rescueCleanupFailed => '清理失败，现场文件仍已保留';
  @override
  String get rescueAbandonAction => '放弃救援并清理现场';
  @override
  String get rescueAbandonConfirmTitle => '确认放弃救援';
  @override
  String get rescueAbandonConfirmBody => '此操作会清除阻塞标记与隔离文件，请确认已备份重要数据或无须继续恢复';
  @override
  String get rescueRulesGuideTitle => '规则恢复阻塞指引';
  @override
  String get rescueRulesGuideBody => '检测到自动记账规则与订阅处于回滚未完成状态，完成数据检查前已禁止自动写入';
  @override
  String get rescueLoading => '正在扫描可用安全副本…';
  @override
  String get rescueLoadFailed => '扫描救援信息失败';
  @override
  String get rescueErrCorruptCandidate => '候选副本损坏或校验未通过';
  @override
  String get rescueErrRollbackIncomplete => '回滚未完成，已停止写入以保护现场';
  @override
  String get rescueErrRulesBlocked => '规则状态待救援，请先完成救援流程';
  @override
  String get rescueErrGenericIo => '读取或写入本地文件失败，请检查存储空间后重试';
  @override
  String homeDayMoreEntries(int count) => '本天还有 $count 笔';

  // -- WP-10：记一笔全链条、模板、退款、成员与计算器 --
  @override
  String createCrossBookBadge(String name) => '正在编辑「$name」中的明细';
  @override
  String get createCrossBookReadonlyHint => '该明细所属账本处于只读审计状态，仅可查看';
  @override
  String get createComboLockedForSingle => '编辑单笔明细时不支持转为组合账户';
  @override
  String get createSingleLockedForCombo => '编辑组合账单时不支持切回单账户';
  @override
  String get comboRevertToSingle => '改回单账户';
  @override
  String get comboPartAmountMustPositive => '每个分片账户金额须大于 0';
  @override
  String templateMappingZeroedHint(String missing) =>
      '模板中以下项目在当前账本缺失或重名，已置空：$missing';
  @override
  String get templateMappingAmountZeroedHint => '模板金额无法沿用至当前账本，已置为 0，请重新确认';
  @override
  String get defaultAccountPerBookHint => '默认账户按当前账本单独保存，切换账本互不影响';
  @override
  String get defaultAccountLoadFailed => '加载默认账户设置失败';
  @override
  String get defaultAccountSaveFailed => '保存默认账户设置失败';
  @override
  String get createDiscardTitle => '放弃未保存的更改？';
  @override
  String get createDiscardBody => '当前编辑内容尚未保存，离开后将丢失这些改动';
  @override
  String get createKeepEditing => '继续编辑';
  @override
  String get createDiscardAction => '放弃更改';
  @override
  String get entrySavedToast => '已保存';
  @override
  String get transferPreferentialHiddenHint => '转账不支持优惠，已隐藏优惠项（手续费仍保留）';
  @override
  String get transferPreferentialLegacyReadonly =>
      '历史转账包含优惠金额，重新保存后优惠将清零，统计保留原记录';
  @override
  String get incomeBxHiddenHint => '仅支出支持报销，切换档位已清空报销标记';
  @override
  String get incomeBxLegacyHint => '历史收入包含报销状态，未修改时将保留原值，也可手动清空';
  @override
  String get createPendingReimburseBanner => '待报销 · 确认报销前不扣余额';
  @override
  String get bxRefundPendingBlocked => '已退款的账单不能设为待报销';
  @override
  String get bxPendingRefundBlocked => '待报销账单不能退款';
  @override
  String get loanDueDateClear => '清除还款日';
  @override
  String get msgSelectSourceAccount => '请选择转出账户';
  @override
  String get calcErrDivideByZero => '不能除以 0';
  @override
  String get calcErrInvalidExpression => '计算表达式无效';
  @override
  String get calcErrOverflow => '计算结果超出范围';
  @override
  String get calcClearKey => '清除';
  @override
  String get amountInputInvalid => '请输入有效金额';
  @override
  String get amountMustBePositive => '金额须大于 0';
  @override
  String get locateTooltip => '获取当前位置';
  @override
  String get locationFailed => '获取位置失败，请检查定位权限';
  @override
  String get photoMissingPlaceholder => '照片不可用';
  @override
  String get editEntryDeleteTooltip => '删除此明细';
  @override
  String get memberNameEmpty => '请输入成员名称';
  @override
  String get memberSaveFailed => '保存成员失败，请重试';
  @override
  String get memberLoadFailed => '加载成员失败，请重试';
  @override
  String get templateLoadFailed => '加载模板失败，请重试';
  @override
  String get refundSaveFailed => '保存退款失败，请重试';
  @override
  String get refundDeleteFailed => '撤销退款失败，请重试';

  // -- WP-11a：账户即流水、明细批量与回收站 6 档原子批量 --
  @override
  String get accountViewEntries => '查看明细';
  @override
  String get accountAddEntryHere => '按此账户记一笔';
  @override
  String get transferIncomingLeg => '转入';
  @override
  String creditRepayNextMonthSoon(String name, int days) =>
      '$name 跨月还款日还有 $days 天';
  @override
  String get sharedLimitClear => '清空共享额度组';
  @override
  String get sharedLimitCleared => '已清空共享额度组';
  @override
  String get maxLimitNegativeError => '额度不能为负数';
  @override
  String get reconcileBalanceInvalid => '请输入有效的实际余额';
  @override
  String get detailSortAmountFlatHint => '当前按窗口内全量金额降序排列';
  @override
  String get batchUncheck => '取消核对';
  @override
  String batchUncheckConfirm(int count) => '取消所选 $count 笔明细的核对标记？';
  @override
  String batchUncheckDone(int count) => '已取消 $count 笔核对';
  @override
  String get batchChangeDateKeepTimeHint => '仅修改日期，保留每笔原有时间（时:分）';
  @override
  String batchChangeDateDone(int count) => '已更新 $count 笔日期';
  @override
  String batchOperationDone(int count) => '已处理 $count 笔';
  @override
  String get batchLinkUpdateFailed => '更新关联组失败，请重试';
  @override
  String get listQueryFailed => '加载明细失败，请重试';
  @override
  String get recycleTabCategoriesDesc => '含一级大类与二级小类';
  @override
  String get recycleTabBudgetsDesc => '含预算组与预算项';
  @override
  String get recycleBatchRestore => '批量恢复';
  @override
  String get recycleBatchPurge => '批量彻底删除';
  @override
  String get recycleClearCurrentTab => '清空当前页签';
  @override
  String get recycleClearAll => '清空全回收站';
  @override
  String recycleClearTabConfirmTitle(String tab) => '确认清空「$tab」？';
  @override
  String recycleClearTabConfirmBody(String tab, int count) =>
      '将彻底删除当前账本「$tab」中的 $count 项，操作不可恢复';
  @override
  String get recycleClearAllConfirmTitle => '确认清空全回收站？';
  @override
  String recycleClearAllConfirmBody(int bookItems, int deletedBooks) =>
      '将彻底删除当前账本全部 $bookItems 项回收内容，以及全局 $deletedBooks 个已删除账本。此操作不可恢复！';
  @override
  String recycleBatchRestored(int affected, int extra) =>
      '已恢复 $affected 项（含连带组合分片 $extra 项）';
  @override
  String recycleBatchRestoredSimple(int affected) => '已恢复 $affected 项';
  @override
  String recycleBatchPurged(int affected) => '已彻底删除 $affected 项';
  @override
  String recycleBatchFailedAllRolledBack(String reason) =>
      '整批操作失败，已全部回滚且未改动任何数据：$reason';
  @override
  String get recycleComboRestoreHint => '该明细属于组合账单，将整组一并恢复';
  @override
  String get recycleRefundParentDeletedHint => '原支出单仍在回收站，请先恢复原支出单再恢复此退款记录';
  @override
  String get recycleActionPurgeConfirmTitle => '确认彻底删除？';

  // -- WP-11b：搜索净收支、筛选芯片条与报销 --
  @override
  String get searchCountedExpense => '计入支出';
  @override
  String get searchCountedIncome => '计入收入';
  @override
  String filterBookChipPrefix(String name) => '账本：$name';
  @override
  String removeFilterChipTooltip(String label) => '移除筛选：$label';
  @override
  String get dateRangeInvalid => '起始日期不能晚于截止日期';
  @override
  String get clearCategoryFilter => '清除分类筛选';
  @override
  String get clearAccountFilter => '清除账户筛选';
  @override
  String searchBatchDeleteConfirm(int count) => '删除选中的 $count 笔搜索结果？删除后可在回收站找回';
  @override
  String searchBatchDeleteDone(int count) => '已删除 $count 笔明细';
  @override
  String get savedFilterBookMismatch => '该常用筛选属于其他账本，请先切换账本或删除';
  @override
  String get savedFilterLoadFailed => '加载常用筛选失败，请重试';
  @override
  String get filterBooksLoadFailed => '加载账本列表失败，请重试';
  @override
  String get bxDoneNetHint => '已报销净额（已扣退款）';
  @override
  String get bxPendingNetHint => '待报销净额（已扣退款）';
  @override
  String get bxUpdateFailed => '更新报销状态失败，请重试';
  @override
  String get bxLoadFailed => '加载报销记录失败，请重试';

  // -- WP-12a：日历休班、节假日隐私（A16）、周期与提醒权限 --
  @override
  String get calendarDayRestSuffix => ' 休';
  @override
  String get calendarDayWorkSuffix => ' 班';
  @override
  String get calendarAddEntry => '补记一笔';
  @override
  String get calendarLoadFailed => '加载日历明细失败，请重试';
  @override
  String get holidayOnlineTitle => '节假日数据联网';
  @override
  String get holidayOnlineSubtitle => '关闭时仅使用本机缓存，不发起任何网络请求';
  @override
  String get holidayOnlineOffHint => '已关闭联网：仅使用已缓存的年度节假日数据，零外联';
  @override
  String get holidayOnlineConsentTitle => '开启节假日数据联网？';
  @override
  String get holidayOnlineConsentBody =>
      '开启后将向 timor.tech 请求公开年度节假日安排（仅发送年份，不含任何账单或个人数据），用于法定工作日周期与日历休班标记。可随时关闭。';
  @override
  String get holidayOnlineConsentAgree => '同意并开启';
  @override
  String cycleHolidaySkippedBanner(String years) =>
      '法定工作日周期因缺少 $years 年度节假日缓存已暂停，点击开启或查看';
  @override
  String get cycleHolidaySkippedAction => '开启或查看';
  @override
  String cycleHolidayBackfillDone(int count) => '节假日缓存已恢复，已补跑 $count 笔到期周期';
  @override
  String get cycleAlignAction => '一键对齐';
  @override
  String get cycleAlignKeepHistoryHint => '仅重新对齐下次执行日期，保留已执行次数与全部历史明细';
  @override
  String cycleAlignDone(int count) => '已对齐 $count 条周期计划';
  @override
  String get cycleRunNowConfirmTitle => '提前执行周期？';
  @override
  String cycleRunNowConfirmBody(String name) =>
      '将立即生成一笔「$name」对应的账单并推进下次执行日期，确定继续？';
  @override
  String get cycleRunNowConfirmAction => '立即执行';
  @override
  String get cycleNameRequired => '请输入周期名称';
  @override
  String get cycleAmountMustPositive => '每期金额须大于 0';
  @override
  String get cycleCustomDaysInvalid => '间隔天数须为 1 至 3650 的整数';
  @override
  String get cycleEndDateBeforeStart => '结束日期不能早于开始日期';
  @override
  String get cycleInstallmentPeriodsInvalid => '分期期数须为正整数';
  @override
  String get reminderNotifPermTitle => '通知权限';
  @override
  String get reminderNotifPermRationale => '开启通知权限后，才能按时发送每日记账、还款与自定义提醒';
  @override
  String get reminderNotifPermDenied => '通知权限已被拒绝，提醒将无法弹出，请前往系统设置开启';
  @override
  String get reminderGoSettings => '去设置开启';
  @override
  String get reminderCustomDeleteTitle => '删除自定义提醒？';
  @override
  String reminderCustomDeleteBody(String name) => '确定删除提醒「$name」？删除后将不再触发';
  @override
  String get reminderLoadFailed => '加载提醒状态失败，请重试';
  @override
  String get reminderSaveFailed => '保存提醒失败，请重试';

  // -- WP-12b：预算、分类、首页迁移（B07）、导出备份（A14）与自动记账（A07/B10） --
  @override
  String get budgetPrevMonth => '上个月';
  @override
  String get budgetNextMonth => '下个月';
  @override
  String get budgetGroupEdit => '编辑预算组';
  @override
  String get budgetGroupDelete => '删除预算组';
  @override
  String budgetGroupDeleteConfirm(String name) => '确定删除预算组「$name」？组内预算项将变为未分组';
  @override
  String get budgetGroupNameRequired => '请输入预算组名称';
  @override
  String get budgetAmountMustPositive => '预算金额须大于 0';
  @override
  String get budgetCustomDaysInvalid => '预算周期天数须为正整数';
  @override
  String get budgetLoadFailed => '加载预算详情失败，请重试';
  @override
  String get bookNameRequired => '请输入账本名称';
  @override
  String get bookMonthStartInvalid => '每月起始日须在 1 到 28 之间';
  @override
  String get categoryGroupRename => '重命名大类';
  @override
  String get categoryGroupNameRequired => '请输入大类名称';
  @override
  String get categoryLoadFailed => '加载分类失败，请重试';
  @override
  String get homeQuickMigratedHint => '首页快捷入口已升级，原设置入口可从左上角抽屉进入，也可在自定义首页加回';
  @override
  String homeQuickMaxHint(int max) => '最多显示 $max 个快捷入口';
  @override
  String homeQuickLimitReached(int max) => '已达 $max 个上限，请先移除一个快捷入口';
  @override
  String exportRangeMonthSubtitle(String start, String end) =>
      '当前账单月：$start 至 $end';
  @override
  String get backupRestoreCancelled => '已取消恢复';
  @override
  String get backupSaveFailed => '另存备份失败，请重试';
  @override
  String get storageSpaceInsufficient => '存储空间不足，无法完成备份或恢复，请清理后重试';
  @override
  String get autoTargetBookDeletedBanner => '当前默认入账账本已被删除，请在重新选择前暂停自动记账入库';
  @override
  String get autoTargetBookReselect => '重新选择账本';
  @override
  String get autoDraftDiscardTitle => '丢弃此草稿？';
  @override
  String get autoDraftDiscardBody => '丢弃后该条自动记账草稿将被删除且无法恢复';
  @override
  String get autoDraftDiscardAction => '丢弃';
  @override
  String get autoDraftEditAndConfirm => '编辑并确认';
  // ---- WP-15 B03：应用语言选择与英文审校补充 ----
  @override
  String get settingsLanguageTitle => '语言';
  @override
  String get languageOptionSystem => '跟随系统';
  @override
  String get languageOptionChinese => '简体中文';
  @override
  String get languageOptionEnglish => '英文';
  @override
  String get settingsLanguageHint =>
      'Android 13 及以上会同步系统通知与无障碍语言；更低版本原生通知跟随系统语言，应用界面与悬浮面板跟随此处选择。';
  @override
  String chartAxisAmount(int yuan) =>
      yuan.abs() >= 10000 ? '${(yuan / 10000).toStringAsFixed(1)}万' : '$yuan';
  @override
  String budgetPeriodCustomDays(String base, int days) => '$base $days 天';
  @override
  String preConfirmAmountWithTotal(String amount, String total) =>
      '$amount（$total）';
  // ---- 悬浮记账面板（89-3） ----
  @override
  String get recordPanelAutoTitle => '自动记账';
  @override
  String get recordPanelQuickTitle => '快速记账';
  @override
  String get recordPanelClose => '关闭面板';
  @override
  String get recordPanelAmountLabel => '金额';
  @override
  String get recordPanelAutoChooseCategory => '第一次识别请选择分类';
  @override
  String get recordPanelQuickChooseCategory => '选择分类（可选）';
  @override
  String get recordPanelPhotos => '照片';
  @override
  String get recordPanelPhotoAdd => '添加照片';
  @override
  String get recordPanelPhotoDelete => '删除照片';
  @override
  String get recordPanelPhotoLimit => '最多 9 张';
  @override
  String get recordPanelPhotoUnavailable => '无法打开相机或相册';
  @override
  String get recordPanelPhotoEmpty => '照片为空或无法读取';
  @override
  String get recordPanelPhotoTooLarge => '照片过大';
  @override
  String get recordPanelPhotoFailed => '照片处理失败，请重试';
  @override
  String get recordPanelPhotoBusy => '正在处理照片…';
  @override
  String get recordPanelSaveDraftConfirm => '备注与照片不会随草稿保存，仍要存入草稿吗？';
  @override
  String get recordPanelSaving => '保存中…';
  @override
  String get recordPanelActionFailed => '操作未完成，请重试';
  @override
  String get recordPanelResultUnknown => '操作结果未知，请先查账，不要重试';
  @override
  String get recordPanelInvalidPayload => '面板数据无效，无法打开';
  @override
  String get recordPanelVersionMismatch => '面板版本不兼容，请更新应用';
  @override
  String get recordPanelOpenFailedTitle => '无法打开面板';
  @override
  String get recordPanelAutoResultOk => '已入账';
  @override
  String get recordPanelAutoResultFailed => '保存失败，请重试';
  @override
  String get recordPanelAutoResultBookCurrencyMismatch =>
      '草稿所属账本或币种已变更，未入账，草稿已保留';
  @override
  String get recordPanelAutoResultCurrencyUnavailable => '草稿币种信息不可用，未入账，草稿已保留';
  @override
  String get recordPanelQuickResultOk => '已入账';
  @override
  String get recordPanelQuickResultAmount => '请输入有效金额';
  @override
  String get recordPanelQuickResultBook => '当前账本已切换，请重新打开快速记账';
  @override
  String get recordPanelQuickResultRefs => '账户或分类不属于当前账本';
  @override
  String get recordPanelQuickResultCategory => '分类与收支类型不一致';
  @override
  String get recordPanelQuickResultTransfer => '请选择不同的转出/转入账户';
  @override
  String get recordPanelQuickResultStorage => '保存失败，请重试';
  @override
  String get recordPanelQuickResultParam => '记账参数无效';

  @override
  String get backupErrorTooManyPhotos => '备份中的照片数量超过上限';
  @override
  String get backupErrorTooManyEntries => '备份包条目数量超过上限';
  @override
  String get backupErrorPhotoTooLarge => '单张照片超过备份大小上限';
  @override
  String get backupErrorDbTooLarge => '账本快照超过备份大小上限';
  @override
  String get backupErrorManifestTooLarge => '备份清单超过大小上限';
  @override
  String get backupErrorCompressionRatio => '备份包压缩比异常，已拒绝';
  @override
  String get backupErrorPackageOverflow => '备份包展开大小超过限制';
  @override
  String get backupErrorInvalidZip => '备份文件不是有效的 ZIP 包';
  @override
  String get backupErrorUnsupportedEncryption => '备份包使用了不支持的加密方式';
  @override
  String get backupErrorWrongPassword => '备份口令错误，无法打开该备份';
  @override
  String get backupErrorInvalidPackageLayout => '备份包内部路径布局不合法';
  @override
  String get backupErrorDuplicateEntry => '备份包内存在重复条目';
  @override
  String get backupErrorUnsafePath => '备份包内包含不安全路径';
  @override
  String get backupErrorPackageVersionUnsupported => '备份包版本不受支持，请更新应用';
  @override
  String get backupErrorInvalidManifest => '备份清单不完整或不合法，已停止恢复';
  @override
  String get backupErrorChecksumMismatch => '备份文件或照片校验失败，内容可能已损坏';
  @override
  String get backupErrorEncryptionModeMismatch => '备份包内加密方式不一致';
  @override
  String get backupErrorSettingsTooLarge => '备份中的设置内容超过大小上限';
  @override
  String get backupErrorPhotoMissing => '备份缺少被引用的照片';
  @override
  String get backupErrorLedgerSummaryOverflow => '账本金额汇总超出可表示范围';
  @override
  String get backupErrorInvalidSettings => '备份中的设置内容不合法';
  @override
  String get backupErrorSettingsInvalidCategory => '备份的设置段包含账本或本机专用键，已拒绝';
  @override
  String get backupErrorInvalidDomainSelection => '恢复域选择不合法，未做任何改动';
  @override
  String get backupErrorInvalidPhotosMode => '该备份的照片模式不支持此操作';
  @override
  String get backupErrorInvalidPhotoManifest => '共享照片清单缺失或不合法';
  @override
  String get backupErrorRestoreTicketInvalid => '恢复票据不存在或已失效，请重新预检';
  @override
  String get backupErrorRestoreTicketExpired => '恢复票据已过期，请重新预检';
  @override
  String get backupErrorRestoreJournalUnsupported => '恢复日志版本不受支持，请启动恢复或更新应用';
  @override
  String get backupErrorRulesReloadFailed => '规则或订阅重载失败，请重试或重启应用';
  @override
  String get backupErrorSettingsRestoreNoTarget =>
      '目标数据库不存在，无法写回设置；已保留票据，请先修复目标库或启动恢复';
  @override
  String get cloudPlainUploadRiskTitle => '未设置备份密码';
  @override
  String get cloudPlainUploadRiskBody =>
      '您尚未设置备份密码。若继续开启或上传，云端将保存未加密的明文 .rstar 备份包（仍自动剔除云凭据与隐私开关，但云盘服务商可读账单内容）。';
  @override
  String get cloudPlainUploadRiskConfirm => '了解风险，明文上传';
  @override
  String get cloudPlainUploadNeedsPassword =>
      '未设置备份口令：自动上传已跳过，请先设置备份口令或手动确认明文上传';
  @override
  String get cloudPlainUploadAckRequired => '未确认明文上传风险，已取消上传';
  @override
  String get cloudPlainUploadGoPasswordHint =>
      '先去设密码（推荐）：设置后本地与云端统一启用 AES-256 端到端加密。';
  @override
  String get cloudPlainUploadRiskConfirmHint =>
      '明文上传：记录本次风险确认（本机有效，不随备份同步），不再重复打扰；永不生成旧明文 .db。';
  @override
  String get webdavErrorInvalidEndpoint => 'WebDAV 地址无效，请填写 HTTPS 地址。';
  @override
  String get webdavErrorInsecureEndpoint => 'WebDAV 仅支持 HTTPS，请改用 HTTPS 地址。';
  @override
  String get webdavErrorInvalidCredentials => 'WebDAV 用户名或应用密码无效。';
  @override
  String get webdavErrorAuthFailed => 'WebDAV 登录失败，请检查用户名与应用密码。';
  @override
  String get webdavErrorForbidden => 'WebDAV 服务器拒绝访问该目录。';
  @override
  String get webdavErrorNotFound => 'WebDAV 文件不存在或已被删除。';
  @override
  String get webdavErrorCertUntrusted => 'WebDAV 服务器证书指纹尚未信任，请确认更新指纹后再连接。';
  @override
  String get webdavErrorCertRotated =>
      'WebDAV 服务器证书已轮换，指纹与已保存的不一致；请确认更新指纹后再连接。';
  @override
  String get webdavErrorCertExpired => 'WebDAV 服务器证书已过期，已阻止连接。';
  @override
  String get webdavErrorCertNotYetValid => 'WebDAV 服务器证书尚未生效，已阻止连接。';
  @override
  String get webdavErrorCertInvalid => 'WebDAV 证书指纹无效，无法建立安全连接。';
  @override
  String get webdavErrorCrossOriginRedirect => '已阻止 WebDAV 跨源重定向。';
  @override
  String get webdavErrorInsecureRedirect => '已阻止 WebDAV HTTPS 降级到 HTTP 的重定向。';
  @override
  String get webdavErrorTooManyRedirects => 'WebDAV 重定向次数过多，已中止。';
  @override
  String get webdavErrorConnectTimeout => '连接 WebDAV 服务器超时，请检查网络后重试。';
  @override
  String get webdavErrorIdleTimeout => 'WebDAV 传输长时间无数据，已超时中止。';
  @override
  String get webdavErrorNetwork => 'WebDAV 网络异常，请检查网络后重试。';
  @override
  String get webdavErrorTlsFailed => 'WebDAV 安全连接失败，请检查证书或网络。';
  @override
  String get webdavErrorPropfindTooLarge => 'WebDAV 目录列表响应过大，已拒绝。';
  @override
  String get webdavErrorInvalidXml => 'WebDAV 服务器返回了无法解析的目录响应。';
  @override
  String get webdavErrorConflict => 'WebDAV 目标文件已存在，未覆盖。';
  @override
  String get webdavErrorThrottled => 'WebDAV 服务器繁忙，请稍后重试。';
  @override
  String get webdavErrorRange => 'WebDAV 断点续传范围无效。';
  @override
  String get webdavErrorVerifyFailed => 'WebDAV 写入或下载校验失败。';
  @override
  String get webdavErrorHttp => 'WebDAV 请求失败。';
  @override
  String get webdavErrorUnsupported => '此 WebDAV 服务器不支持所需操作。';
  @override
  String get webdavErrorCredentialUnavailable => 'WebDAV 凭据暂时不可用，请稍后重试。';
  @override
  String get webdavErrorCredentialInvalid => 'WebDAV 凭据无法读取，请重新配置。';
  @override
  String get webdavErrorCredentialSaveFailed => '保存 WebDAV 凭据或证书指纹失败。';
  @override
  String get webdavErrorProtocol => 'WebDAV 响应不符合协议。';
  @override
  String get webdavCertificateConfirmUpdate => '确认更新指纹';
  @override
  String get webdavPresetNutstore => '坚果云';
  @override
  String get webdavPresetCustom => '自定义 WebDAV';
  @override
  String get rstarSelectDomainsTitle => '选择要恢复的内容';
  @override
  String get rstarV5SelectionHint =>
      '设置只覆盖备份中存在的键，本机其余设置保留；只选设置/规则时不会改动账本、照片代或迁移确认。选照片时必须同时选账本。';
  @override
  String get rstarDomainLedger => '账本（账本数据与数据库）';
  @override
  String get rstarDomainSettings => '设置';
  @override
  String get rstarDomainRules => '规则与订阅';
  @override
  String get rstarDomainPhotos => '照片';
  @override
  String get rstarPhotoMissingTitle => '缺少引用照片';
  @override
  String rstarPhotoMissingBody(int count, String keys) =>
      '有 $count 张引用照片缺失：$keys。可改选同时恢复照片后重试，或确认允许缺失并继续（不会删除云端墓碑）。';
  @override
  String get rstarPhotoMissingAllow => '允许缺失并继续';
  @override
  String get rstarPhotoMissingSelectPhotos => '同时恢复照片后重试';
  @override
  String rstarPhotoMissingSummary(int count, String keys) =>
      '缺少 $count 张引用照片：$keys';

  @override
  String get backupSyncTitle => '备份与同步';
  @override
  String get settingsBackupSubtitle => '本机、阿里云盘与 WebDAV 统一备份、恢复与同步';
  @override
  String get backupHelpTitle => '兼容与恢复说明';
  @override
  String get backupOverviewOk => '备份保护正常';
  @override
  String get backupOverviewOff => '自动备份已关闭';
  @override
  String get backupOverviewNever => '尚未备份';
  @override
  String backupLastSummary(String detail, String time) => '上次：$time · $detail';
  @override
  String get backupContentSummary =>
      '备份内容（固定全量分域）：账本与流水 · 软件设置 · 自动记账规则 · 本机含原图与头像（云端走明细图增量同步）；不含凭据与联网开关。';
  @override
  String get backupTargetsTitle => '备份目标';
  @override
  String get backupTargetLocal => '本机目录';
  @override
  String backupTargetLocalSub(int count) => '共 $count 份 · 离线可用 · 含明细与头像原图';
  @override
  String get backupTargetAlipan => '阿里云盘';
  @override
  String get backupTargetWebdav => 'WebDAV（坚果云 / NAS）';
  @override
  String backupCloudEntryConnected(String time) => '已连接 · $time 已上传至 v5';
  @override
  String get backupCloudEntryReauth => '需要重新登录';
  @override
  String get backupWebdavNotConfigured => '未配置';
  @override
  String backupPhotoBrief(int synced, int pending, String mode) =>
      '已同步 $synced 张明细图 · 待传 $pending · $mode';
  @override
  String get backupPolicyTitle => '统一策略与加密';
  @override
  String backupPolicySummary(
    String interval,
    String retention,
    String password,
  ) => '$interval · $retention · $password';
  @override
  String backupRetentionCountShort(int count) => '保留 $count 份';
  @override
  String backupRetentionDaysShort(int days) => '保留 $days 天';
  @override
  String get backupPasswordSetShort => '密码已设';
  @override
  String get backupPasswordNotSetShort => '未设密码';
  @override
  String get backupRecentTitle => '最近备份';
  @override
  String get backupHistoryAll => '全部历史';
  @override
  String get backupFilterAll => '全部';
  @override
  String get backupFilterLocal => '本机';
  @override
  String get backupFilterAlipan => '阿里云盘';
  @override
  String get backupFilterWebdav => 'WebDAV';
  @override
  String get backupTagLocal => '本机';
  @override
  String get backupTagAlipan => '阿里云盘';
  @override
  String get backupTagWebdav => 'WebDAV';
  @override
  String get backupTagLocked => '已锁定';
  @override
  String get backupTagLegacyDb => '旧版 .db';
  @override
  String get backupLock => '锁定（永不自动删）';
  @override
  String get backupUnlock => '取消锁定';
  @override
  String get backupDeleteAction => '删除（无法撤回）';
  @override
  String get backupLockedToast => '已锁定该备份，自动清理不会删除它';
  @override
  String get backupUnlockedToast => '已取消锁定';
  @override
  String get backupCloudEmptiedHint => '云端备份已被清空，本机游标仍指向旧快照；可重新上传本机快照或从其他备份恢复。';
  @override
  String get backupManage => '管理';

  @override
  String get backupAutoPageTitle => '自动备份与保留';
  @override
  String get backupAutoEnableTitle => '进入 App 自动备份';
  @override
  String get backupAutoEnableHint => '每次启动或回到前台时按间隔统一检查本机与云目标';
  @override
  String get backupIntervalTitle => '检查间隔（最小 5 分钟防抖）';
  @override
  String backupIntervalHourLabel(int hours) => '$hours 小时';
  @override
  String backupIntervalDayLabel(int days) => '$days 天';
  @override
  String get backupQuickSyncTitle => '快速同步（多设备，默认关）';
  @override
  String get backupQuickSyncHint =>
      '按云端最新快照 ID 与本机写库序号比对（不靠时钟）；云端有新版先弹二选一，绝不静默覆盖。';
  @override
  String get backupWifiOnlyTitle => '仅 Wi-Fi 连接时云备份';
  @override
  String get backupWifiOnlyHint => '自动云备份与照片同步仅使用非计费 Wi-Fi；手动操作可在确认后使用移动网络。';
  @override
  String get backupWifiOnlyShort => '仅 Wi-Fi';
  @override
  String get backupAnyNetworkShort => '允许移动网络';
  @override
  String get backupDeviceNameTitle => '本机名称';
  @override
  String get backupDeviceNameHint => '自动附安装短 ID 防同型号撞名，仅本机生效不入设置包';
  @override
  String get backupDeviceNameEditTitle => '编辑本机名称';
  @override
  String get backupDeviceNameEditHint => '留空恢复为系统设备名';
  @override
  String get backupDeviceNameSaved => '本机名称已保存';
  @override
  String get backupRetentionSectionTitle => '自动保留策略（按目标独立清理自动池）';
  @override
  String get backupRetentionModeCount => '按份数保留';
  @override
  String get backupRetentionModeDays => '按天数保留';
  @override
  String backupRetentionCountChip(int count) => '$count 份';
  @override
  String backupRetentionDayChip(int days) => '$days 天';
  @override
  String backupRetentionHintCount(int count) =>
      '保留最近 $count 份自动备份（旧版已选份数在未改选项时保留）；手动、锁定与存量旧文件永不自动删；云端删除本应用无法撤回。';
  @override
  String backupRetentionHintDays(int days) =>
      '保留最近 $days 天内自动备份；手动、锁定与存量旧文件永不自动删；云端删除本应用无法撤回。';
  @override
  String get backupRetentionFloorHint => '按天数保留时自动池保底 3 份';
  @override
  String get backupPasswordManageTitle => '备份密码（Android Keystore 保护）';
  @override
  String get backupPasswordManageAction => '管理';

  @override
  String get cloudTargetsTitle => '云目标配置';
  @override
  String get cloudAlipanSectionTitle => '阿里云盘';
  @override
  String get cloudWebdavSectionTitle => 'WebDAV（坚果云 / NAS）';
  @override
  String get cloudPhotoSectionTitle => '照片同步';
  @override
  String get webdavServerUrlLabel => '服务器地址（强制 HTTPS，禁明文 HTTP）';
  @override
  String get webdavServerUrlHint => '例如 https://dav.jianguoyun.com/dav/';
  @override
  String get webdavRootFolderLabel => '备份根目录';
  @override
  String get webdavUsernameLabel => '用户名（Basic Auth）';
  @override
  String get webdavAppPasswordLabel => '应用密码（独立 Keystore 槽位）';
  @override
  String get webdavNutstoreTip => '坚果云请在网页端「安全选项 → 第三方应用管理」生成应用密码，勿填账号登录密码。';
  @override
  String get webdavCertTile => '局域网自签证书指纹';
  @override
  String get webdavCertNone => '尚未信任自签证书';
  @override
  String webdavCertTrusted(String hostPort) => '已信任 $hostPort';
  @override
  String get webdavTestConnection => '测试连接';
  @override
  String get webdavSaveEnable => '保存并启用';
  @override
  String get webdavSaved => 'WebDAV 已保存并启用';
  @override
  String get webdavTestOk => '连接测试通过：鉴权有效，目录可读写';
  @override
  String get webdavCertFirstTitle => '验证服务器自签证书';
  @override
  String webdavCertFirstBody(
    String hostPort,
    String validity,
    String fingerprint,
  ) =>
      '服务器 $hostPort 使用自签证书，有效期 $validity。\nSHA-256 指纹：\n$fingerprint\n确认这是你要连接的服务器后再信任。';
  @override
  String get webdavCertRotateTitle => '服务器证书已变更';
  @override
  String webdavCertRotateBody(String hostPort) =>
      '服务器 $hostPort 的证书指纹与已保存的不一致。若你未更换服务器或证书，可能存在中间人攻击风险。';
  @override
  String get webdavCertOldFp => '旧指纹';
  @override
  String get webdavCertNewFp => '新指纹';
  @override
  String get webdavCertTrustAction => '信任并连接';
  @override
  String get webdavCertCancelRecommended => '取消（推荐）';
  @override
  String get cloudConnectedTitle => '阿里云盘已连接';
  @override
  String get cloudKeystoreProtected => 'Keystore 保护';
  @override
  String cloudV5Dir(String root) => '目录：/$root/v5';
  @override
  String get cloudReauthCardTitle => '登录已失效，需重新授权';
  @override
  String get cloudReauthCardBody => '自动云备份与照片同步已暂停；本机自动备份不受影响。重新登录后自动恢复。';
  @override
  String get cloudReauthReconnect => '重新连接阿里云盘';
  @override
  String get cloudPhotoCardTitle => '明细照片增量同步';
  @override
  String get cloudPhotoCardHint =>
      '云端 .rstar 不含大图更省流量；仅同步明细原图（成员头像仅随本机 .rstar 备份）';
  @override
  String cloudPhotoBriefSynced(int synced, int pending) =>
      '已同步 $synced 张 · 待上传 $pending 张';
  @override
  String get cloudUploadNow => '立即上传到阿里云盘';

  @override
  String get quickSyncDialogTitle => '检测到云端有较新备份';
  @override
  String quickSyncDialogBody(String target, String device, String time) =>
      '云端（$target · $device · $time）的快照与本机上次同步记录不一致。为避免静默覆盖，请选择处理方式：';
  @override
  String get quickSyncBulletRestore => '恢复云端（推荐）：先用云端快照替换本机，恢复前自动保留安全副本。';
  @override
  String get quickSyncBulletKeep => '保留本机覆盖：以本机当前账本生成新快照并上传，覆盖云端最新版本。';
  @override
  String get quickSyncRestoreAction => '恢复云端（自动留安全副本）';
  @override
  String get quickSyncKeepLocalAction => '保留本机覆盖';
  @override
  String get quickSyncLaterAction => '稍后处理';
  @override
  String get quickSyncRestoring => '正在恢复云端备份…';
  @override
  String get quickSyncRestoreFailed => '恢复云端失败';
  @override
  String get quickSyncTargetAlipan => '阿里云盘';
  @override
  String get quickSyncTargetWebdav => 'WebDAV';
  @override
  String backupWifiConfirmBodyTarget(String target) =>
      '已开启「仅 Wi-Fi 连接时云备份」，当前未连接免费 Wi-Fi。继续本次手动上传到 $target 将消耗移动流量。';
  @override
  String get backupWifiConfirmOnceHint =>
      '本次授权仅对当前这一次操作生效，不会关闭「仅 Wi-Fi」开关；自动云备份仍会等待 Wi-Fi。';
  @override
  String get cloudPlainUploadGoPassword => '先去设密码（启用 AES-256）';
  @override
  String get backupPackageDetectedTitle => '检测到标准账单包';
  @override
  String get backupPackageDetectedBody =>
      '检测到这是单账本可读导出包，而非整机备份。可一键前往「账单导入导出」追加导入。';
  @override
  String get backupGoImportExport => '前往账单导入导出';
  @override
  String get ledgerBackupDetectedTitle => '检测到这是 R星记账备份包';
  @override
  String get ledgerBackupDetectedBody =>
      '这是整机备份包（.rstar 或旧版 .db），而非标准账单包。可一键前往「备份与恢复」恢复。';
  @override
  String get ledgerGoBackup => '前往备份与恢复';
  @override
  String get rstarPhotoExternalPairHint =>
      '云端 .rstar 不含大图，将按云端增量照片清单配对；只恢复账本时不会改动照片代，成员头像仅随本机备份恢复。';
  @override
  String rstarRestoreSelectedCount(int count) => '恢复所选 $count 项';
  @override
  String rstarDomainLedgerSub(int count) => '整本账本与全部明细（$count 笔）';
  @override
  String get rstarDomainSettingsSub => '仅覆盖白名单设置键，不产生悬空引用';
  @override
  String rstarDomainRulesSub(int subscriptions) =>
      '自动记账覆盖项与 $subscriptions 个受管订阅';
  @override
  String get rstarDomainPhotosSub => '依赖账本；本机包含头像，云端按明细图配对';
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
  String get noRecentBill => 'No entries this month';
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
  String get quickSearch => 'Search';
  @override
  String get quickCalendar => 'Calendar';
  @override
  String get quickBudget => 'Budget';
  @override
  String get quickCycle => 'Cycles';
  @override
  String get quickReimburse => 'Reimbursement';
  @override
  String get quickReceivable => 'Receivables';
  @override
  String get quickLinks => 'Links';
  @override
  String get quickBackup => 'Backup';
  @override
  String get quickImportExport => 'Import/export';
  @override
  String get quickCloud => 'Cloud';
  @override
  String get quickRecycle => 'Trash';
  @override
  String get quickAutoBookkeeping => 'Auto entry';
  @override
  String get quickHomeSettings => 'Home layout';
  @override
  String get quickCreateSettings => 'Entry defaults';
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
  String get drawerCycle => 'Recurring entries';
  @override
  String get drawerReimburse => 'Reimbursement';
  @override
  String get drawerReceivable => 'Receivables';
  @override
  String get preReceiveTab => 'Receivable';
  @override
  String get prePayTab => 'Payable';
  @override
  String get prePendingTotal => 'Pending total';
  @override
  String get preEmptyReceive => 'No pending receivables';
  @override
  String get preEmptyPay => 'No pending payables';
  @override
  String get preConfirmTitle => 'Confirm receivable/payable';
  @override
  String get preConfirmAmount => 'Confirm amount';
  @override
  String get preConfirmOk => 'Confirm';
  @override
  String get msgPreAmountInvalid =>
      'Amount must be greater than 0 and not exceed the pending amount';
  @override
  String get msgPreConfirmFailed => 'Confirmation failed';
  @override
  String get batchConfirm => 'Confirm selected';
  @override
  String selectedCount(int count) =>
      count == 1 ? '1 selected' : '$count selected';
  @override
  String selectedCountOf(int selected, int total) =>
      '$selected/$total selected';
  @override
  String get msgPreBatchConfirmHint =>
      'Confirm the selected pending entries in full. Continue?';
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
  String get homeSettingsHint =>
      'Only changes how the home page is displayed, never your entries.';
  @override
  String get homeDisplaySection => 'Display';
  @override
  String get homeShowBudget => 'Show budget card';
  @override
  String get homeRecentDays => 'Recent entry days';
  @override
  String get homeRecentLimit => 'Max recent entries';
  @override
  String get homeRecentLimitHint =>
      'Applies together with days; default 6 entries';
  @override
  String get homeCardOrder => 'Card order';
  @override
  String get homeQuickEntries => 'Quick entries';
  @override
  String get homeQuickEmpty => 'All quick entries are hidden';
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
  String recycleHasItems(int count) =>
      count == 1 ? 'Recycle bin has 1 item' : 'Recycle bin has $count items';

  @override
  String get createTitle => 'New entry';
  @override
  String get editTitle => 'Edit entry';
  @override
  String get duplicateEntry => 'Duplicate';
  @override
  String get duplicateReady => 'Copied — edit and save';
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
  String get confirm => 'Confirm';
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
  String get dateLabel => 'Date';
  @override
  String get timeLabel => 'Time';
  @override
  String get dateTimePickerTitle => 'Select date & time';
  @override
  String get dateTimeYearUnit => 'Year';
  @override
  String get dateTimeMonthUnit => 'Month';
  @override
  String get dateTimeDayUnit => 'Day';
  @override
  String get dateTimeHourUnit => 'Hour';
  @override
  String get dateTimeMinuteUnit => 'Minute';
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
  String get deleteRefundChildBlocked =>
      'This refund entry cannot be deleted here. Undo it in Refund management.';
  @override
  String get deleteRefundedParentBlocked =>
      'This expense has a refund. Undo the refund before deleting it.';
  @override
  String get msgShareFailed => 'Share failed';
  @override
  String get errNetwork =>
      'Network error. Check your connection and try again.';
  @override
  String get errPermission => 'Permission denied.';
  @override
  String get errStorage => 'Storage error. Please try again.';
  @override
  String get errGeneric => 'Operation failed. Please try again.';
  @override
  String get networkDisabledGeneric =>
      'Network master switch is off. To use network features, turn it on in Settings → Network controls.';
  @override
  String get alipanErrorNetworkDisabled =>
      "Network master switch is off, so Aliyun Drive can't be reached. Turn it on in Settings → Network controls.";

  // ---- Network control page & feature statuses (76b) ----
  @override
  String get networkControlTitle => 'Network controls';
  @override
  String get networkControlEntrySubtitle => 'Manage network features';
  @override
  String get networkMasterTitle => 'Network master switch';
  @override
  String get networkMasterSubtitleOn =>
      'The app accesses the network as configured. Local bookkeeping, local backup, local restore, and import/export are unaffected.';
  @override
  String get networkMasterSubtitleOff =>
      'No new network requests will be made.';
  @override
  String get networkMasterNote =>
      'Requests or authorization pages already opened may still finish.';
  @override
  String get networkFeaturesSection => 'Network status by feature';
  @override
  String get networkFeatureFxSubtitle => 'Automatic exchange-rate updates';
  @override
  String get networkFeatureHolidaySubtitle =>
      'Holiday and adjusted workday data';
  @override
  String get networkFeatureUpdateSubtitle => 'Update checks and release links';
  @override
  String get networkFeatureCloudSubtitle =>
      'Aliyun Drive, cloud backup, cloud restore, and photo sync';
  @override
  String get networkFeatureSubscriptionSubtitle =>
      'Rule subscription updates and link import';
  @override
  String get networkDisabledGo => 'Open Network controls';
  @override
  String get holidayNetworkDisabledReason =>
      "Network master switch is off, so online holiday data can't be enabled.";

  // ---- Official rules source note (77-A) ----
  @override
  String get rulesOfficialScopeNote =>
      'Official v2 rules cover 4 apps / 15 scenes / 41 rules and use the /rules-feed/v2/ download path. No rule requests are sent while the main Network switch is off.';
  @override
  String get rulesNetworkPaused =>
      'The main Network switch is off. Rule checks are paused and will not send requests or advance retries.';

  // ---- Official rules card, consent notice, and auto-update (77-A) ----
  @override
  String get rulesOfficialCardTitle => 'Official rules subscription';
  @override
  String get rulesOfficialPackName => 'Rstar Official Rules';
  @override
  String get rulesOfficialNotInstalled =>
      'Official rules are not installed. Agree to download them when online before automatic bookkeeping can start.';
  @override
  String get rulesOfficialFirstImportPending =>
      'The official rules download is not finished yet; it will retry on schedule when online.';
  @override
  String rulesOfficialInstalledVersion(String version) =>
      'Installed version $version';
  @override
  String get rulesOfficialCheckUpdate => 'Check for updates';
  @override
  String get rulesOfficialRetry => 'Retry';
  @override
  String get rulesOfficialSubAutoUpdate => 'Auto-update this subscription';
  @override
  String get rulesOfficialUpdating => 'Checking for updates…';
  @override
  String rulesOfficialUpdatedTo(String version) =>
      'Updated to version $version';
  @override
  String rulesOfficialImportedVersion(String version) =>
      'Imported version $version';
  @override
  String get rulesOfficialMirrorStaleNotice =>
      'Mirrors have not synced to the installed version yet';
  @override
  String get rulesOfficialHistoryTitle => 'Update history';
  @override
  String get rulesOfficialHistoryEmpty => 'No update history yet';
  @override
  String get rulesOfficialDetailsToggle => 'View source and privacy details';
  @override
  String get rulesOfficialDetailsHide => 'Hide source and privacy details';
  @override
  String get rulesOfficialSourceDetailsTitle => 'Source and privacy details';
  @override
  String get rulesOfficialMirrorListTitle =>
      'Four download services are tried in this order (mirrors are not hidden):';
  @override
  String get rulesOfficialCacheNote =>
      'Mirrors may cache for about 12 hours and are not instantaneous. Automatic checks run about once every 24 hours (on foreground launch/resume, plus manual checks). Failures keep the local last-good pack and retry automatically.';
  @override
  String get rulesOfficialRequestNote =>
      'Rule fetches send GET only; the only explicit request headers are a fixed User-Agent and Accept.';
  @override
  String get rulesOfficialRequestNoIds =>
      'No app version, device/install ID, account, Cookie, Authorization, Referer, or conditional headers are sent. Third-party services can see your IP address, request time and this fixed identifier.';
  @override
  String get rulesOfficialStorageNote =>
      'Rule packs and update state are stored in app-private storage. Rule checks do not read or send your ledgers, accounts, or screenshots.';
  @override
  String get rulesOfficialDiagnosticsTitle => 'Details / diagnostics';
  @override
  String rulesOfficialDiagnosticsErrorCode(String code) => 'Error code: $code';
  @override
  String rulesOfficialDiagnosticsSourceHost(String host) =>
      'Adopted host: $host';
  @override
  String rulesOfficialDiagnosticsVisitedHosts(String hosts) =>
      'Visited mirrors: $hosts';
  @override
  String rulesOfficialLastSuccess(String time) => 'Last success: $time';
  @override
  String get rulesOfficialStaleSourceWarning =>
      'Another source is using the official rules identifier. Delete the old subscription, then add the official rules again.';
  @override
  String get rulesOfficialArchivesTitle => 'Version history';
  @override
  String rulesOfficialArchiveVersion(String version) => 'Version $version';
  @override
  String rulesOfficialArchiveSummary(int appCount, int ruleCount) =>
      '$appCount apps · $ruleCount rules';
  @override
  String get rulesOfficialArchiveCurrent => 'Current version';
  @override
  String get rulesOfficialRestoreAction => 'Restore this version';
  @override
  String get rulesOfficialRestoreTitle => 'Restore older official rules';
  @override
  String rulesOfficialRestoreConfirm(String current, String target) =>
      'Restore official rules from version $current to version $target. Downloaded rules, subscription switches, overrides and version choices are kept. Official subscription auto-update is paused by default after restoring; if you turn it back on, the next check will replace it with the latest remote version.';
  @override
  String rulesOfficialRestoreDone(String version) =>
      'Restored version $version';
  @override
  String get rulesOfficialRestoredSuspendNote =>
      'Official subscription auto-update was paused after restoring; you can turn it back on with the switch above.';
  @override
  String rulesHistoryImported(String version) => 'Imported version $version';
  @override
  String get rulesHistoryImportedNoVersion => 'Official rules imported';
  @override
  String rulesHistoryUpdated(String version) => 'Updated to version $version';
  @override
  String get rulesHistoryUpdatedNoVersion => 'Official rules updated';
  @override
  String rulesHistoryRestored(String version) => 'Restored version $version';
  @override
  String get rulesHistoryRestoredNoVersion => 'Official rules restored';
  @override
  String rulesHistoryFailed(String reason) => 'Not updated: $reason';
  @override
  String get rulesStateCorruptNotice =>
      'The rule update state file was damaged and has fallen back to defaults.';
  @override
  String get rulesErrorMirrorInconsistent =>
      'Official rule mirrors disagree. The current rules were kept; try again later';
  @override
  String get rulesErrorNetwork =>
      'Network unavailable. The current rules were kept; try again later';
  @override
  String get rulesErrorIdSourceConflict =>
      'A non-official subscription with the same identifier exists and was not overwritten. Delete the old subscription, then add the official rules again';
  @override
  String get rulesErrorUnsupportedPack =>
      'This app version does not support that official rules pack yet';
  @override
  String get rulesErrorInvalidPack =>
      'The official rules pack is invalid. The current rules were kept';
  @override
  String get rulesErrorStorage =>
      'Could not save rule update state; try again later';
  @override
  String get rulesErrorGeneric =>
      'The check did not finish. The current rules were kept; try again later';

  // ---- Network master switch off: exchange rates and external links (76c) ----
  @override
  String get fxErrorNetworkDisabled =>
      "Network master switch is off, so exchange rates can't be updated. Turn it on in Settings → Network controls.";
  @override
  String get fxNetworkDisabledBanner =>
      "Network master switch is off; exchange rates won't update automatically.";
  @override
  String get fxMasterDisabled => 'Network master switch is off';
  @override
  String get externalLinkNetworkDisabled =>
      "Network master switch is off, so the link wasn't opened. Turn it on in Settings → Network controls.";

  // ---- Network master switch off: cloud, backup, and restore (76d) ----
  @override
  String get cloudNetworkDisabledBanner =>
      'Network master switch is off; cloud backup and photo sync are unavailable. Local backup, local restore, and import/export still work.';
  @override
  String get restoreKeptNetworkOffNotice =>
      'Backup restored. To protect your privacy, the network master switch stays off. Turn it on in Settings → Network controls if needed.';
  @override
  String get restoreNetworkSaveFailedNotice =>
      "Backup restored, but the off setting couldn't be saved; network stays off for this session. If it turns back on after a restart, turn it off again in Settings → Network controls.";
  @override
  String get restoreAdoptedNetworkSettingNotice =>
      "Couldn't read this device's setting, so the backup's network switch setting was used. Adjust it in Settings → Network controls if needed.";
  @override
  String get restoreNetworkReadFailedNotice =>
      "Couldn't confirm the network setting, so it stays off. Adjust it in Settings → Network controls if needed.";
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
  String get properties => 'Properties';
  @override
  String get moveUp => 'Up';
  @override
  String get moveDown => 'Down';
  @override
  String get stepDown => 'Decrease';
  @override
  String get stepUp => 'Increase';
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
  String get addCurrency => 'Add currency';
  @override
  String get currencyCode => 'Code';
  @override
  String get currencyDeleteHint =>
      'This cannot be undone. Currencies used by books, accounts or entries are kept.';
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
  String get cyclesTitle => 'Recurring entries';
  @override
  String get newCycle => 'New recurring entry';
  @override
  String get editCycle => 'Edit recurring entry';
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
  @override
  String get cycleCustomDays => 'Interval days';
  @override
  String get cycleWorkday => 'Workdays';
  @override
  String get workdayNone => 'Any day';
  @override
  String get workdayWeekday => 'Mon–Fri';
  @override
  String get workdayLegal => 'Statutory workdays';
  @override
  String get workdayUnavailable =>
      'Holiday data unavailable; connect and retry';
  @override
  String get cycleEndMode => 'Ends';
  @override
  String get endNever => 'Never';
  @override
  String get cycleEndsOn => 'On date';
  @override
  String get endCount => 'After count';
  @override
  String get cycleEndDate => 'End date';
  @override
  String get cycleExecuteCount => 'Occurrences';
  @override
  String get cycleScheduleResetHint =>
      'Changing period, first run or end condition resets future progress';
  @override
  String get cycleWorkdaySkipped =>
      'Holiday data unavailable; workday cycles were skipped';
  @override
  String get cycleError => 'Run failed';
  @override
  String get newInstallment => 'New installment plan';
  @override
  String get installmentTotal => 'Total amount';
  @override
  String get installmentPeriods => 'Number of periods';
  @override
  String get batchMerge => 'Merge';
  @override
  String get batchCopy => 'Copy';
  @override
  String get batchSplit => 'Split';
  @override
  String get batchChangeDate => 'Change date';
  @override
  String get batchChangeCategory => 'Change category';
  @override
  String get batchChangeAccount => 'Change account';
  @override
  String get batchSimpleKindsOnly =>
      'Transfers and loans must be edited one by one';
  @override
  String get batchSameTypeRequired =>
      'Select entries of the same type (expense or income)';
  @override
  String get noCategoriesYet => 'This book has no categories yet';
  @override
  String get goCreateCategories => 'Create categories';
  @override
  String get copyCategories => 'Copy categories';
  @override
  String get pickSourceBook => 'Choose source book';
  @override
  String get noOtherBooks => 'No other book to copy from';
  @override
  String copyCategoriesDone(int groups, int categories) =>
      'Copied $groups groups and $categories categories';
  @override
  String copyCategoriesSkipped(int skipped) =>
      'Skipped $skipped duplicate or blank categories';
  @override
  String copyCategoriesFailed(String bookName) =>
      'Category copy did not finish; categories already written are kept. You can retry; if it keeps failing, check the diagnostic log (target book: $bookName)';
  @override
  String get copyToBook => 'Copy to another book';
  @override
  String get moveToBook => 'Move to another book';
  @override
  String moveToBookHint(String name) =>
      'Moves these entries to "$name" and removes them from the current book. Missing accounts and categories in the target book are created automatically; combo accounts move as a whole group; split, merged, refunded, pre-recorded and system entries cannot be transferred; entries with a loan counterparty cannot be transferred, and loans without a counterparty need one selected when the target book has members.';
  @override
  String copyToBookHint(String name) =>
      'Copies these entries to "$name" and leaves the current book unchanged. Missing accounts and categories in the target book are created automatically; combo accounts are copied as a whole group; split, merged, refunded, pre-recorded and system entries cannot be copied; entries with a loan counterparty cannot be copied, and loans without a counterparty need one selected when the target book has members.';
  @override
  String get noOtherBook => 'No other book available';
  @override
  String get booksLoadFailed => 'Failed to load books. Please try again.';
  @override
  String get transferRmbOnly =>
      'Transfers are only supported between RMB books';
  @override
  String get transferTargetNonRmb => 'Target book is not an RMB book';
  @override
  String transferCountSummary(int count) => 'This will include $count entries.';
  @override
  String transferComboCountSummary(int total, int groups, int members) =>
      'This will include $total entries (including $groups combo groups with $members entries).';
  @override
  String get transferFailed => 'Transfer failed. Please try again.';
  @override
  String get transferNoSelection => 'Select entries to transfer first';
  @override
  String get transferTargetRequired => 'Choose a target book';
  @override
  String get transferTargetMissing =>
      'Target book does not exist or was deleted';
  @override
  String get transferSameBook => 'Source and target books are the same';
  @override
  String get transferCurrencyMismatch =>
      'Source and target books use different currencies';
  @override
  String get transferNonRmb => 'Transfers are only supported between RMB books';
  @override
  String get transferSourceMissing =>
      'Source entry does not exist or was deleted';
  @override
  String get transferSourceAssetMissing =>
      'A source account or category is missing';
  @override
  String get transferSourceInvalid => 'Source data is invalid';
  @override
  String get transferMixedBooks => 'Selected entries belong to multiple books';
  @override
  String get transferDeleted => 'Selected entries were deleted';
  @override
  String get transferDuplicate =>
      'The target book has an item with the same name';
  @override
  String get transferComboRefund =>
      'A combo account contains a refund; the whole group cannot be transferred';
  @override
  String get transferRefund => 'Refunded entries cannot be transferred';
  @override
  String get transferSplitMerge =>
      'Split or merged entries cannot be transferred';
  @override
  String get transferMember =>
      'Entries with a loan counterparty cannot be transferred';
  @override
  String get transferPre => 'Pre-recorded entries cannot be transferred';
  @override
  String get transferSystem => 'System entries cannot be transferred';
  @override
  String get transferPhotoMissing => 'Photo file is missing or unavailable';
  @override
  String get transferPhotoInvalid =>
      'Photo path is invalid; transfer cancelled';
  @override
  String get transferPhotoFailed => 'Failed to copy photos. Please try again.';
  @override
  String splitPartAmount(int index) => 'Part $index amount';
  @override
  String get batchMergeHint =>
      'Only same account, currency and type expense/income; total stays unchanged';
  @override
  String get linkDeleteHint =>
      'Deleting a link keeps its entries and only removes the grouping';
  @override
  String get removeFromLink => 'Remove from link';
  @override
  String get accountExtra => 'Account details';
  @override
  String get accountCardNum => 'Card number';
  @override
  String get sharedLimitGroup => 'Shared limit group';
  @override
  String get sharedLimitHint =>
      'Cards in the same group share one credit limit';
  @override
  String get sharedLimits => 'Shared limits';
  @override
  String sharedLimitCount(int count) => 'Shared by $count accounts';
  @override
  String get maxLimit => 'Maximum limit';
  @override
  String get accountSort => 'Sort order';
  @override
  String get accountReorderHandle => 'Drag to reorder';
  @override
  String get accountReorderDisabled => 'Show all accounts to reorder';
  @override
  String get accountExpireDate => 'Card expiry';
  @override
  String get accountExpireDateHint => 'Used for card expiry reminders';
  @override
  String get billingDayModeThis => 'Statement day counts in current period';
  @override
  String get billingDayModeNext => 'Statement day counts in next period';
  @override
  String get annualFeeTypeAmount => 'Spend amount';
  @override
  String get annualFeeTypeMonths => 'Active months';
  @override
  String get annualFeeProgress => 'Progress';
  @override
  String get undoReconcile => 'Undo reconciliation';
  @override
  String get undoReconcileDone => 'The latest reconciliation was undone';
  @override
  String creditBillToday(String name) => '$name · statement day today';
  @override
  String creditRepayToday(String name) => '$name · repayment due today';
  @override
  String creditRepaySoon(String name, int days) =>
      '$name · repayment in $days days';
  @override
  String get sharePhoto => 'Share photo';
  @override
  String get cropPhoto => 'Crop';
  @override
  String reminderRepayText(String name) => '$name repayment due today';
  @override
  String reminderExpiryText(String name) => '$name card is expiring';
  @override
  String get remindRepay => 'Credit card repayment reminder';
  @override
  String get remindExpiry => 'Card expiry reminder';
  @override
  String get exportXlsxTitle => 'Export standard XLSX';
  @override
  String get exportXlsxHint => '18-column standard workbook; re-importable';
  @override
  String get helpTitle => 'Help';
  @override
  String get helpIntro =>
      'Rstar keeps your data in on-device SQLite; bookkeeping works offline.';
  @override
  String get helpDataTitle => 'Where data lives';
  @override
  String get helpDataBody =>
      'Books, entries and photos live in the app private folder. Uninstalling removes them, so back up first.';
  @override
  String get helpBackupTitle => 'Backup and restore';
  @override
  String get helpBackupBody =>
      'Create .rstar packages in Backup: with a password they are v3 encrypted, without one (after confirmation) they are v4 plain. v3/v4 back up and restore rule overrides and subscriptions together; older backups keep local rules on restore; the advanced auto_rules.ini and system backups do not include rules. Automatic backup requires a backup password (otherwise it is skipped). Restore replaces books, photos and rules as a whole (.db snapshots only replace books) and creates a safety copy first.';
  @override
  String get helpImportTitle => 'Import and export';
  @override
  String get helpImportBody =>
      'Both CSV and XLSX use the 18-column standard single-sheet format (the XLSX sheet name is fixed in Chinese; keep it unchanged) for export and re-import. Convert WeChat, Alipay, or legacy 14-column / six-sheet files with the conversion skill first.';
  @override
  String get createDefaultsTitle => 'Entry defaults';
  @override
  String get createResetAmount => 'Clear amount on "Save & add another"';
  @override
  String get commonRemarks => 'Common notes';
  @override
  String get commonRemarksHint =>
      'These notes appear in the note sheet together with recent ones.';
  @override
  String get addRemark => 'Add note';
  @override
  String get defaultKind => 'Default entry type';
  @override
  String get defaultAccount => 'Default account';
  @override
  String get autoFirstAccount => 'Use the first account automatically';
  @override
  String get deleteGeneratedDetails => 'Also delete generated entries';
  @override
  String get executeNow => 'Run now';
  @override
  String get retryCycle => 'Retry';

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
  String get saveDraft => 'Save draft';
  @override
  String get keypadBackspace => 'Backspace';
  @override
  String get keypadCollapse => 'Collapse';
  @override
  String get keyAgain => 'Again';
  @override
  String get payAccount => 'Payment account';
  @override
  String get receiveAccount => 'Receiving account';
  @override
  String get unselected => 'Not selected';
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
  String get billingDay => 'Billing day';
  @override
  String get repayDayTypeLabel => 'Repayment style';
  @override
  String get repayFixedDay => 'Fixed day';
  @override
  String get repayDelayed => 'Days after billing';
  @override
  String get hideWhenZero => 'Hide when balance is zero';
  @override
  String get showZeroBalanceAccounts => 'Show zero-balance accounts';
  @override
  String get hideZeroBalanceAccounts => 'Hide zero-balance accounts';
  @override
  String get accountActions => 'Account actions';
  @override
  String get accountChecked => 'Checked';
  @override
  String get accountReconcile => 'Reconcile';
  @override
  String get accountMarkChecked => 'Mark checked';
  @override
  String get accountMarkUnchecked => 'Unmark checked';
  @override
  String get reconcileActualBalance => 'Actual balance';
  @override
  String get reconcileDone => 'Reconciled';
  @override
  String get reconcileDiff => 'Difference';
  @override
  String get annualFee => 'Annual fee';
  @override
  String get annualFeeTypeFixed => 'Fixed annual fee';
  @override
  String get annualFeeTypeCount => 'Waived after N swipes';
  @override
  String get annualFeeAmount => 'Annual fee amount';
  @override
  String get annualFeeCount => 'Swipes to waive';
  @override
  String get annualFeeDelete => 'Delete annual fee rule';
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
  String get recentRemarkTitle => 'Common notes';
  @override
  String get noRecentRemark => 'No common notes';
  @override
  String get templates => 'Templates';
  @override
  String get detailAddress => 'Address';
  @override
  String get memberPickerTitle => 'Select counterparty';
  @override
  String get manageMembers => 'Manage members';
  @override
  String get addMember => 'New member';
  @override
  String get editMember => 'Edit member';
  @override
  String get membersPageHint => 'Members are used only as loan counterparties';
  @override
  String get memberPickerEmpty => 'No available members';
  @override
  String get memberDeletedFallback => 'Deleted member';
  @override
  String memberDeletedLabel(String name) {
    final trimmed = name.trim();
    return trimmed.isEmpty ? memberDeletedFallback : '$trimmed (deleted)';
  }

  @override
  String get defaultMember => 'Default member';
  @override
  String get changeAvatar => 'Change avatar';
  @override
  String get removeAvatar => 'Remove avatar';
  @override
  String get splitEvenly => 'Split evenly';
  @override
  String get comboAccountTitle => 'Combined accounts';
  @override
  String get comboDeleteHint =>
      'This removes the whole combo entry and all of its account parts. Continue?';
  @override
  String get msgComboAtLeastTwo => 'Choose at least two accounts';
  @override
  String get msgComboSumMismatch =>
      'Account amounts must add up to the entry amount';
  @override
  String get saveAsTemplate => 'Save as template';
  @override
  String get templateName => 'Template name';
  @override
  String get msgTemplateSaved => 'Template saved';
  @override
  String get msgTemplateNameRequired => 'Enter a template name';
  @override
  String get msgNoTemplates => 'No templates yet';
  @override
  String get legacyForeignTemplateHint =>
      'Legacy foreign-currency template; save it again';
  @override
  String get legacyForeignTemplateApplied =>
      'Amount from a legacy foreign-currency template was not applied; enter it in the current book currency.';
  @override
  String get membersEmpty =>
      'No members yet; add one to use as a loan counterparty';
  @override
  String get refundTitle => 'Refund';
  @override
  String get addRefund => 'Add refund';
  @override
  String get refundedTotal => 'Refunded';
  @override
  String get refundable => 'Refundable';
  @override
  String get refundAmount => 'Refund amount';
  @override
  String get refundExceeds => 'Refund exceeds the refundable amount';
  @override
  String get refundDifference => 'Refund difference';
  @override
  String get refundDifferenceHint => 'Optional, e.g. replacement price gap';
  @override
  String get refundDifferenceInvalid => 'Invalid refund difference';
  @override
  String get refundAccount => 'Refund account';
  @override
  String get myBooks => 'Books';
  @override
  String get msgSelectCounterpartyMember => 'Select a loan counterparty';
  @override
  String get counterpartyRequired => 'Select a counterparty member for loans';
  @override
  String get counterpartyDeleted => 'The selected counterparty was deleted';
  @override
  String get counterpartyInvalid => 'The selected counterparty is invalid';
  @override
  String get counterpartyNotAllowed =>
      'Only loans can have a counterparty member';
  @override
  String get counterpartyPresent =>
      'Clear the loan counterparty before changing the type';
  @override
  String get comboLoanNotAllowed => 'Combined accounts do not support loans';
  @override
  String get transferCounterpartyRequired =>
      'Select a counterparty for loans before transferring to a book with members';
  @override
  String get migrationErrPending => 'Data upgrade is pending confirmation';
  @override
  String get migrationErrConfirmationRequired =>
      'Please confirm the data upgrade from a fresh preview';
  @override
  String get migrationErrPreviewChanged =>
      'Data changed after preview; review the preview again';
  @override
  String get migrationErrNotPending => 'There is no pending upgrade';
  @override
  String get migrationErrFutureVersion =>
      'This data comes from a newer app version and cannot be opened';
  @override
  String get migrationErrInvalidTarget =>
      'This upgrade operation is not available';
  @override
  String get migrationErrGeneric => 'Data upgrade failed, please retry';
  @override
  String get startupRescueBlocked =>
      'Incomplete recovery or a corrupted database file was detected; opening is blocked to preserve local data';
  @override
  String get startupOpenFailed =>
      'Failed to open the database. Please try again.';
  @override
  String get csvLegacyRemovedColumns =>
      'The legacy role/tag/shop CSV columns contain data and are no longer supported';
  @override
  String get csvV3Unsupported =>
      'CSV v3 is no longer supported; export again with this version';
  @override
  String get csvErrGeneric => 'Unsupported CSV file';
  @override
  String get importErrPreflightStale =>
      'The file changed. Run the precheck again before confirming.';
  @override
  String get importErrSkipSelectionInvalid =>
      'The skipped-row selection is invalid. Run the precheck again and confirm.';
  @override
  String get importErrSkipGroupIncomplete =>
      'Refund groups and combo groups must be skipped as a whole. Choose the full group again.';
  @override
  String get importErrSkipLineNotInvalid =>
      'One of the selected rows cannot be skipped. Choose only rows with problems.';
  @override
  String get importErrTooManyInvalidRows =>
      'More than 200 rows need to be skipped. Fix the file or split it and try again.';
  @override
  String get importErrNoValidRows =>
      'No valid rows can be imported. Check the file contents.';
  @override
  String get importErrMissingItemUnresolved =>
      'Some missing items still need a mapping or creation choice. Complete the choices or use the import confirmation plan instead.';
  @override
  String get importErrMissingItemChoiceInvalid =>
      'A missing-item choice is invalid. Pick an existing item again or adjust the creation details.';
  @override
  String get importErrMissingItemAmbiguous =>
      'Several items share this name. Choose one existing item explicitly.';
  @override
  String get importErrCreateNameDuplicate =>
      'The new name conflicts with an existing item or category group. Use another name.';
  @override
  String get importErrMissingItemConflict =>
      'Two new subcategories would share the same name. Give one a different name or map it to an existing subcategory.';
  @override
  String get importErrCategoryParentUnresolved =>
      'The parent category group for a subcategory is unresolved. Choose or create the group first.';
  @override
  String get importErrTooManyMissingItems =>
      'More than 200 missing items need attention. Add them first or split the file and try again.';
  @override
  String get exportErrGeneric =>
      'Export was blocked. Check the data and try again.';
  @override
  String get exportErrRefDeleted =>
      'A referenced account, category, or member was deleted or is missing. Restore it, then export again.';
  @override
  String get exportErrCurrencyUnusable =>
      'A currency is disabled or not supported for export. Enable it or switch to a currency with 0 or 2 decimals.';
  @override
  String get exportErrCurrencySnapshotMissing =>
      'The foreign currency amount or exchange rate is missing or invalid. Fix the entry currency or complete the original amount and exchange rate.';
  @override
  String get exportErrGroupMissing =>
      'An expense or income entry has no category group. Choose a category group first.';
  @override
  String get exportErrLoanRoleUnresolved =>
      'The loan direction could not be determined. Set the loan direction or fix the category first.';
  @override
  String get exportErrRefundInconsistent =>
      'Refund data is inconsistent. Fix the refund entries first.';
  @override
  String get exportErrRefundComboOverlap =>
      'This entry is both part of a combo payment and a refund. Remove it from the combo or resolve the refund before exporting.';
  @override
  String get exportErrPhotoPackageV2Required =>
      'This content needs the new format and cannot be included in a photo export yet. Use CSV/XLSX or a full backup instead.';
  @override
  String get exportWarningTransferCategoryIgnored =>
      'The category on a transfer entry was ignored.';
  @override
  String get exportWarningCategoryMissing =>
      'Some entries have no subcategory. They can still be exported.';
  @override
  String get exportWarningImportKeyPlaintextOmitted =>
      'A legacy duplicate-check key was left out to avoid exposing an order number.';
  @override
  String get exportWarningRefundGroupOutOfScope =>
      'Some refund groups were left out because the parent entry is outside the selected time range.';
  @override
  String get exportWarningLoanRoleCustom =>
      'Custom loan categories are saved with an explicit direction in the new format.';
  @override
  String get v2ReasonRefund =>
      'Contains refund data. The file will use the new format.';
  @override
  String get v2ReasonRefundDiff =>
      'Contains a refund difference. The file will use the new format.';
  @override
  String get v2ReasonTargetAmount =>
      'Contains transfer or loan two-sided amounts. The file will use the new format.';
  @override
  String get v2ReasonCombo =>
      'Contains combo payments. The file will use the new format.';
  @override
  String get v2ReasonDueDate =>
      'Contains loan due dates. The file will use the new format.';
  @override
  String get v2ReasonFeeIncluded =>
      'Contains fee-included amounts. The file will use the new format.';
  @override
  String get v2ReasonImportKey =>
      'Contains new-format duplicate-check keys. The file will use the new format.';
  @override
  String get v2ReasonIsReimburse =>
      'Contains reimbursement flag differences. The file will use the new format.';
  @override
  String get importSkippedMemberSplit => 'Legacy member split rows skipped';
  @override
  String get importDroppedTagsShops => 'Legacy tag/shop data dropped';
  @override
  String get memberErrGeneric => 'Member operation failed';
  @override
  String get migrationDialogTitle => 'Confirm data upgrade';
  @override
  String get migrationDialogDeletedTitle => 'Entries to be deleted';
  @override
  String get migrationDialogCleanupTitle => 'Data to be cleaned up';
  @override
  String get migrationDialogComboSplitTitle => 'Combined entries to split';
  @override
  String get migrationDialogLoading => 'Building upgrade preview…';
  @override
  String get migrationDialogLoadFailed => 'Could not load upgrade preview';
  @override
  String get migrationDialogConfirmFailed => 'Could not confirm upgrade';
  @override
  String get migrationDialogConfirm => 'Confirm upgrade';
  @override
  String get migrationDialogExit => 'Not now, exit';
  @override
  String get migrationV12Title => 'Confirm data upgrade';
  @override
  String get migrationV12Intro =>
      'This upgrade cannot be undone, and older app versions cannot open the data. No entries will be deleted; only legacy feature links and settings are cleaned up, and existing entries stay unchanged.';
  @override
  String migrationV12IntroWithDelete(int count) =>
      'This upgrade cannot be undone, and older app versions cannot open the data. $count ${count == 1 ? 'entry' : 'entries'} will be deleted and cannot be recovered; other changes only clean legacy feature links without deleting entries.';
  @override
  String get migrationV12NoDeleteHeadline => 'No entries will be deleted';
  @override
  String migrationV12DeletedTitle(int count) =>
      count == 1 ? '1 entry will be deleted' : '$count entries will be deleted';
  @override
  String get migrationV12DeletedHint =>
      'Take screenshots or export first if you want to keep them; deletion cannot be undone (legacy member split entries are no longer supported; photo files are kept).';
  @override
  String get migrationV12CleanupNoDeleteTitle =>
      'Legacy feature links to be cleaned';
  @override
  String get migrationV12CleanupNoDeleteNote =>
      'The following only cleans legacy feature links and settings; no entries will be deleted.';
  @override
  String get migrationV12CleanupKeepTitle =>
      'Other link cleanup (no entries deleted)';
  @override
  String get migrationV12CleanupKeepNote =>
      'These link cleanups do not delete any entries.';
  @override
  String get migrationV12ShareSummaryMembers => 'Member split';
  @override
  String get migrationV12ReasonLegacySplit => 'Legacy member split';
  @override
  String get migrationV12ReasonCorruptShare => 'Corrupt member split';
  @override
  String get migrationV12ReasonComboCascade => 'Removed with combo group';
  @override
  String get migrationV12ReasonRefundCascade => 'Removed with refund child';
  @override
  String get migrationV12TagShopTitle => 'Tags and merchants';
  @override
  String get migrationV12TagShopBody =>
      'Tags, merchants, their groups and entry links will be cleaned up (links cleaned, entries kept); user-created empty groups count too.';
  @override
  String get migrationV12BudgetTitle => 'Legacy budget hidden scopes';
  @override
  String get migrationV12BudgetBody =>
      'Legacy member/tag/merchant hidden scopes on budget items will be cleaned up (settings cleaned, entries kept), keeping category/account dimensions.';
  @override
  String get migrationV12CleanupMemberSplit =>
      'Member split links (links cleaned, entries kept)';
  @override
  String get migrationV12CleanupLoanCounterparty =>
      'Loan counterparty (links cleaned, entries kept)';
  @override
  String get migrationV12CleanupComboSplit =>
      'Combined entries split (entries kept)';
  @override
  String get migrationV12CleanupSavedFilters => 'Saved filters';
  @override
  String get migrationV12CleanupTemplates => 'Templates';
  @override
  String get migrationV12CleanupAutoMaps => 'Auto mappings';
  @override
  String migrationV12CleanupCount(String kind, int count, String showName) {
    final unit = _migrationV12CleanupUnit(kind);
    return showName.isEmpty ? '$count $unit' : '$count $unit · $showName';
  }

  String _migrationV12CleanupUnit(String kind) {
    switch (kind) {
      case 'member_split_links_cleaned':
      case 'loan_counterparties_cleared':
      case 'detail_tag_links_removed':
      case 'detail_shop_fields_cleared':
        return 'links';
      default:
        return 'settings';
    }
  }

  @override
  String get migrationV12Confirm => 'I understand, continue';
  @override
  String get migrationV12Exit => 'Not now, exit';
  @override
  String get migrationV12Retry => 'Retry';
  @override
  String get migrationV12Failed => 'Upgrade failed, please retry';
  @override
  String migrationDeletedReasonText(String code) {
    switch (code) {
      case 'legacy_split':
        return migrationV12ReasonLegacySplit;
      case 'corrupt_share':
        return migrationV12ReasonCorruptShare;
      case 'combo_cascade':
        return migrationV12ReasonComboCascade;
      case 'refund_cascade':
        return migrationV12ReasonRefundCascade;
      default:
        return 'Legacy entry';
    }
  }

  @override
  String migrationCleanupKindText(String kind) {
    switch (kind) {
      case 'non_borrow_split_records_deleted':
        return 'Legacy member split entries';
      case 'loan_counterparties_cleared':
        return migrationV12CleanupLoanCounterparty;
      case 'member_split_links_cleaned':
        return migrationV12CleanupMemberSplit;
      case 'combo_groups_split_cleared':
        return migrationV12CleanupComboSplit;
      case 'tags_removed':
        return 'Tags removed';
      case 'tag_groups_removed':
        return 'Tag groups removed';
      case 'detail_tag_links_removed':
        return 'Entry tag links removed (links cleaned, entries kept)';
      case 'shops_removed':
        return 'Shops removed';
      case 'shop_groups_removed':
        return 'Shop groups removed';
      case 'detail_shop_fields_cleared':
        return 'Entry shop fields cleared (links cleaned, entries kept)';
      case 'budget_items_scope_cleaned':
        return 'Legacy budget scopes cleaned';
      case 'saved_filter_fields_cleaned':
        return migrationV12CleanupSavedFilters;
      case 'template_fields_cleaned':
        return migrationV12CleanupTemplates;
      case 'auto_maps_removed':
        return migrationV12CleanupAutoMaps;
      default:
        return kind;
    }
  }

  @override
  String get msgNoAccount => 'No accounts yet';
  @override
  String get msgLocationDisabled => 'Please enable location services';
  @override
  String get msgLocationDenied => 'Location permission denied';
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
  String get deleteRecycleHint =>
      'Deleted entries can be restored from the recycle bin';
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
  String get searchHint => 'Search amount, category or note';
  @override
  String get searchTip => 'Search by amount, category and note';
  @override
  String get searchTipFilter =>
      'Tap the funnel at top right for advanced filters';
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
  String get filterCurrency => 'Currency';
  @override
  String get filterAmountRangeNote =>
      'Amount range uses the book display currency; the currency filter still matches each entry by its original currency.';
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
  @override
  String get photoDataBroken =>
      'This entry\'s photo data is invalid; photo changes are unavailable';
  @override
  String get photoViewerTitle => 'Photos';
  @override
  String get photoViewerEmpty => 'No photos';
  @override
  String get photoViewerAdd => 'Add photo';
  @override
  String get photoViewerDelete => 'Remove photo';
  @override
  String get photoViewerDeleteTitle => 'Remove this photo from the entry?';
  @override
  String get photoViewerDeleteBody =>
      'Only removes it from the entry; the file stays on your phone.';
  @override
  String get photoViewerReorderHint =>
      'Tap to switch, press and hold to reorder';
  @override
  String get photoSourceCamera => 'Camera';
  @override
  String get photoSourceGallery => 'Choose from gallery';
  @override
  String get msgPhotoUnavailable =>
      'This entry was deleted or is no longer writable';
  @override
  String photoPosition(int index, int total) => 'Photo $index of $total';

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
  String get bookIcon => 'Book icon';
  @override
  String get copyTemplates => 'Copy templates';
  @override
  String get copyTemplatesHint =>
      'Copy templates from another book into this one';
  @override
  String templatesCopied(int count) =>
      count == 1 ? 'Copied 1 template' : 'Copied $count templates';
  @override
  String get currencyLocked => 'Currency cannot be changed after creation';
  @override
  String get currencyRmbOnly => 'Only CNY books are supported in this version';
  @override
  String get currencyNonRmbReadOnly =>
      'This legacy non-CNY book is pending currency audit. It is read-only and displayed in CNY.';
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
  String get manageCategories => 'Manage categories';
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
  String get categoryCheck => 'Check categories';
  @override
  String get categoryCheckTitle => 'Check categories';
  @override
  String get categoryCheckRecheck => 'Recheck';
  @override
  String get categoryCheckScope => 'Current book · All types';
  @override
  String categoryCheckSummary(int nodeCount, int issueCount) =>
      '$nodeCount nodes involved, $issueCount issues in total';
  @override
  String get categoryCheckSelectAllFiltered => 'Select all in filter';
  @override
  String get clearSelection => 'Clear';
  @override
  String categoryCheckSelected(int count) =>
      '$count selected (deduplicated by node)';
  @override
  String categoryCheckDeleteSelected(int count) => 'Delete selected ($count)';
  @override
  String get categoryCheckConfirmTitle => 'Delete selected categories?';
  @override
  String categoryCheckConfirmBody(int groups, int categories, int cascaded) =>
      'This will delete $groups groups and $categories categories '
      '($cascaded of the categories are removed through group cascade). '
      'Deleting a group also soft-deletes its subcategories; historical entries are kept, '
      'and the categories can no longer be selected; all deleted rows are stored in the current book, '
      'so groups and their subcategories must be restored separately from the recycle bin. '
      'If a parent group is still deleted or missing after restoring an orphan category, '
      'it may remain hidden and be flagged again; '
      'items with cross-book ownership mismatches stored in another book cannot be deleted here '
      'and are excluded from this batch.';
  @override
  String get categoryCheckStorageReadonly =>
      'Book storage is read-only or deleted';
  @override
  String get categoryCheckBookMismatchManual =>
      'Cross-book ownership mismatch: repair manually or via a migration task; not deleted here';
  @override
  String categoryCheckDeleted(int affected, int remaining) =>
      'Deleted $affected categories, $remaining issues remaining';
  @override
  String get categoryCheckRetry => 'Retry';
  @override
  String get categoryCheckClean => 'Categories look good. No issues found.';
  @override
  String get categoryCheckFailed => 'Check failed';
  @override
  String get categoryCheckStale => 'Results changed. Recheck and try again.';
  @override
  String get categoryCheckBookUnavailable =>
      "Couldn't get the current book. Please try again.";
  @override
  String get categoryCheckStateSelected => 'Selected';
  @override
  String get categoryCheckStateUnselected => 'Not selected';
  @override
  String get categoryCheckNoFiltered => 'No issues in this filter';
  @override
  String categoryCheckGroupCascade(int count) =>
      'Also deletes $count subcategories';
  @override
  String get categoryCheckGroupCrossBook =>
      'Contains subcategories stored in another book; cannot delete';
  @override
  String categoryCheckParentGroup(String name) => 'Category group: $name';
  @override
  String get categoryCheckEmptyName => '(blank name)';
  @override
  String categoryCheckDupGroupCard(String name) => 'Duplicate group "$name"';
  @override
  String categoryCheckDupCategoryCard(String name) =>
      'Duplicate category "$name"';
  @override
  String get categoryCheckExceptionCard => 'Issues';
  @override
  String categoryCheckDupWith(int count) => 'Same name as $count other(s)';
  @override
  String get categoryCheckIssueDupGroup => 'Duplicate group';
  @override
  String get categoryCheckIssueDupCategory => 'Duplicate category';
  @override
  String get categoryCheckIssueBlankLike => 'Blank name';
  @override
  String get categoryCheckIssueOrphanMissing => 'Parent group missing';
  @override
  String get categoryCheckIssueOrphanDeleted => 'Parent group deleted';
  @override
  String get categoryCheckIssueBookMismatch => 'Cross-book ownership mismatch';
  @override
  String get categoryCheckIssueTypeMismatch => 'Type mismatch';
  @override
  String get categoryCheckStrategyMost => 'Keep most content';
  @override
  String get categoryCheckStrategyOldest => 'Keep oldest';
  @override
  String get categoryCheckStrategyNewest => 'Keep newest';
  @override
  String get categoryCheckStrategyHint =>
      'Smart keep: keep 1 per group and select only extras';
  @override
  String get categoryCheckSelectAllPending => 'Select all to delete';
  @override
  String get categoryCheckSuggestKeep => 'Suggested keep';
  @override
  String get categoryCheckPendingCleanup => 'To clean up';
  @override
  String get categoryCheckSetKeep => 'Keep this';
  @override
  String get categoryCheckNoKeepWarning =>
      'No item kept in this group; all will be soft-deleted';
  @override
  String categoryCheckConfirmRetention(int keep, int deleted, int cascaded) =>
      'Keep $keep, soft-delete $deleted duplicate items (including $cascaded cascaded subcategories); existing entries are not affected';
  @override
  String categoryCheckUsedDetails(int count) =>
      count == 1 ? 'Linked to 1 entry' : 'Linked to $count entries';
  @override
  String categoryCheckSampleChildren(List<String> names, bool hasMore) =>
      'Includes: ${names.join(', ')}${hasMore ? ', etc.' : ''}';
  @override
  String get categoryCheckCreatedOlder => 'Created earlier';
  @override
  String get categoryCheckCreatedNewer => 'Created later';
  @override
  String get categoryIcon => 'Icon';
  @override
  String get categoryColor => 'Color';
  @override
  String get categoryIconAuto => 'Not set (auto by category name)';
  @override
  String get categoryIconAutoHint =>
      'When not set, the icon matches the category name';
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
  String get budgetItemEmpty => 'No periodic budgets yet';
  @override
  String get budgetItemPeriodic => 'Periodic budgets';
  @override
  String get newBudgetGroup => 'New budget group';
  @override
  String get newBudgetItem => 'New periodic budget';
  @override
  String get editBudgetItem => 'Edit periodic budget';
  @override
  String get budgetUngrouped => 'Ungrouped';
  @override
  String get budgetTarget => 'Target type';
  @override
  String get budgetTargetExpense => 'Expense budget';
  @override
  String get budgetTargetIncome => 'Income target';
  @override
  String get budgetTargetBalance => 'Balance target';
  @override
  String get budgetName => 'Budget name';
  @override
  String get budgetItemNameRequired => 'Enter a budget name';
  @override
  String get budgetAmount => 'Budget amount';
  @override
  String get budgetAmountRequired => 'Enter a valid amount';
  @override
  String get budgetUsed => 'Used';
  @override
  String get budgetCarry => 'Carry';
  @override
  String get budgetCarryOver => 'Carry over';
  @override
  String get budgetCarryOverHint =>
      'Expense budgets only; carry left/overspend';
  @override
  String get budgetShowHome => 'Show on home';
  @override
  String get budgetGroup => 'Group';
  @override
  String get budgetScope => 'Scope';
  @override
  String get budgetScopeAll => 'All';
  @override
  String get budgetScopeGroup => 'Category group';
  @override
  String get budgetScopeCategory => 'Subcategory';
  @override
  String get budgetScopeAccount => 'Account';
  @override
  String get budgetPeriodMonth => 'Month';
  @override
  String get budgetPeriodYear => 'Year';
  @override
  String get budgetPeriodWeek => 'Week';
  @override
  String get budgetPeriodDay => 'Day';
  @override
  String get budgetPeriodCustom => 'Custom';
  @override
  String get budgetCustomDays => 'Custom days';
  @override
  String get budgetTransferFrom => 'From budget';
  @override
  String get budgetTransferTo => 'To budget';
  @override
  String get budgetTransferPick => 'Pick two different budgets';
  @override
  String budgetPeriodName(int period) => switch (period) {
    1 => 'Year',
    2 => 'Week',
    3 => 'Day',
    4 => 'Custom',
    _ => 'Month',
  };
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
  String get cycleTypeFamily => 'Family';
  @override
  String get newFamilyCycle => 'New family card';
  @override
  String get familyTarget => 'Target balance';
  @override
  String get familyFromAccount => 'Top-up source account';
  @override
  String get familyHint =>
      'Each run brings the family card balance to the target: below target transfers in, above target transfers back.';
  @override
  String get familySameAccount =>
      'Family card and source account must be different';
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
  String get settingsBooksSubtitle => 'Book names, icons and order';
  @override
  String get settingsCategoriesSubtitle =>
      'Add, rename, reorder and style category groups and subcategories';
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
  String get dailyReminderTitle => 'Daily reminder';
  @override
  String get dailyReminderSubtitle => 'Remind me to record at a fixed time';
  @override
  String get reminderTime => 'Reminder time';
  @override
  String get reminderEnabled => 'Enable daily reminder';
  @override
  String get reminderScheduled => 'Daily reminder scheduled';
  @override
  String get reminderCancelled => 'Daily reminder disabled';
  @override
  String get reminderRepayTime => 'Repayment reminder time';
  @override
  String get reminderExpiryTime => 'Card expiry reminder time';
  @override
  String get reminderCustomTitle => 'Custom reminders';
  @override
  String get reminderCustomAdd => 'Add reminder';
  @override
  String get reminderCustomEmpty => 'No custom reminders yet';
  @override
  String get reminderCustomName => 'Reminder name';
  @override
  String get reminderCustomAlarm => 'Ring (alarm-style reminder)';
  @override
  String get reminderCustomDaily => 'Repeats daily';
  @override
  String get reminderExactTitle => 'Exact alarm permission';
  @override
  String get reminderExactBody =>
      'Exact alarms are not allowed, so reminders may arrive a few minutes late. Allow it to fire at the selected minute.';
  @override
  String get reminderExactAction => 'Allow';
  @override
  String get settingsNotifySubtitle => 'Entry and repayment reminders';
  @override
  String get settingsMembersSubtitle => 'Manage loan counterparties';
  @override
  String get settingsLinksSubtitle =>
      'Group related entries together for combined viewing and batch actions';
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
  String get settingsDeveloperOptionsSubtitle =>
      'On-device capture and local debugging';
  @override
  String get devOptionsTitle => 'Developer options';
  @override
  String get devCaptureTitle => 'Device capture channel';
  @override
  String get devCaptureSubtitleOff =>
      'Off by default. When on, it listens on loopback only.';
  @override
  String get devCaptureSubtitleOn =>
      'On. Turns off automatically when the app restarts.';
  @override
  String get devCaptureNoticeTitle => 'Monitor notifications continuously';
  @override
  String get devCaptureNoticeSubtitle =>
      'Captures new notifications from other apps as channel events';
  @override
  String get devCaptureNoticeNeedsMaster =>
      'Turn on Device capture channel first';
  @override
  String get devCapturePermissionsSection => 'Permission status';
  @override
  String get devCaptureAccessibilityLabel => 'Accessibility service';
  @override
  String get devCaptureAccessibilityRunning => 'Running';
  @override
  String get devCaptureAccessibilityOff => 'Off';
  @override
  String get devCaptureNotificationLabel => 'Notification access';
  @override
  String get devCaptureNotificationOn => 'On';
  @override
  String get devCaptureNotificationOff => 'Off';
  @override
  String get devCaptureOcrLabel => 'On-device OCR';
  @override
  String get devCaptureOcrAvailable => 'Available';
  @override
  String get devCaptureOcrUnavailable => 'OCR is not available on this device';
  @override
  String get devCaptureGoSettings => 'Open settings';
  @override
  String get devCaptureConnectionSection => 'Local connection';
  @override
  String get devCapturePortLabel => 'Current port';
  @override
  String get devCaptureCopyCommand => 'Copy command';
  @override
  String get devCaptureCopied => 'Command copied';
  @override
  String get devCaptureCopyFailed =>
      'Copy failed. Press and hold the command to copy it.';
  @override
  String get devCapturePrivacyNote =>
      'For local USB debugging only. Turn the switch off when you are done.';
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
      'Book data stays in this app local directory. Backup, import/export '
      'and cloud sync are always started by you. The app queries the latest '
      'version number while it is open (launch, returning to foreground or a '
      'checkpoint); it does not send book contents, accounts, amounts or '
      'device identifiers.';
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
  String get themeSeed => 'Theme color';
  @override
  String get themeSeedDefault => 'Default blue';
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
  String get themeFontSizeExtraSmall => 'Extra small';
  @override
  String get themeFontSizeSmall => 'Small';
  @override
  String get themeFontSizeStandard => 'Standard';
  @override
  String get themeFontSizeMedium => 'Medium';
  @override
  String get themeFontSizeLarge => 'Large';
  @override
  String get themeFontSizeExtraLarge => 'Extra large';
  @override
  String get themeFontSizeFollowSystem => 'Follow system';
  @override
  String get themeFontSizeFollowSystemHint => 'System size; slider off';
  @override
  String get themeFontSizeFixedHint => 'Use preset above';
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
  String get themeDetailStyle => 'Entry list style';
  @override
  String get themeDetailStyleHint => 'Choose how entry rows look';
  @override
  String get themeDetailStyleCard => 'Cards';
  @override
  String get themeDetailStyleCompact => 'Compact';
  @override
  String get themeHideSystem => 'Hide system entries';
  @override
  String get themeHideSystemHint =>
      'System rows such as balance changes and refund reversals are hidden from lists only; nothing is deleted or excluded from totals';

  // ---- Auto bookkeeping (WP-23a) ----
  @override
  String get autoTitle => 'Auto bookkeeping';
  @override
  String get autoServiceOn => 'Accessibility is on';
  @override
  String get autoServiceOff => 'Accessibility is off';
  @override
  String get autoGoEnable => 'Enable';
  @override
  String get autoTargetTitle => 'Bookkeeping defaults';
  @override
  String get autoBookTitle => 'Target book';
  @override
  String get autoAccountTitle => 'Default account';
  @override
  String get autoAccountNone => 'Not set (auto-detect)';
  @override
  String get autoStatDay => 'Today';
  @override
  String get autoStatMonth => 'This month';
  @override
  String get autoStatTotal => 'Total';
  @override
  String get autoNotifyTitle => 'Notify after saving';
  @override
  String get autoNotifySubtitle => 'Send a system notification';
  @override
  String get autoNotifListenerTitle => 'Notification fallback';
  @override
  String get autoNotifListenerOff => 'Not allowed';
  @override
  String get autoNotifListenerPending => 'Allowed · Waiting to connect';
  @override
  String get autoNotifListenerOn => 'Connected · Can read payments';
  @override
  String get autoNotifGoEnable => 'Allow';
  @override
  String get autoNotifOpened =>
      'Enable "Rstar" in system settings; this page refreshes when you return';
  @override
  String get autoSavedTitle => 'History';
  @override
  String get autoSavedEmpty => 'No saved history yet';
  @override
  String get autoPrivacyTitle => 'Privacy';
  @override
  String get autoPrivacyBody =>
      'Auto bookkeeping reads payment pages and notifications on this device and writes '
      'to the local book. Auto bookkeeping itself does not upload your book; cloud '
      'backup is enabled separately. Turn networking off for all features in '
      'Settings → Network controls.\n'
      'The app checks GitHub for updates on launch, when returning to the foreground, '
      'and at checkpoints, possibly through a mirror proxy. It does not send book '
      'contents, accounts, amounts, or device identifiers.\n'
      'Lock-screen notifications hide amounts.';
  @override
  String get autoAppAlipay => 'Alipay';
  @override
  String get autoAppWechat => 'WeChat';
  @override
  String get autoAppJd => 'JD';
  @override
  String get autoAppTaobao => 'Taobao/Tmall';
  @override
  String get autoAppMeituan => 'Meituan';
  @override
  String get autoAppPdd => 'Pinduoduo';
  @override
  String get autoAppDcep => 'e-CNY';
  @override
  String get autoAppUnionpay => 'UnionPay';
  @override
  String get autoAppDouyin => 'Douyin';
  @override
  String get autoAppMybank => 'MYbank';
  @override
  String get autoDraftMode => 'Draft first';
  @override
  String get autoDraftModeHint => 'Confirm first; off saves directly';
  @override
  String get autoDraftBox => 'Draft box';
  @override
  String get autoRecordsTitle => 'Drafts & history';
  @override
  String get autoDraftEmpty => 'No pending drafts';
  @override
  String get autoDraftConfirm => 'Save';
  @override
  String get autoDraftDiscard => 'Delete';
  @override
  String get autoDraftConfirmed => 'Saved to book';
  @override
  String get autoPreviewPanel => 'Preview panel';
  @override
  String get autoPreviewHint => 'Preview the floating card';
  @override
  String get autoRunNotificationsTitle => 'Run & notifications';

  // ---- Backup / import-export (WP-23b) ----
  @override
  String get upgradeNoticeTitle => 'Data upgrade notice';
  @override
  String get upgradeNoticeBody =>
      'This update migrated your book data for multi-currency support. Older app versions cannot open backups created after the upgrade, and rolling back to an older version loses writes made after the upgrade. Create a backup on the Backup page before upgrading.';
  @override
  String get upgradeNoticeAction => 'Got it';
  @override
  String get singleCurrencyNoticeTitle => 'Notice';
  @override
  String get singleCurrencyNoticeBody =>
      'Although multiple currencies are supported, each book can use only one currency.';
  @override
  String get singleCurrencyNoticeAction => 'Got it';
  @override
  String get backupUpgradeNotice =>
      'Upgrade notice: back up before upgrading; new .rstar backups are v3 (encrypted)/v4 (plain) and include rules and subscriptions, and older versions cannot open them; rolling back loses writes made after the upgrade; automatic backup requires setting a backup password first.';
  @override
  String get backupLocalTitle => 'Local backup';
  @override
  String get backupLocalHint =>
      'Backups stay on this device and can be restored anytime';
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
      'Restoring replaces current books and photos with the selected backup (a '
      'pre-restore copy is created first); .db snapshots do not include rules, so '
      'local rule settings stay unchanged. Continue?';
  @override
  String get backupSaveAs => 'Save as';
  @override
  String get backupDone => 'Backup complete';
  @override
  String get backupRestoreDone => 'Restored. Data reloaded';
  @override
  String get backupRestoreCloudKept => 'Restored. Cloud sign-in preserved';
  @override
  String get backupRestoreCloudRelogin =>
      'Restored. Signed out of Aliyun Drive; reconnect from Cloud backup';
  @override
  String get backupFailed => 'Backup failed';
  @override
  String get backupRestoreFailed => 'Restore failed';
  @override
  String get rstarCreate => 'Set a password and back up';
  @override
  String get backupPlain => 'No password';
  @override
  String get backupPlainWarning =>
      'An unencrypted package includes rule overrides and subscriptions (subscription source URLs and update addresses are stored in plain text), readable by anyone who gets the file; automatic backup does not create this package when no password is set.';
  @override
  String get backupEncryptedBadge => 'Encrypted';
  @override
  String get backupPlainBadge => 'Unencrypted';
  @override
  String get backupFromFile => 'Restore from file';
  @override
  String get backupFromFileHint =>
      'Pick a .rstar or legacy .db backup on this device';
  @override
  String get backupFromFileInvalid =>
      'The selected file is not a recognized backup';
  @override
  String get backupFromFileUnreadable => 'Could not read the selected file';
  @override
  String get rstarPasswordTitle => 'Set backup password';
  @override
  String get rstarPasswordHint =>
      'At least 8 characters; keep it safe, it cannot be recovered';
  @override
  String get rstarPasswordConfirm => 'Repeat password';
  @override
  String get rstarPasswordMismatch => 'Passwords do not match';
  @override
  String get rstarPasswordTooShort => 'Password must be at least 8 characters';
  @override
  String get rstarPasswordPrompt => 'Enter backup password';
  @override
  String get rstarBackupDone => 'Encrypted backup created';
  @override
  String get rstarCreateFailed => 'Failed to create encrypted backup';
  @override
  String get rstarRestoreTitle => 'Restore backup';
  @override
  String get rstarPreviewTitle => 'Restore preview';
  @override
  String get rstarRestoreConfirm =>
      'Whole-book replace: current books and photo generation will be replaced by '
      'the bundle contents; a safety copy is created first. Continue?';
  @override
  String get rstarRestoreDone => 'Backup restored. Data reloaded';
  @override
  String get rstarRestoreFailed => 'Failed to restore backup';
  @override
  String get rstarPreviewDetails => 'Entries';
  @override
  String get rstarPreviewPhotos => 'Photos';
  @override
  String get rstarPreviewTarget => 'Current library';
  @override
  String get rstarPreviewWarnings => 'Notes';
  @override
  String get rstarPreviewRules => 'Rules and subscriptions';
  @override
  String get rstarPreviewOverridePresent => 'Override: included';
  @override
  String get rstarPreviewOverrideAbsent => 'Override: none';
  @override
  String get rstarPreviewSubscriptionCount => 'Subscriptions';
  @override
  String get rstarPreviewReplaceNote => ' (replaces local rule settings)';
  @override
  String get rstarPreviewRulesLegacy =>
      'Rules and subscriptions: this older backup does not include them (local rule settings stay unchanged)';
  @override
  String get rstarRestoreConfirmWithRules =>
      'Full restore: rules and subscriptions are also restored. Current books, photos, rule overrides, and subscriptions will all be replaced by this backup (no merge). Subscriptions missing from the backup are removed; subscriptions disabled in the backup stay disabled. The advanced auto_rules.ini is left untouched. A safety copy is created first. Continue?';
  @override
  String get rstarRestoreConfirmLegacy =>
      'Full restore: current books and photos will be replaced by this backup. This older backup does not include rules or subscriptions; your local rule settings stay unchanged. A safety copy is created first. Continue?';
  @override
  String get backupAutoNeedsPasswordForRules =>
      'Automatic backup needs a backup password (otherwise rules and subscriptions will not be saved in the backup).';
  @override
  String get backupRulesErrorTooLarge =>
      'Rules or subscriptions in this backup exceed the size limit';
  @override
  String get backupRulesErrorTooMany =>
      'This backup contains too many subscriptions';
  @override
  String get backupRulesErrorEntryInvalid =>
      'This backup contains an invalid rule entry';
  @override
  String get backupRulesErrorCorrupt =>
      'Rules or subscriptions in this backup are corrupted';
  @override
  String get backupRulesErrorTargetChanged =>
      'Local rules changed after preview. Please preview again.';
  @override
  String get backupPasswordTitle => 'Backup password';
  @override
  String get backupPasswordNotSet =>
      'Not set: automatic backups are skipped (set a password first)';
  @override
  String get backupPasswordSetOnDevice =>
      'Set (stored on this device, viewable)';
  @override
  String get backupPasswordSetAction => 'Set';
  @override
  String get backupPasswordViewAction => 'View';
  @override
  String get backupPasswordClearAction => 'Clear';
  @override
  String get backupPasswordClearConfirm =>
      'After clearing, automatic backups are skipped and no new package is '
      'created; existing encrypted backups still need the old password.';
  @override
  String get backupPasswordHardHint =>
      'Write the backup password down before clearing app data or uninstalling. '
      'A forgotten password cannot be recovered and encrypted cloud backups '
      'cannot be opened. Older unencrypted backups remain restorable.';
  @override
  String get backupPasswordCopy => 'Copy';
  @override
  String get backupPasswordCopied => 'Copied';
  @override
  String get backupPasswordInvalidHint =>
      'The backup password is no longer valid. Please set it again.';
  @override
  String get backupPasswordSetTitle => 'Set backup password';
  @override
  String get backupPasswordViewTitle => 'View backup password';
  @override
  String get backupPasswordConfirmCopied =>
      'I have written the password down; a forgotten password cannot be '
      'recovered, and I must copy it before clearing app data or uninstalling';
  @override
  String get backupEncryptAction => 'Encrypted backup';
  @override
  String get backupPasswordSaved => 'Backup password saved';
  @override
  String get backupPasswordCleared => 'Backup password cleared';
  @override
  String get backupAutoEncryptedHint =>
      'With a password set, automatic backups create v3 encrypted packages; '
      'without one they are skipped and no plaintext package is created '
      '(manual "Back up now" can still choose unencrypted).';
  @override
  String get cloudLatestTitle => 'Latest cloud backup';
  @override
  String get cloudUploadLatest => 'Upload latest backup now';
  @override
  String get cloudUploadLatestHint =>
      'Creates a fresh backup package (.rstar) in a temporary directory and '
      'uploads it to v5/ in the cloud; encrypted when a backup password is '
      'set, plaintext otherwise.';
  @override
  String get cloudIncludeBundle => 'Include encrypted backup package';
  @override
  String get cloudKeepSplitHint =>
      'Snapshots and encrypted packages are kept separately';
  @override
  String get cloudIncludeBundleSkip =>
      'No backup password is set, so there is no encrypted package to upload.';
  @override
  String cloudLatestBundleAt(String when) => 'Latest encrypted package: $when';
  @override
  String get cloudLogout => 'Sign out';
  @override
  String get cloudLogoutHint =>
      'Clears local sign-in data; cloud backups are not deleted';
  @override
  String get cloudLogoutConfirmBody =>
      'This clears the Aliyun Drive sign-in saved on this device. Cloud backups are '
      'not deleted. You will need to sign in again next time.';
  @override
  String get cloudLogoutConfirm => 'Sign out';
  @override
  String get cloudRecordLocal => 'Local';
  @override
  String get cloudRecordCloud => 'Cloud';
  @override
  String get cloudRecordLedgerOnly => 'Book only';
  @override
  String get cloudRecordEncrypted => 'Encrypted · password required';
  @override
  String get backupRecordBundle => 'Backup package';
  @override
  String get backupRecordPlainBundle => 'Unencrypted package';
  @override
  String get backupRecordDbSnapshot => 'Database snapshot';
  @override
  String get cloudDbHomeRestoreHint =>
      'This restores only the book (not photos); to restore photos as well, use "Book & photo restore" on the Aliyun Drive page.';
  @override
  String get cloudRestorePasswordHint =>
      'The password is stored only on the original phone; enter it manually '
      'after switching devices. A forgotten password cannot be recovered.';
  @override
  String get cloudRecordNoMeta => 'No meta';
  @override
  String get cloudReading => 'Reading cloud backups…';
  @override
  String get cloudReadTimeout => 'Cloud read timed out';
  @override
  String get pickFileFailed => 'Could not read the selected file';
  @override
  String get backupAutoTitle => 'Auto backup';
  @override
  String get backupAutoHint =>
      'Backs up in the background when due at app launch';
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
  String get backupCloudNotConfigured => 'App credentials missing';
  @override
  String get backupCloudNotConfiguredHint =>
      'This build has no built-in Aliyun Drive app credentials, so cloud backup is unavailable. Install the official release build.';
  @override
  String get backupCloudConnect => 'Connect Aliyun Drive';
  @override
  String get backupCloudRestore => 'Restore from cloud';
  @override
  String get backupCloudList => 'Cloud backups';
  @override
  String get backupCloudEmpty => 'No cloud backups';
  @override
  String get backupCloudAuto => 'Auto upload';
  @override
  String get backupCloudBuiltinHint =>
      'App credentials are built in — just sign in to Aliyun Drive to authorize.';
  @override
  String get backupCloudWaitingAuth =>
      'Sign in to Aliyun Drive in the page that just opened; you will return here automatically';
  @override
  String get backupCloudAuthTimeout => 'Authorization timed out, please retry';
  @override
  String get backupCloudConnected => 'Connected';
  @override
  String get backupCloudFailed => 'Cloud operation failed';
  @override
  String get backupCloudKeep => 'Cloud copies to keep';
  @override
  String get backupCloudUploadMode => 'Auto upload cadence';
  @override
  String get backupCloudUploadInstant => 'Instant (after each entry)';
  @override
  String get backupCloudUploadDaily => 'Once a day';
  @override
  String get backupCloudAutoHint =>
      'Uploads backup packages (.rstar) to v5/ in the cloud on the cadence '
      'below; encrypted when a backup password is set, uploaded in plaintext '
      'otherwise.';
  @override
  String get exportCsvTitle => 'Export CSV';
  @override
  String get exportCsvHint => 'Export a CSV file to any location on your phone';
  @override
  String get exportOptionsTitle => 'Export options';
  @override
  String get exportRangeMonth => 'This month';
  @override
  String get exportRangeYear => 'This year';
  @override
  String get exportRangeAll => 'All';
  @override
  String get exportRangeCustom => 'Custom dates';
  @override
  String get importCsvTitle => 'Import CSV';
  @override
  String get ioTabImport => 'Import';
  @override
  String get ioTabExport => 'Export';
  @override
  String importCsvReport(int inserted, int skipped) =>
      'Imported $inserted entries, skipped $skipped rows';
  @override
  String get importDuplicateTitle => 'This file was already imported';
  @override
  String get importDuplicateConfirm => 'Import anyway';
  @override
  String get importBatches => 'Recent imports';
  @override
  String get undoImport => 'Undo import';
  @override
  String get undoImportConfirm =>
      'This removes the entries imported in this batch (including split/merged rows) and recalculates balances. Accounts created by this import are kept and are not deleted.';
  @override
  String get batchUndone => 'Undone';
  @override
  String get importCsvUnsupported =>
      'Convert WeChat, Alipay, or legacy exports first';
  @override
  String get importStandardTitle => 'Import standard entries (CSV / XLSX)';
  @override
  String get importStandardHint => '18-column CSV/XLSX; re-importable';
  @override
  String get ledgerPackageImportTitle => 'Import standard package (ZIP)';
  @override
  String get ledgerPackageImportHint =>
      'Import accounts, entries, and photos together; legacy statements and tables are also supported';
  @override
  String get ledgerPackageWorkbenchTitle => 'Unified preflight';
  @override
  String ledgerPackageSummary(
    int accounts,
    int entries,
    int photos,
    String size,
  ) =>
      'Standard package · $accounts accounts · $entries entries · '
      '$photos photos ($size)';
  @override
  String get ledgerPackageConfirmTarget => 'I confirm importing into this book';
  @override
  String get ledgerPackageDuplicateTitle => 'A matching import was found';
  @override
  String get ledgerPackageDuplicateNew => 'Import again as new entries';
  @override
  String get ledgerPackageDuplicateSupplement =>
      'Only add photos to existing entries';
  @override
  String get ledgerPackageDuplicateNeedsChoice =>
      'Choose whether to import as new entries or only add photos';
  @override
  String get ledgerPackageSupplementSkipsAccounts =>
      'Photo supplement mode does not change the account list';
  @override
  String get ledgerPackageConversionTitle => 'Conversion source';
  @override
  String ledgerPackageConversionLine(String toolVersion, String sourceKind) =>
      'Converter $toolVersion · Source ${ledgerPackageConversionSource(sourceKind)}';
  @override
  String ledgerPackageConversionSource(String sourceKind) =>
      switch (_ledgerConversionSourceOf(sourceKind)) {
        _LedgerConversionSource.legacyRstarCsv => 'Legacy Rstar CSV',
        _LedgerConversionSource.legacyXlsx6 => 'Legacy Rstar spreadsheet',
        _LedgerConversionSource.wechat => 'WeChat Pay',
        _LedgerConversionSource.alipay => 'Alipay',
        _LedgerConversionSource.meituan => 'Meituan',
        _LedgerConversionSource.jd => 'JD',
        _LedgerConversionSource.bank => 'Bank statement',
        _LedgerConversionSource.xiaoxing => 'Xiaoxing',
        _LedgerConversionSource.qianji => 'Qianji',
        _LedgerConversionSource.shayu => 'Shayu',
        _LedgerConversionSource.shouji => 'Shouji',
        _LedgerConversionSource.rstarV2 => 'Rstar standard statement',
        _LedgerConversionSource.genericCsv => 'Generic CSV',
        _LedgerConversionSource.genericXlsx => 'Generic spreadsheet',
        _LedgerConversionSource.genericZip => 'Generic archive',
        _LedgerConversionSource.alipan => 'Aliyun Drive',
        _LedgerConversionSource.other => 'Other source',
      };
  @override
  String ledgerPackageConversionMissing(List<String> fields) {
    final words = <String>[];
    for (final field in fields) {
      final text = ledgerPackageConversionField(field);
      if (!words.contains(text)) words.add(text);
    }
    return words.isEmpty
        ? ledgerPackageConversionNone
        : 'Missing fields: ${words.join(', ')}';
  }

  String ledgerPackageConversionField(String field) =>
      switch (_ledgerConversionFieldOf(field)) {
        _LedgerConversionField.category => 'Category',
        _LedgerConversionField.group => 'Group',
        _LedgerConversionField.account => 'Account',
        _LedgerConversionField.accountOpening => 'Account opening balance',
        _LedgerConversionField.accountType => 'Account type',
        _LedgerConversionField.accountLimit => 'Credit limit',
        _LedgerConversionField.accountIcon => 'Account icon',
        _LedgerConversionField.accountCurrency => 'Account currency',
        _LedgerConversionField.date => 'Date',
        _LedgerConversionField.time => 'Time',
        _LedgerConversionField.amount => 'Amount',
        _LedgerConversionField.currency => 'Currency',
        _LedgerConversionField.counterparty => 'Counterparty',
        _LedgerConversionField.note => 'Note',
        _LedgerConversionField.member => 'Member',
        _LedgerConversionField.type => 'Entry type',
        _LedgerConversionField.photo => 'Photo',
        _LedgerConversionField.refund => 'Refund',
        _LedgerConversionField.orderId => 'Order ID',
        _LedgerConversionField.balance => 'Balance',
        _LedgerConversionField.other => 'Other field',
      };
  @override
  String get ledgerPackageConversionNone => 'No missing fields declared';
  @override
  String ledgerPackageConversionCounts(int inferred, int excluded) =>
      'Normalized by rules: $inferred · Excluded rows: $excluded';
  @override
  String get ledgerPackageAccountsSection => 'Account list';
  @override
  String ledgerPackageAccountsSummary(
    int create,
    int keep,
    int update,
    int missing,
  ) => 'New $create · Kept $keep · Updatable $update · Type needed $missing';
  @override
  String get ledgerPackageAccountUpdate => 'Update this account\'s details';
  @override
  String ledgerPackageAccountKindPrompt(String name) =>
      'Choose a type for "$name"';
  @override
  String get ledgerPackageAccountKindRequired =>
      'Choose a type for every account that needs one';
  @override
  String get ledgerPackageLedgerSection => 'Statement entries';
  @override
  String ledgerPackageLedgerSummary(int valid, int mapping, int invalid) =>
      'Ready $valid · Needs choice $mapping · Invalid rows $invalid';
  @override
  String ledgerPackageDateOnlyHint(int count) =>
      '$count entries have no time and will use 00:00 on that day';
  @override
  String ledgerPackageInvalidGroup(int index, String lines) =>
      'Linked rows in group $index must be skipped together (lines: $lines)';
  @override
  String get ledgerPackageSkipAllInvalid => 'Skip all invalid rows';
  @override
  String get ledgerPackageInvalidTruncated =>
      'More than 200 invalid rows cannot be imported at once. Fix the file and try again.';
  @override
  String get ledgerPackageMissingItemsTitle =>
      'Missing categories, accounts, or members';
  @override
  String get ledgerPackageBlankFieldsTitle => 'Entries with missing fields';
  @override
  String ledgerPackageBlankAccountTitle(int rows) =>
      'Entries missing an account ($rows rows)';
  @override
  String ledgerPackageBlankGroupTitle(int rows) =>
      'Entries missing a category group ($rows rows)';
  @override
  String ledgerPackageBlankSamples(String lines) => 'Affected lines: $lines';
  @override
  String get ledgerPackageActionMap => 'Map to existing';
  @override
  String get ledgerPackageActionCreate => 'Create';
  @override
  String get ledgerPackageActionSkip => 'Skip';
  @override
  String get ledgerPackageCreateName => 'New name';
  @override
  String get ledgerPackageNoExistingOptions =>
      'No existing item is available to map. Create one or skip.';
  @override
  String get ledgerPackageMissingUnresolved =>
      'Resolve every missing choice first';
  @override
  String get ledgerPackagePhotosSection => 'Package photos';
  @override
  String ledgerPackagePhotosLine(int photos, String size) =>
      '$photos photos included · $size';
  @override
  String ledgerPackageSpaceOk(String available, String required) =>
      'Enough space ($available available, $required required)';
  @override
  String ledgerPackageSpaceInsufficient(String available, String required) =>
      'Not enough space ($available available, $required required)';
  @override
  String get ledgerPackageUnknownSize => 'unknown';
  @override
  String get ledgerPackageSubmit => 'Confirm and start import';
  @override
  String get ledgerPackageCancelImport => 'Cancel import';
  @override
  String ledgerPackageProgressPhotos(int done, int total) =>
      'Photos processed: $done / $total';
  @override
  String ledgerPackageProgressRows(int done, int total) =>
      'Entries processed: $done / $total';
  @override
  String get ledgerPackageRunning => 'Importing…';
  @override
  String get ledgerPackageCanceling => 'Canceling…';
  @override
  String get ledgerPackageFinalizing =>
      'Finishing the write; cancel is unavailable';
  @override
  String get ledgerPackageCanceled => 'Import canceled; nothing was written';
  @override
  String get ledgerPackageResultTitle => 'Import complete';
  @override
  String ledgerPackageResultAccounts(int created, int updated, int kept) =>
      'Accounts: new $created · updated $updated · kept $kept';
  @override
  String ledgerPackageResultEntries(int imported, int skipped) =>
      'Entries: imported $imported · skipped $skipped';
  @override
  String ledgerPackageResultPhotos(int linked, int written, int reused) =>
      'Photos: linked $linked · written $written · reused $reused';
  @override
  String ledgerPackageResultSupplement(int rows, int batch) =>
      'Photo supplement: $rows rows affected · target batch $batch';
  @override
  String get ledgerPackageResultAccountsOnly =>
      'Only accounts were imported; there were no entries';
  @override
  String get ledgerPackageUndoKeepsAccounts =>
      'Undoing the batch removes imported entries and photo links, but keeps accounts created by this import';
  @override
  String get ledgerPackageUnsupportedFile =>
      'This file type is not supported. Choose a standard ZIP package, CSV, or XLSX file.';
  @override
  String get ledgerPackageExportZipTitle => 'Export standard package (ZIP)';
  @override
  String get ledgerPackageExportZipHint =>
      'Includes accounts, entries, and photos for one-step re-import';
  @override
  String get ledgerPackageExportConfirmTitle =>
      'Confirm standard package export';
  @override
  String ledgerPackageExportProbeAccounts(int count) => 'Accounts: $count';
  @override
  String ledgerPackageExportProbeEntries(int count) => 'Entries: $count';
  @override
  String ledgerPackageExportProbePhotos(int count, String size) =>
      'Photos: $count ($size)';
  @override
  String ledgerPackageExportProbeSkipped(
    int missing,
    int unsupported,
    int invalid,
  ) =>
      'Will skip: missing $missing · unsupported $unsupported · '
      'invalid references $invalid';
  @override
  String ledgerPackageExportSpace(String available, String required) =>
      'Available $available · Required $required';
  @override
  String get ledgerPackageExportPrivacy =>
      'Saved only to the location you choose. The app never uploads this package automatically.';
  @override
  String get ledgerPackageExportAction => 'Export standard package';
  @override
  String get ledgerPackageExportRunning => 'Exporting standard package…';
  @override
  String get ledgerPackageExportCanceling => 'Canceling export…';
  @override
  String get ledgerPackageExportFinalizing =>
      'Finishing the write; cancel is unavailable';
  @override
  String ledgerPackageExportProgressPhotos(int done, int total) =>
      'Photos processed: $done / $total';
  @override
  String ledgerPackageExportProgressRows(int done, int total) =>
      'Entries processed: $done / $total';
  @override
  String get ledgerPackageExportCancel => 'Cancel export';
  @override
  String get ledgerPackageExportCanceled =>
      'Export canceled; no file was created';
  @override
  String ledgerPackageExportDone(int accounts, int entries, int photos) =>
      'Export complete: $accounts accounts · $entries entries · $photos photos';
  @override
  String get ledgerPackageExportSaveAction => 'Save export package';
  @override
  String get ledgerPackageExportSaveAgain => 'Choose another location';
  @override
  String get ledgerPackageExportRestart => 'Export again';
  @override
  String get ledgerPackageExportSaved => 'Saved to the selected location';
  @override
  String get ledgerPackageExportNotSaved => 'No file was saved';
  @override
  String get ledgerPackageExportSaveFailed =>
      'Save failed; choose another location or export again';
  @override
  String get ledgerPackageExportTempKeptNote =>
      'The temporary package is kept until you leave this page or export again';
  @override
  String ledgerPackageExportFile(String name) => 'Export file: $name';
  @override
  String get ledgerPackageExportResultTitle => 'Export complete';
  @override
  String ledgerPackageExportSkippedSummary(
    int missing,
    int unsupported,
    int invalid,
  ) =>
      'Skipped photos: missing $missing · unsupported $unsupported · '
      'invalid references $invalid';
  @override
  String ledgerPackageExportMissingTitle(int count) =>
      'Missing photos ($count)';
  @override
  String ledgerPackageExportUnsupportedTitle(int count) =>
      'Cannot package ($count)';
  @override
  String ledgerPackageExportInvalidTitle(int count) =>
      'Invalid references ($count)';
  @override
  String ledgerPackageExportTruncated(int shown, int total) =>
      'Showing the first $shown of $total';
  @override
  String get importStandardColumnsTitle => 'Standard columns (18)';
  @override
  String get importFormatDetailsSubtitle => 'Fields and items not included';
  @override
  String get importStandardColumnsBody =>
      'Type, date, group, category, amount, account, target account, reimbursement, exclude from stats, exclude from budget, payment status, loan counterparty, note, currency, discount, fee, original amount, rate x1000';
  @override
  String get importStandardNotRoundTrippedBody =>
      'Photos, refund child rows, system adjustments, and split/merge links do not round-trip via standard tables; use .rstar backup or a photo package.';
  @override
  String importIssuesTitle(int count) => 'Skipped rows ($count)';
  @override
  String importIssueLine(int line, String reason) => 'Line $line: $reason';
  @override
  String csvRowIssueText(String reason) {
    switch (reason) {
      // Standard 18-column import error codes (tabular_import.rs)
      case 'column_count':
        return 'Invalid column count (expected 18 columns)';
      case 'type_invalid':
        return 'Invalid entry type (expected expense, income, transfer, loan, payable, or receivable)';
      case 'invalid_type':
        return 'Invalid entry type';
      case 'date_invalid':
        return 'Invalid date format (expected YYYY-MM-DD HH:MM or YYYY-MM-DD HH:MM:SS)';
      case 'invalid_date':
        return 'Invalid date';
      case 'group_required':
        return 'Category group is required';
      case 'group_ambiguous':
        return 'Category group name is ambiguous';
      case 'group_not_found':
        return 'Category group not found (will not auto-create)';
      case 'category_not_allowed':
        return 'Subcategory is not allowed for this type';
      case 'category_ambiguous':
        return 'Subcategory name is ambiguous';
      case 'category_not_found':
        return 'Subcategory not found (will not auto-create)';
      case 'account_required':
        return 'Account is required';
      case 'account_ambiguous':
        return 'Account name is ambiguous';
      case 'account_not_found':
        return 'Account not found (will not auto-create)';
      case 'target_account_required':
        return 'Target account is required for transfers';
      case 'target_account_ambiguous':
        return 'Target account name is ambiguous';
      case 'target_account_not_found':
        return 'Target account not found (will not auto-create)';
      case 'target_account_same':
        return 'Transfer source and target accounts must differ';
      case 'target_account_not_allowed':
        return 'Target account is not allowed for this type';
      case 'bx_invalid':
        return 'Invalid reimbursement state';
      case 'bx_not_allowed':
        return 'Reimbursement state is not allowed for this type';
      case 'not_include_invalid':
        return 'Invalid exclude-from-stats flag';
      case 'budget_exclude_invalid':
        return 'Invalid exclude-from-budget flag';
      case 'paid_invalid':
        return 'Invalid payment status';
      case 'invalid_paid_state':
        return 'Invalid payment status';
      case 'paid_not_allowed':
        return 'Payment status is not allowed for this type';
      case 'paid_state_not_allowed':
        return 'Payment status is not allowed on this row';
      case 'member_ambiguous':
        return 'Counterparty member name is ambiguous';
      case 'member_not_found':
        return 'Counterparty member not found (will not auto-create)';
      case 'member_not_allowed':
        return 'Counterparty member is not allowed for this type';
      case 'remark_invalid':
        return 'Note exceeds length limit or contains invalid characters';
      case 'preferential_invalid':
        return 'Discount amount is invalid or out of range';
      case 'preferential_not_allowed':
        return 'Discount amount is not allowed for this type';
      case 'fee_invalid':
        return 'Fee amount is invalid or out of range';
      case 'fee_not_allowed':
        return 'Fee amount is not allowed for this type';
      case 'currency_ambiguous':
        return 'Currency code or name is ambiguous in this database';
      case 'foreign_row_invalid':
        return 'Currency snapshot or base currency columns are incomplete or inconsistent';
      // Currency/amount/rate codes (standard import and legacy compatibility)
      case 'csv_currency_unknown':
        return 'Unknown currency';
      case 'csv_currency_disabled':
        return 'Currency is disabled';
      case 'csv_currency_decimals_unsupported':
        return 'Unsupported currency decimals (only 0 or 2 digits supported)';
      case 'csv_v1_foreign_currency':
        return 'Foreign-currency rows are not supported in v1 files';
      case 'csv_amount_overflow':
        return 'Amount cannot be parsed or is out of range';
      case 'csv_v2_source_base_unknown':
        return 'Cannot determine source book base currency (no base row)';
      case 'csv_v2_source_base_mismatch':
        return 'Source book base currency does not match this book';
      case 'csv_v2_base_row_invalid':
        return 'Base row amount or rate columns are inconsistent';
      case 'csv_v2_foreign_row_invalid':
        return 'Foreign-currency row fields are incomplete or inconsistent';
      case 'csv_v2_rate_invalid':
        return 'Invalid rate column';
      case 'csv_v2_rate_mismatch':
        return 'Rate does not match amounts';
      case 'csv_v2_rate_underflow':
        return 'Cannot recover a valid rate for the foreign amount';
      case 'v2_loan_role_invalid':
        return 'Invalid loan direction';
      case 'v2_due_date_not_allowed':
        return 'Due date is not allowed on this row';
      case 'v2_target_amount_not_allowed':
        return 'Target amount is not allowed on this row';
      case 'v2_fee_included_invalid':
        return 'Invalid fee-included flag';
      case 'v2_is_reimburse_invalid':
        return 'Reimbursement flag must be blank, yes, or no';
      case 'skip_group_member':
        return 'Skipped with group';
      default:
        return reason;
    }
  }

  @override
  String exportCsvDone(int rows) => 'Exported $rows entries';
  @override
  String get importExportFailed => 'Operation failed';
  @override
  String get importPreflightTitle => 'Import check';
  @override
  String get importPreflightChecking => 'Checking file';
  @override
  String get importCommitting => 'Importing';
  @override
  String importPreflightTargetBook(String bookName) => 'Import into: $bookName';
  @override
  String get importPreflightConfirmTarget =>
      'I confirm importing into this book';
  @override
  String get importFormatVersionLabel => 'Format';
  @override
  String importPreflightFormat(String version) => switch (version) {
    'v1' => 'Standard table v1',
    'v2' => 'Standard table v2',
    _ => version,
  };
  @override
  String importPreflightTotal(int count) => 'Total rows: $count';
  @override
  String importPreflightValid(int count) => 'Ready to import: $count';
  @override
  String importPreflightNeedsMapping(int count) =>
      'Missing items to confirm: $count rows';
  @override
  String importPreflightInvalid(int count) => 'Problem rows: $count';
  @override
  String importDuplicateBatch(int batchId) =>
      'This file was already imported (batch #$batchId)';
  @override
  String get importAllowDuplicateAgain => 'Import again anyway';
  @override
  String get importPreflightReportTitle => 'Import check report';
  @override
  String get importCopyReport => 'Copy report';
  @override
  String get importCopyError => 'Copy error';
  @override
  String get importReportCopied => 'Report copied';
  @override
  String get importCopyFailed => "Couldn't copy. Please try again.";
  @override
  String importMissingCount(int count) => 'Missing items: $count';
  @override
  String importBatchId(int batchId) => 'Batch #$batchId';
  @override
  String importCreatedSummary(
    int accounts,
    int groups,
    int categories,
    int members,
  ) {
    final parts = <String>[
      if (accounts > 0) 'accounts $accounts',
      if (groups > 0) 'groups $groups',
      if (categories > 0) 'subcategories $categories',
      if (members > 0) 'members $members',
    ];
    return parts.isEmpty ? '' : 'Created: ${parts.join(', ')}';
  }

  @override
  String get importIssuesTruncatedNotice =>
      'More than 200 rows need review or skipping. Fix or split the file, or reject the whole import.';
  @override
  String get importSkipSectionTitle => 'Problem rows and groups to skip';
  @override
  String get importSkipSectionHint =>
      'Select rows or groups to skip; leave unchecked to reject the whole file';
  @override
  String get importGroupKindRefund => 'Refund group';
  @override
  String get importGroupKindCombo => 'Combo group';
  @override
  String importGroupSummary(String kindLabel, int count, String lines) =>
      '$kindLabel, $count rows: lines $lines';
  @override
  String get importGroupMemberSkipHint =>
      'Other rows in this group (including rows only missing items) are skipped with it';
  @override
  String get importIssueDetails => 'Details';
  @override
  String importIssueReasonDetail(String reason) => 'Reason: $reason';
  @override
  String get importIssueReasonUnavailable => 'No further details';
  @override
  String get importSkipAllHint =>
      'Cancel the import or select every problem row and group to skip';
  @override
  String get importConfirmImport => 'Confirm import';
  @override
  String get importConfirmSkipImport => 'Skip selected rows and import';
  @override
  String get importMissingTruncatedNotice =>
      'More than 200 missing items need handling. Handle them first or reject the whole import.';
  @override
  String importMissingSectionTitle(int count) =>
      'Missing items to handle ($count)';
  @override
  String importMissingGroupHeader(String kindLabel, int count) =>
      '$kindLabel ($count)';
  @override
  String importMissingKindName(String kind) => switch (kind) {
    'account' => 'Account',
    'group' => 'Group',
    'category' => 'Subcategory',
    'member' => 'Member',
    'currency' => 'Currency',
    _ => kind,
  };
  @override
  String importMissingItemTitle(String kindLabel, String name) =>
      '$kindLabel: $name';
  @override
  String importMissingTypeLabel(String type) => 'Type: $type';
  @override
  String importMissingParentGroup(String name) => 'Group: $name';
  @override
  String get importMissingActionMap => 'Map to existing';
  @override
  String get importMissingActionCreate => 'Create with defaults';
  @override
  String get importMissingAmbiguousHint =>
      'Duplicate names exist; choose an existing one';
  @override
  String get importMissingCurrencyHint =>
      'Currencies can only map to an existing one; if none is available, add it in currency settings and try again';
  @override
  String importMissingNameConflict(String groups) {
    final list = groups.trim();
    if (list.isEmpty) {
      return 'Same subcategory name under another group; use a different name';
    }
    return 'Same subcategory name under another group ($list); use a different name';
  }

  @override
  String get importConflictNameRequired =>
      'Use a name different from the original';
  @override
  String get importConflictCreateNameDuplicate =>
      'Another new subcategory uses this name; choose a different name';
  @override
  String get importMissingCreateName => 'New name';
  @override
  String get importMissingAccountType => 'Account type';
  @override
  String get importMissingAccountIcon => 'Icon (optional)';
  @override
  String get importMissingAccountDefaultsHint =>
      'Defaults: zero opening balance, book currency, added at the end';
  @override
  String get importMissingIncompleteHint => 'Handle all missing items first';
  @override
  String importMissingCandidateOrdinal(int index) => 'Option $index';
  @override
  String get importRejectedNoWrite =>
      'Import did not complete; nothing was written';
  @override
  String get importRepreflight => 'Check again';
  @override
  String get accountInitImportTitle => 'Import account setup list';
  @override
  String get accountInitImportHint =>
      'Set up account types, opening balances, and credit limits';
  @override
  String get accountInitExportTitle => 'Export account setup list';
  @override
  String get accountInitExportHint =>
      'Export this book as an account setup list';
  @override
  String get accountInitReviewTitle => 'Review account setup';
  @override
  String get accountInitChecking => 'Checking account list';
  @override
  String get accountInitApplying => 'Applying account list';
  @override
  String get accountInitExporting => 'Exporting account list';
  @override
  String accountInitTargetBook(String bookName) => 'Apply to: $bookName';
  @override
  String get accountInitConfirmTarget =>
      'I confirm applying this to the current book';
  @override
  String accountInitTotalCount(int count) => 'Total accounts: $count';
  @override
  String accountInitCreateCount(int count) => 'To create: $count';
  @override
  String accountInitKeepCount(int count) => 'Keep unchanged: $count';
  @override
  String accountInitUpdateCount(int count) => 'Update candidates: $count';
  @override
  String accountInitInvalidCount(int count) => 'Problem rows: $count';
  @override
  String accountInitItemsTitle(int count) => 'Accounts ($count)';
  @override
  String accountInitItemLine(int line) => 'Row $line';
  @override
  String get accountInitActionCreate => 'Create';
  @override
  String get accountInitActionKeep => 'Keep unchanged';
  @override
  String get accountInitActionUpdate => 'Update available';
  @override
  String accountInitCurrency(String code) => 'Currency: $code';
  @override
  String accountInitOpeningLabel(String amount) => 'Opening: $amount';
  @override
  String accountInitLimitLabel(String amount) => 'Credit limit: $amount';
  @override
  String get accountInitNone => 'None';
  @override
  String accountInitBillingDay(int day) =>
      day <= 0 ? 'Billing day: None' : 'Billing day: $day';
  @override
  String accountInitRepayDay(int day) =>
      day <= 0 ? 'Repayment day: None' : 'Repayment day: $day';
  @override
  String accountInitIncludeInNet(bool include) =>
      'In net assets: ${include ? 'Yes' : 'No'}';
  @override
  String get accountInitOpeningIgnored =>
      'Existing account: opening balance stays unchanged';
  @override
  String get accountInitUpdateExisting => "Update this account's details";
  @override
  String get accountInitInvalidNotice =>
      'The list has errors. Fix the source file and import again.';
  @override
  String get accountInitEmptyNotice => 'The list has no accounts to import.';
  @override
  String get accountInitSequentialHint =>
      'Import the account setup list first, then the standard entries. The account list is submitted on its own and is not combined with entries.';
  @override
  String get accountInitApply => 'Apply accounts';
  @override
  String get accountInitResultTitle => 'Account setup complete';
  @override
  String accountInitResultSummary(int created, int updated, int kept) =>
      'Created $created, updated $updated, kept $kept';
  @override
  String accountInitResultTotal(int total) => 'Total accounts in list: $total';
  @override
  String accountInitDone(int created, int updated, int kept) =>
      'Account list applied: created $created, updated $updated, kept $kept';
  @override
  String get accountInitRejected =>
      'The list has errors; no accounts were written.';
  @override
  String accountInitExportDone(int accounts) => 'Exported $accounts accounts';
  @override
  String get accountInitExportFailed =>
      'Could not export the account list. Please try again.';
  @override
  String get accountInitErrVersionUnsupported =>
      'This file needs a newer Rstar. Update the app, then import again.';
  @override
  String get accountInitErrExportDuplicateName =>
      'There are live accounts with the same name. Rename or merge them in account settings before exporting.';
  @override
  String get accountInitErrExportForeignCurrency =>
      'There are live accounts in a currency other than the book currency. Delete or disable them in account settings before exporting.';
  @override
  String get accountInitErrPreflightStale =>
      'The file has changed. Check it again before confirming.';
  @override
  String get accountInitErrUpdateSelectionInvalid =>
      'The update selection is no longer valid. Check the file again before confirming.';
  @override
  String get accountInitErrInvalidHeader =>
      'The list header or format is incorrect. Use the account setup list template.';
  @override
  String get accountInitErrInvalidUtf8 => 'The file is not valid UTF-8 text.';
  @override
  String get accountInitErrTooManyRows =>
      'The list has too many account rows. Split it and import in batches.';
  @override
  String get accountInitErrInvalidCsv => 'The file is not valid CSV text.';
  @override
  String get accountInitErrIo =>
      'Could not read the file. Check that it is still available.';
  @override
  String get accountInitErrNameInvalid =>
      'The account name is invalid. It cannot be empty or contain unsupported characters.';
  @override
  String get accountInitErrDupInFile =>
      'The list has duplicate account names. Rename or remove the repeated rows.';
  @override
  String get accountInitErrTypeInvalid =>
      'The account type is invalid. Use a type from the template.';
  @override
  String get accountInitErrIconTooLong =>
      'The account icon is too long (64 characters at most).';
  @override
  String get accountInitErrCurrencyInvalid =>
      "The currency must match this book's main currency.";
  @override
  String get accountInitErrOpeningInvalid =>
      'The opening balance format or value is invalid.';
  @override
  String get accountInitErrLimitInvalid => 'The credit limit is invalid.';
  @override
  String get accountInitErrBillingDateInvalid =>
      'The billing day is invalid (use 0 or 1 to 31).';
  @override
  String get accountInitErrRepayDateInvalid =>
      'The repayment day is invalid (use 0 or 1 to 31).';
  @override
  String get accountInitErrFieldNotAllowed =>
      'This attribute is not allowed for this account type.';
  @override
  String get accountInitErrIncludeInNetInvalid =>
      '"Include in net assets" must be yes, no, or blank.';
  @override
  String get accountInitErrAmbiguous =>
      'The book has more than one live account with this name. Rename or merge them first.';
  @override
  String get accountInitErrColumnCount =>
      'The number of columns does not match the template.';
  @override
  String get accountInitErrGeneric =>
      'Account setup failed. Check the list and try again.';
  @override
  String get exportNeedsNewRstar => 'This file needs a newer Rstar';
  @override
  String get exportNoticesTitle => 'Export notice';
  @override
  String exportNoticeFormat(String version) => 'Format: $version';
  @override
  String exportNoticeFile(String name) => 'File: $name';
  @override
  String get exportV2ReasonsTitle => 'Why the new format is used';
  @override
  String get exportV2ReasonUnknown =>
      'Contains content that needs the new format. The file will use the new format.';
  @override
  String get exportWarningsTitle => 'Notices to review';
  @override
  String exportWarningCount(int count) => 'Affects $count rows/groups';
  @override
  String get exportWarningUnknown =>
      'Some content may not be kept in full. Please review.';
  @override
  String get exportIssuesTruncatedNotice => 'More notices are not shown.';
  @override
  String get exportNotReimportable => 'This file may not import back in full.';
  @override
  String get exportCopyNotice => 'Copy notice';
  @override
  String get exportNoticeCopied => 'Notice copied';

  @override
  String get photoImportTitle => 'Import photo package with entries (ZIP)';
  @override
  String get photoImportHint => 'Entries and photos; can add photos later';
  @override
  String get photoImportProbing => 'Checking photo package…';
  @override
  String get photoImportConfirmTitle => 'Confirm photo package import';
  @override
  String photoImportPhotosLine(int photos, String size) =>
      'Photos in package: $photos (about $size uncompressed)';
  @override
  String get photoImportTargetTitle => 'Matching existing import batch';
  @override
  String photoImportTargetLine(String file, String time, int rows) =>
      'Source file: $file · Imported: $time · Total rows: $rows';
  @override
  String photoImportSpaceLine(String available, String required) =>
      'Available: $available · Required: $required';
  @override
  String get photoImportPrivacy =>
      'Photos are saved on this device. If cloud photo sync is enabled, they may be uploaded according to your existing settings; check the sync switch in settings before importing. Photos may contain EXIF/GPS metadata; the app does not remove it automatically.';
  @override
  String get photoImportNewBatchNote =>
      'Importing as a new batch adds another set of entries and may create duplicates.';
  @override
  String get photoImportSupplementAction => 'Add photos to this batch';
  @override
  String get photoImportNewAction => 'Import as a new batch';
  @override
  String get photoImportNewDuplicateAction =>
      'Import as a new batch (adds duplicate entries)';
  @override
  String photoSupplementConflict(int conflictRows, int invalidImgRows) =>
      '$conflictRows rows already have photos and $invalidImgRows rows have damaged photo records (photo records could not be read). This package cannot be used to add photos to the existing import. Cancel or import it as a new ledger.';
  @override
  String get photoSupplementConflictFallback =>
      'The target ledger already has photos or damaged photo records, so this package cannot be used to add photos. Cancel or import it as a new ledger.';
  @override
  String get photoSupplementInvalidPosition =>
      'Position unknown (photo record damaged)';
  @override
  String get photoImportConflictListTitle => 'Rows that already have photos';
  @override
  String get photoImportConflictTruncated =>
      'Only the first 200 rows are listed';
  @override
  String photoImportConflictRowLine(int row, int photos) =>
      'Row $row · $photos photos already present';
  @override
  String get photoImportRunning => 'Importing photo package…';
  @override
  String get photoImportCanceling => 'Canceling…';
  @override
  String get photoImportFinalizing =>
      'Finishing the write; it cannot be canceled';
  @override
  String get photoImportCancel => 'Cancel import';
  @override
  String get photoImportCanceled => 'Import canceled; no changes were written';
  @override
  String get photoImportDoneState => 'Completed';
  @override
  String get photoImportFailedState => 'Failed';
  @override
  String photoImportProgressPhotos(int done, int total) =>
      'Processing photos $done/$total';
  @override
  String photoImportProgressRows(int done, int total) =>
      'Processing rows $done/$total';
  @override
  String photoImportFullSuccess(int imported) =>
      'Import complete: $imported entries';
  @override
  String photoImportPartialSuccess(int imported, int skipped) =>
      'Partially imported: $imported entries, $skipped rows skipped';
  @override
  String photoImportNothingImported(int skipped) =>
      'No entries were imported: $skipped rows skipped';
  @override
  String get photoImportResultTitle => 'Import result';
  @override
  String photoImportPhotosLinked(int linked, int written, int reused) =>
      'Photos: $linked linked ($written newly written, $reused reused)';
  @override
  String get photoImportSupplementDoneTitle => 'Photos added';
  @override
  String photoImportSupplementResult(int affectedRows, int linked) =>
      'Added photos to $affectedRows rows ($linked photos linked)';
  @override
  String photoImportSupplementTargetMeta(String file, String time, int rows) =>
      'Target batch: $file · $time · $rows rows';
  @override
  String get photoImportSupplementUndoButton => 'Undo this photo addition';
  @override
  String photoUndoConfirm(int affectedRows) =>
      'This removes the photos added to $affectedRows rows. Image files not referenced anywhere else will be deleted from the app. The undo record is kept for audit.';
  @override
  String photoImportUndoDone(
    int affectedRows,
    int removedKeys,
    int removedFiles,
  ) =>
      'Photo addition undone: $affectedRows rows affected, $removedKeys photo references removed, $removedFiles unreferenced photo files deleted';
  @override
  String get photoImportUndoProtected =>
      'Not undone to protect changes you made later';
  @override
  String get photoImportUndoNoRecords =>
      'No photo additions recorded for this batch';
  @override
  String get photoImportAuditTitle => 'Photo addition history';
  @override
  String get photoImportAuditStatusActive => 'Not undone';
  @override
  String photoImportAuditStatusUndone(String time) => 'Undone at $time';
  @override
  String photoImportAuditRecordLine(String time, int rows, String file) =>
      '$time · $rows rows affected · $file';
  @override
  String get photoImportAuditUndoAction => 'Undo this photo addition';
  @override
  String get photoImportDuplicateExistingTitle =>
      'This file was already imported';
  @override
  String photoImportDuplicateExistingLine(String file, String time, int rows) =>
      'Existing batch: $file · $time · $rows rows';
  @override
  String get photoImportDuplicateChooseSupplement =>
      'Add photos to the existing batch';
  @override
  String get photoImportDuplicateChooseNew =>
      'Import as a new batch (adds duplicate entries)';
  @override
  String get photoImportFallbackConflictTitle => 'Cannot add photos';
  @override
  String get photoImportCleanupAction => 'Clean up leftover import files';
  @override
  String photoImportCleanupDone(int removed) => removed == 1
      ? 'Cleaned up 1 leftover import file'
      : 'Cleaned up $removed leftover import files';
  @override
  String get photoImportCleanupFailed =>
      'Could not clean up leftover import files. Try again later.';
  @override
  String get photoImportSpaceInsufficient =>
      'Not enough free space to import this package';

  @override
  String get photoExportPackageTitle =>
      'Export photo package with entries (ZIP)';
  @override
  String get photoExportPackageHint => 'Entries and photos; can be re-imported';
  @override
  String get photoExportProbing => 'Checking export contents…';
  @override
  String get photoExportConfirmTitle => 'Confirm photo package export';
  @override
  String get photoExportScopeTitle => 'Export scope';
  @override
  String get photoExportScopeBody =>
      'All business entries in the current book (excluding the recycle bin, system rows, and refund system rows)';
  @override
  String photoExportRows(int rows) => 'Business entries: $rows';
  @override
  String photoExportPhotosSummary(int referenced, int included) =>
      'Photo references: $referenced · Included: $included';
  @override
  String photoExportSkippedSummary(int missing, int unsupported, int invalid) =>
      'Skipped: missing $missing · unsupported $unsupported · damaged $invalid';
  @override
  String photoExportSpaceLine(String available, String required) =>
      'Temporary export volume available: $available · Required: $required';
  @override
  String get photoExportAction => 'Export package';
  @override
  String get photoExportRunning => 'Exporting photo package…';
  @override
  String get photoExportCanceling => 'Canceling…';
  @override
  String get photoExportFinalizing =>
      'Finishing the write; it cannot be canceled';
  @override
  String get photoExportCancel => 'Cancel export';
  @override
  String get photoExportCanceled => 'Export canceled; no file was created';
  @override
  String photoExportProgressPhotos(int done, int total) =>
      'Processing photos $done/$total';
  @override
  String photoExportProgressRows(int done, int total) =>
      'Processing rows $done/$total';
  @override
  String get photoExportLimitExceeded =>
      'Export content exceeds the single-package limit: the manifest exceeds 1 MiB, skipped items exceed 5,000, or the package row/byte limits were exceeded, so no file was created. Reduce entries or restore missing photos and try again; you can use a .rstar backup to save an oversized book.';
  @override
  String get photoExportNoLedgerRows => 'No business entries to export';
  @override
  String get photoExportMismatch =>
      'Export parameters expired; please export again';
  @override
  String get photoExportResultTitle => 'Export result';
  @override
  String get photoExportNoPhotos =>
      'Ledger exported (this ledger has no photos)';
  @override
  String photoExportAllSkipped(int skipped) =>
      'Ledger exported with 0 photos. $skipped photos were not included (view reasons).';
  @override
  String photoExportDone(int included) =>
      'Ledger exported ($included photos included)';
  @override
  String get photoExportPartialNote =>
      'Some photos were not included; see the reasons above';
  @override
  String get photoExportPrivacy =>
      'The app does not automatically upload this export. If you save it to cloud storage or a synced folder, that location may upload or back it up according to its service settings. Choose a local folder to keep it on this device.';
  @override
  String get photoExportSkippedSectionTitle => 'Photos not included';
  @override
  String photoExportMissingTitle(int count) => 'Missing photos ($count)';
  @override
  String photoExportUnsupportedTitle(int count) => 'Cannot package ($count)';
  @override
  String photoExportInvalidTitle(int count) =>
      'Damaged photo references ($count)';
  @override
  String photoExportSkipLine(
    int row,
    String position,
    String file,
    String reason,
  ) => 'Exported entry $row · $position · $file · $reason';
  @override
  String photoExportNthPhoto(int k) => 'Photo $k';
  @override
  String get photoExportUnknownFile => 'Photo';
  @override
  String photoExportReason(String reason) => switch (reason) {
    'missing_file' => 'File missing',
    'unsupported_format' => 'Unsupported format',
    'photo_too_large' =>
      'This photo is over 8 MB and was not included in the export package',
    'read_error' => 'Could not read photo',
    'invalid_img_json' => 'Photo info damaged',
    _ => 'Could not be included in the export package',
  };
  @override
  String get photoExportSaveAction => 'Save export package';
  @override
  String get photoExportSaveAgain => 'Choose another location';
  @override
  String get photoExportRestart => 'Export again';
  @override
  String get photoExportSaved => 'Saved to the selected location';
  @override
  String get photoExportNotSaved => 'No file was saved';
  @override
  String get photoExportSaveFailed =>
      'Save failed; choose another location or export again';
  @override
  String get photoExportTempKeptNote =>
      'The temporary package is kept until you leave this page or export again';
  @override
  String get skillDownloadTitle => 'Entry conversion helper';
  @override
  String get skillLedgerConverterTitle => 'Bookkeeping conversion Skill';
  @override
  String get skillLedgerConverterHint =>
      'Use an AI assistant to turn exports from other apps and photos into a one-step ZIP package';
  @override
  String skillSourcePreparing(String source) => '$source link coming soon';
  @override
  String skillCopySource(String source) => 'Copy $source link';
  @override
  String get skillLinkCopied => 'Link copied';
  @override
  String get skillLinkCopyFailed => 'Could not copy. Please try again.';
  @override
  String get skillCopyLink => 'Copy link';
  @override
  String get autoRuleSkillTitle => 'Auto bookkeeping rule Skill';
  @override
  String get autoRuleSkillDescription =>
      'Copy the GitHub link to an AI assistant to author and check auto bookkeeping rules';
  @override
  String autoRuleSkillVersion(String version) => 'Version $version';
  @override
  String get autoRuleSkillCopyGithub => 'Copy GitHub link';
  @override
  String get autoRuleSkillCopied => 'GitHub link copied';
  @override
  String get autoRuleSkillCopyFailed => 'Could not copy. Please try again.';
  @override
  String get photoImportExportUnknownError =>
      'Import/export failed. Please try again later.';
  @override
  String get photoDiagnosticsTitle => 'Details / diagnostics';

  @override
  String photoImportError(String code) => switch (code) {
    'invalid_zip' => 'This file is not a valid ZIP photo package.',
    'encrypted_zip' => 'Encrypted ZIP photo packages are not supported.',
    'unsafe_path' =>
      'The package contains an unsafe path and cannot be imported.',
    'duplicate_entry' =>
      'The package contains duplicate entries and cannot be imported.',
    'file_too_large' => 'A file in the package exceeds the size limit.',
    'too_many_entries' => 'The package has too many entries.',
    'package_too_large' => 'The photo package exceeds the size limit.',
    'compression_ratio' => 'A photo in the package has an abnormal compression ratio, so the import was rejected.',
    'missing_ledger' => 'The package is missing its entries table.',
    'multiple_ledgers' => 'The package must contain exactly one entries table.',
    'missing_manifest' => 'The package is missing its photo list.',
    'invalid_manifest_header' => 'The photo list has an invalid header.',
    'invalid_manifest_row' =>
      'The photo list contains a row that could not be read.',
    'row_out_of_range' =>
      'The photo list references an entry that does not exist.',
    'invalid_order' => 'The photo order is invalid.',
    'duplicate_mapping' => 'The photo list contains duplicate mappings.',
    'missing_photo' => 'A photo listed in the package is missing.',
    'orphan_photo' =>
      'The package contains photos that are not referenced by any entry.',
    'hash_mismatch' => 'A photo does not match the checksum in the photo list.',
    'unsupported_photo_format' => 'The package contains an unsupported photo format (JPEG, PNG, and WebP only).',
    'too_many_photos' => 'The package contains too many photos.',
    'photo_too_large' => 'This photo is over 8 MB and cannot be imported.',
    'no_ledger_rows' => 'The entries table has no rows to import.',
    'invalid_current_generation' =>
      'The current photo folder is invalid. Open the book and try again.',
    'current_generation_changed' =>
      'The photo folder changed. Please try the import again.',
    'photo_storage_error' =>
      'Could not save photos. Check available storage and try again.',
    'insufficient_space' => 'Not enough free space to import this package.',
    'canceled' => 'Import canceled.',
    'no_current_book' => 'Open a book first.',
    'supplement_batch_not_found' => 'Adding photos requires the exact same original import file; a renamed or re-exported table may not match.',
    'supplement_batch_modified' =>
      'The target batch was changed, so photos cannot be safely added.',
    'supplement_target_has_photos' => photoSupplementConflictFallback,
    'supplement_not_found' => 'This photo addition was not found.',
    'supplement_already_undone' =>
      'This photo addition has already been undone.',
    'supplement_cross_book' => 'This photo addition belongs to another book. Switch back to that book and try again.',
    'import_busy' =>
      'A photo package is already being imported. Try again later.',
    'session_not_found' =>
      'The import session does not exist or has expired. Please try again.',
    'invalid_export_manifest' =>
      'The export manifest in the package is invalid.',
    'internal_error' => 'Import failed. Please try again later.',
    _ => photoImportExportUnknownError,
  };

  @override
  String photoExportError(String code) => switch (code) {
    'book_not_found' => 'The current book could not be found.',
    'invalid_current_generation' =>
      'The current photo folder is invalid, so photos cannot be exported.',
    'export_limit_exceeded' => photoExportLimitExceeded,
    'no_ledger_rows' => photoExportNoLedgerRows,
    'exported_at_mismatch' => photoExportMismatch,
    'insufficient_space' =>
      'Not enough free space to create the export package.',
    'export_busy' =>
      'A photo package is already being exported. Try again later.',
    'session_not_found' =>
      'The export session does not exist or has expired. Please export again.',
    'canceled' => 'Export canceled.',
    'export_write_error' => 'Could not write the export package. Check available storage and try again.',
    'internal_error' => 'Export failed. Please try again later.',
    _ => photoImportExportUnknownError,
  };

  @override
  String get ledgerPackageErrInvalidZip =>
      'This file is not a valid ZIP archive and cannot be imported.';
  @override
  String get ledgerPackageErrEncryptedZip =>
      'Password-protected ZIP archives are not supported.';
  @override
  String get ledgerPackageErrUnsafePath =>
      'The package contains an unsafe path and cannot be imported.';
  @override
  String get ledgerPackageErrDuplicateEntry =>
      'The package contains duplicate file entries and cannot be imported.';
  @override
  String get ledgerPackageErrFileTooLarge =>
      'A file in the package exceeds the size limit.';
  @override
  String get ledgerPackageErrTooManyEntries =>
      'The package contains too many files.';
  @override
  String get ledgerPackageErrPackageTooLarge =>
      'The package exceeds the size limit.';
  @override
  String get ledgerPackageErrCompressionRatio =>
      'An image in the package has an abnormal compression ratio, so the import was rejected.';
  @override
  String get ledgerPackageErrMissingManifest =>
      'This is not a valid Rstar standard package. Confirm where the ZIP came from.';
  @override
  String get ledgerPackageErrInvalidManifest =>
      'The package description file is invalid.';
  @override
  String get ledgerPackageErrInvalidPackageLayout =>
      'The package layout is not supported.';
  @override
  String get ledgerPackageErrPackageVersionUnsupported =>
      'This package was created by a newer version. Please update Rstar and try again.';
  @override
  String get ledgerPackageErrEmptyPackage =>
      'The package contains no accounts or entries to import.';
  @override
  String get ledgerPackageErrMultipleLedgers =>
      'The package may contain only one entries table.';
  @override
  String get ledgerPackageErrInvalidPhotosHeader =>
      'The photo list has an invalid header.';
  @override
  String get ledgerPackageErrInvalidPhotosRow =>
      'The photo list contains a row that could not be read.';
  @override
  String get ledgerPackageErrRowOutOfRange =>
      'The photo list references an entry that does not exist.';
  @override
  String get ledgerPackageErrInvalidOrder => 'The photo order is invalid.';
  @override
  String get ledgerPackageErrDuplicateMapping =>
      'The photo list contains duplicate mappings.';
  @override
  String get ledgerPackageErrMissingPhoto =>
      'A photo listed in the package is missing.';
  @override
  String get ledgerPackageErrOrphanPhoto =>
      'The package contains photos that are not used in the list.';
  @override
  String get ledgerPackageErrHashMismatch =>
      'A photo does not match the checksum in the photo list.';
  @override
  String get ledgerPackageErrUnsupportedPhotoFormat =>
      'The package contains an unsupported photo format (JPEG, PNG, and WebP only).';
  @override
  String get ledgerPackageErrTooManyPhotos =>
      'The package contains too many photos.';
  @override
  String get ledgerPackageErrPhotoTooLarge =>
      'This photo is over 8 MB and cannot be imported.';
  @override
  String get ledgerPackageErrPhotoRowNotAllowed =>
      'Photos are not allowed on this entry.';
  @override
  String get ledgerPackageErrInvalidCurrentGeneration =>
      'The current photo folder is invalid. Please try again later.';
  @override
  String get ledgerPackageErrCurrentGenerationChanged =>
      'The photo folder changed. Please import again.';
  @override
  String get ledgerPackageErrPhotoStorageError =>
      'Could not save photos. Check available storage and try again.';
  @override
  String get ledgerPackageErrPreflightStale =>
      'The package file changed. Check it again before importing.';
  @override
  String get ledgerPackageErrAccountKindUnresolved =>
      'Choose a type for each account that is missing one.';
  @override
  String get ledgerPackageErrBlankFieldUnresolved =>
      'Resolve the entries that are missing a category or account first.';
  @override
  String get ledgerPackageErrMissingItemUnresolved =>
      'Resolve the missing categories, accounts, or members first.';
  @override
  String get ledgerPackageErrMissingItemChoiceInvalid =>
      'The choice for a missing item is invalid. Please choose again.';
  @override
  String get ledgerPackageErrMissingItemAmbiguous =>
      'Several items have similar names. Please confirm again.';
  @override
  String get ledgerPackageErrCreateNameDuplicate =>
      'The new name conflicts with an existing item. Try another name.';
  @override
  String get ledgerPackageErrMissingItemConflict =>
      'The choices for missing items conflict. Please choose again.';
  @override
  String get ledgerPackageErrCategoryParentUnresolved =>
      'Choose the parent category for the missing subcategory first.';
  @override
  String get ledgerPackageErrTooManyMissingItems =>
      'There are too many missing items. Clean them up before importing.';
  @override
  String get ledgerPackageErrSkipSelectionInvalid =>
      'The skipped rows selection is invalid. Please choose again.';
  @override
  String get ledgerPackageErrSkipLineNotInvalid =>
      'Only rows with problems can be skipped. Please choose again.';
  @override
  String get ledgerPackageErrSkipGroupIncomplete =>
      'Related rows must be skipped together. Please choose again.';
  @override
  String get ledgerPackageErrTooManyInvalidRows =>
      'There are too many problem rows to import at once.';
  @override
  String get ledgerPackageErrNoValidRows =>
      'There are no valid entries to import.';
  @override
  String get ledgerPackageErrSupplementBatchNotFound =>
      'No matching import batch was found for this file, so photos cannot be added.';
  @override
  String get ledgerPackageErrSupplementBatchModified =>
      'The target batch was changed, so photos cannot be safely added.';
  @override
  String get ledgerPackageErrSupplementTargetHasPhotos =>
      'The target batch already has photos and cannot be overwritten.';
  @override
  String get ledgerPackageErrInsufficientSpace =>
      'Not enough free space. Free up space and try again.';
  @override
  String get ledgerPackageErrCanceled => 'Canceled.';
  @override
  String get ledgerPackageErrNoCurrentBook => 'Open a book first.';
  @override
  String get ledgerPackageErrBookNotFound =>
      'The current book could not be found.';
  @override
  String get ledgerPackageErrImportBusy =>
      'An import is already in progress. Try again later.';
  @override
  String get ledgerPackageErrExportBusy =>
      'An export is already in progress. Try again later.';
  @override
  String get ledgerPackageErrSessionNotFound =>
      'The task does not exist or has expired. Please try again.';
  @override
  String get ledgerPackageErrExportLimitExceeded =>
      'The export exceeds the package limit and no file was created. Reduce items or restore missing photos and try again.';
  @override
  String get ledgerPackageErrExportedAtMismatch =>
      'The export settings are out of date. Please export again.';
  @override
  String get ledgerPackageErrExportWriteError =>
      'Could not write the export package. Check available storage and try again.';
  @override
  String get ledgerPackageErrInternalError =>
      'Import or export failed. Please try again later.';

  @override
  String get currencyLoading => 'Loading currency…';
  @override
  String get currencyLoadingSemantics => 'Loading currency';
  @override
  String get currencyDisplayLoadFailed => 'Failed to load currencies';
  @override
  String get currencyRetry => 'Retry';
  @override
  String currencyConvertedSemantics(String amount, String code) =>
      'Equivalent to $amount $code';
  // ---- Shared picker (UI-02) ----
  @override
  String get searchCategoryHint => 'Search categories';
  @override
  String get noMatchingCategory => 'No matching categories';
  @override
  String get clearSearch => 'Clear search';
  @override
  String get noCategoriesInGroup => 'No categories yet';
  @override
  String get duplicateCategoryName =>
      'A category with this name already exists';
  @override
  String newCategoryUnder(String group) => 'New subcategory under "$group"';

  @override
  String get autoMasterSwitchTitle => 'In-app switch';
  @override
  String get autoMasterSwitchSubtitle =>
      'When off, payments are no longer detected or recorded';
  @override
  String get autoEntryTitle => 'Notification card';
  @override
  String get autoEntrySubtitle => 'Hide quick entry; recording still works';
  @override
  String get autoNotificationSectionTitle => 'Notifications & quick entry';
  @override
  String get autoSwitchTitle => 'Auto bookkeeping';
  @override
  String get autoSwitchSubtitle => 'Stop detecting and recording payments';
  @override
  String get autoStatusRunning => 'Running';
  @override
  String get autoStatusPaused => 'Paused';
  @override
  String get autoStatusOff => 'Off';
  @override
  String get autoStatusPause => 'Pause';
  @override
  String get autoStatusResume => 'Resume';
  @override
  String get autoStatusHint => 'Pauses new detection; drafts remain';
  @override
  String get autoPermissionWarning => 'Not allowed · Tap to allow';
  @override
  String get autoNotificationPermissionTitle => 'Notification permission';
  @override
  String get autoChannelWarning => 'Channel off · Tap to enable';
  @override
  String get autoNotificationChannelTitle => 'Notification channel';
  @override
  String get autoEntryOffTitle => 'Notification card turned off';
  @override
  String get autoEntryOffBody =>
      'Auto bookkeeping still works, but the system may stop the background '
      'service when memory is low. To keep it reliable, allow Rstar to run in '
      'the background under Settings → Apps → Rstar → Battery saver / Autostart.';
  @override
  String get autoEntryNeedService =>
      'The card appears after the accessibility service is enabled';
  @override
  String get autoServiceStateTitle => 'Accessibility service';
  @override
  String get autoServiceWaiting =>
      'Authorized, waiting for the system to bind the service (leave and reopen the app if it stays here)';
  @override
  String get autoServiceOpenDetail => 'Open accessibility service details';
  @override
  String get autoStatsTitle => 'Auto bookkeeping stats';
  @override
  String autoDraftCount(int count) =>
      count == 1 ? '1 pending draft' : '$count pending drafts';
  @override
  String autoSavedCount(int count) => count == 1 ? '1 entry' : '$count entries';
  @override
  String get autoSaveFailed => "Couldn't save settings. Try again.";
  @override
  String get autoActionFailed => "Couldn't complete the action. Try again.";
  @override
  String get autoPreviewNeedService => 'Enable accessibility first';
  @override
  String get autoDiagEntry => 'Diagnostics';
  @override
  String get autoDiagEntryHint => 'Status, app results & logs';
  @override
  String get autoDiagTitle => 'Auto bookkeeping diagnostics';
  @override
  String get autoDiagSystemTitle => 'System status';
  @override
  String get autoDiagAccessibilityEnabled => 'Accessibility: enabled';
  @override
  String get autoDiagAccessibilityRunning => 'Accessibility: running';
  @override
  String get autoDiagAccessibilityTool => 'Accessibility: system tool';
  @override
  String get autoDiagYes => 'Yes';
  @override
  String get autoDiagNo => 'No';
  @override
  String get autoDiagUnknown => 'Unknown';
  @override
  String get autoDiagGoSettings => 'Open settings';
  @override
  String get autoDiagNotificationEnabled => 'Notification access';
  @override
  String get autoDiagNotificationConnected => 'Listener connected';
  @override
  String get autoDiagKeepalive => 'Foreground keep-alive';
  @override
  String get autoDiagReconnects => 'Reconnects';
  @override
  String get autoDiagNotAttempted => 'Not attempted';
  @override
  String get autoDiagSuccess => 'Succeeded';
  @override
  String get autoDiagFailure => 'Failed';
  @override
  String get autoDiagRecentTitle => 'Recent auto entries and drafts';
  @override
  String get autoDiagRecentEmpty => 'No auto entries or drafts yet';
  @override
  String get autoDiagSourceSaved => 'Auto';
  @override
  String get autoDiagSourceDraft => 'Draft';
  @override
  String get autoDiagAppsTitle => 'Per-app stats';
  @override
  String get autoDiagNoEvent => '—';
  @override
  String autoDiagAppStats(int events, String time, String result) =>
      'Events $events · Last $time · Result $result';
  @override
  String get autoResultNotRecognized => 'Not recognized';
  @override
  String get autoResultStored => 'Saved';
  @override
  String get autoResultDrafted => 'Drafted';
  @override
  String get autoResultDuplicate => 'Duplicate';
  @override
  String get autoResultDisabled => 'Disabled';
  @override
  String get autoResultSkippedTransfer => 'Transfer skipped';
  @override
  String autoResultUnknown(int code) => 'Unknown result code ($code)';
  @override
  String get autoDiagExport => 'Export diagnostic log';
  @override
  String get autoDiagExportPrivacy =>
      'The log contains only package names, counts, result codes and keyword hits; no page text';
  @override
  String get autoDiagExportDone => 'Diagnostic log exported';
  @override
  String get autoDiagExportFailed => "Couldn't export the log. Try again.";
  @override
  String get autoDiagExportNoLog => 'No log yet';
  @override
  String get autoDiagExportSaveFailed => 'Save not completed';

  @override
  String get summaryIncome => 'Income';
  @override
  String get summaryExpense => 'Expense';
  @override
  String get summaryBalance => 'Balance';
  @override
  String get summaryNet => 'Net';
  @override
  String get moreActions => 'More';
  @override
  String get batchMoreTooltip => 'More';
  @override
  String get batchActionsTitle => 'Batch actions';
  @override
  String get batchGroupEdit => 'Edit';
  @override
  String get batchGroupStructure => 'Structure & copy';
  @override
  String get batchGroupBooks => 'Books';
  @override
  String get batchMergeNeedsTwo => 'Select at least 2 entries';
  @override
  String get batchSplitNeedsOne => 'Select only 1 entry';
  @override
  String get batchManage => 'Select entries';
  @override
  String get batchSetRemark => 'Edit note';
  @override
  String get batchLink => 'Add to group';
  @override
  String get batchCheck => 'Mark checked';
  @override
  String get linkTitle => 'Link group';
  @override
  String get newLink => 'New link group';
  @override
  String get noLinks => 'No link groups';
  @override
  String get linksIntro =>
      'A link group just puts entries under one name; it does not change amounts or balances.';
  @override
  String get linksStep1 => '1. In Details, select a few entries';
  @override
  String get linksStep2 => '2. Tap "Add to group"';
  @override
  String get linksStep3 => '3. Pick an existing group or create a new one';
  @override
  String get goToDetails => 'Go to Details';
  @override
  String get linkCreatedTitle => 'Group created';
  @override
  String linkCreatedHint(String name) =>
      'Created "$name". Select entries in Details, tap "Add to group", and choose this group.';
  @override
  String get linkDetailsEmptyHint =>
      'No entries in this group yet. Select entries in Details, tap "Add to group", and choose this group.';
  @override
  String batchLinkHint(int count) =>
      'Pick an existing group or enter a new name; $count selected ${count == 1 ? 'entry' : 'entries'} will be added to it.';
  @override
  String get emptyFilteredDetails => 'No entries match these conditions';
  @override
  String get clearConditions => 'Clear conditions';
  @override
  String get clearFilters => 'Clear filters';
  @override
  String get recentSearchTitle => 'Recent notes';
  @override
  String get searchHistoryTitle => 'Recent searches';
  @override
  String get savedFilters => 'Saved filters';
  @override
  String get saveFilter => 'Save filter';
  @override
  String get filterName => 'Filter name';
  @override
  String get msgFilterNameEmpty => 'Enter a filter name';
  @override
  String get msgFilterEmpty => 'Set at least one filter first';
  @override
  String get filterSaved => 'Filter saved';
  @override
  String get msgDeleteFilterConfirm => 'Delete this saved filter?';
  @override
  String get moreConditions => 'More filters';
  @override
  String get amountRangeInvalid => "Min amount can't be higher than max";
  @override
  String applyFilterCount(int count) =>
      count == 1 ? 'View 1 entry' : 'View $count entries';
  @override
  String get calendarTitle => 'Calendar';
  @override
  String get calendarNoDetails => 'No entries on this day';
  @override
  String get calendarHeatmapHint => 'Darker means more spending';
  @override
  String get calendarBackToToday => 'Back to today';
  @override
  String weekdayShort(int index) =>
      const <String>['M', 'T', 'W', 'T', 'F', 'S', 'S'][index.clamp(0, 6)];

  @override
  String get homeRecent => 'Recent entries';
  @override
  String get homeAllDetails => 'All entries';
  @override
  String get homeSetBudget => 'Set budget';
  @override
  String get manageBooks => 'Manage books';
  @override
  String get addBook => 'Add book';

  // ---- 报表（UI-08） ----
  @override
  String get reportSelectPeriod => 'Select period';
  @override
  String reportMonthOnly(int month) => '$month';
  @override
  String reportPeriodYearTitle(int year) => '$year';
  @override
  String reportPeriodMonthTitle(int year, int month) => '$month/$year';
  @override
  String get reportCompareWithPrev => 'vs previous';
  @override
  String get reportNoPrevExpense => 'No expense last period';
  @override
  String get reportSameAsPrev => 'Same as previous';
  @override
  String get reportExpenseBreakdown => 'Expense breakdown';
  @override
  String get reportIncomeBreakdown => 'Income breakdown';
  @override
  String get dimAccount => 'Account';
  @override
  String get reportEmptyCategory => 'No category';
  @override
  String get reportEmptyAccount => 'No account';
  @override
  String get reportUnknownItem => 'Deleted or unknown';
  @override
  String get reportOther => 'Other';
  @override
  String get reportShowAll => 'Show all';
  @override
  String get reportCollapse => 'Collapse';
  @override
  String get reportTrendTitle => 'Monthly trend';
  @override
  String get reportCompareTitle => 'Income vs expense';
  @override
  String get reportCompareBooks => 'Compare books';
  @override
  String get reportCompareBooksHint =>
      'Choose books to display each on its own basis (not added across books).';
  @override
  String get reportCompareMixedCurrencyNotice =>
      'Selected books use different accounting bases; amounts are not directly comparable.';
  @override
  String get reportCompareBooksEmpty => 'No other books to compare';
  @override
  String get reportCompareChoose => 'Choose books';
  @override
  String get reportMonthNoteTitle => 'Monthly note';
  @override
  String get reportMonthNoteHint => 'Write a few lines about this month…';
  @override
  String get reportMonthNoteSaved => 'Note saved';
  @override
  String get reportBalanceDiff => 'Difference';
  @override
  String get reportDailyTitle => 'Daily expense';
  @override
  String get reportDailyEmpty => 'No expense this month';
  @override
  String get reportViewDetails => 'View details';
  @override
  String get reportAssetTitle => 'Asset composition';
  @override
  String get reportAssetTrendEmpty => 'No asset trend available';
  @override
  String get reportAllHidden => 'All report cards are hidden';
  @override
  String get reportGoSettings => 'Open settings';
  @override
  String get reportNoAccounts => 'No accounts';
  @override
  String get reportOpenAccounts => 'View accounts';
  @override
  String get reportPresetTitle => 'Report view';
  @override
  String get reportPresetPersonal => 'Personal';
  @override
  String get reportPresetMerchant => 'Merchant';
  @override
  String get merchantSales => 'Sales';
  @override
  String get merchantRefunds => 'Refunds';
  @override
  String get merchantNetIncome => 'Net revenue';
  @override
  String get merchantOrders => 'Orders';
  @override
  String get merchantAov => 'Avg. order';
  @override
  String get merchantRefundRate => 'Refund rate';
  @override
  String get merchantNet => 'Net';
  @override
  String get merchantIncomeRank => 'Revenue by category';
  @override
  String get merchantNoIncome => 'No income in this period';
  @override
  String get reportViewsTitle => 'Named views';
  @override
  String get reportViewSave => 'Save current view';
  @override
  String get reportViewName => 'View name';
  @override
  String get reportViewEmpty =>
      'No named views yet; save one to switch with a tap';
  @override
  String get reportViewApplied => 'View applied';
  @override
  String get reportViewApply => 'Apply';

  // ==== ANCHOR_EN_V5 （迁移卡在下方追加英文实现；保留本行） ====

  @override
  String get budgetSpentColumn => 'Spent';
  @override
  String get budgetDailyAvailable => 'Per day';
  @override
  String get budgetOverspentBy => 'Over budget by';
  @override
  String get budgetSetAction => 'Set budget';
  @override
  String get budgetCategorySection => 'Category budgets';
  @override
  String get budgetNoCategory => 'No category budgets yet';
  @override
  String get budgetAddCategory => 'Add category budget';
  @override
  String get budgetNoTotalYet => 'No total budget this month';
  @override
  String budgetDaysLeft(int days) => '$days days left';
  @override
  String get budgetPeriodLabel => 'Period';
  @override
  String get notSet => 'Not set';
  @override
  String get cycleStatusOn => 'On';
  @override
  String get cycleNeedsRebuild => 'Needs rebuild';
  @override
  String get cycleNotScheduled => 'Not scheduled';
  @override
  String get cycleNoInstallment => 'Installment plans are not available';
  @override
  String get bxGoCreate => 'Add an entry';
  @override
  String get bxViewPending => 'View pending';

  @override
  String get pageNotAvailable =>
      'This feature is not available in this version';
  @override
  String get backToPrev => 'Back';
  @override
  String purgeConfirmBody(String name) =>
      '"$name" will be permanently deleted and cannot be undone.';
  @override
  String get backupFreqTitle => 'Backup frequency';
  @override
  String get backupLastErrorTitle => 'Last backup failed';
  @override
  String backupDetailCount(int count) =>
      count == 1 ? '1 entry' : '$count entries';
  @override
  String get backupFileInvalid => 'File unavailable';
  @override
  String get cloudLocalTitle => 'Local backup status';
  @override
  String get cloudLocalHint =>
      'Local backup and cloud upload are independent; one finishing does not mean the other did';
  @override
  String cloudLocalCount(int count) => count == 1 ? '1 file' : '$count files';
  @override
  String get cloudLastUpload => 'Latest cloud backup';
  @override
  String get cloudAccountTitle => 'Drive account';
  @override
  String cloudDeleteConfirmBody(String name) =>
      'The cloud backup "$name" will be deleted. This app cannot undo this deletion.';
  @override
  String get cloudOpenAuthFailed => 'Unable to open the authorization page';
  @override
  String get cloudNoLocalBackup => 'No local backup is available to upload';
  @override
  String get alipanNeedsReauth => 'Please sign in to Aliyun Drive again';
  @override
  String get alipanNeedsReauthHint =>
      'Your sign-in expired; auto sync is paused until you sign in again.';
  @override
  String get alipanReconnect => 'Sign in again';
  @override
  String get cloudOffline => 'Network unavailable';
  @override
  String get backupWifiConfirmationRequired =>
      'You are on mobile data; confirmation is required to continue';
  @override
  String get backupWifiConfirmTitle => 'You are on mobile data';
  @override
  String get backupWifiConfirmBody =>
      '"Wi-Fi only cloud backup" is on and you are not connected to unmetered Wi-Fi. Continuing this manual action uses mobile data.';
  @override
  String get backupWifiConfirmContinue => 'Upload anyway';
  @override
  String get backupQuickSyncConflictTitle => 'A newer cloud backup exists';
  @override
  String get backupQuickSyncConflictBody =>
      'The cloud backup differs from the last synced version. Restore from cloud or keep and overwrite with this device.';
  @override
  String get backupPasswordUnavailable =>
      'Backup password unavailable. Please set it again.';
  @override
  String backupDbPhotoPrecheck(int referenced, int missing) =>
      'References $referenced photos, $missing missing; only the book is '
      'restored and missing photos will not be filled automatically.';
  @override
  String get photoSyncTitle => 'Photo sync';
  @override
  String get photoSyncEnableHint =>
      'Photos referenced by entries are uploaded incrementally to Aliyun Drive';
  @override
  String photoSyncStatusSynced(int count) =>
      count == 1 ? '1 synced' : '$count synced';
  @override
  String photoSyncStatusPending(int count) =>
      count == 1 ? '1 pending upload' : '$count pending upload';
  @override
  String photoSyncStatusPendingDelete(int count) =>
      count == 1 ? '1 pending delete' : '$count pending delete';
  @override
  String get photoSyncLastAt => 'Last sync';
  @override
  String get photoSyncNever => 'Never synced';
  @override
  String get photoSyncNow => 'Sync now';
  @override
  String get photoSyncRunning => 'Uploading';
  @override
  String get photoSyncDeleting => 'Deleting';
  @override
  String photoSyncProgress(int done, int total, String bytes) =>
      '$done/$total · $bytes';
  @override
  String get photoSyncFailed => 'Sync failed';
  @override
  String get photoSyncOfflineQueued =>
      'Offline; queued and will resume when online';
  @override
  String get photoSyncDone => 'Photo sync complete';
  @override
  String get photoSyncFirstTitle => 'Enable photo sync';
  @override
  String get photoSyncFirstBody =>
      'Photos are uploaded to your Aliyun Drive in plaintext. When you remove or unbind a photo from an entry, the next sync deletes the cloud copy; this app cannot undo that, and older restored books may show missing images. Photos still referenced by other entries are kept.';
  @override
  String get photoSyncFirstAgree => 'Agree and enable';
  @override
  String get photoSyncNeedConnect => 'Connect Aliyun Drive first';
  @override
  String get photoSyncDeleteConfirmTitle => 'Confirm cloud photo deletion';
  @override
  String photoSyncDeleteConfirmBody(int count, int total, String percent) =>
      'This round will delete $count cloud photos ($percent of $total synced). This app cannot undo it; photos still referenced by other entries are kept.';
  @override
  String get photoSyncDeleteConfirm => 'Delete';
  @override
  String get photoRestoreTitle => 'Book & photo restore';
  @override
  String get photoRestoreHint =>
      'Restore the whole book (all entries) and its photos from the cloud; this replaces this device\'s book and photos, and hashes and references are verified first.';
  @override
  String get cloudRestoreKindV5Rstar => 'v5 backup package';
  @override
  String get cloudRestoreKindLegacyRstar => 'Legacy backup package';
  @override
  String get photoRestoreEmpty => 'No restorable book in the cloud';
  @override
  String get photoRestoreLoading => 'Loading restorable books…';
  @override
  String get photoRestoreMetaMissing => 'No meta: photo status unknown';
  @override
  String photoRestoreDetails(int count) =>
      count == 1 ? '1 entry' : '$count entries';
  @override
  String photoRestorePhotos(int count) =>
      count == 1 ? '1 photo' : '$count photos';
  @override
  String photoRestoreSize(String size) => 'Size $size';
  @override
  String get photoRestoreButton => 'Restore';
  @override
  String get photoRestorePreviewTitle => 'Confirm book & photo restore';
  @override
  String photoRestorePreviewBody(
    String name,
    int details,
    int photos,
    String size,
  ) =>
      'Book "$name"\n$details entries · $photos photos · $size\nThis replaces the local book and photos and rebuilds the sync index.';
  @override
  String get photoRestoreMissingTitle => 'Photos missing in cloud';
  @override
  String photoRestoreMissingBody(int count, String sample) =>
      '$count referenced photos are missing from the cloud: $sample. Continuing will leave missing images. Continue?';
  @override
  String get photoRestoreAllowMissing => 'Restore anyway';
  @override
  String photoRestoreProgress(
    String phase,
    int done,
    int total,
    String bytes,
  ) => 'Restoring: $phase $done/$total · $bytes';
  @override
  String get photoRestoreCommitting => 'Switching book and photos…';
  @override
  String get photoRestoreDone => 'Restore complete; sync index rebuilt';
  @override
  String get photoRestoreFailed => 'Restore failed';
  @override
  String get photoRestoreMissingMetaWarning =>
      'This book has no meta, so photo status is unknown; the first sync after restore only uploads and never deletes.';
  @override
  String get photoRestorePhaseLedger => 'Book';
  @override
  String get photoRestorePhaseMeta => 'Meta';
  @override
  String get photoRestorePhasePhotos => 'Photos';
  @override
  String get photoRestorePhaseCommit => 'Commit';
  @override
  String get importSourceTitle => 'Import source';
  @override
  String get importSourceLocalCsv => 'CSV file exported by this app';
  @override
  String get importResultTitle => 'Last import result';
  @override
  String get importResultFile => 'File';
  @override
  String importTotalRows(int count) => '$count rows';
  @override
  String importImportedRows(int count) => '$count imported';
  @override
  String importSkippedRows(int count) => '$count skipped';
  @override
  String get importRowDetailsUnavailable =>
      'Only the skipped row count is available; per-row details are not';
  @override
  String get exportResultTitle => 'Last export result';
  @override
  String exportSavedFile(String name) => 'Saved: $name';
  @override
  String get exportCancelled => 'Save cancelled';
  @override
  String get aboutLicenses => 'Open-source licenses';
  @override
  String get aboutLicensesHint =>
      'Review licenses for bundled third-party components';
  @override
  String get aboutMaterialIcons => 'Material icon license';
  @override
  String get aboutMaterialIconsBody =>
      'This app uses Material Icons, licensed under the Apache License, Version 2.0.';

  // ---- Update check (A2) ----
  @override
  String get updateCheckTitle => 'Check for updates';
  @override
  String get updateCheckHint => 'Look up the latest version on GitHub';
  @override
  String get updateChecking => 'Checking…';
  @override
  String get updateAvailableTitle => 'New version available';
  @override
  String get updateUpToDate => 'You are on the latest version';
  @override
  String get updateDownload => 'Open download page';
  @override
  String get updateViewRelease => 'View release page';
  @override
  String get updateLater => 'Remind me later';
  @override
  String get updateSkipVersion => 'Ignore this version';
  @override
  String get updateNotAutoInstalled =>
      'Updates are never installed automatically; you can keep using the app as is.';
  @override
  String get updateAutoCheckTitle => 'Automatically check for updates';
  @override
  String get updateAutoCheckSubtitle =>
      'Checks at 09:00 and 16:00; only while the app is open';
  @override
  String get updateAutoCheckBoundary =>
      'Automatic checks run only while the app is open (checkpoints at 09:00 and 16:00); '
      'a missed check runs the next time you open the app.';
  @override
  String updateIgnoredVersion(String version) => 'Ignored $version';
  @override
  String get updateOpenFailed => 'Could not open the browser. Copy this link:';
  @override
  String get updateOpenFailedTitle => 'Cannot open the browser';
  @override
  String get updateCopyLink => 'Copy link';
  @override
  String get updateLinkCopied => 'Link copied';
  @override
  String get updateUnknownTitle => 'Cannot determine the latest version';
  @override
  String get updateNotesTitle => 'Release notes';
  @override
  String updateNewVersion(String version) => 'New version $version';
  @override
  String updateVersionLine(String version) => 'Version $version';
  @override
  String updateSizeLine(String size) => 'Package size: $size';
  @override
  String updateLastCheck(String reason) => 'Last check: $reason';
  @override
  String get updateReasonNetwork => 'Network unavailable';
  @override
  String get updateReasonRateLimited => 'Too many requests';
  @override
  String get updateReasonBadResponse =>
      'Unexpected response (Wi-Fi login may be required)';
  @override
  String get updateReasonVersionUnknown =>
      'Current version cannot be recognized';
  @override
  String get updateReasonNetworkDisabled =>
      "Network master switch is off, so updates weren't checked. Turn it on in Settings → Network controls.";

  @override
  String get commonCategories => 'Common categories';
  @override
  String get commonCategoryCount => 'Common category count';
  @override
  String commonCategoryCountValue(int count) =>
      count == 1 ? '1 item' : '$count items';
  @override
  String get allCategories => 'All categories';
  @override
  String get counterparty => 'Counterparty';

  @override
  String get settingsSectionLedger => 'Books & bookkeeping';
  @override
  String get settingsSectionReport => 'Reports';
  @override
  String get settingsSectionGeneral => 'General';
  @override
  String get settingsReportCustomTitle => 'Custom report';
  @override
  String get settingsReportCustomSubtitle =>
      'Choose report cards and default views';
  @override
  String get reportCardSummary => 'Summary';
  @override
  String get reportCardBudget => 'Monthly budget';
  @override
  String get reportCardExpense => 'Spending breakdown';
  @override
  String get reportCardTrend => 'Monthly trend';
  @override
  String get reportCardCompare => 'Income vs expense';
  @override
  String get reportCardDaily => 'Daily spending';
  @override
  String get reportCardIncome => 'Income sources';
  @override
  String get reportPeriodMode => 'Default period';
  @override
  String get reportPeriodMonth => 'Monthly';
  @override
  String get reportPeriodYear => 'Yearly';
  @override
  String get reportTrendMetric => 'Trend metric';
  @override
  String get reportMetricExpense => 'Expense';
  @override
  String get reportMetricIncome => 'Income';
  @override
  String get reportMetricBalance => 'Balance';
  @override
  String get reportTrendChart => 'Chart type';
  @override
  String get reportChartBar => 'Bar';
  @override
  String get reportChartLine => 'Line';
  @override
  String get reportTrendPoints => 'Trend range';
  @override
  String get reportMonths6 => 'Last 6 billing months';
  @override
  String get reportMonths12 => 'Last 12 billing months';
  @override
  String get reportMonths6Short => '6 mo';
  @override
  String get reportMonths12Short => '12 mo';
  @override
  String get reportBreakdownView => 'Breakdown view';
  @override
  String get reportViewRank => 'Ranking';
  @override
  String get reportViewDonut => 'Share';
  @override
  String get reportPrefSaveFailed => 'Save failed; previous settings restored';

  @override
  String get fxErrorGeneric => 'Operation failed. Please try again.';
  @override
  String get fxErrorRateMissing =>
      'No exchange rate available. Set a manual rate or refresh online.';
  @override
  String get fxErrorRateInvalid => 'The exchange rate is invalid.';
  @override
  String get fxErrorDecimalsUnsupported =>
      'This currency uses unsupported decimal places (only 0 or 2 are supported).';
  @override
  String get fxErrorDecimalsImmutable =>
      'Decimal places cannot be changed for an existing currency.';
  @override
  String get fxErrorAmountOverflow =>
      'The amount is outside the supported range.';
  @override
  String get fxErrorCurrencyNotFound =>
      'The currency does not exist or was deleted.';
  @override
  String get fxErrorCurrencyDisabled => 'This currency is disabled.';
  @override
  String get fxErrorCurrencyReadOnly =>
      'CNY is the read-only base currency and cannot be changed.';
  @override
  String get fxErrorCurrencyExists =>
      'A currency with this code already exists.';
  @override
  String get fxErrorCurrencyInvalid => 'Currency details are invalid.';
  @override
  String get fxErrorBookNotFound => 'The book does not exist or was deleted.';
  @override
  String get fxErrorLegacyAuditPending =>
      'This legacy non-CNY book is read-only pending currency audit.';
  @override
  String get fxErrorInvalidUrl =>
      'Invalid self-host URL: use an HTTPS base address without query or fragment.';
  @override
  String get fxErrorConsentRequired =>
      'Accept the online exchange rate privacy notice before enabling.';
  @override
  String get fxErrorConsentVersion => 'Unsupported privacy consent version.';
  @override
  String get fxErrorNetwork =>
      'Network request failed. Check your connection or try again.';

  @override
  String get fxRateSourceBase => 'Base';
  @override
  String get fxRateSourceManual => 'Manual';
  @override
  String get fxRateSourceFrankfurter => 'Frankfurter';
  @override
  String get fxRateSourceEcb => 'ECB';
  @override
  String get fxRateSourceCross => 'Cross';
  @override
  String get fxRateSourceLegacy => 'Legacy';
  @override
  String get fxRateSourceUnknown => 'Unknown source';

  @override
  String get fxCurrencyEditTitle => 'Edit currency';
  @override
  String get fxCurrencySymbol => 'Symbol';
  @override
  String get fxCurrencyDecimals => 'Decimal places';
  @override
  String get fxCurrencyDecimalsHint =>
      'Only 0 or 2 decimal places are supported; 3-decimal currencies are not available.';
  @override
  String get fxCurrencyEnabled => 'Enabled';
  @override
  String get fxCurrencyAuto => 'Auto-update rate';
  @override
  String get fxCurrencySort => 'Sort order';
  @override
  String get fxCurrencySortHint =>
      'Smaller sorts first; 0 keeps the existing order when editing';
  @override
  String get fxCurrencyInvalidCode => 'Code must be 3 uppercase letters';
  @override
  String get fxCurrencyInvalidName =>
      'Name is required and must be at most 32 characters';
  @override
  String get fxCurrencyInvalidSymbol => 'Symbol must be at most 4 characters';
  @override
  String get fxCurrencyInvalidSort =>
      'Sort order must be a non-negative integer';
  @override
  String get fxCurrencyInvalidRate => 'Enter a valid rate, e.g. 7.1234';
  @override
  String get fxCurrencyDecimalsImmutable =>
      'Decimal places cannot be changed after creation';
  @override
  String get fxCurrencySavedDecimalsLocked =>
      'Currency created; decimal places can no longer be changed';
  @override
  String get fxCurrencyDecimalsUnknownHint =>
      'This legacy currency has unknown decimal places and cannot be used for new entries; only metadata can be edited.';
  @override
  String get fxCurrencyDecimalsUnknownBadge => 'Unknown decimals';
  @override
  String get fxCurrencyDisabledBadge => 'Disabled';
  @override
  String get fxCurrencyReadOnly => 'Read-only';
  @override
  String get fxCurrencyNoRate => 'No rate set';
  @override
  String get fxManualRate => 'Manual rate (1 unit = CNY)';
  @override
  String get fxManualRateHint =>
      'Leave blank to keep unchanged; digits and a dot only';
  @override
  String get fxClearManualRate => 'Clear manual rate';
  @override
  String get fxManualCleared => 'Manual rate cleared';
  @override
  String get fxSettingsTitle => 'Online exchange rates';
  @override
  String get fxEnabled => 'Enable online exchange rates';
  @override
  String get fxConsentTitle => 'Privacy consent';
  @override
  String get fxConsentBody =>
      'Online rates only send selected currency codes to the rate source; no book data, amounts, or personal information is uploaded. Sources: Frankfurter and the European Central Bank (ECB). You can turn it off or on again anytime in Settings → Books.';
  @override
  String get fxConsentAgree => 'Agree and enable';
  @override
  String get fxSelfHostUrl => 'Self-hosted FX URL (optional)';
  @override
  String get fxSelfHostHint =>
      'HTTPS base URL only; leave blank to use the official source.';
  @override
  String get fxSourceOrder => 'Rate source order';
  @override
  String get fxLastSync => 'Last sync';
  @override
  String get fxNeverSynced => 'Never synced';
  @override
  String get fxRateExpired => 'Outdated';
  @override
  String get fxRefreshNow => 'Refresh now';
  @override
  String get fxSyncCatalog => 'Sync currency catalog';
  @override
  String get fxOfflineGuide =>
      'When offline, you can still set manual rates per currency; online updates resume when connected.';
  @override
  String get fxSyncSuccess => 'Exchange rates refreshed';
  @override
  String get fxNoRateCurrencies => 'No foreign currencies to update';
  @override
  String get fxDisabled => 'Online exchange rates are off';
  @override
  String fxCatalogMerged(int inserted, int updated, int skipped) =>
      'Catalog synced: $inserted added, $updated updated, $skipped skipped';
  @override
  String get fxWheelTitle => 'Select currency';
  @override
  String get fxWheelGroupCommon => 'Common';
  @override
  String get fxWheelGroupRecent => 'Recent';
  @override
  String get fxWheelGroupAll => 'All';
  @override
  String get fxWheelSearchHint => 'Search currency code or name';
  @override
  String get fxWheelRecentEmpty => 'No recent currencies';
  @override
  String get fxWheelEmpty => 'No currencies available';
  @override
  String get fxWheelCnyUnavailable => 'CNY unavailable for non-CNY books';
  @override
  String get fxWheelConfirm => 'Confirm';
  @override
  String get fxRateLabel => 'Rate';
  @override
  String get fxRateEstimated => 'Estimated';
  @override
  String get fxManualRateAction => 'Set manual rate';

  // ---- Auto rule management (ADR-0082 / item 61 M3) ----
  @override
  String get autoSystemStatusTitle => 'System access & diagnostics';
  @override
  String get autoRulesEntry => 'Rules & apps';
  @override
  String get autoRulesSectionTitle => 'Rules & supported apps';
  @override
  String get autoRulesEntrySummary => 'App rules, subscriptions & switches';
  @override
  String get autoRulesTitle => 'Auto bookkeeping rules';
  @override
  String get autoRulesTabApps => 'Apps';
  @override
  String get autoRulesTabSubscriptions => 'Subscriptions';
  @override
  String get autoRulesInstalledSection => 'Installed';
  @override
  String get autoRulesNotInstalledSection => 'Installation not detected';
  @override
  String get autoRulesNotInstalledTag => 'Not detected';
  @override
  String autoRulesSceneSummary(int total, int enabled) =>
      '$total scenes · $enabled enabled';
  @override
  String get autoRulesInstalledCheckFailed =>
      'Could not detect installed apps. Please retry.';
  @override
  String get autoRulesAppsTruncated =>
      'More than 50 apps; only the first 50 are checked';
  @override
  String get autoRulesEmpty => 'No apps to manage';
  @override
  String get autoRulesNoneAvailable =>
      'No rules are available; entries will not be generated automatically';
  @override
  String get autoRulesNoneAvailableDetail =>
      'System capture switches only control capture, and custom overrides do not provide rules. Import a rule pack or get official rules from Subscriptions.';
  @override
  String get autoRulesNoRuleSummary => 'No rules available';
  @override
  String get autoRulesOpenSubscriptions => 'Open Subscriptions';
  @override
  String autoRulesNoActiveBannerDisabled(int count) =>
      'You have $count disabled subscriptions; re-enable them in Subscriptions';
  @override
  String get autoRulesUndetectedHint =>
      'Some apps may be hidden without visibility permission; this does not mean they are not installed';
  @override
  String autoRulesAllScenesDisabled(String sourceName) =>
      'All scenes off · $sourceName';
  @override
  String autoRulesAppPaused(String detail) =>
      'Auto bookkeeping paused · $detail';
  @override
  String get autoRulesAppPausedNoRules =>
      'Auto bookkeeping paused · No rules available';
  @override
  String get autoRulesAppPartialDisabled =>
      'Some clients paused · Toggle to apply to all';
  @override
  String autoRulesSingleSourceSummary(
    int total,
    int enabled,
    String sourceName,
  ) => enabled > 0 && enabled < total
      ? '$enabled of $total scenes on · $sourceName'
      : '$total scenes · $sourceName';
  @override
  String autoRulesMultiSourceSummary(int sources, int enabledScenes) =>
      '$sources sources · $enabledScenes scenes on';
  @override
  String get autoRulesPartialDisabledDetail =>
      'Some clients are off; toggling the switch applies the same state to all';
  @override
  String get autoRulesNoRuleDetailEmpty => 'No rules apply to this app yet';
  @override
  String get autoRulesGoSubscriptions => 'Add rules in Subscriptions';
  @override
  String get autoRulesViewSubscription => 'View subscription';
  @override
  String get autoRulesPriorityFallbackNote =>
      'The selected source is preferred; other enabled sources are used as fallback when it does not match';
  @override
  String autoRulesSourceUnavailableFallback(String sourceName) =>
      'The preferred source $sourceName is unavailable; using the automatic fallback.';
  @override
  String get autoRulesSourceUnavailableUnknown =>
      'The previously preferred source is unavailable; another source is in use';
  @override
  String get autoRulesSourceVersionMatched => 'Version compatible';
  @override
  String get autoRulesSourceVersionPending => 'Version unverified';
  @override
  String get autoRulesSourceVersionIncompatibleHint => 'Version mismatch';
  @override
  String autoRulesSourceShadowedValid(String clientName, String sourceName) =>
      '$clientName already uses $sourceName as its own preferred source, so this default does not apply';
  @override
  String autoRulesSourceShadowedStale(String clientName) =>
      'The separate source setting for $clientName is stale; automatic order is used now';
  @override
  String get autoRulesClearShadowing => 'Clear separate setting';
  @override
  String get autoRulesClearStaleShadowing => 'Clear stale setting';
  @override
  String autoRulesVersionUnverified(String reference) =>
      'Current client version unverified (detected version: $reference)';
  @override
  String get autoRulesVersionUnverifiedNoRef =>
      'Current client version unverified (detected version unavailable)';
  @override
  String get autoClientTaobao => 'Taobao';
  @override
  String get autoClientTmall => 'Tmall';
  @override
  String get autoClientMeituan => 'Meituan';
  @override
  String get autoClientDianping => 'Dianping';
  @override
  String get autoClientMeituanOther => 'Meituan (other clients)';
  @override
  String get autoClientJdJr => 'JD Finance';
  @override
  String get autoClientJdWaimai => 'JD Delivery';
  @override
  String get autoClientDouyinOther => 'Douyin (other clients)';
  @override
  String autoClientOtherApps(String appName) => '$appName (other clients)';
  @override
  String autoRulesOverridesWarning(String detail) =>
      'Parts of the overrides file were not applied ($detail)';
  @override
  String get autoRulesOverridesWriteFailed =>
      'Save failed; previous setting restored';
  @override
  String get autoRulesOverridesTooLarge =>
      'Overrides file exceeds the 256 KB limit and was not saved';
  @override
  String get autoRulesScenesTitle => 'Scenes';
  @override
  String get autoRulesAppDisabledHint =>
      'Auto bookkeeping is off for this app; the rules below are inactive for now';
  @override
  String get autoRulesGoEnable => 'Enable';
  @override
  String get autoRulesIgnoreVersion => 'Ignore app version limit';
  @override
  String autoRulesIgnoreVersionHint(String constraint, String version) =>
      'Rules target $constraint; current $version';
  @override
  String autoRulesIgnoreVersionHintUnknown(String constraint) =>
      'Rules target $constraint; current version unknown';
  @override
  String get autoRulesIgnoreVersionHintNone =>
      'Current rules have no version limit';
  @override
  String get autoRulesVersionIgnored => 'Ignored';
  @override
  String autoRulesVersionLine(String ruleId, String constraint) =>
      'Rule $ruleId: $constraint';
  @override
  String autoRulesAliases(String aliases) => 'Also: $aliases';
  @override
  String get autoRulesModeA11y => 'Accessibility';
  @override
  String get autoRulesModeNotice => 'Notification';
  @override
  String get autoRulesModeOcr => 'Screenshot OCR';
  @override
  String get ruleVersionNone => 'No version limit';
  @override
  String get ruleVersionCodes => 'Matched by version codes';
  @override
  String get autoRulesVersionGroupTitle => 'Version rules';
  @override
  String get autoRulesVersionGroupAuto => 'Auto';
  @override
  String get autoRulesVersionGroupFallback =>
      'Manual selection is stale; using auto';
  @override
  String get autoRulesVersionGroupIgnoreNote =>
      'App version limit ignored; version rules are inactive';
  @override
  String get autoRulesVersionGroupUnknownHint =>
      'App version unknown; manually selected rules still skip version checks';
  @override
  String autoRulesVersionGroupCodesRange(int? min, int? max) {
    if (min != null && max != null) return 'Version codes $min–$max';
    if (min != null) return 'Version codes ≥$min';
    if (max != null) return 'Version codes ≤$max';
    return 'Version codes';
  }

  @override
  String autoRulesVersionGroupCodesAny(String list) => 'Version codes $list';
  @override
  String autoRulesVersionGroupExcludeCodes(String list) =>
      'Exclude codes $list';

  // ---- Multi-source and version-group two-layer selection (77-B) ----
  @override
  String get autoRulesSourceTitle => 'Rule source';
  @override
  String get autoRulesSourceSubtitle =>
      'Multiple subscriptions can provide rules for the same app. Source priority only changes the try order; version-group choices stay unchanged.';
  @override
  String get autoRulesSourceAuto => 'Auto (subscription order)';
  @override
  String get autoRulesSourceAutoHint =>
      'Tries subscriptions by import time and pack identifier';
  @override
  String autoRulesSourceVersion(int version) => 'v$version';
  @override
  String autoRulesSourceAuthor(String author) => 'By $author';
  @override
  String get autoRulesSourceStatusEnabled => 'Enabled';
  @override
  String get autoRulesSourceStatusDisabled => 'Disabled';
  @override
  String get autoRulesSourceStatusInvalid => 'Invalid';
  @override
  String get autoRulesSourceVersionAvailable => 'Works with installed version';
  @override
  String get autoRulesSourceVersionUnavailable => 'Not for installed version';
  @override
  String get autoRulesSourceVersionUnknown => 'Installed version unknown';
  @override
  String autoRulesSourceConflict(int count) =>
      '$count rule sources work with the installed version. Choose a preferred source here.';
  @override
  String get autoRulesSourceFallback =>
      'The previously chosen source is unavailable; falling back to automatic order.';
  @override
  String get autoRulesSourceWriteFailed => 'Failed to save rule source; retry';
  @override
  String get autoRulesSourceWarning =>
      'Source preferences could not be read; using automatic order';
  @override
  String get autoRulesSourceDetailsToggle => 'Show internal source IDs';
  @override
  String get autoRulesSourceDetailsHide => 'Hide internal source IDs';
  @override
  String autoRulesSourceInternalId(String packId) => 'Pack ID: $packId';
  @override
  String get autoRulesSourceBackupNote =>
      'Source priority is stored only on this device and not in backups; after restoring or moving to a new device, automatic order is used.';
  @override
  String get autoRulesSourceThirdPartyTag => 'Third-party';
  @override
  String autoRulesSourceUpdatedAt(String time) => 'Updated $time';
  @override
  String get autoRulesSceneKeepOneMode => 'Keep at least one';
  @override
  String get autoRulesSceneSingleMode => 'Single mode';
  @override
  String autoRulesScenesCurrentSource(String sourceName) =>
      'Scenes · Showing: $sourceName';
  @override
  String get autoRulesVersionSectionTitle => 'Version compatibility';

  @override
  String get autoSceneWechatPaySuccess => 'Payment success';
  @override
  String get autoSceneWechatReceive => 'Payment received';
  @override
  String get autoSceneWechatRedPacketReceive => 'Red packet received';
  @override
  String get autoSceneWechatRedPacketSend => 'Red packet sent';
  @override
  String get autoSceneWechatTransfer => 'Transfers & withdrawals';
  @override
  String get autoSceneWechatBillDetail => 'Transaction details';
  @override
  String get autoSceneWechatMerchantTransfer => 'Merchant transfer';
  @override
  String get autoSceneAlipayPaySuccess => 'Payment success';
  @override
  String get autoSceneAlipayTransfer => 'Transfers & withdrawals';
  @override
  String get autoSceneAlipayBillDetail => 'Transaction details';
  @override
  String get autoSceneAlipayReceive => 'Payment received';
  @override
  String get autoSceneAlipayOcrDetail =>
      'Transaction details / payment success (screenshot)';
  @override
  String get autoSceneJdPaySuccess => 'Payment success';
  @override
  String get autoSceneJdBillDetail => 'Transaction details';
  @override
  String get autoSceneJdReceive => 'Payment received';
  @override
  String get autoSceneMeituanBillDetail => 'Transaction details';
  @override
  String get autoSceneMeituanReceive => 'Payment received';
  @override
  String get autoSceneTaobaoPaySuccess => 'Payment success';
  @override
  String get autoSceneDouyinPaySuccess => 'Payment success';
  @override
  String get autoSceneDouyinBillDetail => 'Transaction details';
  @override
  String get autoSceneDouyinReceive => 'Payment received';
  @override
  String get autoScenePddBillDetail => 'Transaction details';
  @override
  String get autoSceneDcepPaySuccess => 'Payment success';
  @override
  String get autoSceneDcepBillDetail => 'Transaction details';
  @override
  String get autoSceneUnionpayPaySuccess => 'Payment success';
  @override
  String get autoSceneUnionpayBillDetail => 'Transaction details';
  @override
  String get autoSceneMybankPaySuccess => 'Payment success';
  @override
  String get autoSceneMybankTransfer => 'Transfers & withdrawals';
  @override
  String get autoSceneMybankBillDetail => 'Transaction details';
  @override
  String get autoSubImportFile => 'Import from file';
  @override
  String get autoSubImportLink => 'Import from link';
  @override
  String get autoSubNetworkDisabledBanner =>
      "Network master switch is off; subscriptions won't update. Local import still works.";
  @override
  String get autoSubEmpty => 'No subscriptions yet';
  @override
  String get autoSubSectionImported => 'Imported subscriptions';
  @override
  String get autoSubStatusEnabled => 'Enabled';
  @override
  String get autoSubStatusDisabled => 'Disabled';
  @override
  String get autoSubStatusUpdating => 'Updating…';
  @override
  String autoSubStatusLastError(String reason) => 'Last update failed: $reason';
  @override
  String autoSubSourceFile(String fileName) => 'Local file ($fileName)';
  @override
  String autoSubVersion(String version) => 'Version $version';
  @override
  String autoSubSummaryLine(String version, int apps, int rules) =>
      'Version $version · $apps apps / $rules rules';
  @override
  String get autoSubOriginFile => 'Source: file import';
  @override
  String get autoSubMenuCheckUpdate => 'Check for updates';
  @override
  String get autoSubMenuRename => 'Rename';
  @override
  String get autoSubMenuDelete => 'Delete';
  @override
  String get autoSubRenameTitle => 'Rename subscription';
  @override
  String get autoSubNameLabel => 'Name';
  @override
  String get autoSubNameHint => 'Up to 40 characters';
  @override
  String get autoSubLinkNameLabel => 'Name (optional)';
  @override
  String get autoSubLinkNameHint => 'Leave empty to use the pack name';
  @override
  String get autoSubLinkUrlLabel => 'Subscription link (https:// only)';
  @override
  String get autoSubLinkUrlHint => 'https://…';
  @override
  String get autoSubInvalidUrl => 'Enter a valid https:// link';
  @override
  String get autoSubInvalidName => 'Name must be 1 to 40 characters';
  @override
  String get autoSubDuplicateTitle => 'Subscription already exists';
  @override
  String autoSubDuplicateConfirm(int version) =>
      'The same subscription already exists (current version $version). Update it with the new file?';
  @override
  String get autoSubImportAction => 'Import';
  @override
  String get autoSubImporting => 'Importing…';
  @override
  String get autoSubDeleteTitle => 'Delete subscription';
  @override
  String get autoSubDeleteConfirm =>
      'Deleting this subscription removes the rules it provides. Your per-scene switches are kept. System capture switches and custom overrides do not generate rules.';
  @override
  String get autoSubCorruptDeleteConfirm =>
      'Delete this corrupt subscription file? Nothing will remain.';
  @override
  String get autoSubCorrupt => 'Corrupt file';
  @override
  String get autoSubCorruptHint => 'Delete and re-import';
  @override
  String get autoSubCheckUpdateUpToDate => 'Already up to date';
  @override
  String get autoSubImported => 'Imported';
  @override
  String get autoSubUpdated => 'Updated';
  @override
  String get autoSubUpdateFailed => 'Update failed; current subscription kept';
  @override
  String get autoSubFileUpdateConfirmTitle => 'Confirm update address';
  @override
  String autoSubFileUpdateConfirmBody(String host) =>
      'This subscription was imported from a file. Its update address comes from the rule pack and will contact $host. Continue?';
  @override
  String get autoSubAnchorChangeTitle => 'Confirm new update address';
  @override
  String autoSubAnchorChangeBody(String oldHost, String newHost) =>
      'The new pack changes the update address from $oldHost to $newHost. Continue and switch?';
  @override
  String get autoSubUpdateInvalidUrl =>
      'The pack update address is invalid; re-import the subscription';
  @override
  String autoSubWarnings(String detail) =>
      'Some subscription content did not take effect: $detail';
  @override
  String autoSubAuthor(String author) => 'Author: $author';
  @override
  String autoSubSupport(String uri) => 'Support: $uri';
  @override
  String get autoSubCopyRedacted => 'Copy redacted link';
  @override
  String get autoSubCopied => 'Copied';
  @override
  String get autoSubErrorFileTooLarge => 'File exceeds 1 MB';
  @override
  String get autoSubErrorTooMany => 'Subscription limit of 64 reached';
  @override
  String get autoSubErrorStorageLimit =>
      'Rules and subscriptions exceed the 16 MB limit';
  @override
  String get autoSubErrorNetworkDisabled =>
      "Network master switch is off, so subscriptions can't be updated. Turn it on in Settings → Network controls.";
  @override
  String get autoSubErrorNetwork =>
      'Could not fetch the subscription; check the network or link';
  @override
  String get autoSubErrorTimeout =>
      'Request timed out; check the network and retry';
  @override
  String get autoSubErrorInvalidUtf8 => 'File is not valid UTF-8 text';
  @override
  String get autoSubErrorInvalidJson => 'Not valid strict JSON';
  @override
  String get autoSubErrorJson5 =>
      'Strict JSON only: remove comments, single quotes, trailing commas and unquoted keys';
  @override
  String get autoSubErrorZip =>
      'Archives are not supported; extract it or use a direct subscription JSON link';
  @override
  String get autoSubErrorUnsupportedSchema => 'Unsupported rule pack schema';
  @override
  String get autoSubErrorMinEngine => 'Rule pack requires a newer Rstar engine';
  @override
  String get autoSubErrorMinEngineRequired =>
      'This rule pack requires a newer engine; please update the app and import it again';
  @override
  String get autoSubErrorDuplicateId =>
      'A subscription with this id already exists';
  @override
  String get autoSubErrorVersionNotAdvanced =>
      'New version is not higher than the current one';
  @override
  String get autoSubErrorStorage => 'Save failed; please retry';
  @override
  String get autoSubErrorConflict =>
      'Subscription storage conflict; please retry';
  @override
  String get autoSubErrorUnsupportedFeature =>
      'Rule pack uses an unsupported rule feature';
  @override
  String get autoSubErrorInvalidScene => 'Rule references an undeclared scene';
  @override
  String get autoSubErrorTooManyRules =>
      'Rule pack exceeds the rule count limit';
  @override
  String get autoSubErrorIdMismatch =>
      'Update pack is not the same subscription';
  @override
  String get autoSubErrorInvalidName => 'Name must be 1 to 40 characters';
  @override
  String get autoSubErrorNotFound => 'Subscription not found';
  @override
  String get autoSubErrorOfficialIdConflict =>
      'The official rules identifier conflicts with the current source. Delete the old subscription first';
  @override
  String get autoSubErrorOfficialArchiveNotAllowed =>
      'Only archived official rule versions can be restored';
  @override
  String get autoSubErrorArchiveNotFound =>
      'This archived version was not found and may have been pruned';
  @override
  String get autoSubErrorArchiveCorrupt =>
      'This archived version is damaged and cannot be restored';
  @override
  String get autoSubDuplicateCrossSource =>
      'A subscription with the same identifier already comes from another source and cannot be overwritten across sources. Delete the old subscription, then add this one again.';
  @override
  String get autoSubOfficialConflict =>
      'The official rules identifier is already used by another source. Delete the old subscription, then add the official rules again.';
  @override
  String get autoSubSourcePriorityBackupNote =>
      'Source priority is stored only on this device and not in backups; after restoring or moving to a new device, automatic order is used.';
  @override
  String get autoSubErrorGeneric => 'Operation failed; please retry';
  @override
  String get autoSubImportFileLocal => 'Import from local file';
  @override
  String autoSubRowSummary(int version, int apps, int rules) =>
      'v$version · $apps apps · $rules rules';
  @override
  String autoSubLastUpdate(String time) => 'Last $time';
  @override
  String get autoSubNeverUpdated => 'Never updated';
  @override
  String get autoSubCheckFailedShort => 'Update failed';
  @override
  String get autoSubOfficialTag => 'Official';
  @override
  String get autoSubThirdPartyTag => 'Third-party';
  @override
  String get autoSubDisabledTag => 'Disabled';
  @override
  String get autoSubCheckShort => 'Check';
  @override
  String get autoSubConflictDeleteHint =>
      'Source conflict; open details to delete';
  @override
  String get autoSubImportSheetTitle => 'Import subscription';
  @override
  String get autoSubNetworkOffShort => 'Network off';
  @override
  String get autoSubGoNetworkControl => 'Open network controls';
  @override
  String get autoSubDetailEnable => 'Enable this subscription';
  @override
  String get autoSubDetailEnableSubtitle =>
      'When off, the rules from this subscription are temporarily inactive';
  @override
  String get autoSubDetailAutoUpdateSubtitle =>
      'Allows network access; checks for updates every 24 hours';
  @override
  String autoSubDetailSceneCount(int count) => '$count scenes';
  @override
  String get autoSubDetailAppsSection => 'Applicable apps';
  @override
  String get autoSubDetailSourceSection => 'Source and history';
  @override
  String get autoSubDetailCorruptOnly =>
      'Damaged subscriptions show only the error; delete and import again';
  @override
  String get autoSubDetailNoApps => 'No apps covered yet';
  @override
  String get autoSubDetailHistoryToggle => 'Update history';
  @override
  String get autoSubDetailArchivesToggle => 'Previous versions';
  @override
  String get autoSubDetailCheckNow => 'Check now';
  @override
  String get autoSubDetailCheckOffline =>
      'Network is off; cannot check for updates';

  // ---- Batch 3 pre-registered keys (3-Pre: WP-09 / WP-10 / WP-11a / WP-11b / WP-12a / WP-12b) ----

  // -- WP-09: Database rescue page (A17) & home truncated day hint (UX-03) --
  @override
  String get rescuePageTitle => 'Database rescue';
  @override
  String get rescueSubtitle =>
      'Startup issue detected; book access is paused to protect your data';
  @override
  String get rescueReasonCorruptCandidate =>
      'An incomplete database swap or damaged file was detected; verify a safe copy before restoring';
  @override
  String get rescueReasonRollbackIncomplete =>
      'An incomplete rollback marker (.rollback-incomplete) was detected; do not overwrite data and restore from a safe copy';
  @override
  String get rescueReasonRulesBlocked =>
      'Auto bookkeeping rules are blocked pending rescue; complete rule and data rescue first';
  @override
  String get rescueJournalPendingNotice =>
      'Pending restore journal detected; candidates referenced by it are listed first';
  @override
  String get rescueQuarantinePresentNotice =>
      'An existing quarantine folder was detected and will be preserved during restore';
  @override
  String get rescuePrivacyRedactedHint =>
      'Only redacted metadata and fingerprints are shown; absolute paths are hidden for privacy';
  @override
  String get rescueStepVerify => 'Verify';
  @override
  String get rescueStepPreview => 'Preview';
  @override
  String get rescueStepConfirm => 'Confirm';
  @override
  String get rescueStepCleanup => 'Cleanup';
  @override
  String get rescueCandidatesTitle => 'Available safe copies';
  @override
  String get rescueCandidatesEmpty =>
      'No safe copies found; keep the current state intact and restore from an external backup';
  @override
  String get rescueSourceJournalRollback => 'Restore journal rollback copy';
  @override
  String get rescueSourceJournalWork => 'Restore journal work copy';
  @override
  String get rescueSourceDbRollback => 'Database rollback copy';
  @override
  String get rescueSourceV12Safety => 'v12 upgrade safety copy';
  @override
  String get rescueSourceV13Safety => 'v13 upgrade safety copy';
  @override
  String get rescueSourceRestoreSafety => 'Pre-restore safety copy';
  @override
  String get rescueSourceBackupSafety => 'Backup safety copy';
  @override
  String get rescueSourceUnknown => 'Other safety copy';
  @override
  String rescueCandidateMeta(String size, String modified) =>
      'Size $size · Modified $modified';
  @override
  String get rescueVerifyAction => 'Verify copy';
  @override
  String get rescueVerifying => 'Verifying candidate copy (read-only)…';
  @override
  String get rescueVerifyFailed => 'Candidate verification failed';
  @override
  String get rescuePreviewTitle => 'Verification summary';
  @override
  String get rescuePreviewQuickCheckOk =>
      'Integrity check (quick_check): Passed';
  @override
  String get rescuePreviewQuickCheckFailed =>
      'Integrity check (quick_check): Failed';
  @override
  String rescuePreviewSchema(int version) => 'Current schema: v$version';
  @override
  String rescuePreviewUpgradeRequired(int from, int to) =>
      'Will safely upgrade from v$from to v$to before swapping in';
  @override
  String rescuePreviewCounts(int books, int details) =>
      '$books books · $details entries';
  @override
  String rescuePreviewFingerprint(String prefix) =>
      'SHA-256 fingerprint: $prefix';
  @override
  String get rescueRestoreConfirmTitle => 'Confirm restore';
  @override
  String get rescueRestoreConfirmBody =>
      'The damaged database will be quarantined and replaced with the verified safe copy. Continue?';
  @override
  String get rescueRestoreAction => 'Restore now';
  @override
  String get rescueRestoring =>
      'Quarantining original files and restoring safe copy…';
  @override
  String get rescueRestoreDone =>
      'Safe copy restored; continue to open your book';
  @override
  String get rescueRestoreFailed =>
      'Restore failed; original state was kept where possible';
  @override
  String get rescueContinueToApp => 'Open book';
  @override
  String get rescueCleanupTitle => 'Clean up damaged files';
  @override
  String get rescueCleanupHint =>
      'Restore succeeded. You may clean up the quarantined damaged files, or cancel to keep them for troubleshooting';
  @override
  String get rescueCleanupAction => 'Clean up';
  @override
  String get rescueCleanupKeepAction => 'Keep for now';
  @override
  String get rescueCleanupConfirmTitle => 'Confirm cleanup';
  @override
  String get rescueCleanupConfirmBody =>
      'Quarantined damaged files will be permanently removed and cannot be used for troubleshooting. Continue?';
  @override
  String get rescueCleanupDone => 'Damaged files cleaned up';
  @override
  String get rescueCleanupKept => 'Current files were kept';
  @override
  String get rescueCleanupFailed => 'Cleanup failed; files were kept intact';
  @override
  String get rescueAbandonAction => 'Abandon rescue and clean up';
  @override
  String get rescueAbandonConfirmTitle => 'Confirm abandoning rescue';
  @override
  String get rescueAbandonConfirmBody =>
      'This removes blocking markers and quarantined files; ensure important data is backed up before continuing';
  @override
  String get rescueRulesGuideTitle => 'Rule rescue guidance';
  @override
  String get rescueRulesGuideBody =>
      'Auto bookkeeping rules and subscriptions are in an incomplete rollback state; automatic writes are paused until resolved';
  @override
  String get rescueLoading => 'Scanning for safe copies…';
  @override
  String get rescueLoadFailed => 'Failed to scan rescue information';
  @override
  String get rescueErrCorruptCandidate =>
      'Candidate copy is damaged or failed verification';
  @override
  String get rescueErrRollbackIncomplete =>
      'Rollback is incomplete; writes are paused to protect data';
  @override
  String get rescueErrRulesBlocked =>
      'Rules are blocked pending rescue; finish rescue first';
  @override
  String get rescueErrGenericIo =>
      'Local file read/write failed; check storage space and retry';
  @override
  String homeDayMoreEntries(int count) => '$count more on this day';

  // -- WP-10: Create entry, template, refund, members & calculator --
  @override
  String createCrossBookBadge(String name) => 'Editing entry in "$name"';
  @override
  String get createCrossBookReadonlyHint =>
      'This entry belongs to a read-only audit book and cannot be edited';
  @override
  String get createComboLockedForSingle =>
      'Cannot convert an existing single entry to a split-account entry';
  @override
  String get createSingleLockedForCombo =>
      'Cannot switch an existing split-account entry back to a single account';
  @override
  String get comboRevertToSingle => 'Switch to single account';
  @override
  String get comboPartAmountMustPositive =>
      'Each split account amount must be greater than 0';
  @override
  String templateMappingZeroedHint(String missing) =>
      'Missing or duplicate template items in this book were cleared: $missing';
  @override
  String get templateMappingAmountZeroedHint =>
      'Template amount could not be applied to this book and was reset to 0';
  @override
  String get defaultAccountPerBookHint =>
      'Default account is saved separately for each book';
  @override
  String get defaultAccountLoadFailed =>
      'Failed to load default account setting';
  @override
  String get defaultAccountSaveFailed =>
      'Failed to save default account setting';
  @override
  String get createDiscardTitle => 'Discard unsaved changes?';
  @override
  String get createDiscardBody =>
      'Your changes have not been saved and will be lost if you leave';
  @override
  String get createKeepEditing => 'Keep editing';
  @override
  String get createDiscardAction => 'Discard';
  @override
  String get entrySavedToast => 'Saved';
  @override
  String get transferPreferentialHiddenHint =>
      'Discounts are not supported for transfers and are hidden (fees remain available)';
  @override
  String get transferPreferentialLegacyReadonly =>
      'This legacy transfer has a discount; saving again clears it while keeping historical stats';
  @override
  String get incomeBxHiddenHint =>
      'Only expenses support reimbursement; the flag was cleared on tab switch';
  @override
  String get incomeBxLegacyHint =>
      'This legacy income has a reimbursement flag; leaving it unchanged preserves it, or you can clear it';
  @override
  String get createPendingReimburseBanner =>
      'Pending reimbursement · Balance deducted when confirmed';
  @override
  String get bxRefundPendingBlocked =>
      'Refunded entries cannot be marked as pending reimbursement';
  @override
  String get bxPendingRefundBlocked =>
      'Pending reimbursement entries cannot be refunded';
  @override
  String get loanDueDateClear => 'Clear due date';
  @override
  String get msgSelectSourceAccount => 'Select the source account';
  @override
  String get calcErrDivideByZero => 'Cannot divide by zero';
  @override
  String get calcErrInvalidExpression => 'Invalid expression';
  @override
  String get calcErrOverflow => 'Result is out of range';
  @override
  String get calcClearKey => 'Clear';
  @override
  String get amountInputInvalid => 'Enter a valid amount';
  @override
  String get amountMustBePositive => 'Amount must be greater than 0';
  @override
  String get locateTooltip => 'Get current location';
  @override
  String get locationFailed =>
      'Failed to get location; check location permission';
  @override
  String get photoMissingPlaceholder => 'Photo unavailable';
  @override
  String get editEntryDeleteTooltip => 'Delete this entry';
  @override
  String get memberNameEmpty => 'Enter a member name';
  @override
  String get memberSaveFailed => 'Failed to save member; please retry';
  @override
  String get memberLoadFailed => 'Failed to load members; please retry';
  @override
  String get templateLoadFailed => 'Failed to load templates; please retry';
  @override
  String get refundSaveFailed => 'Failed to save refund; please retry';
  @override
  String get refundDeleteFailed => 'Failed to undo refund; please retry';

  // -- WP-11a: Account ledger, batch details & 6-tab atomic recycle bin --
  @override
  String get accountViewEntries => 'View entries';
  @override
  String get accountAddEntryHere => 'Add entry for account';
  @override
  String get transferIncomingLeg => 'Incoming';
  @override
  String creditRepayNextMonthSoon(String name, int days) =>
      '$name payment due in $days days (next month)';
  @override
  String get sharedLimitClear => 'Clear shared limit group';
  @override
  String get sharedLimitCleared => 'Shared limit group cleared';
  @override
  String get maxLimitNegativeError => 'Limit cannot be negative';
  @override
  String get reconcileBalanceInvalid => 'Enter a valid actual balance';
  @override
  String get detailSortAmountFlatHint =>
      'Sorted by amount (descending) across the current window';
  @override
  String get batchUncheck => 'Uncheck';
  @override
  String batchUncheckConfirm(int count) =>
      'Remove the checked mark from $count selected entries?';
  @override
  String batchUncheckDone(int count) => 'Unchecked $count entries';
  @override
  String get batchChangeDateKeepTimeHint =>
      'Only the date changes; each entry keeps its original time';
  @override
  String batchChangeDateDone(int count) => 'Updated date for $count entries';
  @override
  String batchOperationDone(int count) => 'Updated $count entries';
  @override
  String get batchLinkUpdateFailed =>
      'Failed to update link group; please retry';
  @override
  String get listQueryFailed => 'Failed to load entries; please retry';
  @override
  String get recycleTabCategoriesDesc => 'Includes groups and subcategories';
  @override
  String get recycleTabBudgetsDesc => 'Includes budget groups and items';
  @override
  String get recycleBatchRestore => 'Restore selected';
  @override
  String get recycleBatchPurge => 'Permanently delete selected';
  @override
  String get recycleClearCurrentTab => 'Clear current tab';
  @override
  String get recycleClearAll => 'Empty entire recycle bin';
  @override
  String recycleClearTabConfirmTitle(String tab) => 'Clear "$tab"?';
  @override
  String recycleClearTabConfirmBody(String tab, int count) =>
      'Permanently delete $count items in "$tab" for the current book. This cannot be undone';
  @override
  String get recycleClearAllConfirmTitle => 'Empty entire recycle bin?';
  @override
  String recycleClearAllConfirmBody(int bookItems, int deletedBooks) =>
      'Permanently delete all $bookItems recycled items in the current book and $deletedBooks deleted books globally. This cannot be undone!';
  @override
  String recycleBatchRestored(int affected, int extra) =>
      'Restored $affected items (including $extra linked split parts)';
  @override
  String recycleBatchRestoredSimple(int affected) => 'Restored $affected items';
  @override
  String recycleBatchPurged(int affected) =>
      'Permanently deleted $affected items';
  @override
  String recycleBatchFailedAllRolledBack(String reason) =>
      'Batch operation failed; everything was rolled back with no changes: $reason';
  @override
  String get recycleComboRestoreHint =>
      'This entry belongs to a split-account group; the entire group will be restored';
  @override
  String get recycleRefundParentDeletedHint =>
      'The original expense is still in the recycle bin; restore it before restoring this refund';
  @override
  String get recycleActionPurgeConfirmTitle => 'Permanently delete?';

  // -- WP-11b: Search net totals, filter chips & reimbursement --
  @override
  String get searchCountedExpense => 'Counted expense';
  @override
  String get searchCountedIncome => 'Counted income';
  @override
  String filterBookChipPrefix(String name) => 'Book: $name';
  @override
  String removeFilterChipTooltip(String label) => 'Remove filter: $label';
  @override
  String get dateRangeInvalid => 'Start date cannot be after end date';
  @override
  String get clearCategoryFilter => 'Clear category filter';
  @override
  String get clearAccountFilter => 'Clear account filter';
  @override
  String searchBatchDeleteConfirm(int count) =>
      'Delete $count selected search results? You can restore them from the recycle bin';
  @override
  String searchBatchDeleteDone(int count) => 'Deleted $count entries';
  @override
  String get savedFilterBookMismatch =>
      'This saved filter belongs to another book; switch books or delete it';
  @override
  String get savedFilterLoadFailed =>
      'Failed to load saved filters; please retry';
  @override
  String get filterBooksLoadFailed => 'Failed to load books; please retry';
  @override
  String get bxDoneNetHint => 'Reimbursed net (after refunds)';
  @override
  String get bxPendingNetHint => 'Pending net (after refunds)';
  @override
  String get bxUpdateFailed =>
      'Failed to update reimbursement status; please retry';
  @override
  String get bxLoadFailed =>
      'Failed to load reimbursement entries; please retry';

  // -- WP-12a: Calendar holiday badges, privacy (A16), cycles & reminders --
  @override
  String get calendarDayRestSuffix => ' Rest';
  @override
  String get calendarDayWorkSuffix => ' Work';
  @override
  String get calendarAddEntry => 'Add entry for this day';
  @override
  String get calendarLoadFailed =>
      'Failed to load calendar entries; please retry';
  @override
  String get holidayOnlineTitle => 'Online holiday data';
  @override
  String get holidayOnlineSubtitle =>
      'Uses local cache only with no network requests when off';
  @override
  String get holidayOnlineOffHint =>
      'Offline mode: uses cached holiday data only, with no network access';
  @override
  String get holidayOnlineConsentTitle => 'Enable online holiday data?';
  @override
  String get holidayOnlineConsentBody =>
      'When enabled, Rstar fetches public yearly holiday schedules from timor.tech (sending only the year, no book or personal data) for workday cycles and calendar badges. You can turn this off anytime.';
  @override
  String get holidayOnlineConsentAgree => 'Agree & enable';
  @override
  String cycleHolidaySkippedBanner(String years) =>
      'Legal-workday cycles are paused because holiday cache for $years is missing; tap to enable or review';
  @override
  String get cycleHolidaySkippedAction => 'Enable or review';
  @override
  String cycleHolidayBackfillDone(int count) =>
      'Holiday cache restored; backfilled $count due cycle entries';
  @override
  String get cycleAlignAction => 'Align schedule';
  @override
  String get cycleAlignKeepHistoryHint =>
      'Only recalculates the next run date; keeps run count and all historical entries';
  @override
  String cycleAlignDone(int count) => 'Aligned $count cycle schedules';
  @override
  String get cycleRunNowConfirmTitle => 'Run cycle now?';
  @override
  String cycleRunNowConfirmBody(String name) =>
      'Creates one entry for "$name" immediately and advances its next run date. Continue?';
  @override
  String get cycleRunNowConfirmAction => 'Run now';
  @override
  String get cycleNameRequired => 'Enter a cycle name';
  @override
  String get cycleAmountMustPositive => 'Cycle amount must be greater than 0';
  @override
  String get cycleCustomDaysInvalid =>
      'Interval must be an integer between 1 and 3650';
  @override
  String get cycleEndDateBeforeStart => 'End date cannot be before start date';
  @override
  String get cycleInstallmentPeriodsInvalid =>
      'Installment count must be a positive integer';
  @override
  String get reminderNotifPermTitle => 'Notification permission';
  @override
  String get reminderNotifPermRationale =>
      'Allow notifications to receive daily bookkeeping, repayment, and custom reminders on time';
  @override
  String get reminderNotifPermDenied =>
      'Notification permission denied; reminders cannot appear. Enable it in system settings';
  @override
  String get reminderGoSettings => 'Open settings';
  @override
  String get reminderCustomDeleteTitle => 'Delete custom reminder?';
  @override
  String reminderCustomDeleteBody(String name) =>
      'Delete reminder "$name"? It will no longer trigger';
  @override
  String get reminderLoadFailed =>
      'Failed to load reminder status; please retry';
  @override
  String get reminderSaveFailed => 'Failed to save reminder; please retry';

  // -- WP-12b: Budgets, categories, home migration (B07), export/backup (A14) & auto drafts (A07/B10) --
  @override
  String get budgetPrevMonth => 'Previous month';
  @override
  String get budgetNextMonth => 'Next month';
  @override
  String get budgetGroupEdit => 'Edit budget group';
  @override
  String get budgetGroupDelete => 'Delete budget group';
  @override
  String budgetGroupDeleteConfirm(String name) =>
      'Delete budget group "$name"? Items inside will become ungrouped';
  @override
  String get budgetGroupNameRequired => 'Enter a budget group name';
  @override
  String get budgetAmountMustPositive => 'Budget amount must be greater than 0';
  @override
  String get budgetCustomDaysInvalid =>
      'Budget period days must be a positive integer';
  @override
  String get budgetLoadFailed => 'Failed to load budget details; please retry';
  @override
  String get bookNameRequired => 'Enter a book name';
  @override
  String get bookMonthStartInvalid =>
      'Billing month start day must be between 1 and 28';
  @override
  String get categoryGroupRename => 'Rename group';
  @override
  String get categoryGroupNameRequired => 'Enter a group name';
  @override
  String get categoryLoadFailed => 'Failed to load categories; please retry';
  @override
  String get homeQuickMigratedHint =>
      'Home shortcuts have been updated. Settings is in the top-left drawer, and you can add it back in Home settings';
  @override
  String homeQuickMaxHint(int max) => 'Up to $max shortcuts can be shown';
  @override
  String homeQuickLimitReached(int max) =>
      'Limit of $max reached; remove a shortcut first';
  @override
  String exportRangeMonthSubtitle(String start, String end) =>
      'Current billing month: $start to $end';
  @override
  String get backupRestoreCancelled => 'Restore cancelled';
  @override
  String get backupSaveFailed => 'Failed to save backup; please retry';
  @override
  String get storageSpaceInsufficient =>
      'Not enough storage space to finish the backup or restore. Free up space and try again.';
  @override
  String get autoTargetBookDeletedBanner =>
      'The default target book has been deleted; select a new book to resume auto bookkeeping writes';
  @override
  String get autoTargetBookReselect => 'Select another book';
  @override
  String get autoDraftDiscardTitle => 'Discard this draft?';
  @override
  String get autoDraftDiscardBody =>
      'This auto bookkeeping draft will be deleted and cannot be recovered';
  @override
  String get autoDraftDiscardAction => 'Discard';
  @override
  String get autoDraftEditAndConfirm => 'Edit & confirm';
  // ---- WP-15 B03：应用语言选择与英文审校补充 ----
  @override
  String get settingsLanguageTitle => 'Language';
  @override
  String get languageOptionSystem => 'Follow system';
  @override
  String get languageOptionChinese => 'Chinese (Simplified)';
  @override
  String get languageOptionEnglish => 'English';
  @override
  String get settingsLanguageHint =>
      'On Android 13 and later, system notifications and accessibility labels follow this choice; on earlier versions native notifications follow the system language, while the app UI and floating panel follow this choice.';
  @override
  String chartAxisAmount(int yuan) =>
      yuan.abs() >= 10000 ? '${(yuan / 1000).toStringAsFixed(1)}k' : '$yuan';
  @override
  String budgetPeriodCustomDays(String base, int days) =>
      '$base · $days ${days == 1 ? 'day' : 'days'}';
  @override
  String preConfirmAmountWithTotal(String amount, String total) =>
      '$amount ($total)';
  // ---- Record panel (89-3) ----
  @override
  String get recordPanelAutoTitle => 'Auto bookkeeping';
  @override
  String get recordPanelQuickTitle => 'Quick entry';
  @override
  String get recordPanelClose => 'Close panel';
  @override
  String get recordPanelAmountLabel => 'Amount';
  @override
  String get recordPanelAutoChooseCategory =>
      'Pick a category on first recognition';
  @override
  String get recordPanelQuickChooseCategory => 'Pick a category (optional)';
  @override
  String get recordPanelPhotos => 'Photos';
  @override
  String get recordPanelPhotoAdd => 'Add photo';
  @override
  String get recordPanelPhotoDelete => 'Delete photo';
  @override
  String get recordPanelPhotoLimit => 'Up to 9 photos';
  @override
  String get recordPanelPhotoUnavailable => 'Can\'t open camera or gallery';
  @override
  String get recordPanelPhotoEmpty => 'Photo is empty or unreadable';
  @override
  String get recordPanelPhotoTooLarge => 'Photo is too large';
  @override
  String get recordPanelPhotoFailed => 'Couldn\'t process photo; try again';
  @override
  String get recordPanelPhotoBusy => 'Processing photos…';
  @override
  String get recordPanelSaveDraftConfirm =>
      'Notes and photos won\'t be saved with the draft. Save draft anyway?';
  @override
  String get recordPanelSaving => 'Saving…';
  @override
  String get recordPanelActionFailed => 'Action not completed; try again';
  @override
  String get recordPanelResultUnknown =>
      'Result unknown; check entries before retrying';
  @override
  String get recordPanelInvalidPayload => 'Panel data is invalid; cannot open';
  @override
  String get recordPanelVersionMismatch =>
      'Panel version is incompatible; update the app';
  @override
  String get recordPanelOpenFailedTitle => 'Can\'t open panel';
  @override
  String get recordPanelAutoResultOk => 'Saved';
  @override
  String get recordPanelAutoResultFailed => 'Save failed; try again';
  @override
  String get recordPanelAutoResultBookCurrencyMismatch =>
      'Draft book or currency changed; not saved. Draft kept.';
  @override
  String get recordPanelAutoResultCurrencyUnavailable =>
      'Draft currency info unavailable; not saved. Draft kept.';
  @override
  String get recordPanelQuickResultOk => 'Saved';
  @override
  String get recordPanelQuickResultAmount => 'Enter a valid amount';
  @override
  String get recordPanelQuickResultBook =>
      'The current book changed; reopen quick entry';
  @override
  String get recordPanelQuickResultRefs =>
      'Account or category does not belong to the current book';
  @override
  String get recordPanelQuickResultCategory =>
      'Category does not match the entry type';
  @override
  String get recordPanelQuickResultTransfer =>
      'Pick two different accounts for the transfer';
  @override
  String get recordPanelQuickResultStorage => 'Save failed; try again';
  @override
  String get recordPanelQuickResultParam => 'Invalid entry parameters';

  @override
  String get backupErrorTooManyPhotos => 'Too many photos in this backup';
  @override
  String get backupErrorTooManyEntries =>
      'Too many entries in this backup package';
  @override
  String get backupErrorPhotoTooLarge =>
      'A photo exceeds the backup size limit';
  @override
  String get backupErrorDbTooLarge =>
      'The book snapshot exceeds the backup size limit';
  @override
  String get backupErrorManifestTooLarge =>
      'The backup manifest exceeds the size limit';
  @override
  String get backupErrorCompressionRatio =>
      'Suspicious compression ratio in backup package; rejected';
  @override
  String get backupErrorPackageOverflow =>
      'Expanded backup package exceeds the size limit';
  @override
  String get backupErrorInvalidZip =>
      'The backup file is not a valid ZIP package';
  @override
  String get backupErrorUnsupportedEncryption =>
      'This backup uses an unsupported encryption method';
  @override
  String get backupErrorWrongPassword =>
      'Wrong backup password; cannot open this backup';
  @override
  String get backupErrorInvalidPackageLayout =>
      'Invalid path layout inside the backup package';
  @override
  String get backupErrorDuplicateEntry =>
      'Duplicate entries inside the backup package';
  @override
  String get backupErrorUnsafePath =>
      'The backup package contains an unsafe path';
  @override
  String get backupErrorPackageVersionUnsupported =>
      'Unsupported backup version; please update the app';
  @override
  String get backupErrorInvalidManifest =>
      'The backup manifest is incomplete or invalid; restore stopped';
  @override
  String get backupErrorChecksumMismatch =>
      'Backup file or photo checksum mismatch; the content may be corrupted';
  @override
  String get backupErrorEncryptionModeMismatch =>
      'Inconsistent encryption mode inside the backup package';
  @override
  String get backupErrorSettingsTooLarge =>
      'Settings in this backup exceed the size limit';
  @override
  String get backupErrorPhotoMissing =>
      'The backup is missing referenced photos';
  @override
  String get backupErrorLedgerSummaryOverflow =>
      'Book amount total exceeds the supported range';
  @override
  String get backupErrorInvalidSettings =>
      'Settings in this backup are invalid';
  @override
  String get backupErrorSettingsInvalidCategory =>
      'The backup settings section contains book or local-only keys; rejected';
  @override
  String get backupErrorInvalidDomainSelection =>
      'Invalid restore domain selection; nothing was changed';
  @override
  String get backupErrorInvalidPhotosMode =>
      'This backup photo mode does not support this operation';
  @override
  String get backupErrorInvalidPhotoManifest =>
      'Shared photo manifest is missing or invalid';
  @override
  String get backupErrorRestoreTicketInvalid =>
      'Restore ticket is missing or no longer valid; run the preview again';
  @override
  String get backupErrorRestoreTicketExpired =>
      'Restore ticket expired; run the preview again';
  @override
  String get backupErrorRestoreJournalUnsupported =>
      'Unsupported restore journal version; run startup recovery or update the app';
  @override
  String get backupErrorRulesReloadFailed =>
      'Failed to reload rules or subscriptions; retry or restart the app';
  @override
  String get backupErrorSettingsRestoreNoTarget =>
      'Target database is missing, so settings cannot be written back; the ticket is kept until the target is repaired or startup recovery finishes';
  @override
  String get cloudPlainUploadRiskTitle => 'No backup password set';
  @override
  String get cloudPlainUploadRiskBody =>
      'You have not set a backup password. If you continue, an unencrypted plaintext .rstar backup will be stored in the cloud (cloud credentials and privacy switches are still stripped, but the storage provider can read your book contents).';
  @override
  String get cloudPlainUploadRiskConfirm =>
      'I understand the risk, upload plaintext';
  @override
  String get cloudPlainUploadNeedsPassword =>
      'No backup password is set: automatic upload was skipped. Set a backup password or manually confirm a plaintext upload';
  @override
  String get cloudPlainUploadAckRequired =>
      'Plaintext upload risk not acknowledged; upload cancelled';
  @override
  String get cloudPlainUploadGoPasswordHint =>
      'Set a password first (recommended): local and cloud backups then use AES-256 end-to-end encryption.';
  @override
  String get cloudPlainUploadRiskConfirmHint =>
      'Upload plaintext: remembers this acknowledgement on this device (not synced) so you are not asked again; legacy plaintext .db is never produced.';
  @override
  String get webdavErrorInvalidEndpoint =>
      'Invalid WebDAV address. Enter an HTTPS URL.';
  @override
  String get webdavErrorInsecureEndpoint =>
      'WebDAV supports HTTPS only. Use an HTTPS URL.';
  @override
  String get webdavErrorInvalidCredentials =>
      'Invalid WebDAV username or app password.';
  @override
  String get webdavErrorAuthFailed =>
      'WebDAV sign-in failed. Check the username and app password.';
  @override
  String get webdavErrorForbidden =>
      'The WebDAV server denied access to this folder.';
  @override
  String get webdavErrorNotFound =>
      'The WebDAV file is missing or was deleted.';
  @override
  String get webdavErrorCertUntrusted =>
      'The WebDAV server certificate fingerprint is not trusted. Confirm the new fingerprint before connecting.';
  @override
  String get webdavErrorCertRotated =>
      'The WebDAV server certificate has changed and no longer matches the saved fingerprint. Confirm the new fingerprint before connecting.';
  @override
  String get webdavErrorCertExpired =>
      'The WebDAV server certificate has expired; the connection was blocked.';
  @override
  String get webdavErrorCertNotYetValid =>
      'The WebDAV server certificate is not valid yet; the connection was blocked.';
  @override
  String get webdavErrorCertInvalid =>
      'The WebDAV certificate fingerprint is invalid; a secure connection cannot be made.';
  @override
  String get webdavErrorCrossOriginRedirect =>
      'Blocked a cross-origin WebDAV redirect.';
  @override
  String get webdavErrorInsecureRedirect =>
      'Blocked a WebDAV redirect from HTTPS to HTTP.';
  @override
  String get webdavErrorTooManyRedirects =>
      'Too many WebDAV redirects; stopped.';
  @override
  String get webdavErrorConnectTimeout =>
      'Timed out connecting to the WebDAV server. Check your connection and try again.';
  @override
  String get webdavErrorIdleTimeout =>
      'The WebDAV transfer stalled with no data and timed out.';
  @override
  String get webdavErrorNetwork =>
      'WebDAV network error. Check your connection and try again.';
  @override
  String get webdavErrorTlsFailed =>
      'Secure WebDAV connection failed. Check the certificate or network.';
  @override
  String get webdavErrorPropfindTooLarge =>
      'The WebDAV folder listing is too large and was rejected.';
  @override
  String get webdavErrorInvalidXml =>
      'The WebDAV server returned a folder response that could not be parsed.';
  @override
  String get webdavErrorConflict =>
      'The target WebDAV file already exists and was not overwritten.';
  @override
  String get webdavErrorThrottled =>
      'The WebDAV server is busy. Try again later.';
  @override
  String get webdavErrorRange => 'The WebDAV resume range is invalid.';
  @override
  String get webdavErrorVerifyFailed =>
      'WebDAV write or download verification failed.';
  @override
  String get webdavErrorHttp => 'WebDAV request failed.';
  @override
  String get webdavErrorUnsupported =>
      'This WebDAV server does not support the required operation.';
  @override
  String get webdavErrorCredentialUnavailable =>
      'WebDAV credentials are temporarily unavailable. Try again later.';
  @override
  String get webdavErrorCredentialInvalid =>
      'WebDAV credentials could not be read. Configure them again.';
  @override
  String get webdavErrorCredentialSaveFailed =>
      'Failed to save the WebDAV credentials or fingerprint.';
  @override
  String get webdavErrorProtocol =>
      'The WebDAV response does not match the protocol.';
  @override
  String get webdavCertificateConfirmUpdate => 'Confirm fingerprint update';
  @override
  String get webdavPresetNutstore => 'Nutstore';
  @override
  String get webdavPresetCustom => 'Custom WebDAV';
  @override
  String get rstarSelectDomainsTitle => 'Choose what to restore';
  @override
  String get rstarV5SelectionHint =>
      'Settings only overwrite keys present in the backup; other local settings are kept. Restoring only settings/rules does not touch the book, photo generation, or migration confirmation. Choosing photos requires choosing the book as well.';
  @override
  String get rstarDomainLedger => 'Book (book data and database)';
  @override
  String get rstarDomainSettings => 'Settings';
  @override
  String get rstarDomainRules => 'Rules & subscriptions';
  @override
  String get rstarDomainPhotos => 'Photos';
  @override
  String get rstarPhotoMissingTitle => 'Referenced photos missing';
  @override
  String rstarPhotoMissingBody(int count, String keys) =>
      '$count referenced photos are missing: $keys. Retry with photos included, or confirm to continue with missing photos (no cloud tombstones are created).';
  @override
  String get rstarPhotoMissingAllow => 'Allow missing and continue';
  @override
  String get rstarPhotoMissingSelectPhotos => 'Include photos and retry';
  @override
  String rstarPhotoMissingSummary(int count, String keys) =>
      'Missing $count referenced photos: $keys';

  @override
  String get backupSyncTitle => 'Backup & sync';
  @override
  String get settingsBackupSubtitle =>
      'Unified local, Aliyun Drive and WebDAV backup, restore and sync';
  @override
  String get backupHelpTitle => 'Compatibility & restore help';
  @override
  String get backupOverviewOk => 'Backup protection healthy';
  @override
  String get backupOverviewOff => 'Auto backup is off';
  @override
  String get backupOverviewNever => 'No backup yet';
  @override
  String backupLastSummary(String detail, String time) =>
      'Last: $time · $detail';
  @override
  String get backupContentSummary =>
      'Backup contents (fixed full domains): books & entries · app settings · auto bookkeeping rules · local originals & avatars (cloud syncs entry photos incrementally); credentials and network switches are never included.';
  @override
  String get backupTargetsTitle => 'Backup targets';
  @override
  String get backupTargetLocal => 'Local folder';
  @override
  String backupTargetLocalSub(int count) => count == 1
      ? '1 copy · available offline · entries & original avatars'
      : '$count copies · available offline · entries & original avatars';
  @override
  String get backupTargetAlipan => 'Aliyun Drive';
  @override
  String get backupTargetWebdav => 'WebDAV (Nutstore / NAS)';
  @override
  String backupCloudEntryConnected(String time) =>
      'Connected · uploaded to v5 at $time';
  @override
  String get backupCloudEntryReauth => 'Sign in again required';
  @override
  String get backupWebdavNotConfigured => 'Not configured';
  @override
  String backupPhotoBrief(int synced, int pending, String mode) =>
      '$synced entry photos synced · $pending pending · $mode';
  @override
  String get backupPolicyTitle => 'Policy & encryption';
  @override
  String backupPolicySummary(
    String interval,
    String retention,
    String password,
  ) => '$interval · $retention · $password';
  @override
  String backupRetentionCountShort(int count) =>
      count == 1 ? 'Keep 1 copy' : 'Keep $count copies';
  @override
  String backupRetentionDaysShort(int days) => 'Keep $days days';
  @override
  String get backupPasswordSetShort => 'Password set';
  @override
  String get backupPasswordNotSetShort => 'No password';
  @override
  String get backupRecentTitle => 'Recent backups';
  @override
  String get backupHistoryAll => 'All history';
  @override
  String get backupFilterAll => 'All';
  @override
  String get backupFilterLocal => 'Local';
  @override
  String get backupFilterAlipan => 'Aliyun Drive';
  @override
  String get backupFilterWebdav => 'WebDAV';
  @override
  String get backupTagLocal => 'Local';
  @override
  String get backupTagAlipan => 'Aliyun Drive';
  @override
  String get backupTagWebdav => 'WebDAV';
  @override
  String get backupTagLocked => 'Locked';
  @override
  String get backupTagLegacyDb => 'Legacy .db';
  @override
  String get backupLock => 'Lock (never auto-delete)';
  @override
  String get backupUnlock => 'Unlock';
  @override
  String get backupDeleteAction => 'Delete (cannot be undone)';
  @override
  String get backupLockedToast =>
      'Locked. Automatic cleanup will never delete it';
  @override
  String get backupUnlockedToast => 'Unlocked';
  @override
  String get backupCloudEmptiedHint =>
      'Cloud backups were emptied while this device still points at an old snapshot. Upload this device again or restore another backup.';
  @override
  String get backupManage => 'Manage';

  @override
  String get backupAutoPageTitle => 'Auto backup & retention';
  @override
  String get backupAutoEnableTitle => 'Auto backup in app';
  @override
  String get backupAutoEnableHint =>
      'Checks local and cloud targets together on startup/resume using the interval';
  @override
  String get backupIntervalTitle => 'Check interval (5 minute debounce)';
  @override
  String backupIntervalHourLabel(int hours) =>
      hours == 1 ? '1 hour' : '$hours hours';
  @override
  String backupIntervalDayLabel(int days) => days == 1 ? '1 day' : '$days days';
  @override
  String get backupQuickSyncTitle =>
      'Quick sync (multi-device, off by default)';
  @override
  String get backupQuickSyncHint =>
      'Compares the latest cloud snapshot ID with the local write sequence (no clocks). A newer cloud copy asks before overwriting anything.';
  @override
  String get backupWifiOnlyTitle => 'Cloud backup on Wi-Fi only';
  @override
  String get backupWifiOnlyHint =>
      'Automatic cloud backup and photo sync wait for unmetered Wi-Fi; manual actions can use mobile data after confirmation.';
  @override
  String get backupWifiOnlyShort => 'Wi-Fi only';
  @override
  String get backupAnyNetworkShort => 'Mobile data allowed';
  @override
  String get backupDeviceNameTitle => 'Device name';
  @override
  String get backupDeviceNameHint =>
      'A short install ID is appended to avoid same-model collisions; local only, never in settings backup';
  @override
  String get backupDeviceNameEditTitle => 'Edit device name';
  @override
  String get backupDeviceNameEditHint =>
      'Leave blank to use the system device name';
  @override
  String get backupDeviceNameSaved => 'Device name saved';
  @override
  String get backupRetentionSectionTitle =>
      'Automatic retention (per target, auto pool only)';
  @override
  String get backupRetentionModeCount => 'Keep by count';
  @override
  String get backupRetentionModeDays => 'Keep by days';
  @override
  String backupRetentionCountChip(int count) =>
      count == 1 ? '1 copy' : '$count copies';
  @override
  String backupRetentionDayChip(int days) => '$days days';
  @override
  String backupRetentionHintCount(int count) =>
      'Keep the newest $count automatic backups (legacy counts are kept while this option is unchanged); manual, locked, and pre-existing files are never auto-deleted. Cloud deletion cannot be undone by this app.';
  @override
  String backupRetentionHintDays(int days) =>
      'Keep automatic backups within $days days; manual, locked, and pre-existing files are never auto-deleted. Cloud deletion cannot be undone by this app.';
  @override
  String get backupRetentionFloorHint =>
      'Days mode always keeps at least 3 auto backups';
  @override
  String get backupPasswordManageTitle => 'Backup password (Android Keystore)';
  @override
  String get backupPasswordManageAction => 'Manage';

  @override
  String get cloudTargetsTitle => 'Cloud targets & WebDAV';
  @override
  String get cloudAlipanSectionTitle => 'Aliyun Drive';
  @override
  String get cloudWebdavSectionTitle => 'WebDAV (Nutstore / NAS)';
  @override
  String get cloudPhotoSectionTitle => 'Photo sync';
  @override
  String get webdavServerUrlLabel =>
      'Server URL (HTTPS required, plain HTTP blocked)';
  @override
  String get webdavServerUrlHint => 'e.g. https://dav.jianguoyun.com/dav/';
  @override
  String get webdavRootFolderLabel => 'Backup root folder';
  @override
  String get webdavUsernameLabel => 'Username (Basic Auth)';
  @override
  String get webdavAppPasswordLabel => 'App password (separate Keystore slot)';
  @override
  String get webdavNutstoreTip =>
      'For Nutstore, create an app password in Security Options → Third-party apps on the website; do not use your login password.';
  @override
  String get webdavCertTile => 'LAN self-signed certificate fingerprint';
  @override
  String get webdavCertNone => 'No self-signed certificate trusted yet';
  @override
  String webdavCertTrusted(String hostPort) => 'Trusted $hostPort';
  @override
  String get webdavTestConnection => 'Test connection';
  @override
  String get webdavSaveEnable => 'Save & enable';
  @override
  String get webdavSaved => 'WebDAV saved and enabled';
  @override
  String get webdavTestOk =>
      'Connection test passed: auth valid, folder read/write';
  @override
  String get webdavCertFirstTitle => 'Verify self-signed server certificate';
  @override
  String webdavCertFirstBody(
    String hostPort,
    String validity,
    String fingerprint,
  ) =>
      'Server $hostPort uses a self-signed certificate valid $validity.\nSHA-256 fingerprint:\n$fingerprint\nTrust it only if this is the server you expect.';
  @override
  String get webdavCertRotateTitle => 'Server certificate changed';
  @override
  String webdavCertRotateBody(String hostPort) =>
      'The certificate fingerprint for $hostPort no longer matches the saved value. If you did not change the server or certificate, this may be a man-in-the-middle attack.';
  @override
  String get webdavCertOldFp => 'Old fingerprint';
  @override
  String get webdavCertNewFp => 'New fingerprint';
  @override
  String get webdavCertTrustAction => 'Trust & connect';
  @override
  String get webdavCertCancelRecommended => 'Cancel (recommended)';
  @override
  String get cloudConnectedTitle => 'Aliyun Drive connected';
  @override
  String get cloudKeystoreProtected => 'Keystore protected';
  @override
  String cloudV5Dir(String root) => 'Folder: /$root/v5';
  @override
  String get cloudReauthCardTitle =>
      'Sign-in expired, reauthorization required';
  @override
  String get cloudReauthCardBody =>
      'Automatic cloud backup and photo sync are paused; local auto backup still runs. Signing in again resumes them.';
  @override
  String get cloudReauthReconnect => 'Reconnect Aliyun Drive';
  @override
  String get cloudPhotoCardTitle => 'Incremental entry-photo sync';
  @override
  String get cloudPhotoCardHint =>
      'Cloud .rstar omits full-size photos to save data; only entry originals sync (member avatars stay in local .rstar backups).';
  @override
  String cloudPhotoBriefSynced(int synced, int pending) =>
      '$synced synced · $pending pending upload';
  @override
  String get cloudUploadNow => 'Upload to Aliyun Drive now';

  @override
  String get quickSyncDialogTitle => 'A newer cloud backup was found';
  @override
  String quickSyncDialogBody(String target, String device, String time) =>
      'The cloud snapshot ($target · $device · $time) differs from this device\'s last sync. To avoid overwriting silently, choose what to do:';
  @override
  String get quickSyncBulletRestore =>
      'Restore cloud (recommended): replace this device with the cloud snapshot and keep a safety copy first.';
  @override
  String get quickSyncBulletKeep =>
      'Keep this device: create a new snapshot and upload it over the latest cloud version.';
  @override
  String get quickSyncRestoreAction => 'Restore cloud (keep safety copy)';
  @override
  String get quickSyncKeepLocalAction => 'Keep this device and overwrite';
  @override
  String get quickSyncLaterAction => 'Ask later';
  @override
  String get quickSyncRestoring => 'Restoring the cloud backup…';
  @override
  String get quickSyncRestoreFailed => 'Cloud restore failed';
  @override
  String get quickSyncTargetAlipan => 'Aliyun Drive';
  @override
  String get quickSyncTargetWebdav => 'WebDAV';
  @override
  String backupWifiConfirmBodyTarget(String target) =>
      '"Wi-Fi only cloud backup" is on and no unmetered Wi-Fi is connected. Continuing this manual upload to $target uses mobile data.';
  @override
  String get backupWifiConfirmOnceHint =>
      'This permission applies only to this one action and does not turn off "Wi-Fi only"; automatic cloud backup still waits for Wi-Fi.';
  @override
  String get cloudPlainUploadGoPassword => 'Set a password first (AES-256)';
  @override
  String get backupPackageDetectedTitle => 'Standard book package detected';
  @override
  String get backupPackageDetectedBody =>
      'This is a single-book readable export, not a full-device backup. You can jump to Import & Export to append-import it.';
  @override
  String get backupGoImportExport => 'Go to Import & Export';
  @override
  String get ledgerBackupDetectedTitle => 'Rstar backup package detected';
  @override
  String get ledgerBackupDetectedBody =>
      'This is a full-device backup (.rstar or legacy .db), not a standard book package. You can jump to Backup & sync to restore it.';
  @override
  String get ledgerGoBackup => 'Go to Backup & sync';
  @override
  String get rstarPhotoExternalPairHint =>
      'Cloud .rstar omits full-size photos and pairs with the cloud incremental photo manifest. Restoring the book only leaves the photo generation untouched; member avatars come only from local backups.';
  @override
  String rstarRestoreSelectedCount(int count) =>
      count == 1 ? 'Restore 1 item' : 'Restore $count items';
  @override
  String rstarDomainLedgerSub(int count) =>
      count == 1 ? 'Whole book with 1 entry' : 'Whole book with $count entries';
  @override
  String get rstarDomainSettingsSub =>
      'Overwrites whitelisted settings keys only; no dangling references';
  @override
  String rstarDomainRulesSub(int subscriptions) =>
      'Auto bookkeeping overrides and $subscriptions managed subscriptions';
  @override
  String get rstarDomainPhotosSub =>
      'Requires the book; local includes avatars, cloud pairs entry photos';
}
