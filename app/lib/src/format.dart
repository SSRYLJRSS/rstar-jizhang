// 展示层纯函数（时间/标签格式化；WP-12）。
//
// 时间口径：bridge 交付 int 毫秒 UTC（ADR-8），此处用本地时区 DateTime 仅做
// 渲染换算，不影响存储；聚合/日分组在 Rust 侧完成（Dart 只渲染）。
library;

import 'cloud/alipan.dart' show AlipanException, kAlipanKeystoreUnavailable;
import 'backup_network_policy.dart'
    show WifiConfirmationRequiredException, kWifiConfirmationRequiredCode;
import 'cloud/webdav_credentials.dart'
    show
        WebDavException,
        kWebDavErrAuthFailed,
        kWebDavErrCertExpired,
        kWebDavErrCertInvalid,
        kWebDavErrCertNotYetValid,
        kWebDavErrCertRotated,
        kWebDavErrCertUntrusted,
        kWebDavErrConflict,
        kWebDavErrConnectTimeout,
        kWebDavErrCredentialInvalid,
        kWebDavErrCredentialSaveFailed,
        kWebDavErrCredentialUnavailable,
        kWebDavErrCrossOriginRedirect,
        kWebDavErrForbidden,
        kWebDavErrHttp,
        kWebDavErrIdleTimeout,
        kWebDavErrInsecureEndpoint,
        kWebDavErrInsecureRedirect,
        kWebDavErrInvalidCredentials,
        kWebDavErrInvalidEndpoint,
        kWebDavErrInvalidXml,
        kWebDavErrNetwork,
        kWebDavErrNotFound,
        kWebDavErrProtocol,
        kWebDavErrPropfindTooLarge,
        kWebDavErrRange,
        kWebDavErrThrottled,
        kWebDavErrTlsFailed,
        kWebDavErrTooManyRedirects,
        kWebDavErrUnsupported,
        kWebDavErrVerifyFailed;
import 'l10n.dart';
import 'network_gate.dart' show NetworkDisabledException;
import 'platform/storage_space.dart'
    show InsufficientStorageException, kStorageSpaceErrorMarker;
import 'rust/api.dart' show BridgeError, DetailDto;

// 分 → 元文案随本文件一并导出（页面只需 import format.dart）
export 'amount.dart' show formatCents;

final RegExp _whitespacePattern = RegExp(r'\s+');
final RegExp _exportCodePattern = RegExp(r'^[a-z0-9_]+');
final RegExp _trailingZeroPattern = RegExp(r'0+$');

/// 异常 → 原始诊断文本（bridge 错误取 message，避免 `Instance of 'BridgeError'`）。
///
/// 仅供前缀识别、日志与调试摘要使用；展示给用户前必须经过 [userError]。
String errorText(Object e) => e is BridgeError ? e.message : '$e';

