// 展示层纯函数（时间/标签格式化；WP-12）。
//
// 时间口径：bridge 交付 int 毫秒 UTC（ADR-8），此处用本地时区 DateTime 仅做
// 渲染换算，不影响存储；聚合/日分组在 Rust 侧完成（Dart 只渲染）。
library;

import 'l10n.dart';
import 'rust/api.dart' show BridgeError, DetailDto;

// 分 → 元文案随本文件一并导出（页面只需 import format.dart）
export 'amount.dart' show formatCents;

/// 异常 → 人读文本（bridge 错误取 message，避免 `Instance of 'BridgeError'`）。
String errorText(Object e) => e is BridgeError ? e.message : '$e';

/// 诊断日志摘要：原始错误压成单行并截断，避免长数据进入 `rstar_diag.log`。
String diagErrorSummary(Object e, {int maxChars = 500}) {
  final raw = errorText(e);
  final flat = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars)}...';
}

/// 异常 → 用户可读提示（保存 / 操作失败时展示）。
///
/// 只按可识别的类别给出本地化文案，绝不拼接异常本身的字符串：对
/// [BridgeError] 而言 `'$e'` / `e.toString()` 只能得到 `Instance of 'BridgeError'`；
/// 它的 `message` 是存储层错误链（多为中文技术描述），同样不适合直接展示。
/// 需要排查原始异常时，调用点用 `debugPrint` 记录，不要拼进提示。
///
/// [fallback] 用于调用点已有更具体语境（如「保存失败」「加载失败」）时替代通用文案。
String userError(Object e, RstarStrings s, {String? fallback}) {
  final raw = (e is BridgeError ? e.message : '$e').toLowerCase();
  // 删除守卫的退款拒绝：Rust 侧保留领域诊断，这里映射成具体可操作文案。
  if (raw.contains('退款记录请在退款管理中撤销')) return s.deleteRefundChildBlocked;
  if (raw.contains('这笔支出有退款')) return s.deleteRefundedParentBlocked;
  if (_containsAny(raw, _networkHints)) return s.errNetwork;
  if (_containsAny(raw, _permissionHints)) return s.errPermission;
  if (_containsAny(raw, _storageHints)) return s.errStorage;
  return fallback ?? s.errGeneric;
}

/// 跨账本转移异常 → 本地化文案（ADR-0075 §2/§7）。
///
/// bridge 公开边界保证转移错误消息带稳定机器前缀 `TRANSFER_ERR:<code>: `；
/// 用 `indexOf` 而非 `startsWith`，兼容旧层或包装层留下的「非法数据: 」等脏前缀。
/// 只按稳定错误码映射本地化文案：未知码与 `internal` 一律回退
/// [RstarStrings.transferFailed]，绝不把原始诊断串展示给用户；调用点用 `debugPrint`
/// 记录原始异常；原始诊断串只用于调试日志。
String transferErrorText(Object e, RstarStrings s) {
  final message = e is BridgeError ? e.message : '$e';
  const marker = 'TRANSFER_ERR:';
  final start = message.indexOf(marker);
  if (start < 0) return s.transferFailed;
  final rest = message.substring(start + marker.length);
  final colon = rest.indexOf(':');
  final code = (colon < 0 ? rest : rest.substring(0, colon)).trim();
  return switch (code) {
    'no_selection' => s.transferNoSelection,
    'target_required' => s.transferTargetRequired,
    'target_missing' => s.transferTargetMissing,
    'same_book' => s.transferSameBook,
    'currency_mismatch' => s.transferCurrencyMismatch,
    'non_rmb' => s.transferNonRmb,
    'source_missing' => s.transferSourceMissing,
    'source_asset_missing' => s.transferSourceAssetMissing,
    'source_invalid' => s.transferSourceInvalid,
    'mixed_books' => s.transferMixedBooks,
    'deleted' => s.transferDeleted,
    'duplicate_account' ||
    'duplicate_shop' ||
    'duplicate_tag' ||
    'duplicate_category' ||
    'duplicate_category_group' ||
    'duplicate_tag_group' ||
    'duplicate_link' => s.transferDuplicate,
    'unsupported_combo_refund' => s.transferComboRefund,
    'unsupported_refund' => s.transferRefund,
    'unsupported_split_merge' => s.transferSplitMerge,
    'unsupported_member' => s.transferMember,
    'counterparty_required' => s.transferCounterpartyRequired,
    'unsupported_pre' => s.transferPre,
    'unsupported_system' => s.transferSystem,
    'photo_generation_missing' ||
    'photo_source_missing' => s.transferPhotoMissing,
    'photo_invalid_path' => s.transferPhotoInvalid,
    'photo_io' => s.transferPhotoFailed,
    'internal' => s.transferFailed,
    _ => s.transferFailed,
  };
}