/// 诊断日志摘要：原始错误压成单行并截断，避免长数据进入 `rstar_diag.log`。
String diagErrorSummary(Object e, {int maxChars = 500}) {
  final raw = errorText(e);
  final flat = raw.replaceAll(_whitespacePattern, ' ').trim();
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
  final message = e is BridgeError ? e.message : '$e';
  if (e is WifiConfirmationRequiredException ||
      message.contains(kWifiConfirmationRequiredCode)) {
    return s.backupWifiConfirmationRequired;
  }
  // 备份/恢复写盘前的空间预检失败：稳定标记优先于关键词兜底。
  if (e is InsufficientStorageException ||
      message.contains(kStorageSpaceErrorMarker)) {
    return s.storageSpaceInsufficient;
  }
  // 联网总开关关闭的文案优先级（ADR-0091）：
  // 1) 阿里云盘异常且 code=network_disabled → 阿里云盘专用键；
  // 2) 其余 network_disabled（NetworkDisabledException / AutoSubException /
  //    字符串首段 / Bridge 错误码）→ 通用键；
  // 3) 之后才走既有 AlipanException 其他分支、稳定前缀与关键词猜测。
  // 任何 network_disabled 都不得落入“检查网络” errNetwork。
  if (e is AlipanException &&
      (e.code ?? '').trim().toLowerCase() == 'network_disabled') {
    return s.alipanErrorNetworkDisabled;
  }
  if (e is AlipanException) {
    final code = (e.code ?? '').trim().toLowerCase();
    if (code == 'backup_password_unavailable') {
      return s.backupPasswordUnavailable;
    }
    if (code == 'cloud_plain_upload_ack_required') {
      return s.cloudPlainUploadAckRequired;
    }
  }
  if (e is WebDavException) {
    return webdavErrorText(e, s);
  }
  if (e is NetworkDisabledException ||
      _networkDisabledCodePattern.hasMatch(message)) {
    return s.networkDisabledGeneric;
  }
  // 公开边界注册的稳定机器前缀：按错误码映射，未知码回退各自通用文案，
  // 任何前缀都不进入下面的关键词猜测或 fallback（避免泄露存储层细节）。
  if (message.contains('TRANSFER_ERR:')) return transferErrorText(e, s);
  if (message.contains('MEMBER_ERR:')) return memberErrorText(e, s);
  if (message.contains('MIGRATION_ERR:')) return migrationErrorText(e, s);
  if (message.contains('CSV_ERR:')) return csvErrorText(e, s);
  if (message.contains('XLSX_ERR:')) return xlsxErrorText(e, s);
  if (message.contains('FX_ERR:')) return fxErrorText(e, s);
  if (message.contains('RULE_ERR:')) return ruleErrorText(e, s);
  if (message.contains('RESCUE_ERR:')) return rescueErrorText(e, s);
  if (message.contains('LEDGER_PKG_ERR:')) {
    return ledgerPackageErrorText(e, s);
  }
  if (message.contains('PHOTO_PKG_ERR:')) {
    return photoImportErrorText(e, s);
  }
  if (message.contains('PHOTO_EXPORT_ERR:')) {
    return photoExportErrorText(e, s);
  }
  if (message.contains('EXPORT_ERR:') &&
      !message.contains('PHOTO_EXPORT_ERR:')) {
    return exportErrorText(e, s);
  }
  final rstarV5 = rstarV5ErrorText(e, s);
  if (rstarV5 != null) return rstarV5;
  // 账户导出裸码（无机器前缀）由账户导出与统一账单包共用，优先于关键词兜底。
  if (message.contains('account_export_duplicate_name')) {
    return s.accountInitErrExportDuplicateName;
  }
  if (message.contains('account_export_foreign_currency')) {
    return s.accountInitErrExportForeignCurrency;
  }
  if (message.contains('CATEGORY_CHECK_ERR:')) {
    return categoryCheckErrorText(e, s);
  }
  // `.rstar` 规则备份/恢复的稳定码没有机器前缀，直接按码映射。
  final backupRules = backupRulesErrorText(message, s);
  if (backupRules != message) return backupRules;
  // 旧版恢复提交流程会抛不带机器前缀的救援稳定码（如 rollback_incomplete）。
  if (message.contains('rollback_incomplete') ||
      message.contains('rules_rescue_blocked') ||
      message.contains('rescue_blocked') ||
      message.contains('corrupt_candidate')) {
    return rescueErrorText(e, s);
  }
  final raw = message.toLowerCase();
  // 删除守卫的退款拒绝：Rust 侧保留领域诊断，这里映射成具体可操作文案。
  if (raw.contains('退款记录请在退款管理中撤销')) return s.deleteRefundChildBlocked;
  if (raw.contains('这笔支出有退款')) return s.deleteRefundedParentBlocked;
  // 待报销挂账与退款子单互斥（ADR-0109）：父子并存会让余额凭空多出退款额。
  if (raw.contains('已有退款的账单不能设为待报销')) return s.bxRefundPendingBlocked;
  if (raw.contains('待报销账单不能退款')) return s.bxPendingRefundBlocked;
  // 阿里云盘异常按服务端状态码/错误码与本地消息一起收敛：
  // 授权失效 → 重新登录；限流/网络失败 → 网络异常；未知状态留给调用点语境回退。
  if (e is AlipanException) {
    final code = (e.code ?? '').toLowerCase();
    if (code == kAlipanKeystoreUnavailable) return s.errStorage;
    if (e.statusCode == 401 ||
        code.contains('needs_reauth') ||
        code.contains('invalid_grant') ||
        code.contains('invalidgrant') ||
        code.contains('invalid_refresh_token') ||
        code.contains('invalid_token') ||
        code.contains('accesstokenexpired') ||
        code.contains('invalidaccesstoken') ||
        code.contains('access_token_expired') ||
        code.contains('tokenexpired')) {
      return s.alipanNeedsReauth;
    }
    if (e.statusCode == 429 ||
        e.statusCode == 403 ||
        code.contains('toomanyrequests') ||
        code.contains('throttl') ||
        code.contains('ratelimit') ||
        code.contains('rate_limit')) {
      return s.errNetwork;
    }
  }
  // 阿里云盘授权/重新登录：映射到既有重新登录文案，避免把服务端短消息透出。
  if (_containsAny(raw, _reauthHints)) return s.alipanNeedsReauth;
  // 存储关键词优先于泛化的 network「offline」：存储/数据库离线应提示存储问题。
  if (_containsAny(raw, _storageHints)) return s.errStorage;
  if (_containsAny(raw, _networkHints)) return s.errNetwork;
  if (_containsAny(raw, _permissionHints)) return s.errPermission;
  return fallback ?? s.errGeneric;
}

/// `.rstar` v5 稳定错误码（ADR-0112 §4）。匹配码首或 `码:` / `码 ` 边界，
/// 避免底层旧包装的 `非法数据: ` 前缀或正文中的同名词污染分派。
String? rstarV5ErrorCode(Object e) {
  final message = errorText(e).trim();
  if (message.isEmpty) return null;
  if (_hasRstarCodeBoundary(message, 'MIGRATION_ERR:confirmation_required')) {
    return 'MIGRATION_ERR:confirmation_required';
  }
  for (final code in _rstarV5ErrorCodes) {
    if (_hasRstarCodeBoundary(message, code)) {
      return code;
    }
  }
  return null;
}

/// WebDAV 异常 → 双语本地化文案（未识别码回退通用 WebDAV 失败文案）。
String webdavErrorText(Object e, RstarStrings s) {
  if (e is! WebDavException) return s.webdavErrorHttp;
  final code = e.code.trim().toLowerCase();
  switch (code) {
    case kWebDavErrInvalidEndpoint:
      return s.webdavErrorInvalidEndpoint;
    case kWebDavErrInsecureEndpoint:
      return s.webdavErrorInsecureEndpoint;
    case kWebDavErrInvalidCredentials:
      return s.webdavErrorInvalidCredentials;
    case kWebDavErrAuthFailed:
      return s.webdavErrorAuthFailed;
    case kWebDavErrForbidden:
      return s.webdavErrorForbidden;
    case kWebDavErrNotFound:
      return s.webdavErrorNotFound;
    case kWebDavErrCertUntrusted:
      return s.webdavErrorCertUntrusted;
    case kWebDavErrCertRotated:
      return s.webdavErrorCertRotated;
    case kWebDavErrCertExpired:
      return s.webdavErrorCertExpired;
    case kWebDavErrCertNotYetValid:
      return s.webdavErrorCertNotYetValid;
    case kWebDavErrCertInvalid:
      return s.webdavErrorCertInvalid;
    case kWebDavErrCrossOriginRedirect:
      return s.webdavErrorCrossOriginRedirect;
    case kWebDavErrInsecureRedirect:
      return s.webdavErrorInsecureRedirect;
    case kWebDavErrTooManyRedirects:
      return s.webdavErrorTooManyRedirects;
    case kWebDavErrConnectTimeout:
      return s.webdavErrorConnectTimeout;
    case kWebDavErrIdleTimeout:
      return s.webdavErrorIdleTimeout;
    case kWebDavErrNetwork:
      return s.webdavErrorNetwork;
    case kWebDavErrTlsFailed:
      return s.webdavErrorTlsFailed;
    case kWebDavErrPropfindTooLarge:
      return s.webdavErrorPropfindTooLarge;
    case kWebDavErrInvalidXml:
      return s.webdavErrorInvalidXml;
    case kWebDavErrConflict:
      return s.webdavErrorConflict;
    case kWebDavErrThrottled:
      return s.webdavErrorThrottled;
    case kWebDavErrRange:
      return s.webdavErrorRange;
    case kWebDavErrVerifyFailed:
      return s.webdavErrorVerifyFailed;
    case kWebDavErrHttp:
      return s.webdavErrorHttp;
    case kWebDavErrUnsupported:
      return s.webdavErrorUnsupported;
    case kWebDavErrCredentialUnavailable:
      return s.webdavErrorCredentialUnavailable;
    case kWebDavErrCredentialInvalid:
      return s.webdavErrorCredentialInvalid;
    case kWebDavErrCredentialSaveFailed:
      return s.webdavErrorCredentialSaveFailed;
    case kWebDavErrProtocol:
      return s.webdavErrorProtocol;
    case 'network_disabled':
      return s.networkDisabledGeneric;
    default:
      return s.webdavErrorHttp;
  }
}

bool _hasRstarCodeBoundary(String message, String code) {
  if (!message.startsWith(code)) return false;
  if (message.length == code.length) return true;
  final next = message[code.length];
  return next == ':' || next == ' ' || next == ';';
}