String _stableCode(Object e, String marker) {
  final message = e is BridgeError ? e.message : '$e';
  final start = message.indexOf(marker);
  if (start < 0) return '';
  final rest = message.substring(start + marker.length);
  final colon = rest.indexOf(':');
  return (colon < 0 ? rest : rest.substring(0, colon)).trim();
}

/// 成员/借贷对方错误 → 本地化文案（`MEMBER_ERR:<code>:`）。
String memberErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'MEMBER_ERR:');
  return switch (code) {
    'counterparty_required' => s.counterpartyRequired,
    'counterparty_deleted' => s.counterpartyDeleted,
    'counterparty_invalid' => s.counterpartyInvalid,
    'counterparty_not_allowed' => s.counterpartyNotAllowed,
    'counterparty_present' => s.counterpartyPresent,
    'combo_loan_not_allowed' => s.comboLoanNotAllowed,
    _ => s.memberErrGeneric,
  };
}

/// 迁移/升级错误 → 本地化文案（`MIGRATION_ERR:<code>:`）。
String migrationErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'MIGRATION_ERR:');
  return switch (code) {
    'pending' => s.migrationErrPending,
    'confirmation_required' => s.migrationErrConfirmationRequired,
    'preview_changed' => s.migrationErrPreviewChanged,
    'not_pending' => s.migrationErrNotPending,
    'future_version' => s.migrationErrFutureVersion,
    'invalid_target' => s.migrationErrInvalidTarget,
    _ => s.migrationErrGeneric,
  };
}

/// CSV 旧格式错误 → 本地化文案（`CSV_ERR:<code>:`）。
String csvErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'CSV_ERR:');
  return switch (code) {
    'legacy_removed_columns' => s.csvLegacyRemovedColumns,
    'v3_unsupported' => s.csvV3Unsupported,
    _ => s.csvErrGeneric,
  };
}

/// 多币种/汇率异常 → 本地化文案（ADR-0077 稳定错误码）。
///
/// bridge/Dart FX 层保证错误消息带稳定机器前缀 `FX_ERR:<code>: `；用
/// `indexOf` 而非 `startsWith`，兼容旧层或包装层留下的脏前缀。只按稳定码映射
/// 文案，未知码、`internal` 与无前缀异常一律回退 [RstarStrings.fxErrorGeneric]，
/// 绝不把原始诊断串展示给用户；调用点用 `debugPrint` 记录原始异常。
String fxErrorText(Object e, RstarStrings s) {
  final message = e is BridgeError ? e.message : '$e';
  const marker = 'FX_ERR:';
  final start = message.indexOf(marker);
  if (start < 0) return s.fxErrorGeneric;
  final rest = message.substring(start + marker.length);
  final colon = rest.indexOf(':');
  final code = (colon < 0 ? rest : rest.substring(0, colon)).trim();
  return switch (code) {
    'rate_missing' => s.fxErrorRateMissing,
    'rate_invalid' => s.fxErrorRateInvalid,
    'decimals_unsupported' => s.fxErrorDecimalsUnsupported,
    'decimals_immutable' => s.fxErrorDecimalsImmutable,
    'amount_overflow' => s.fxErrorAmountOverflow,
    'currency_not_found' => s.fxErrorCurrencyNotFound,
    'currency_disabled' => s.fxErrorCurrencyDisabled,
    'currency_read_only' => s.fxErrorCurrencyReadOnly,
    'currency_exists' => s.fxErrorCurrencyExists,
    'currency_invalid' => s.fxErrorCurrencyInvalid,
    'book_not_found' || 'book_deleted' => s.fxErrorBookNotFound,
    'legacy_audit_pending' => s.fxErrorLegacyAuditPending,
    'invalid_url' => s.fxErrorInvalidUrl,
    'consent_required' => s.fxErrorConsentRequired,
    'consent_version' => s.fxErrorConsentVersion,
    'fx_network' => s.fxErrorNetwork,
    'internal' => s.fxErrorGeneric,
    _ => s.fxErrorGeneric,
  };
}