const List<String> _rstarV5ErrorCodes = <String>[
  'backup_too_many_photos',
  'backup_package_too_many_entries',
  'backup_photo_too_large',
  'backup_db_too_large',
  'backup_manifest_too_large',
  'backup_compression_ratio',
  'backup_package_overflow',
  'rules_backup_too_large',
  'rules_backup_too_many',
  'rules_backup_entry_invalid',
  'rules_backup_corrupt',
  'backup_settings_too_large',
  'backup_photo_missing',
  'ledger_summary_overflow',
  'settings_invalid_category',
  'settings_restore_no_target',
  'invalid_domain_selection',
  'invalid_photos_mode',
  'invalid_photo_manifest',
  'package_version_unsupported',
  'encryption_mode_mismatch',
  'invalid_package_layout',
  'unsupported_encryption',
  'invalid_manifest',
  'invalid_settings',
  'checksum_mismatch',
  'duplicate_entry',
  'restore_ticket_invalid',
  'restore_ticket_expired',
  'restore_journal_unsupported',
  'rules_reload_failed',
  'invalid_zip',
  'wrong_password',
  'unsafe_path',
  'photo_missing',
  'rules_target_changed',
  'preview_changed',
  'restore_failed',
  'rollback_incomplete',
];

/// 解析 `photo_missing` 错误文本附带的缺失键清单（与 Rust 编码同口径）。
List<String> missingPhotoKeysFromError(Object e) {
  final message = errorText(e);
  const marker = 'missing_photo_keys=';
  final pos = message.indexOf(marker);
  if (pos < 0) return const <String>[];
  final rest = message.substring(pos + marker.length);
  final semi = rest.indexOf(';');
  final list = semi < 0 ? rest : rest.substring(0, semi);
  if (list.isEmpty) return const <String>[];
  return list.split(',').map(_decodeMissingPhotoKey).toList();
}

String _decodeMissingPhotoKey(String text) {
  final out = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (ch == '%' && i + 2 < text.length) {
      final pair = text.substring(i + 1, i + 3);
      final decoded = switch (pair) {
        '25' => '%',
        '2C' => ',',
        '3B' => ';',
        _ => null,
      };
      if (decoded != null) {
        out.write(decoded);
        i += 2;
        continue;
      }
    }
    out.write(ch);
  }
  return out.toString();
}

/// `.rstar` v5 稳定错误码 → 本地化文案；非 v5 码返回 null 交给后续分派。
String? rstarV5ErrorText(Object e, RstarStrings s) {
  final code = rstarV5ErrorCode(e);
  if (code == null) return null;
  switch (code) {
    case 'backup_too_many_photos':
      return s.backupErrorTooManyPhotos;
    case 'backup_package_too_many_entries':
      return s.backupErrorTooManyEntries;
    case 'backup_photo_too_large':
      return s.backupErrorPhotoTooLarge;
    case 'backup_db_too_large':
      return s.backupErrorDbTooLarge;
    case 'backup_manifest_too_large':
      return s.backupErrorManifestTooLarge;
    case 'backup_compression_ratio':
      return s.backupErrorCompressionRatio;
    case 'backup_package_overflow':
      return s.backupErrorPackageOverflow;
    case 'rules_backup_too_large':
      return s.backupRulesErrorTooLarge;
    case 'rules_backup_too_many':
      return s.backupRulesErrorTooMany;
    case 'rules_backup_entry_invalid':
      return s.backupRulesErrorEntryInvalid;
    case 'rules_backup_corrupt':
      return s.backupRulesErrorCorrupt;
    case 'rules_target_changed':
      return s.backupRulesErrorTargetChanged;
    case 'invalid_zip':
      return s.backupErrorInvalidZip;
    case 'unsupported_encryption':
      return s.backupErrorUnsupportedEncryption;
    case 'wrong_password':
      return s.backupErrorWrongPassword;
    case 'invalid_package_layout':
      return s.backupErrorInvalidPackageLayout;
    case 'duplicate_entry':
      return s.backupErrorDuplicateEntry;
    case 'unsafe_path':
      return s.backupErrorUnsafePath;
    case 'package_version_unsupported':
      return s.backupErrorPackageVersionUnsupported;
    case 'invalid_manifest':
      return s.backupErrorInvalidManifest;
    case 'checksum_mismatch':
      return s.backupErrorChecksumMismatch;
    case 'encryption_mode_mismatch':
      return s.backupErrorEncryptionModeMismatch;
    case 'backup_settings_too_large':
      return s.backupErrorSettingsTooLarge;
    case 'backup_photo_missing':
      return s.backupErrorPhotoMissing;
    case 'ledger_summary_overflow':
      return s.backupErrorLedgerSummaryOverflow;
    case 'invalid_settings':
      return s.backupErrorInvalidSettings;
    case 'settings_invalid_category':
      return s.backupErrorSettingsInvalidCategory;
    case 'invalid_domain_selection':
      return s.backupErrorInvalidDomainSelection;
    case 'invalid_photos_mode':
      return s.backupErrorInvalidPhotosMode;
    case 'invalid_photo_manifest':
      return s.backupErrorInvalidPhotoManifest;
    case 'photo_missing':
      final keys = missingPhotoKeysFromError(e);
      if (keys.isEmpty) return s.backupErrorPhotoMissing;
      return s.rstarPhotoMissingSummary(keys.length, keys.join(', '));
    case 'restore_ticket_invalid':
      return s.backupErrorRestoreTicketInvalid;
    case 'restore_ticket_expired':
      return s.backupErrorRestoreTicketExpired;
    case 'restore_journal_unsupported':
      return s.backupErrorRestoreJournalUnsupported;
    case 'rollback_incomplete':
      return rescueErrorText(e, s);
    case 'rules_reload_failed':
      return s.backupErrorRulesReloadFailed;
    case 'settings_restore_no_target':
      return s.backupErrorSettingsRestoreNoTarget;
    case 'MIGRATION_ERR:confirmation_required':
      return s.migrationErrConfirmationRequired;
    case 'preview_changed':
      return s.backupRulesErrorTargetChanged;
    case 'restore_failed':
      return s.backupRestoreFailed;
    default:
      return null;
  }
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

/// Q2/Q4 导入预检与确认提交稳定码 → 本地化短句（CSV/XLSX 共用）。
///
/// 仅识别导入预检/计划提交/跳过提交的稳定码；未知码返回空串，由调用方各自回退。
String _importCommitErrorText(String code, RstarStrings s) {
  return switch (code) {
    'preflight_stale' => s.importErrPreflightStale,
    'skip_selection_invalid' => s.importErrSkipSelectionInvalid,
    'skip_group_incomplete' => s.importErrSkipGroupIncomplete,
    'skip_line_not_invalid' => s.importErrSkipLineNotInvalid,
    'too_many_invalid_rows' => s.importErrTooManyInvalidRows,
    'no_valid_rows' => s.importErrNoValidRows,
    'missing_item_unresolved' => s.importErrMissingItemUnresolved,
    'missing_item_choice_invalid' => s.importErrMissingItemChoiceInvalid,
    'missing_item_ambiguous' => s.importErrMissingItemAmbiguous,
    'create_name_duplicate' => s.importErrCreateNameDuplicate,
    'missing_item_conflict' => s.importErrMissingItemConflict,
    'category_parent_unresolved' => s.importErrCategoryParentUnresolved,
    'too_many_missing_items' => s.importErrTooManyMissingItems,
    _ => '',
  };
}

/// CSV 导入错误 → 本地化文案（`CSV_ERR:<code>:`）。
String csvErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'CSV_ERR:');
  final commitText = _importCommitErrorText(code, s);
  if (commitText.isNotEmpty) return commitText;
  return switch (code) {
    'legacy_removed_columns' => s.csvLegacyRemovedColumns,
    'v3_unsupported' => s.csvV3Unsupported,
    'invalid_header' => s.importCsvUnsupported,
    'duplicate' => s.importDuplicateTitle,
    _ => s.csvErrGeneric,
  };
}

/// XLSX 导入错误 → 本地化文案（`XLSX_ERR:<code>:`）。
///
/// 复用现有导入/存储/UTF-8 文案；未知码回退操作失败。
String xlsxErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'XLSX_ERR:');
  final commitText = _importCommitErrorText(code, s);
  if (commitText.isNotEmpty) return commitText;
  return switch (code) {
    'io' => s.pickFileFailed,
    'size_limit' || 'zip_limit' || 'too_many_rows' => s.importExportFailed,
    'invalid_header' => s.importCsvUnsupported,
    'invalid_utf8' => s.autoSubErrorInvalidUtf8,
    'duplicate' => s.importDuplicateTitle,
    _ => s.importExportFailed,
  };
}