/// 汇率 e8 定点（1e8=1.0）→ 十进制展示串，去掉尾随零（整数换算，不经过浮点）。
String formatFxRateE8(int rateE8) {
  final negative = rateE8 < 0;
  final abs = rateE8.abs();
  final whole = abs ~/ 100000000;
  final frac = (abs % 100000000)
      .toString()
      .padLeft(8, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  final prefix = negative ? '-' : '';
  return frac.isEmpty ? '$prefix$whole' : '$prefix$whole.$frac';
}

bool _containsAny(String text, List<String> hints) => hints.any(text.contains);

// 分类关键词只用来决定展示哪条通用文案，不改变错误本身。
const _networkHints = <String>[
  'network',
  'socket',
  'timeout',
  'timed out',
  'connection',
  'offline',
  'dns',
  'http',
  '网络',
  '连接',
  '超时',
  '离线',
];

const _permissionHints = <String>[
  'permission',
  'denied',
  'forbidden',
  'unauthorized',
  '权限',
  '拒绝',
];

const _storageHints = <String>[
  'database',
  'sqlite',
  'disk',
  'storage',
  'i/o',
  'no space',
  'read-only',
  'corrupt',
  'locked',
  '数据库',
  '存储',
  '磁盘',
  '空间不足',
  '只读',
  '损坏',
  '锁定',
  '文件 io',
];

/// UTC 毫秒 → 本地 `HH:mm`（明细行时间列）。
String localHhmm(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${two(t.hour)}:${two(t.minute)}';
}

/// UTC 毫秒 → 本地 `MM-dd HH:mm`（首页最近行）。
String localMmddHhmm(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// 月标题 `YYYY-MM`（明细页月导航；year/month 由 bridge 按窗口起点给出）。
String monthTitle(int year, int month) => '$year-${two(month)}';

/// 日组头日期 `MM-DD`。
String dayHeaderText(int month, int day) => '${two(month)}-${two(day)}';

/// 明细类型 → 类型标签（口径同旧 UI `list::type_label`）。
String detailTypeName(int detailType, RstarStrings s) => switch (detailType) {
  0 => s.kindExpense,
  1 => s.kindIncome,
  2 => s.kindTransfer,
  3 => s.kindLoan,
  _ => s.kindExpense, // 系统行正常不会出现在记账流；兜底无碍
};

/// 明细行是否可进编辑流（支出/收入/转账/借贷可编辑；系统行 4 只读）。
///
/// 借贷编辑开放后由页面按类型回显对方/还款日等字段，保存统一走
/// `saveDetailFull`（ADR-0081）；系统行仍保持只读。
bool detailEditable(int detailType) => detailType >= 0 && detailType <= 3;

/// 明细行账户列文本：转账行拼 `转出 →转入`（口径同旧 UI reload_list）。
String accountText(DetailDto d) {
  if (d.detailType == 2 && d.targetAccountName.isNotEmpty) {
    return '${d.accountName} →${d.targetAccountName}';
  }
  return d.accountName;
}

String two(int n) => n.toString().padLeft(2, '0');