/// 导出预检阻塞错误 → 本地化文案（`EXPORT_ERR:<code>`）。
///
/// 多个 blocking 码按稳定顺序以 `; ` 拼接；这里取第一个稳定码映射短句。
/// 未知码、无前缀或缺失码一律回退 [RstarStrings.exportErrGeneric]，绝不把
/// 原始诊断串或码展示给用户；注意不能误捕获 `PHOTO_EXPORT_ERR:`。
String exportErrorText(Object e, RstarStrings s) {
  final message = e is BridgeError ? e.message : '$e';
  const marker = 'EXPORT_ERR:';
  final start = message.indexOf(marker);
  if (start < 0) return s.exportErrGeneric;
  final rest = message.substring(start + marker.length);
  final match = _exportCodePattern.firstMatch(rest);
  final code = match?.group(0) ?? '';
  return switch (code) {
    'export_ref_deleted' => s.exportErrRefDeleted,
    'export_currency_unusable' => s.exportErrCurrencyUnusable,
    'export_currency_snapshot_missing' => s.exportErrCurrencySnapshotMissing,
    'export_group_missing' => s.exportErrGroupMissing,
    'export_loan_role_unresolved' => s.exportErrLoanRoleUnresolved,
    'export_refund_inconsistent' => s.exportErrRefundInconsistent,
    'export_refund_combo_overlap' => s.exportErrRefundComboOverlap,
    'export_photo_package_v2_required' => s.exportErrPhotoPackageV2Required,
    'export_transfer_category_ignored' =>
      s.exportWarningTransferCategoryIgnored,
    'export_category_missing' => s.exportWarningCategoryMissing,
    'export_import_key_plaintext_omitted' =>
      s.exportWarningImportKeyPlaintextOmitted,
    'export_refund_group_out_of_scope' => s.exportWarningRefundGroupOutOfScope,
    'v2_trigger_loan_role' => s.exportWarningLoanRoleCustom,
    'v2_trigger_refund' => s.v2ReasonRefund,
    'v2_trigger_refund_diff' => s.v2ReasonRefundDiff,
    'v2_trigger_target_amount' => s.v2ReasonTargetAmount,
    'v2_trigger_combo' => s.v2ReasonCombo,
    'v2_trigger_due_date' => s.v2ReasonDueDate,
    'v2_trigger_fee_included' => s.v2ReasonFeeIncluded,
    'v2_trigger_import_key' => s.v2ReasonImportKey,
    'v2_trigger_is_reimburse' => s.v2ReasonIsReimburse,
    _ => s.exportErrGeneric,
  };
}

/// 统一账单包错误 → 本地化文案（`LEDGER_PKG_ERR:<code>`）。
///
/// 仅按稳定码映射用户短句；未知码与缺失码回退通用失败文案，绝不展示原始
/// 诊断串、路径或内部错误码。
String ledgerPackageErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'LEDGER_PKG_ERR:');
  return switch (code) {
    'invalid_zip' => s.ledgerPackageErrInvalidZip,
    'encrypted_zip' => s.ledgerPackageErrEncryptedZip,
    'unsafe_path' => s.ledgerPackageErrUnsafePath,
    'duplicate_entry' => s.ledgerPackageErrDuplicateEntry,
    'file_too_large' => s.ledgerPackageErrFileTooLarge,
    'too_many_entries' => s.ledgerPackageErrTooManyEntries,
    'package_too_large' => s.ledgerPackageErrPackageTooLarge,
    'compression_ratio' => s.ledgerPackageErrCompressionRatio,
    'missing_manifest' => s.ledgerPackageErrMissingManifest,
    'invalid_manifest' => s.ledgerPackageErrInvalidManifest,
    'invalid_package_layout' => s.ledgerPackageErrInvalidPackageLayout,
    'package_version_unsupported' =>
      s.ledgerPackageErrPackageVersionUnsupported,
    'empty_package' => s.ledgerPackageErrEmptyPackage,
    'multiple_ledgers' => s.ledgerPackageErrMultipleLedgers,
    'invalid_photos_header' => s.ledgerPackageErrInvalidPhotosHeader,
    'invalid_photos_row' => s.ledgerPackageErrInvalidPhotosRow,
    'row_out_of_range' => s.ledgerPackageErrRowOutOfRange,
    'invalid_order' => s.ledgerPackageErrInvalidOrder,
    'duplicate_mapping' => s.ledgerPackageErrDuplicateMapping,
    'missing_photo' => s.ledgerPackageErrMissingPhoto,
    'orphan_photo' => s.ledgerPackageErrOrphanPhoto,
    'hash_mismatch' => s.ledgerPackageErrHashMismatch,
    'unsupported_photo_format' => s.ledgerPackageErrUnsupportedPhotoFormat,
    'too_many_photos' => s.ledgerPackageErrTooManyPhotos,
    'photo_too_large' => s.ledgerPackageErrPhotoTooLarge,
    'photo_row_not_allowed' => s.ledgerPackageErrPhotoRowNotAllowed,
    'invalid_current_generation' => s.ledgerPackageErrInvalidCurrentGeneration,
    'current_generation_changed' => s.ledgerPackageErrCurrentGenerationChanged,
    'photo_storage_error' => s.ledgerPackageErrPhotoStorageError,
    'preflight_stale' => s.ledgerPackageErrPreflightStale,
    'account_kind_unresolved' => s.ledgerPackageErrAccountKindUnresolved,
    'blank_field_unresolved' => s.ledgerPackageErrBlankFieldUnresolved,
    'missing_item_unresolved' => s.ledgerPackageErrMissingItemUnresolved,
    'missing_item_choice_invalid' => s.ledgerPackageErrMissingItemChoiceInvalid,
    'missing_item_ambiguous' => s.ledgerPackageErrMissingItemAmbiguous,
    'create_name_duplicate' => s.ledgerPackageErrCreateNameDuplicate,
    'missing_item_conflict' => s.ledgerPackageErrMissingItemConflict,
    'category_parent_unresolved' => s.ledgerPackageErrCategoryParentUnresolved,
    'too_many_missing_items' => s.ledgerPackageErrTooManyMissingItems,
    'skip_selection_invalid' => s.ledgerPackageErrSkipSelectionInvalid,
    'skip_line_not_invalid' => s.ledgerPackageErrSkipLineNotInvalid,
    'skip_group_incomplete' => s.ledgerPackageErrSkipGroupIncomplete,
    'too_many_invalid_rows' => s.ledgerPackageErrTooManyInvalidRows,
    'no_valid_rows' => s.ledgerPackageErrNoValidRows,
    'supplement_batch_not_found' => s.ledgerPackageErrSupplementBatchNotFound,
    'supplement_batch_modified' => s.ledgerPackageErrSupplementBatchModified,
    'supplement_target_has_photos' =>
      s.ledgerPackageErrSupplementTargetHasPhotos,
    'insufficient_space' => s.ledgerPackageErrInsufficientSpace,
    'canceled' => s.ledgerPackageErrCanceled,
    'no_current_book' => s.ledgerPackageErrNoCurrentBook,
    'book_not_found' => s.ledgerPackageErrBookNotFound,
    'import_busy' => s.ledgerPackageErrImportBusy,
    'export_busy' => s.ledgerPackageErrExportBusy,
    'session_not_found' => s.ledgerPackageErrSessionNotFound,
    'export_limit_exceeded' => s.ledgerPackageErrExportLimitExceeded,
    'exported_at_mismatch' => s.ledgerPackageErrExportedAtMismatch,
    'export_write_error' => s.ledgerPackageErrExportWriteError,
    'internal_error' => s.ledgerPackageErrInternalError,
    _ => s.ledgerPackageErrInternalError,
  };
}

/// 规则/订阅错误 → 本地化文案（`RULE_ERR:<code>:`）。
String ruleErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'RULE_ERR:');
  return switch (code) {
    'file_too_large' => s.autoSubErrorFileTooLarge,
    'too_many_subscriptions' => s.autoSubErrorTooMany,
    'rules_storage_limit' => s.autoSubErrorStorageLimit,
    'network_error' => s.autoSubErrorNetwork,
    'timeout' => s.autoSubErrorTimeout,
    'invalid_utf8' => s.autoSubErrorInvalidUtf8,
    'invalid_json' => s.autoSubErrorInvalidJson,
    'json5_unsupported' => s.autoSubErrorJson5,
    'zip_unsupported' => s.autoSubErrorZip,
    'unsupported_schema' => s.autoSubErrorUnsupportedSchema,
    'min_engine_too_new' => s.autoSubErrorMinEngine,
    'min_engine_required' => s.autoSubErrorMinEngineRequired,
    'duplicate_subscription_id' => s.autoSubErrorDuplicateId,
    'version_not_advanced' => s.autoSubErrorVersionNotAdvanced,
    'storage_error' => s.autoSubErrorStorage,
    'storage_conflict' => s.autoSubErrorConflict,
    'unsupported_rule_feature' ||
    'unsupported_feature' => s.autoSubErrorUnsupportedFeature,
    'invalid_scene' => s.autoSubErrorInvalidScene,
    'too_many_rules' => s.autoSubErrorTooManyRules,
    'id_mismatch' => s.autoSubErrorIdMismatch,
    'invalid_display_name' => s.autoSubErrorInvalidName,
    'not_found' => s.autoSubErrorNotFound,
    'invalid_url' => s.autoSubInvalidUrl,
    'invalid_update_url' => s.autoSubUpdateInvalidUrl,
    _ => s.autoSubErrorGeneric,
  };
}

/// 救援流程错误 → 本地化文案（`RESCUE_ERR:<code>:`）。
String rescueErrorText(Object e, RstarStrings s) {
  final message = e is BridgeError ? e.message : '$e';
  if (!message.contains('RESCUE_ERR:')) {
    if (message.contains('.rollback-incomplete') ||
        message.contains('rollback_incomplete')) {
      return s.rescueErrRollbackIncomplete;
    }
    if (message.contains('corrupt_candidate')) {
      return s.rescueErrCorruptCandidate;
    }
    if (message.contains('rules_rescue_blocked') ||
        message.contains('rescue_blocked')) {
      return s.rescueErrRulesBlocked;
    }
    return s.rescueErrGenericIo;
  }
  final code = _stableCode(e, 'RESCUE_ERR:');
  return switch (code) {
    'corrupt_candidate' => s.rescueErrCorruptCandidate,
    'rollback_incomplete' => s.rescueErrRollbackIncomplete,
    'rules_rescue_blocked' => s.rescueErrRulesBlocked,
    _ => s.rescueErrGenericIo,
  };
}

/// 分类检查/批量清理错误 → 本地化文案（`CATEGORY_CHECK_ERR:<code>:`）。
///
/// `stale` 表示检查后分类状态已变化，需重新检查；未知码回退通用失败文案，
/// 绝不把内部错误码或存储诊断串展示给用户。
String categoryCheckErrorText(Object e, RstarStrings s) {
  final code = _stableCode(e, 'CATEGORY_CHECK_ERR:');
  return switch (code) {
    'stale' => s.categoryCheckStale,
    _ => s.categoryCheckFailed,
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
    'master_disabled' => s.fxErrorNetworkDisabled,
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
      .replaceFirst(_trailingZeroPattern, '');
  final prefix = negative ? '-' : '';
  return frac.isEmpty ? '$prefix$whole' : '$prefix$whole.$frac';
}

bool _containsAny(String text, List<String> hints) => hints.any(text.contains);

final RegExp _networkDisabledCodePattern = RegExp(
  r'(^|[:：\s])network_disabled(?![A-Za-z0-9_])',
);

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
  'too many requests',
  'toomanyrequests',
  'throttl',
  'rate limit',
  'ratelimit',
  '网络',
  '连接',
  '超时',
  '离线',
  '限流',
  '请求过多',
];

const _permissionHints = <String>[
  'permission',
  'denied',
  'forbidden',
  'unauthorized',
  '权限',
  '拒绝',
];

// 阿里云盘授权/重新登录：服务端与本地会话失败都收敛到重新登录提示。
const _reauthHints = <String>[
  '需要重新登录',
  '未连接阿里云盘',
  '请重新授权',
  '请重新打开授权页',
  '授权会话',
  '未识别到授权码',
  '授权失败',
  '刷新登录失败',
  'invalid_grant',
  'invalidgrant',
  'invalid_refresh_token',
  'invalid access token',
  'access_token_expired',
  'accesstokenexpired',
  'invalidaccesstoken',
  'tokenexpired',
  'token expired',
  'needs_reauth',
  'http 401',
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

/// UTC 毫秒 → 本地订阅更新日期：当年 `MM-DD`，跨年 `YYYY-MM-DD`。
String formatSubscriptionDate(int ms, {DateTime? now}) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final reference = now ?? DateTime.now();
  if (t.year == reference.year) {
    return '${two(t.month)}-${two(t.day)}';
  }
  return '${t.year}-${two(t.month)}-${two(t.day)}';
}

/// UTC 毫秒 → 本地订阅更新时间 `HH:mm`。
String formatSubscriptionTime(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${two(t.hour)}:${two(t.minute)}';
}

/// UTC 毫秒 → 本地订阅更新时间：当年 `MM-DD HH:mm`，跨年 `YYYY-MM-DD HH:mm`。
String formatSubscriptionTimestamp(int ms, {DateTime? now}) =>
    '${formatSubscriptionDate(ms, now: now)} ${formatSubscriptionTime(ms)}';

/// 月标题 `YYYY-MM`（明细页月导航；year/month 由 bridge 按窗口起点给出）。
String monthTitle(int year, int month) => '$year-${two(month)}';

/// 日组头日期 `MM-DD`。
String dayHeaderText(int month, int day) => '${two(month)}-${two(day)}';

/// 明细类型 → 类型标签（口径同旧 UI `list::type_label`）。
///
/// 类型 4 既可能是退款子单，也可能是系统余额对账调整行；仅在明确传入退款语义
/// （`fromSrc == 5` 或 `reasonCode == 'refund_cascade'`）时显示退款标签，
/// 其余统一显示系统类型，避免非退款系统行被误标。
String detailTypeName(
  int detailType,
  RstarStrings s, {
  int? fromSrc,
  String? reasonCode,
}) => switch (detailType) {
  0 => s.kindExpense,
  1 => s.kindIncome,
  2 => s.kindTransfer,
  3 => s.kindLoan,
  4 =>
    (fromSrc == 5 || reasonCode == 'refund_cascade')
        ? s.refundLabel
        : s.typeSystem,
  _ => s.kindExpense,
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
