// 账单导入导出页：标准账单 CSV/XLSX（standard-ledger-v1/v2）导入导出与导出提示，
// 以及图文账单包（photo-package-v1/v2）、账户初始化包（rstar-account-init-v1）的导入/导出。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter/services.dart'
    show
        Clipboard,
        ClipboardData,
        MethodChannel,
        PlatformException,
        MissingPluginException;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
import '../calendar.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rust/api.dart';
import '../skill_links.dart';
import '../design/components/responsive_body.dart';

/// A14 导出「本月」账单月窗口（显式按账本 `monthStart` 计算）。
TimeWindow exportBillingMonthWindow(DateTime now, int monthStart) =>
    CalendarWindows.billingMonth(now, monthStart);

/// 本地日历日期 `YYYY-MM-DD`（用于导出副标题）。
String formatExportLocalDate(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final y = d.year.toString().padLeft(4, '0');
  final m = d.month.toString().padLeft(2, '0');
  final day = d.day.toString().padLeft(2, '0');
  return '$y-$m-$day';
}

/// 执行导出并在结束（成功 / 取消 / 失败 / 抛异常）后清理临时文件。
@visibleForTesting
Future<bool?> runExportWithTempCleanup({
  required Future<String> Function() exportTempFile,
  required Future<bool?> Function(String path) saveFile,
}) async {
  String? tmpPath;
  try {
    tmpPath = await exportTempFile();
    return await saveFile(tmpPath);
  } finally {
    final tmp = tmpPath;
    if (tmp != null && tmp.isNotEmpty) {
      try {
        final f = File(tmp);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
}

const int _photoMiB = 1024 * 1024;
const int _photoImportReserveBytes = 8 * _photoMiB + 32 * _photoMiB;
const MethodChannel _photoPlatformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

/// 导入前所需空间（仅 `photos/**` 解压字节 + 8 MiB 峰值 + 32 MiB 余量）。
@visibleForTesting
int requiredPhotoImportBytes(int totalUncompressedBytes) =>
    totalUncompressedBytes + _photoImportReserveBytes;

/// 确认页/调用实参与 probe 回显必须一致；否则 begin 前返回稳定错误码。
@visibleForTesting
String? photoExportTimestampMismatch({
  required int capturedExportedAtMs,
  required PhotoExportProbeDto probe,
  required int beginExportedAtMs,
}) {
  if (probe.exportedAtMs.toInt() != capturedExportedAtMs ||
      beginExportedAtMs != capturedExportedAtMs) {
    return 'PHOTO_EXPORT_ERR:exported_at_mismatch';
  }
  return null;
}

/// 导出跳过项整句；整行损坏时整体替换「第 K 张」片段。
@visibleForTesting
String photoExportSkipLineText(
  PhotoExportSkippedPhotoDto item,
  RstarStrings s,
) {
  final order = item.sourceOrder;
  final index = item.sourceIndex;
  final position = order != null
      ? s.photoExportNthPhoto(order.toInt())
      : index != null
      ? s.photoExportNthPhoto(index.toInt() + 1)
      : s.photoSupplementInvalidPosition;
  final rawKey = item.key.trim();
  final base = rawKey.isEmpty ? '' : rawKey.split(RegExp(r'[/\\]')).last.trim();
  final file = base.isEmpty ? s.photoExportUnknownFile : base;
  return s.photoExportSkipLine(
    item.dataRow.toInt(),
    position,
    file,
    s.photoExportReason(item.reason),
  );
}

/// 导出结果主文案：空账本由调用方拦截，这里区分零图、全跳过、正常/部分。
@visibleForTesting
String photoExportResultText(
  PhotoExportReportDto report,
  PhotoExportProbeDto probe,
  RstarStrings s,
) {
  final skipped =
      report.photosSkippedMissing.toInt() +
      report.photosSkippedUnsupported.toInt() +
      report.photosSkippedInvalid.toInt();
  if (skipped == 0 && probe.referencedPhotos.toInt() == 0) {
    return s.photoExportNoPhotos;
  }
  if (report.photosIncluded.toInt() == 0 && skipped > 0) {
    return s.photoExportAllSkipped(skipped);
  }
  return s.photoExportDone(report.photosIncluded.toInt());
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < _photoMiB) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / _photoMiB).toStringAsFixed(1)} MB';
}

String _volumeKey(String path) {
  final normalized = path.replaceAll('\\', '/');
  final drive = RegExp(r'^([A-Za-z]):/').firstMatch(normalized);
  if (drive != null) return drive.group(1)!.toLowerCase();
  if (normalized.startsWith('/')) {
    final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.length >= 2) return '/${parts[0]}/${parts[1]}';
    if (parts.isNotEmpty) return '/${parts.first}';
    return '/';
  }
  final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? normalized : parts.first;
}

bool _sameVolume(String a, String b) => _volumeKey(a) == _volumeKey(b);

bool _isImportTerminal(PhotoImportStateDto state) =>
    state == PhotoImportStateDto.done ||
    state == PhotoImportStateDto.failed ||
    state == PhotoImportStateDto.canceled;

bool _isExportTerminal(PhotoExportStateDto state) =>
    state == PhotoExportStateDto.done ||
    state == PhotoExportStateDto.failed ||
    state == PhotoExportStateDto.canceled;

int? _duplicateBatchId(Object error) {
  final message = errorText(error);
  final hash = RegExp(r'批次\s*#(\d+)').firstMatch(message);
  if (hash != null) return int.tryParse(hash.group(1)!);
  final code = RegExp(r'(?:CSV_ERR|XLSX_ERR):duplicate:\s*#?(\d+)')
      .firstMatch(message);
  return code == null ? null : int.tryParse(code.group(1)!);
}

/// 推荐导出文件名（账户初始化包）。
const String kAccountInitExportFileName = 'rstar-account-init-v1.csv';

String _firstErrorCode(String message) {
  final prefixed = RegExp(r'(?:CSV_ERR|XLSX_ERR|FX_ERR):([a-z0-9_]+)')
      .firstMatch(message);
  if (prefixed != null) return prefixed.group(1)!;
  final bare = RegExp(r'^\s*([a-z0-9_]+)(?::|\s|(?![a-z0-9_]))')
      .firstMatch(message);
  return bare?.group(1) ?? '';
}

bool _isVersionUnsupportedCode(String code) =>
    code == 'account_init_version_unsupported' ||
    code == 'standard_ledger_version_unsupported' ||
    code.endsWith('_version_unsupported');

String? _accountInitCodeText(String code, RstarStrings s) => switch (code) {
  'account_init_version_unsupported' ||
  'standard_ledger_version_unsupported' => s.accountInitErrVersionUnsupported,
  'account_export_duplicate_name' => s.accountInitErrExportDuplicateName,
  'account_export_foreign_currency' => s.accountInitErrExportForeignCurrency,
  'preflight_stale' => s.accountInitErrPreflightStale,
  'update_selection_invalid' => s.accountInitErrUpdateSelectionInvalid,
  'invalid_header' => s.accountInitErrInvalidHeader,
  'invalid_utf8' => s.accountInitErrInvalidUtf8,
  'too_many_rows' => s.accountInitErrTooManyRows,
  'invalid_csv' => s.accountInitErrInvalidCsv,
  'io' => s.accountInitErrIo,
  'currency_invalid' => s.accountInitErrCurrencyInvalid,
  'account_name_invalid' => s.accountInitErrNameInvalid,
  'account_dup_in_file' => s.accountInitErrDupInFile,
  'account_type_invalid' => s.accountInitErrTypeInvalid,
  'account_icon_too_long' => s.accountInitErrIconTooLong,
  'account_opening_invalid' => s.accountInitErrOpeningInvalid,
  'account_limit_invalid' => s.accountInitErrLimitInvalid,
  'account_billing_date_invalid' => s.accountInitErrBillingDateInvalid,
  'account_repay_date_invalid' => s.accountInitErrRepayDateInvalid,
  'account_field_not_allowed' => s.accountInitErrFieldNotAllowed,
  'include_in_net_invalid' => s.accountInitErrIncludeInNetInvalid,
  'account_ambiguous' => s.accountInitErrAmbiguous,
  'column_count' => s.accountInitErrColumnCount,
  _ => null,
};

/// 账户初始化行级问题短句；未知码回退后端脱敏说明或通用短句，不回显原始码。
@visibleForTesting
String accountInitIssueText(String code, String reason, RstarStrings s) {
  final raw = code.trim();
  final normalized = raw.contains(':') ? raw.split(':').last.trim() : raw;
  final mapped = _accountInitCodeText(normalized, s);
  if (mapped != null) return mapped;
  final trimmedReason = reason.trim();
  if (trimmedReason.isNotEmpty &&
      trimmedReason != raw &&
      trimmedReason != normalized) {
    return trimmedReason;
  }
  return s.accountInitErrGeneric;
}

/// 账户初始化预检/提交/导出异常短句；不把原始异常或路径透给用户。
@visibleForTesting
String accountInitErrorText(Object error, RstarStrings s, {String? fallback}) {
  final message = errorText(error);
  final code = _firstErrorCode(message);
  final mapped = _accountInitCodeText(code, s);
  if (mapped != null) return mapped;
  if (_isVersionUnsupportedCode(code) ||
      message.contains('version_unsupported')) {
    return s.accountInitErrVersionUnsupported;
  }
  if (message.contains('FX_ERR:')) return fxErrorText(error, s);
  return fallback ?? s.accountInitErrGeneric;
}

/// 标准表导入预检/提交异常短句：版本拒绝优先，其余沿用既有 userError 映射。
@visibleForTesting
String pageImportErrorText(Object error, RstarStrings s, {String? fallback}) {
  final message = errorText(error);
  final code = _firstErrorCode(message);
  if (_isVersionUnsupportedCode(code) ||
      message.contains('version_unsupported')) {
    return s.accountInitErrVersionUnsupported;
  }
  return userError(error, s, fallback: fallback);
}

/// v2 导出触发原因短句；未知码兜底通用短句，不回显原始码。
@visibleForTesting
String exportV2ReasonText(String code, RstarStrings s) => switch (code.trim()) {
  'v2_trigger_refund' => s.v2ReasonRefund,
  'v2_trigger_refund_diff' => s.v2ReasonRefundDiff,
  'v2_trigger_target_amount' => s.v2ReasonTargetAmount,
  'v2_trigger_combo' => s.v2ReasonCombo,
  'v2_trigger_due_date' => s.v2ReasonDueDate,
  'v2_trigger_fee_included' => s.v2ReasonFeeIncluded,
  'v2_trigger_import_key' => s.v2ReasonImportKey,
  'v2_trigger_is_reimburse' => s.v2ReasonIsReimburse,
  'v2_trigger_loan_role' => s.exportWarningLoanRoleCustom,
  _ => s.exportV2ReasonUnknown,
};

/// 导出预检 warning 短句；未知码兜底通用短句，不回显原始码。
@visibleForTesting
String exportWarningText(String code, RstarStrings s) => switch (code.trim()) {
  'export_transfer_category_ignored' => s.exportWarningTransferCategoryIgnored,
  'export_category_missing' => s.exportWarningCategoryMissing,
  'export_import_key_plaintext_omitted' =>
    s.exportWarningImportKeyPlaintextOmitted,
  'export_refund_group_out_of_scope' => s.exportWarningRefundGroupOutOfScope,
  'v2_trigger_loan_role' => s.exportWarningLoanRoleCustom,
  _ => s.exportWarningUnknown,
};

bool _isPhotoErrorCode(Object error, String code) =>
    errorText(error).contains('PHOTO_PKG_ERR:$code') ||
    errorText(error).contains('PHOTO_EXPORT_ERR:$code');

Future<bool?> _saveFileAsTriState(String srcPath, String name) async {
  try {
    return await _photoPlatformChannel.invokeMethod<bool>(
          'saveFileAs',
          <String, Object?>{'srcPath': srcPath, 'name': name},
        ) ??
        false;
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// 图文包 UI 依赖；生产默认走真实 bridge/平台通道，测试可替换单点回调。
class PhotoPackageGateway {
  const PhotoPackageGateway({
    this.openDbFn,
    this.listBatchesFn,
    this.refreshPhotoCacheFn,
    this.storageFreeBytesFn,
    this.saveFileAsFn,
    this.tempDirFn,
    this.photoRootFn,
    this.importProbeFn,
    this.importBeginFn,
    this.importPollFn,
    this.importCancelFn,
    this.exportProbeFn,
    this.exportBeginFn,
    this.exportPollFn,
    this.exportCancelFn,
    this.listSupplementsFn,
    this.undoSupplementFn,
    this.cleanupOrphansFn,
    this.nowMsFn,
    this.utcOffsetMsFn,
    this.pickFileFn,
    this.importPreflightFn,
    this.importCommitSkippingFn,
    this.importCommitWithPlanFn,
    this.backupDirFn,
    this.exportCsvFn,
    this.exportXlsxFn,
    this.accountInitPreflightFn,
    this.accountInitCommitFn,
    this.accountInitExportFn,
  });

  final Future<AppInfo> Function()? openDbFn;
  final Future<List<ImportBatchDto>> Function(int bookId, int limit)?
  listBatchesFn;
  final Future<void> Function()? refreshPhotoCacheFn;
  final Future<int?> Function(String path)? storageFreeBytesFn;
  final Future<bool?> Function(String path, String name)? saveFileAsFn;
  final Future<String> Function()? tempDirFn;
  final Future<String> Function()? photoRootFn;
  final Future<PhotoImportProbeDto> Function(String path)? importProbeFn;
  final Future<PhotoImportSessionDto> Function({
    required String path,
    required String sourceFileName,
    required String photoRoot,
    required int nowMs,
    required int utcOffsetMs,
    required bool allowDuplicate,
    required PhotoImportModeDto mode,
    required int availableBytes,
  })?
  importBeginFn;
  final Future<PhotoImportProgressDto> Function(int sessionId)? importPollFn;
  final Future<bool> Function(int sessionId)? importCancelFn;
  final Future<PhotoExportProbeDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  })?
  exportProbeFn;
  final Future<PhotoExportSessionDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
    required String photoRoot,
    required String outPath,
    required int availableBytes,
  })?
  exportBeginFn;
  final Future<PhotoExportProgressDto> Function(int sessionId)? exportPollFn;
  final Future<bool> Function(int sessionId)? exportCancelFn;
  final Future<List<PhotoSupplementDto>> Function(int batchId)?
  listSupplementsFn;
  final Future<PhotoImportUndoReportDto> Function(int supplementId, int nowMs)?
  undoSupplementFn;
  final Future<int> Function()? cleanupOrphansFn;
  final int Function()? nowMsFn;
  final int Function()? utcOffsetMsFn;
  final Future<PickedFile> Function()? pickFileFn;
  final Future<ImportPreflightDto> Function({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
  })?
  importPreflightFn;
  final Future<ImportReportDto> Function({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
    bool? allowDuplicate,
    required String expectedSourceSha256,
    required Int64List skippedLines,
  })?
  importCommitSkippingFn;
  final Future<ImportPlanCommitDto> Function({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
    bool? allowDuplicate,
    required String expectedSourceSha256,
    required List<ImportItemResolutionDto> itemResolutions,
    required Int64List skippedLines,
  })?
  importCommitWithPlanFn;
  final Future<String> Function()? backupDirFn;
  final Future<CsvExportDto> Function({
    required String dir,
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  })?
  exportCsvFn;
  final Future<ExportFileDto> Function({
    required String dir,
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  })?
  exportXlsxFn;
  final Future<AccountInitPreflightDto> Function(String path)?
  accountInitPreflightFn;
  final Future<AccountInitReportDto> Function({
    required String path,
    required String expectedSourceSha256,
    required List<String> updateExistingNames,
  })?
  accountInitCommitFn;
  final Future<AccountInitExportDto> Function({
    required String dir,
    required int bookId,
  })?
  accountInitExportFn;

  Future<AppInfo> openDb() => openDbFn?.call() ?? ensureDb();

  Future<PickedFile> pickFile() =>
      pickFileFn?.call() ?? PlatformChannel.pickFile();

  Future<ImportPreflightDto> preflightImport({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
  }) =>
      importPreflightFn?.call(
        path: path,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
      ) ??
      importPreflight(path: path, nowMs: nowMs, utcOffsetMs: utcOffsetMs);

  Future<ImportReportDto> commitImportSkipping({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
    bool? allowDuplicate,
    required String expectedSourceSha256,
    required Int64List skippedLines,
  }) =>
      importCommitSkippingFn?.call(
        path: path,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        expectedSourceSha256: expectedSourceSha256,
        skippedLines: skippedLines,
      ) ??
      importCommitSkipping(
        path: path,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        expectedSourceSha256: expectedSourceSha256,
        skippedLines: skippedLines,
      );

  Future<ImportPlanCommitDto> commitImportWithPlan({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
    bool? allowDuplicate,
    required String expectedSourceSha256,
    required List<ImportItemResolutionDto> itemResolutions,
    required Int64List skippedLines,
  }) =>
      importCommitWithPlanFn?.call(
        path: path,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        expectedSourceSha256: expectedSourceSha256,
        itemResolutions: itemResolutions,
        skippedLines: skippedLines,
      ) ??
      importCommitWithPlan(
        path: path,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        expectedSourceSha256: expectedSourceSha256,
        itemResolutions: itemResolutions,
        skippedLines: skippedLines,
      );

  Future<String> backupDir() async =>
      backupDirFn != null ? backupDirFn!() : BackupService.backupDir();

  Future<CsvExportDto> exportCsvFile({
    required String dir,
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) =>
      exportCsvFn?.call(
        dir: dir,
        bookId: bookId,
        startMs: startMs,
        endMs: endMs,
        utcOffsetMs: utcOffsetMs,
      ) ??
      exportCsv(
        dir: dir,
        bookId: bookId,
        startMs: startMs,
        endMs: endMs,
        utcOffsetMs: utcOffsetMs,
      );

  Future<ExportFileDto> exportXlsxFile({
    required String dir,
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) =>
      exportXlsxFn?.call(
        dir: dir,
        bookId: bookId,
        startMs: startMs,
        endMs: endMs,
        utcOffsetMs: utcOffsetMs,
      ) ??
      exportXlsx(
        dir: dir,
        bookId: bookId,
        startMs: startMs,
        endMs: endMs,
        utcOffsetMs: utcOffsetMs,
      );

  Future<AccountInitPreflightDto> preflightAccountInit({
    required String path,
  }) => accountInitPreflightFn?.call(path) ?? accountInitPreflight(path: path);

  Future<AccountInitReportDto> commitAccountInit({
    required String path,
    required String expectedSourceSha256,
    required List<String> updateExistingNames,
  }) =>
      accountInitCommitFn?.call(
        path: path,
        expectedSourceSha256: expectedSourceSha256,
        updateExistingNames: updateExistingNames,
      ) ??
      accountInitCommit(
        path: path,
        expectedSourceSha256: expectedSourceSha256,
        updateExistingNames: updateExistingNames,
      );

  Future<AccountInitExportDto> exportAccountInit({
    required String dir,
    required int bookId,
  }) =>
      accountInitExportFn?.call(dir: dir, bookId: bookId) ??
      accountInitExport(dir: dir, bookId: bookId);

  Future<List<ImportBatchDto>> listBatches(int bookId, int limit) =>
      listBatchesFn?.call(bookId, limit) ??
      listImportBatches(bookId: bookId, limit: limit);

  Future<void> refreshPhotoCache() =>
      refreshPhotoCacheFn?.call() ?? refreshPhotoPathCacheFromPlatform();

  Future<int?> storageFreeBytes(String path) =>
      storageFreeBytesFn?.call(path) ?? PlatformChannel.storageFreeBytes(path);

  Future<bool?> saveFileAs(String path, String name) =>
      saveFileAsFn?.call(path, name) ?? _saveFileAsTriState(path, name);

  Future<String> tempDir() async =>
      tempDirFn != null ? tempDirFn!() : (await getTemporaryDirectory()).path;

  Future<String> photoRoot() async => photoRootFn != null
      ? photoRootFn!()
      : '${(await getApplicationSupportDirectory()).path}/$photoRootName';

  Future<PhotoImportProbeDto> importProbe(String path) =>
      importProbeFn?.call(path) ?? photoImportProbe(path: path);

  Future<PhotoImportSessionDto> importBegin({
    required String path,
    required String sourceFileName,
    required String photoRoot,
    required int nowMs,
    required int utcOffsetMs,
    required bool allowDuplicate,
    required PhotoImportModeDto mode,
    required int availableBytes,
  }) =>
      importBeginFn?.call(
        path: path,
        sourceFileName: sourceFileName,
        photoRoot: photoRoot,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        mode: mode,
        availableBytes: availableBytes,
      ) ??
      photoImportBegin(
        path: path,
        sourceFileName: sourceFileName,
        photoRoot: photoRoot,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        mode: mode,
        availableBytes: availableBytes,
      );

  Future<PhotoImportProgressDto> importPoll(int sessionId) =>
      importPollFn?.call(sessionId) ?? photoImportPoll(sessionId: sessionId);

  Future<bool> importCancel(int sessionId) =>
      importCancelFn?.call(sessionId) ??
      photoImportCancel(sessionId: sessionId);

  Future<PhotoExportProbeDto> exportProbe({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  }) =>
      exportProbeFn?.call(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
      ) ??
      photoExportProbe(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
      );

  Future<PhotoExportSessionDto> exportBegin({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
    required String photoRoot,
    required String outPath,
    required int availableBytes,
  }) =>
      exportBeginFn?.call(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
        photoRoot: photoRoot,
        outPath: outPath,
        availableBytes: availableBytes,
      ) ??
      photoExportBegin(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
        photoRoot: photoRoot,
        outPath: outPath,
        availableBytes: availableBytes,
      );

  Future<PhotoExportProgressDto> exportPoll(int sessionId) =>
      exportPollFn?.call(sessionId) ?? photoExportPoll(sessionId: sessionId);

  Future<bool> exportCancel(int sessionId) =>
      exportCancelFn?.call(sessionId) ??
      photoExportCancel(sessionId: sessionId);

  Future<List<PhotoSupplementDto>> listSupplements(int batchId) =>
      listSupplementsFn?.call(batchId) ??
      listPhotoSupplements(batchId: batchId);

  Future<PhotoImportUndoReportDto> undoSupplement(
    int supplementId,
    int nowMs,
  ) =>
      undoSupplementFn?.call(supplementId, nowMs) ??
      undoPhotoSupplement(supplementId: supplementId, nowMs: nowMs);

  Future<int> cleanupOrphans() =>
      cleanupOrphansFn?.call() ??
      (() async {
        final root = await photoRoot();
        final removed = await cleanupPhotoImportOrphans(
          photoRoot: root,
          nowMs: nowMs(),
        );
        return removed.toInt();
      })();

  int nowMs() => nowMsFn?.call() ?? DateTime.now().millisecondsSinceEpoch;

  int utcOffsetMs() =>
      utcOffsetMsFn?.call() ?? DateTime.now().timeZoneOffset.inMilliseconds;
}

/// 账单导入与导出页。
class ImportExportPage extends StatefulWidget {
  /// 创建导入导出页。
  const ImportExportPage({
    super.key,
    this.gateway,
    this.skillLinks = kSkillDownloadLinks,
    this.copySkillLink,
  });

  /// 测试/特殊环境可替换的图文包依赖；null 时使用生产 bridge 与平台通道。
  final PhotoPackageGateway? gateway;

  /// Skill 入口链接；生产使用集中常量，测试可注入空置或已填链接。
  final List<SkillDownloadLink> skillLinks;

  /// 测试可替换的剪贴板写入；null 时使用系统剪贴板。
  final SkillLinkCopier? copySkillLink;

  @override
  State<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends State<ImportExportPage> {
  PhotoPackageGateway get _g => widget.gateway ?? const PhotoPackageGateway();

  bool _busy = false;
  String? _running;
  String? _importName;
  ImportReportDto? _importReport;
  int _importCreatedAccounts = 0;
  int _importCreatedGroups = 0;
  int _importCreatedCategories = 0;
  int _importCreatedMembers = 0;
  _StandardImportState? _standardImport;
  _AccountInitState? _accountInit;
  AccountInitReportDto? _accountInitResult;
  String? _accountInitResultName;
  _ExportNotice? _exportNotice;
  List<ImportBatchDto> _batches = const <ImportBatchDto>[];
  String? _error;
  String? _errorDiagnostic;
  VoidCallback? _retry;
  bool _showExport = false;
  final ScrollController _scrollController = ScrollController();

  bool _photoImportProbing = false;
  int _photoImportToken = 0;
  int? _photoImportSessionId;
  PhotoImportProgressDto? _photoImportProgress;
  PhotoImportReportDto? _photoImportReport;
  String? _photoImportSourceName;
  _PhotoImportTargetInfo? _photoImportTarget;
  int? _photoImportUndoneSupplementId;
  String? _photoImportUndoMessage;
  String? _photoImportDiagnostic;
  String? _photoImportNotice;

  PhotoExportProbeDto? _photoExportProbe;
  int? _photoExportExportedAtMs;
  int? _photoExportSessionId;
  PhotoExportProgressDto? _photoExportProgress;
  PhotoExportReportDto? _photoExportReport;
  String? _photoExportTempPath;
  bool? _photoExportSaved;
  String? _photoExportNotice;
  String? _photoExportOutPath;

  @override
  void initState() {
    super.initState();
    _loadBatches();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    final standard = _standardImport;
    _standardImport = null;
    if (standard != null) {
      _cleanupCacheCopy(standard.path, standard.cacheCopy);
      for (final choice in standard.choices) {
        choice.dispose();
      }
    }
    final accountInit = _accountInit;
    _accountInit = null;
    if (accountInit != null) {
      _cleanupCacheCopy(accountInit.path, accountInit.cacheCopy);
    }
    final importId = _photoImportSessionId;
    if (importId != null) {
      unawaited(_g.importCancel(importId).catchError((_) => false));
    }
    final exportId = _photoExportSessionId;
    if (exportId != null) {
      unawaited(_g.exportCancel(exportId).catchError((_) => false));
    }
    final temp = _photoExportTempPath;
    _photoExportTempPath = null;
    if (temp != null && temp.isNotEmpty) {
      unawaited(_deletePhotoExportTempFiles(temp));
    }
    super.dispose();
  }

  Future<void> _loadBatches() async {
    try {
      final info = await _g.openDb();
      final batches = await _g.listBatches(info.bookId.toInt(), 20);
      if (!mounted) return;
      setState(() {
        _batches = batches;
      });
    } catch (_) {
      // 批次列表失败不阻塞导入导出主流程。
    }
  }

  Future<void> _undoBatch(ImportBatchDto batch) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.undoImport),
        content: Text(s.undoImportConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.undoImport),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await undoImportBatch(batchId: batch.id);
      await _loadBatches();
      if (!mounted) return;
      _toast(s.batchUndone);
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.deleteFailed));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _revealError() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (_scrollController.offset <= 0) return;
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  int get _offsetMs => DateTime.now().timeZoneOffset.inMilliseconds;

  TimeWindow _monthWindow(int monthStart) =>
      exportBillingMonthWindow(DateTime.now(), monthStart);

  (int, int) _yearWindow() {
    final now = DateTime.now();
    return (
      DateTime(now.year).millisecondsSinceEpoch,
      DateTime(now.year + 1).millisecondsSinceEpoch,
    );
  }

  String _fileNameOf(String path) {
    final parts = path.split(RegExp(r'[/\\]'));
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _exportCsv() async {
    if (_busy) return;
    final s = stringsOf(context);
    final picked = await _pickExportRange(s.exportCsvTitle);
    if (picked == null || !mounted) return;
    final (rangeKind, start, end) = picked;
    setState(() {
      _busy = true;
      _running = s.exportCsvTitle;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _exportNotice = null;
    });
    try {
      final info = await _g.openDb();
      final dir = await _g.backupDir();
      final rangeLabel = switch (rangeKind) {
        0 => s.exportRangeMonth,
        1 => s.exportRangeYear,
        3 => s.exportRangeCustom,
        _ => s.exportRangeAll,
      };
      final suggested =
          '${s.appName}-$rangeLabel-${DateTime.now().millisecondsSinceEpoch}.csv';
      var rows = 0;
      CsvExportDto? resultDto;
      final saved = await runExportWithTempCleanup(
        exportTempFile: () async {
          final result = await _g.exportCsvFile(
            dir: dir,
            bookId: info.bookId.toInt(),
            startMs: start,
            endMs: end,
            utcOffsetMs: _offsetMs,
          );
          resultDto = result;
          rows = result.rows.toInt();
          return result.path;
        },
        saveFile: (path) => _g.saveFileAs(path, suggested),
      );
      if (!mounted) return;
      if (saved == true && resultDto != null) {
        final notice = _ExportNotice.fromCsv(resultDto!, suggested);
        if (notice.hasNotice) {
          setState(() {
            _exportNotice = notice;
          });
        }
      }
      _toast(
        saved == true
            ? s.exportCsvDone(rows)
            : saved == false
            ? s.exportCancelled
            : s.backupSaveFailed,
      );
    } catch (e) {
      if (!mounted) return;
      final message = userError(e, s);
      setState(() {
        _error = message;
        _retry = _exportCsv;
        _exportNotice = null;
      });
      _revealError();
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _exportXlsx() async {
    if (_busy) return;
    final s = stringsOf(context);
    final picked = await _pickExportRange(s.exportXlsxTitle);
    if (picked == null || !mounted) return;
    final (_, start, end) = picked;
    setState(() {
      _busy = true;
      _running = s.exportXlsxTitle;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _exportNotice = null;
    });
    try {
      final info = await _g.openDb();
      final dir = await _g.backupDir();
      final suggested =
          '${s.appName}-${DateTime.now().millisecondsSinceEpoch}.xlsx';
      var rows = 0;
      ExportFileDto? resultDto;
      final saved = await runExportWithTempCleanup(
        exportTempFile: () async {
          final result = await _g.exportXlsxFile(
            dir: dir,
            bookId: info.bookId.toInt(),
            startMs: start,
            endMs: end,
            utcOffsetMs: _offsetMs,
          );
          resultDto = result;
          rows = result.rows.toInt();
          return result.path;
        },
        saveFile: (path) => _g.saveFileAs(path, suggested),
      );
      if (!mounted) return;
      if (saved == true && resultDto != null) {
        final notice = _ExportNotice.fromXlsx(resultDto!, suggested);
        if (notice.hasNotice) {
          setState(() {
            _exportNotice = notice;
          });
        }
      }
      _toast(
        saved == true
            ? s.exportCsvDone(rows)
            : saved == false
            ? s.exportCancelled
            : s.backupSaveFailed,
      );
    } catch (e) {
      if (!mounted) return;
      final message = userError(e, s);
      setState(() {
        _error = message;
        _retry = _exportXlsx;
        _exportNotice = null;
      });
      _revealError();
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<(int, int, int)?> _pickExportRange(String title) async {
    final s = stringsOf(context);
    var monthStart = 1;
    try {
      final info = await _g.openDb();
      monthStart = info.monthStart;
    } catch (_) {
      // 未打开 DB 时回退自然月 1 日，避免弹层阻塞。
    }
    if (!mounted) return null;
    final monthWin = _monthWindow(monthStart);
    final monthSubtitle = s.exportRangeMonthSubtitle(
      formatExportLocalDate(monthWin.startMs),
      formatExportLocalDate(monthWin.endMs - 1),
    );
    final picked = await PickerSheet.show<int>(
      context: context,
      title: title,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.calendar_month_outlined,
            title: s.exportRangeMonth,
            subtitle: monthSubtitle,
            onTap: () => Navigator.of(context).pop<int>(0),
          ),
          GroupedListTile(
            icon: Icons.calendar_today_outlined,
            title: s.exportRangeYear,
            onTap: () => Navigator.of(context).pop<int>(1),
          ),
          GroupedListTile(
            icon: Icons.all_inbox_outlined,
            title: s.exportRangeAll,
            onTap: () => Navigator.of(context).pop<int>(2),
          ),
          GroupedListTile(
            icon: Icons.date_range_outlined,
            title: s.exportRangeCustom,
            onTap: () => Navigator.of(context).pop<int>(3),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return null;
    if (picked == 0) {
      return (picked, monthWin.startMs, monthWin.endMs);
    }
    if (picked == 1) {
      final (start, end) = _yearWindow();
      return (picked, start, end);
    }
    if (picked == 3) {
      final range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2000),
        lastDate: DateTime.now().add(const Duration(days: 1)),
      );
      if (range == null || !mounted) return null;
      return (
        picked,
        DateTime(
          range.start.year,
          range.start.month,
          range.start.day,
        ).millisecondsSinceEpoch,
        DateTime(
          range.end.year,
          range.end.month,
          range.end.day + 1,
        ).millisecondsSinceEpoch,
      );
    }
    return (picked, 0, 0);
  }

  Future<void> _importStandard() async {
    if (_busy || _standardImport != null) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.importPreflightChecking;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
    });
    String? pickedPath;
    var pickedCacheCopy = false;
    try {
      final picked = await _g.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      pickedCacheCopy = picked.cacheCopy;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      final preflight = await _g.preflightImport(
        path: path,
        nowMs: _g.nowMs(),
        utcOffsetMs: _g.utcOffsetMs(),
      );
      if (!mounted) return;
      _clearStandardImport();
      setState(() {
        _importName = name;
        _importReport = null;
        _resetImportCreated();
        _standardImport = _StandardImportState(
          path: path,
          displayName: name,
          cacheCopy: pickedCacheCopy,
          preflight: preflight,
        );
      });
      pickedPath = null;
      pickedCacheCopy = false;
    } catch (e) {
      if (!mounted) return;
      final message = pageImportErrorText(e, s, fallback: s.importExportFailed);
      setState(() {
        _error = message;
        _errorDiagnostic = null;
        _retry = _importStandard;
      });
      _revealError();
    } finally {
      _cleanupCacheCopy(pickedPath, pickedCacheCopy);
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _repreflightStandard() async {
    final st = _standardImport;
    if (st == null || st.submitting || _busy) return;
    final s = stringsOf(context);
    final path = st.path;
    final name = st.displayName;
    final cacheCopy = st.cacheCopy;
    setState(() {
      _busy = true;
      _running = s.importPreflightChecking;
    });
    try {
      final preflight = await _g.preflightImport(
        path: path,
        nowMs: _g.nowMs(),
        utcOffsetMs: _g.utcOffsetMs(),
      );
      if (!mounted) return;
      _clearStandardImport();
      setState(() {
        _importName = name;
        _importReport = null;
        _resetImportCreated();
        _standardImport = _StandardImportState(
          path: path,
          displayName: name,
          cacheCopy: cacheCopy,
          preflight: preflight,
        );
      });
    } catch (e) {
      if (!mounted) return;
      final message = pageImportErrorText(e, s, fallback: s.importExportFailed);
      setState(() {
        st.error = message;
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  void _cancelStandardImport() {
    final st = _standardImport;
    if (st == null || st.submitting) return;
    _cleanupCacheCopy(st.path, st.cacheCopy);
    _clearStandardImport();
    if (mounted) setState(() {});
  }

  void _clearStandardImport() {
    final old = _standardImport;
    _standardImport = null;
    if (old == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final choice in old.choices) {
        choice.dispose();
      }
    });
  }

  Future<void> _importAccountInit() async {
    if (_busy || _standardImport != null || _accountInit != null) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.accountInitChecking;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _accountInitResult = null;
      _accountInitResultName = null;
    });
    String? pickedPath;
    var pickedCacheCopy = false;
    try {
      final picked = await _g.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      pickedCacheCopy = picked.cacheCopy;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      final preflight = await _g.preflightAccountInit(path: path);
      if (!mounted) return;
      _clearAccountInit();
      setState(() {
        _accountInit = _AccountInitState(
          path: path,
          displayName: name,
          cacheCopy: pickedCacheCopy,
          preflight: preflight,
        );
      });
      pickedPath = null;
      pickedCacheCopy = false;
    } catch (e) {
      if (!mounted) return;
      final message = accountInitErrorText(e, s);
      setState(() {
        _error = message;
        _errorDiagnostic = null;
        _retry = _importAccountInit;
      });
      _revealError();
    } finally {
      _cleanupCacheCopy(pickedPath, pickedCacheCopy);
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _repreflightAccountInit() async {
    final st = _accountInit;
    if (st == null || st.submitting || _busy) return;
    final s = stringsOf(context);
    final path = st.path;
    final name = st.displayName;
    final cacheCopy = st.cacheCopy;
    setState(() {
      _busy = true;
      _running = s.accountInitChecking;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
    });
    try {
      final preflight = await _g.preflightAccountInit(path: path);
      if (!mounted) return;
      _clearAccountInit();
      setState(() {
        _accountInit = _AccountInitState(
          path: path,
          displayName: name,
          cacheCopy: cacheCopy,
          preflight: preflight,
        );
      });
    } catch (e) {
      if (!mounted) return;
      final message = accountInitErrorText(e, s);
      setState(() {
        st.error = message;
        st.errorIssues = const <CsvRowIssueDto>[];
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  void _cancelAccountInit() {
    final st = _accountInit;
    if (st == null || st.submitting) return;
    _cleanupCacheCopy(st.path, st.cacheCopy);
    _clearAccountInit();
    if (mounted) setState(() {});
  }

  void _clearAccountInit() {
    _accountInit = null;
  }

  bool _canSubmitAccountInit(RstarStrings s, _AccountInitState st) {
    if (st.submitting || _busy || st.error != null) return false;
    final pre = st.preflight;
    if (!st.targetConfirmed) return false;
    if (pre.invalidRows.toInt() > 0) return false;
    if (pre.total.toInt() <= 0 || pre.items.isEmpty) return false;
    return true;
  }

  List<String> _selectedAccountInitUpdates(_AccountInitState st) {
    final picked = <String>{};
    final out = <String>[];
    for (final item in st.preflight.items) {
      if (item.action != AccountInitActionDto.updateCandidate) continue;
      final name = item.name.trim();
      if (name.isEmpty || !st.selectedUpdateNames.contains(name)) continue;
      if (picked.add(name)) out.add(name);
    }
    return out;
  }

  Future<void> _submitAccountInit() async {
    final st = _accountInit;
    if (st == null) return;
    final s = stringsOf(context);
    if (st.submitting || !_canSubmitAccountInit(s, st)) return;
    setState(() {
      st.submitting = true;
      st.error = null;
      st.errorIssues = const <CsvRowIssueDto>[];
      _busy = true;
      _running = s.accountInitApplying;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
    });
    final path = st.path;
    final cacheCopy = st.cacheCopy;
    final displayName = st.displayName;
    final expectedSha = st.preflight.sourceSha256;
    final updates = _selectedAccountInitUpdates(st);
    try {
      final report = await _g.commitAccountInit(
        path: path,
        expectedSourceSha256: expectedSha,
        updateExistingNames: updates,
      );
      if (!mounted) return;
      if (report.invalidRows.toInt() > 0) {
        setState(() {
          st.submitting = false;
          st.error = s.accountInitRejected;
          st.errorIssues = report.issues;
          _busy = false;
          _running = null;
        });
        return;
      }
      _cleanupCacheCopy(path, cacheCopy);
      if (_accountInit == st) _clearAccountInit();
      setState(() {
        _accountInitResult = report;
        _accountInitResultName = displayName;
        _busy = false;
        _running = null;
      });
      _toast(
        s.accountInitDone(
          report.created.toInt(),
          report.updated.toInt(),
          report.kept.toInt(),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final message = accountInitErrorText(e, s);
      setState(() {
        st.submitting = false;
        st.error = message;
        st.errorIssues = const <CsvRowIssueDto>[];
        _busy = false;
        _running = null;
      });
    }
  }

  void _dismissAccountInitResult() {
    if (mounted) {
      setState(() {
        _accountInitResult = null;
        _accountInitResultName = null;
      });
    }
  }

  Future<void> _exportAccountInit() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.accountInitExporting;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
    });
    try {
      final info = await _g.openDb();
      final dir = await _g.backupDir();
      var accounts = 0;
      final saved = await runExportWithTempCleanup(
        exportTempFile: () async {
          final result = await _g.exportAccountInit(
            dir: dir,
            bookId: info.bookId.toInt(),
          );
          accounts = result.accounts.toInt();
          return result.path;
        },
        saveFile: (path) => _g.saveFileAs(path, kAccountInitExportFileName),
      );
      if (!mounted) return;
      if (saved == true) {
        _toast(s.accountInitExportDone(accounts));
      } else if (saved == false) {
        _toast(s.exportCancelled);
      } else {
        _toast(s.backupSaveFailed);
      }
    } catch (e) {
      if (!mounted) return;
      final message = accountInitErrorText(
        e,
        s,
        fallback: s.accountInitExportFailed,
      );
      setState(() {
        _error = message;
        _errorDiagnostic = null;
        _retry = _exportAccountInit;
      });
      _revealError();
      _toast(message);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  void _resetImportCreated() {
    _importCreatedAccounts = 0;
    _importCreatedGroups = 0;
    _importCreatedCategories = 0;
    _importCreatedMembers = 0;
  }

  void _cleanupCacheCopy(String? path, bool cacheCopy) {
    if (path == null || !cacheCopy || path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  Future<void> _copyText(
    String text,
    RstarStrings s, {
    String? copiedToast,
  }) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      _toast(copiedToast ?? s.importReportCopied);
    } catch (_) {
      if (!mounted) return;
      _toast(s.importCopyFailed);
    }
  }

  void _copyError(RstarStrings s, String? message) {
    if (message == null) return;
    final text = _isBareErrorText(s, message)
        ? message
        : '${s.importExportFailed}：$message';
    unawaited(_copyText(text, s));
  }

  bool _isBareErrorText(RstarStrings s, String message) =>
      message == s.accountInitErrVersionUnsupported ||
      message == s.accountInitErrExportDuplicateName ||
      message == s.accountInitErrExportForeignCurrency ||
      message == s.accountInitExportFailed ||
      message == s.accountInitErrPreflightStale ||
      message == s.accountInitErrUpdateSelectionInvalid ||
      message == s.accountInitErrInvalidHeader ||
      message == s.accountInitErrInvalidUtf8 ||
      message == s.accountInitErrTooManyRows ||
      message == s.accountInitErrInvalidCsv ||
      message == s.accountInitErrIo ||
      message == s.accountInitErrNameInvalid ||
      message == s.accountInitErrDupInFile ||
      message == s.accountInitErrTypeInvalid ||
      message == s.accountInitErrIconTooLong ||
      message == s.accountInitErrCurrencyInvalid ||
      message == s.accountInitErrOpeningInvalid ||
      message == s.accountInitErrLimitInvalid ||
      message == s.accountInitErrBillingDateInvalid ||
      message == s.accountInitErrRepayDateInvalid ||
      message == s.accountInitErrFieldNotAllowed ||
      message == s.accountInitErrIncludeInNetInvalid ||
      message == s.accountInitErrAmbiguous ||
      message == s.accountInitErrColumnCount ||
      message == s.accountInitErrGeneric;

  void _copyPreflightError(RstarStrings s, _StandardImportState st) {
    final message = st.error;
    if (message == null) return;
    unawaited(_copyText('${s.importPreflightTitle}：$message', s));
  }

  String _preflightCopyText(RstarStrings s, _StandardImportState st) {
    final pre = st.preflight;
    final b = StringBuffer()
      ..writeln(s.importPreflightReportTitle)
      ..writeln(s.importPreflightTargetBook(pre.bookName))
      ..writeln('${s.importResultFile}: ${st.displayName}')
      ..writeln(s.importPreflightFormat(pre.formatVersion))
      ..writeln(s.importPreflightTotal(pre.total.toInt()))
      ..writeln(s.importPreflightValid(pre.validRows.toInt()))
      ..writeln(s.importPreflightNeedsMapping(pre.needsMappingRows.toInt()))
      ..writeln(s.importPreflightInvalid(pre.invalidRows.toInt()));
    if (pre.duplicateBatchId.toInt() != 0) {
      b.writeln(s.importDuplicateBatch(pre.duplicateBatchId.toInt()));
    }
    final issues = <CsvRowIssueDto>[...pre.issues]
      ..sort((a, b) => a.line.toInt().compareTo(b.line.toInt()));
    for (final issue in issues) {
      b.writeln(
        s.importIssueLine(
          issue.line.toInt(),
          s.csvRowIssueText(issue.code.isNotEmpty ? issue.code : issue.reason),
        ),
      );
    }
    if (pre.missingItems.isNotEmpty) {
      b.writeln(s.importMissingCount(pre.missingItems.length));
    }
    return b.toString().trim();
  }

  String _resultCopyText(RstarStrings s, ImportReportDto report) {
    final b = StringBuffer()
      ..writeln(s.importResultTitle)
      ..writeln(s.importTotalRows(report.total.toInt()))
      ..writeln(s.importImportedRows(report.imported.toInt()))
      ..writeln(s.importSkippedRows(report.skipped.toInt()));
    if (report.batchId.toInt() > 0) {
      b.writeln(s.importBatchId(report.batchId.toInt()));
    }
    final created = s.importCreatedSummary(
      _importCreatedAccounts,
      _importCreatedGroups,
      _importCreatedCategories,
      _importCreatedMembers,
    );
    if (created.isNotEmpty) b.writeln(created);
    final issues = <CsvRowIssueDto>[...report.issues]
      ..sort((a, b) => a.line.toInt().compareTo(b.line.toInt()));
    for (final issue in issues) {
      b.writeln(
        s.importIssueLine(
          issue.line.toInt(),
          s.csvRowIssueText(issue.code.isNotEmpty ? issue.code : issue.reason),
        ),
      );
    }
    return b.toString().trim();
  }

  bool _categoryCreateNameDuplicated(_StandardImportState st, int index) {
    final choice = st.choices[index];
    final item = choice.item;
    if (item.kind != 'category' || choice.action != 'create') return false;
    final name = choice.nameController.text.trim();
    if (name.isEmpty) return false;
    final detailType = item.detailType.toInt();
    for (var i = 0; i < st.choices.length; i++) {
      if (i == index) continue;
      final other = st.choices[i];
      if (other.action != 'create' || other.item.kind != 'category') continue;
      if (other.item.detailType.toInt() != detailType) continue;
      if (other.nameController.text.trim() == name) return true;
    }
    return false;
  }

  String? _missingChoiceError(
    RstarStrings s,
    _StandardImportState st,
    int index,
  ) {
    final choice = st.choices[index];
    final item = choice.item;
    if (choice.action != 'create') return null;
    if (item.kind == 'currency' || item.ambiguous) return null;
    final name = choice.nameController.text.trim();
    if (name.isEmpty) return s.enterName;
    if (item.kind == 'category' &&
        (item.nameConflict || item.conflictingParentGroups.isNotEmpty) &&
        name == item.name.trim()) {
      return s.importConflictNameRequired;
    }
    if (item.kind == 'category' && _categoryCreateNameDuplicated(st, index)) {
      return s.importConflictCreateNameDuplicate;
    }
    return null;
  }

  bool _allBadRowsCovered(_StandardImportState st) {
    final pre = st.preflight;
    final mandatoryIndexes = <int>[];
    final mandatoryLines = <int>{};
    for (var i = 0; i < pre.groups.length; i++) {
      final group = pre.groups[i];
      if (!group.hasInvalidLine) continue;
      mandatoryIndexes.add(i);
      for (final line in group.lines) {
        mandatoryLines.add(line.toInt());
      }
    }
    final standalone = pre.issues
        .where((issue) => !mandatoryLines.contains(issue.line.toInt()))
        .toList();
    if (pre.invalidRows.toInt() <= 0 &&
        mandatoryIndexes.isEmpty &&
        standalone.isEmpty) {
      return true;
    }
    if (pre.invalidRows.toInt() > 0 &&
        mandatoryIndexes.isEmpty &&
        standalone.isEmpty) {
      return false;
    }
    for (final index in mandatoryIndexes) {
      if (!st.skippedGroupKeys.contains(index)) return false;
    }
    for (final issue in standalone) {
      if (!st.skippedIssueLines.contains(issue.line.toInt())) return false;
    }
    return true;
  }

  bool _allMissingItemsHandled(RstarStrings s, _StandardImportState st) {
    final pre = st.preflight;
    if (pre.missingItemsTruncated) return false;
    for (var i = 0; i < st.choices.length; i++) {
      final choice = st.choices[i];
      final item = choice.item;
      final action = choice.action;
      if (action == null) return false;
      if (action == 'map_existing') {
        final id = choice.candidateId;
        if (id == null || item.candidates.isEmpty) return false;
        if (!item.candidates.any((c) => c.id.toInt() == id)) return false;
      } else if (action == 'create') {
        if (item.kind == 'currency' || item.ambiguous) return false;
        if (_missingChoiceError(s, st, i) != null) return false;
        if (item.kind == 'account' &&
            (choice.accountType < 0 || choice.accountType > 7)) {
          return false;
        }
      } else {
        return false;
      }
    }
    return true;
  }

  bool _canSubmitStandardImport(RstarStrings s, _StandardImportState st) {
    if (st.submitting || st.error != null) return false;
    final pre = st.preflight;
    if (!st.targetConfirmed) return false;
    if (pre.issuesTruncated || pre.missingItemsTruncated) return false;
    if (pre.duplicateBatchId.toInt() != 0 && !st.duplicateConfirmed) {
      return false;
    }
    if (!_allBadRowsCovered(st)) return false;
    if (!_allMissingItemsHandled(s, st)) return false;
    return true;
  }

  List<int> _selectedSkippedLines(_StandardImportState st) {
    final lines = <int>{};
    final pre = st.preflight;
    for (final issue in pre.issues) {
      final line = issue.line.toInt();
      if (st.skippedIssueLines.contains(line)) lines.add(line);
    }
    for (var i = 0; i < pre.groups.length; i++) {
      final group = pre.groups[i];
      if (!group.hasInvalidLine) continue;
      if (!st.skippedGroupKeys.contains(i)) continue;
      for (final line in group.lines) {
        lines.add(line.toInt());
      }
    }
    final sorted = lines.toList()..sort();
    return sorted;
  }

  List<ImportItemResolutionDto> _buildResolutions(_StandardImportState st) {
    final out = <ImportItemResolutionDto>[];
    for (final choice in st.choices) {
      final item = choice.item;
      final isCreate = choice.action == 'create';
      final isMap = choice.action == 'map_existing';
      out.add(
        ImportItemResolutionDto(
          kind: item.kind,
          name: item.name,
          detailType: item.detailType,
          parentGroupName: item.parentGroupName,
          action: isCreate ? 'create' : 'map_existing',
          existingId: isMap ? (choice.candidateId ?? 0) : 0,
          createName: isCreate ? choice.nameController.text.trim() : '',
          createAccountType: isCreate && item.kind == 'account'
              ? choice.accountType
              : 0,
          createIcon: isCreate && item.kind == 'account'
              ? choice.iconController.text.trim()
              : '',
        ),
      );
    }
    return out;
  }

  Future<void> _submitStandardImport() async {
    final st = _standardImport;
    if (st == null) return;
    final s = stringsOf(context);
    if (st.submitting || !_canSubmitStandardImport(s, st)) return;
    setState(() {
      st.submitting = true;
      _busy = true;
      _running = s.importCommitting;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
    });
    final path = st.path;
    final cacheCopy = st.cacheCopy;
    final displayName = st.displayName;
    final allowDuplicate =
        st.preflight.duplicateBatchId.toInt() != 0 && st.duplicateConfirmed
        ? true
        : null;
    final skippedLines = _selectedSkippedLines(st);
    final usePlan =
        st.preflight.needsMappingRows.toInt() > 0 ||
        st.preflight.missingItems.isNotEmpty;
    try {
      ImportReportDto report;
      var createdAccounts = 0;
      var createdGroups = 0;
      var createdCategories = 0;
      var createdMembers = 0;
      if (usePlan) {
        final result = await _g.commitImportWithPlan(
          path: path,
          nowMs: _g.nowMs(),
          utcOffsetMs: _g.utcOffsetMs(),
          allowDuplicate: allowDuplicate,
          expectedSourceSha256: st.preflight.sourceSha256,
          itemResolutions: _buildResolutions(st),
          skippedLines: Int64List.fromList(skippedLines),
        );
        report = result.report;
        createdAccounts = result.createdAccounts.toInt();
        createdGroups = result.createdGroups.toInt();
        createdCategories = result.createdCategories.toInt();
        createdMembers = result.createdMembers.toInt();
      } else {
        report = await _g.commitImportSkipping(
          path: path,
          nowMs: _g.nowMs(),
          utcOffsetMs: _g.utcOffsetMs(),
          allowDuplicate: allowDuplicate,
          expectedSourceSha256: st.preflight.sourceSha256,
          skippedLines: Int64List.fromList(skippedLines),
        );
      }
      final rejected =
          report.batchId.toInt() <= 0 || report.imported.toInt() <= 0;
      if (rejected) {
        _cleanupCacheCopy(path, cacheCopy);
        if (!mounted) return;
        setState(() {
          st.submitting = false;
          st.error = s.importRejectedNoWrite;
          _busy = false;
          _running = null;
        });
        return;
      }
      _cleanupCacheCopy(path, cacheCopy);
      if (!mounted) return;
      _clearStandardImport();
      setState(() {
        _importName = displayName;
        _importReport = report;
        _importCreatedAccounts = createdAccounts;
        _importCreatedGroups = createdGroups;
        _importCreatedCategories = createdCategories;
        _importCreatedMembers = createdMembers;
        _busy = false;
        _running = null;
      });
      await _loadBatches();
      if (!mounted) return;
      _toast(
        s.importCsvReport(report.imported.toInt(), report.skipped.toInt()),
      );
    } catch (e) {
      _cleanupCacheCopy(path, cacheCopy);
      if (!mounted) return;
      final message = pageImportErrorText(e, s, fallback: s.importExportFailed);
      setState(() {
        st.submitting = false;
        st.error = message;
        _busy = false;
        _running = null;
      });
    }
  }

  Future<void> _exportPhotos() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.exportPhotosZip;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
    });
    String? tmpPath;
    try {
      final info = await ensureDb();
      final docs = await getApplicationDocumentsDirectory();
      final bookId = info.bookId.toInt();
      final gen = await currentPhotoGeneration();
      final bookDir = '${gen.path}/photos/book_$bookId';
      final out =
          '${docs.path}/rstar-photos-$bookId-'
          '${DateTime.now().millisecondsSinceEpoch}.zip';
      tmpPath = out;
      final result = await exportPhotosZip(
        bookId: bookId,
        bookDir: bookDir,
        outPath: out,
      );
      final suggested = 'R-star-photos-$bookId.zip';
      final saved = await PlatformChannel.saveFileAs(result.path, suggested);
      if (!mounted) return;
      _toast(
        saved ? s.exportPhotosZipDone(result.files.toInt()) : s.exportCancelled,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, s);
        _retry = _exportPhotos;
      });
      _revealError();
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      final tmp = tmpPath;
      if (tmp != null) {
        try {
          final f = File(tmp);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  _PhotoImportTargetInfo? _targetFromProbe(PhotoImportProbeDto probe) {
    if (probe.supplementTargetBatchId.toInt() == 0) return null;
    return _PhotoImportTargetInfo(
      batchId: probe.supplementTargetBatchId.toInt(),
      rowCount: probe.supplementTargetRowCount.toInt(),
      fileName: probe.supplementTargetFileName,
      importedAtMs: probe.supplementTargetImportedAtMs.toInt(),
    );
  }

  void _setPhotoImportError(Object error, {VoidCallback? retry}) {
    if (!mounted) return;
    final s = stringsOf(context);
    final message = errorText(error);
    final localized = message.contains('PHOTO_PKG_ERR:')
        ? photoImportErrorText(error, s)
        : message.contains('PHOTO_EXPORT_ERR:')
        ? photoExportErrorText(error, s)
        : userError(error, s, fallback: s.importExportFailed);
    setState(() {
      _error = localized;
      _errorDiagnostic = photoPackageDiagnosticCode(error);
      _retry = retry;
      _busy = false;
      _running = null;
      _photoImportProbing = false;
      _photoImportProgress = null;
      _photoImportSessionId = null;
    });
    _revealError();
  }

  void _setPhotoExportErrorCode(String code, {VoidCallback? retry}) {
    if (!mounted) return;
    final s = stringsOf(context);
    setState(() {
      _error = s.photoExportError(code);
      _errorDiagnostic = 'PHOTO_EXPORT_ERR:$code';
      _retry = retry;
      _busy = false;
      _running = null;
      _photoExportProgress = null;
      _photoExportSessionId = null;
    });
    _revealError();
  }

  void _setPhotoExportError(Object error, {VoidCallback? retry}) {
    if (!mounted) return;
    final s = stringsOf(context);
    final message = errorText(error);
    final localized = message.contains('PHOTO_EXPORT_ERR:')
        ? photoExportErrorText(error, s)
        : message.contains('PHOTO_PKG_ERR:')
        ? photoImportErrorText(error, s)
        : userError(error, s, fallback: s.importExportFailed);
    setState(() {
      _error = localized;
      _errorDiagnostic = photoPackageDiagnosticCode(error);
      _retry = retry;
      _busy = false;
      _running = null;
      _photoExportProgress = null;
      _photoExportSessionId = null;
    });
    _revealError();
  }

  Future<void> _importPhotoPackage() async {
    if (_busy) return;
    final s = stringsOf(context);
    final token = ++_photoImportToken;
    setState(() {
      _busy = true;
      _running = null;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _photoImportProbing = true;
      _photoImportProgress = null;
      _photoImportReport = null;
      _photoImportNotice = null;
      _photoImportDiagnostic = null;
      _photoImportUndoMessage = null;
      _photoImportUndoneSupplementId = null;
      _photoImportTarget = null;
      _photoImportSourceName = null;
    });
    String? pickedPath;
    var cacheCopy = false;
    try {
      final picked = await PlatformChannel.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      cacheCopy = picked.cacheCopy;
      if (token != _photoImportToken) return;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      if (mounted) setState(() => _photoImportSourceName = name);

      final probe = await _g.importProbe(path);
      if (!mounted || token != _photoImportToken) return;
      final photoRoot = await _g.photoRoot();
      if (!mounted || token != _photoImportToken) return;
      final required = requiredPhotoImportBytes(
        probe.totalUncompressedBytes.toInt(),
      );
      final free = await _g.storageFreeBytes(photoRoot);
      if (!mounted || token != _photoImportToken) return;
      final freeBytes = free;
      var spaceOk = freeBytes != null && freeBytes >= required;
      if (spaceOk && cacheCopy) {
        if (!_sameVolume(photoRoot, path)) {
          var zipBytes = 0;
          try {
            zipBytes = await File(path).length();
          } catch (_) {
            zipBytes = 0;
          }
          final cacheFree = await _g.storageFreeBytes(File(path).parent.path);
          if (!mounted || token != _photoImportToken) return;
          if (cacheFree == null || cacheFree < zipBytes) spaceOk = false;
        }
      }
      if (!mounted || token != _photoImportToken) return;
      if (!spaceOk || freeBytes == null) {
        setState(() {
          _photoImportProbing = false;
          _error = s.photoImportSpaceInsufficient;
          _errorDiagnostic = 'PHOTO_PKG_ERR:insufficient_space';
          _retry = _importPhotoPackage;
        });
        _revealError();
        return;
      }
      setState(() => _photoImportProbing = false);
      final target = _targetFromProbe(probe);
      final decision = await showDialog<_PhotoImportDecision>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _PhotoImportConfirmDialog(
          sourceName: name,
          probe: probe,
          target: target,
          availableBytes: freeBytes,
          requiredBytes: required,
        ),
      );
      if (decision == null || !mounted || token != _photoImportToken) return;
      await _startPhotoImport(
        path: path,
        sourceName: name,
        probe: probe,
        target: target,
        decision: decision,
        photoRoot: photoRoot,
        availableBytes: freeBytes,
      );
    } catch (e) {
      if (!mounted || token != _photoImportToken) return;
      _setPhotoImportError(e, retry: _importPhotoPackage);
    } finally {
      final tmp = pickedPath;
      if (tmp != null && cacheCopy) {
        try {
          final f = File(tmp);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      if (mounted && token == _photoImportToken) {
        setState(() {
          _busy = false;
          _photoImportProbing = false;
          _running = null;
        });
      }
    }
  }

  void _cancelPhotoImportProbe() {
    if (!_photoImportProbing) return;
    setState(() {
      _photoImportToken++;
      _photoImportProbing = false;
      _busy = false;
    });
  }

  Future<void> _startPhotoImport({
    required String path,
    required String sourceName,
    required PhotoImportProbeDto probe,
    required _PhotoImportTargetInfo? target,
    required _PhotoImportDecision decision,
    required String photoRoot,
    required int availableBytes,
  }) async {
    try {
      final session = await _g.importBegin(
        path: path,
        sourceFileName: sourceName,
        photoRoot: photoRoot,
        nowMs: _g.nowMs(),
        utcOffsetMs: _g.utcOffsetMs(),
        allowDuplicate: decision.allowDuplicate,
        mode: decision.mode,
        availableBytes: availableBytes,
      );
      final sessionTarget = session.supplementTargetBatchId.toInt() != 0
          ? _PhotoImportTargetInfo(
              batchId: session.supplementTargetBatchId.toInt(),
              rowCount: session.supplementTargetRowCount.toInt(),
              fileName: session.supplementTargetFileName,
              importedAtMs: session.supplementTargetImportedAtMs.toInt(),
            )
          : target;
      if (mounted) {
        setState(() {
          _photoImportTarget =
              decision.mode == PhotoImportModeDto.supplementExisting
              ? sessionTarget
              : null;
          _photoImportSessionId = session.sessionId.toInt();
          _photoImportProgress = PhotoImportProgressDto(
            state: PhotoImportStateDto.running,
            processedPhotos: 0,
            totalPhotos: probe.totalPhotos,
            processedRows: 0,
            totalRows: sessionTarget?.rowCount ?? 0,
          );
          _photoImportReport = null;
          _photoImportNotice = null;
          _photoImportDiagnostic = null;
          _error = null;
          _errorDiagnostic = null;
        });
      }
      await _runPhotoImportSession(session.sessionId.toInt());
    } catch (e) {
      if (!mounted) return;
      if (decision.mode == PhotoImportModeDto.new_ &&
          !decision.allowDuplicate) {
        final duplicateId = _duplicateBatchId(e);
        if (duplicateId != null) {
          final batch = await _findBatch(duplicateId);
          if (!mounted) return;
          if (batch != null) {
            final next = await showDialog<_PhotoImportDecision>(
              context: context,
              barrierDismissible: false,
              builder: (_) => _PhotoDuplicateBatchDialog(batch: batch),
            );
            if (next == null || !mounted) return;
            return _startPhotoImport(
              path: path,
              sourceName: sourceName,
              probe: probe,
              target: target,
              decision: next,
              photoRoot: photoRoot,
              availableBytes: availableBytes,
            );
          }
        }
      }
      if (decision.mode == PhotoImportModeDto.supplementExisting &&
          _isPhotoErrorCode(e, 'supplement_target_has_photos')) {
        final asNew = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _PhotoFallbackConflictDialog(sourceName: sourceName),
        );
        if (asNew == true && mounted) {
          return _startPhotoImport(
            path: path,
            sourceName: sourceName,
            probe: probe,
            target: target,
            decision: const _PhotoImportDecision(
              mode: PhotoImportModeDto.new_,
              allowDuplicate: true,
            ),
            photoRoot: photoRoot,
            availableBytes: availableBytes,
          );
        }
        return;
      }
      _setPhotoImportError(
        e,
        retry: () => _startPhotoImport(
          path: path,
          sourceName: sourceName,
          probe: probe,
          target: target,
          decision: decision,
          photoRoot: photoRoot,
          availableBytes: availableBytes,
        ),
      );
    }
  }

  Future<void> _runPhotoImportSession(int sessionId) async {
    while (true) {
      final progress = await _g.importPoll(sessionId);
      if (mounted) {
        setState(() => _photoImportProgress = progress);
      }
      if (_isImportTerminal(progress.state)) {
        await _finishPhotoImport(progress);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> _finishPhotoImport(PhotoImportProgressDto progress) async {
    if (!mounted) return;
    final s = stringsOf(context);
    if (progress.state == PhotoImportStateDto.done) {
      final report = progress.result;
      if (report == null) {
        final error = BridgeError(
          message: 'PHOTO_PKG_ERR:internal_error: missing report',
        );
        _setPhotoImportError(error, retry: _importPhotoPackage);
        return;
      }
      setState(() {
        _photoImportReport = report;
        _photoImportProgress = null;
        _photoImportSessionId = null;
        _photoImportNotice = null;
        _busy = false;
        _running = null;
      });
      await _g.refreshPhotoCache();
      await _loadBatches();
      return;
    }
    if (progress.state == PhotoImportStateDto.failed) {
      final raw = progress.errorCode ?? 'PHOTO_PKG_ERR:internal_error';
      final error = BridgeError(message: raw);
      setState(() {
        _photoImportProgress = null;
        _photoImportSessionId = null;
        _busy = false;
        _running = null;
        _error = raw.contains('PHOTO_PKG_ERR:')
            ? photoImportErrorText(error, s)
            : raw.contains('PHOTO_EXPORT_ERR:')
            ? photoExportErrorText(error, s)
            : s.importExportFailed;
        _errorDiagnostic = photoPackageDiagnosticCode(error);
        _retry = _importPhotoPackage;
      });
      _revealError();
      return;
    }
    if (progress.state == PhotoImportStateDto.canceled) {
      setState(() {
        _photoImportProgress = null;
        _photoImportSessionId = null;
        _photoImportNotice = s.photoImportCanceled;
        _busy = false;
        _running = null;
      });
    }
  }

  Future<void> _cancelPhotoImport() async {
    final id = _photoImportSessionId;
    if (id == null) return;
    try {
      await _g.importCancel(id);
      final progress = await _g.importPoll(id);
      if (!mounted) return;
      setState(() => _photoImportProgress = progress);
    } catch (e) {
      if (!mounted) return;
      _setPhotoImportError(e, retry: _importPhotoPackage);
    }
  }

  Future<ImportBatchDto?> _findBatch(int batchId) async {
    for (final batch in _batches) {
      if (batch.id.toInt() == batchId) return batch;
    }
    try {
      final info = await _g.openDb();
      final batches = await _g.listBatches(info.bookId.toInt(), 100);
      if (mounted) setState(() => _batches = batches);
      for (final batch in batches) {
        if (batch.id.toInt() == batchId) return batch;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _confirmUndoSupplement(
    int supplementId,
    int affectedRows, {
    ValueChanged<PhotoImportUndoReportDto>? onDone,
  }) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoImportSupplementUndoButton),
        content: Text(s.photoUndoConfirm(affectedRows)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.photoImportSupplementUndoButton),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final result = await _g.undoSupplement(supplementId, _g.nowMs());
      await _g.refreshPhotoCache();
      await _loadBatches();
      final message = s.photoImportUndoDone(
        result.affectedRows.toInt(),
        result.removedKeys.toInt(),
        result.removedFiles.toInt(),
      );
      if (mounted) {
        setState(() {
          _photoImportUndoneSupplementId = supplementId;
          _photoImportUndoMessage = message;
          _photoImportDiagnostic = null;
        });
      }
      onDone?.call(result);
      _toast(message);
    } catch (e) {
      if (!mounted) return;
      final message = photoUndoErrorText(e, s);
      setState(() {
        _photoImportDiagnostic = photoPackageDiagnosticCode(e);
        _photoImportUndoMessage = message;
      });
      _toast(message);
    }
  }

  Future<void> _showPhotoSupplements(ImportBatchDto batch) async {
    if (_busy) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _PhotoSupplementsDialog(
        gateway: _g,
        batch: batch,
        onChanged: () async {
          await _g.refreshPhotoCache();
          await _loadBatches();
        },
      ),
    );
  }

  Future<void> _cleanupPhotoImportOrphans() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _error = null;
      _errorDiagnostic = null;
    });
    try {
      final removed = await _g.cleanupOrphans();
      _toast(s.photoImportCleanupDone(removed));
    } catch (_) {
      _toast(s.photoImportCleanupFailed);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _deletePhotoExportTempFiles(String path) async {
    for (final candidate in <String>[path, '$path.part']) {
      try {
        final f = File(candidate);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  Future<void> _discardRetainedPhotoExportTemp() async {
    final old = _photoExportTempPath;
    _photoExportTempPath = null;
    if (old != null && old.isNotEmpty) {
      await _deletePhotoExportTempFiles(old);
    }
  }

  Future<void> _exportPhotoPackage() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.photoExportProbing;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _photoExportProbe = null;
      _photoExportProgress = null;
      _photoExportReport = null;
      _photoExportNotice = null;
      _photoExportSaved = null;
      _photoExportOutPath = null;
    });
    await _discardRetainedPhotoExportTemp();
    try {
      final info = await _g.openDb();
      final bookId = info.bookId.toInt();
      final exportedAtMs = _g.nowMs();
      final utcOffsetMs = _g.utcOffsetMs();
      final probe = await _g.exportProbe(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
      );
      if (!mounted) return;
      if (probe.ledgerRows.toInt() <= 0) {
        setState(() {
          _photoExportNotice = s.photoExportNoLedgerRows;
          _busy = false;
          _running = null;
        });
        return;
      }
      if (probe.exportedAtMs.toInt() != exportedAtMs) {
        _setPhotoExportErrorCode(
          'exported_at_mismatch',
          retry: _exportPhotoPackage,
        );
        return;
      }
      final tempDir = await _g.tempDir();
      final free = await _g.storageFreeBytes(tempDir);
      final required = probe.requiredExportBytes.toInt();
      if (free == null || free < required) {
        _setPhotoExportErrorCode(
          'insufficient_space',
          retry: _exportPhotoPackage,
        );
        return;
      }
      if (!mounted) return;
      setState(() {
        _running = null;
        _photoExportProbe = probe;
        _photoExportExportedAtMs = exportedAtMs;
      });
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _PhotoExportConfirmDialog(
          probe: probe,
          availableBytes: free,
          requiredBytes: required,
        ),
      );
      if (confirmed != true || !mounted) return;
      final mismatch = photoExportTimestampMismatch(
        capturedExportedAtMs: _photoExportExportedAtMs ?? -1,
        probe: probe,
        beginExportedAtMs: exportedAtMs,
      );
      if (mismatch != null) {
        _setPhotoExportErrorCode(
          'exported_at_mismatch',
          retry: _exportPhotoPackage,
        );
        return;
      }
      final outPath =
          '$tempDir${Platform.pathSeparator}rstar-photo-package-'
          '$bookId-$exportedAtMs.zip';
      _photoExportOutPath = outPath;
      final photoRoot = await _g.photoRoot();
      final session = await _g.exportBegin(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: probe.exportedAtMs.toInt(),
        photoRoot: photoRoot,
        outPath: outPath,
        availableBytes: free,
      );
      if (mounted) {
        setState(() {
          _photoExportSessionId = session.sessionId.toInt();
          _photoExportProgress = PhotoExportProgressDto(
            state: PhotoExportStateDto.running,
            processedPhotos: 0,
            totalPhotos: probe.includedPhotos,
            processedRows: 0,
            totalRows: probe.ledgerRows,
          );
        });
      }
      await _runPhotoExportSession(session.sessionId.toInt(), probe);
    } catch (e) {
      final out = _photoExportOutPath;
      if (out != null) await _deletePhotoExportTempFiles(out);
      _photoExportOutPath = null;
      if (!mounted) return;
      _setPhotoExportError(e, retry: _exportPhotoPackage);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _runPhotoExportSession(
    int sessionId,
    PhotoExportProbeDto probe,
  ) async {
    while (true) {
      final progress = await _g.exportPoll(sessionId);
      if (mounted) {
        setState(() => _photoExportProgress = progress);
      }
      if (_isExportTerminal(progress.state)) {
        await _finishPhotoExport(progress, probe);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> _finishPhotoExport(
    PhotoExportProgressDto progress,
    PhotoExportProbeDto probe,
  ) async {
    final outPath = _photoExportOutPath;
    if (progress.state == PhotoExportStateDto.done) {
      final report = progress.result;
      if (report == null) {
        if (outPath != null) await _deletePhotoExportTempFiles(outPath);
        _photoExportOutPath = null;
        if (!mounted) return;
        _setPhotoExportError(
          const BridgeError(
            message: 'PHOTO_EXPORT_ERR:internal_error: missing report',
          ),
          retry: _exportPhotoPackage,
        );
        return;
      }
      _photoExportOutPath = null;
      if (!mounted) {
        await _deletePhotoExportTempFiles(report.path);
        return;
      }
      setState(() {
        _photoExportReport = report;
        _photoExportProgress = null;
        _photoExportSessionId = null;
        _photoExportTempPath = report.path;
        _photoExportNotice = null;
        _photoExportSaved = null;
      });
      return;
    }
    if (outPath != null) await _deletePhotoExportTempFiles(outPath);
    _photoExportOutPath = null;
    if (!mounted) return;
    final s = stringsOf(context);
    if (progress.state == PhotoExportStateDto.failed) {
      final raw = progress.errorCode ?? 'PHOTO_EXPORT_ERR:internal_error';
      final error = BridgeError(message: raw);
      setState(() {
        _photoExportProgress = null;
        _photoExportSessionId = null;
        _busy = false;
        _running = null;
        _error = raw.contains('PHOTO_EXPORT_ERR:')
            ? photoExportErrorText(error, s)
            : raw.contains('PHOTO_PKG_ERR:')
            ? photoImportErrorText(error, s)
            : s.importExportFailed;
        _errorDiagnostic = photoPackageDiagnosticCode(error);
        _retry = _exportPhotoPackage;
      });
      _revealError();
      return;
    }
    if (progress.state == PhotoExportStateDto.canceled) {
      setState(() {
        _photoExportProgress = null;
        _photoExportSessionId = null;
        _photoExportNotice = s.photoExportCanceled;
        _busy = false;
        _running = null;
      });
    }
  }

  Future<void> _cancelPhotoExport() async {
    final id = _photoExportSessionId;
    if (id == null) return;
    try {
      await _g.exportCancel(id);
      final progress = await _g.exportPoll(id);
      if (!mounted) return;
      setState(() => _photoExportProgress = progress);
    } catch (e) {
      if (!mounted) return;
      _setPhotoExportError(e, retry: _exportPhotoPackage);
    }
  }

  Future<void> _savePhotoExport() async {
    final report = _photoExportReport;
    if (report == null || _busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.photoExportSaveAction;
      _photoExportNotice = null;
    });
    try {
      final saved = await _g.saveFileAs(report.path, 'Rstar-photo-package.zip');
      if (!mounted) return;
      if (saved == true) {
        await _deletePhotoExportTempFiles(report.path);
        if (!mounted) return;
        setState(() {
          _photoExportTempPath = null;
          _photoExportSaved = true;
          _photoExportNotice = s.photoExportSaved;
        });
      } else if (saved == false) {
        setState(() {
          _photoExportSaved = false;
          _photoExportNotice =
              '${s.photoExportNotSaved}\n${s.photoExportTempKeptNote}';
        });
      } else {
        setState(() {
          _photoExportSaved = null;
          _photoExportNotice =
              '${s.photoExportSaveFailed}\n${s.photoExportTempKeptNote}';
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _photoExportSaved = null;
        _photoExportNotice =
            '${s.photoExportSaveFailed}\n${s.photoExportTempKeptNote}';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _restartPhotoExport() async {
    await _discardRetainedPhotoExportTemp();
    if (!mounted) return;
    await _exportPhotoPackage();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    final report = _importReport;
    return Scaffold(
      appBar: AppBar(title: Text(s.drawerImportExport)),
      body: ResponsiveBody(
        child: ListView(
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_busy &&
                _running != null &&
                !_photoImportProbing &&
                _photoImportProgress == null &&
                _photoExportProgress == null)
              _runningCard(s),
            if (_error != null) ...<Widget>[
              _errorCard(s, _error!),
              const SizedBox(height: Tokens.s8),
            ],
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s8,
                0,
                Tokens.s8,
                Tokens.s8,
              ),
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: <ButtonSegment<bool>>[
                  ButtonSegment<bool>(
                    value: false,
                    label: Text(s.ioTabImport),
                    icon: const Icon(Icons.download_outlined),
                  ),
                  ButtonSegment<bool>(
                    value: true,
                    label: Text(s.ioTabExport),
                    icon: const Icon(Icons.upload_outlined),
                  ),
                ],
                selected: <bool>{_showExport},
                onSelectionChanged: (v) =>
                    setState(() => _showExport = v.first),
              ),
            ),
            if (!_showExport) ...<Widget>[
              SectionHeader(s.importSourceTitle),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    GroupedListTile(
                      icon: Icons.table_view_outlined,
                      iconColor: neutral,
                      title: s.importStandardTitle,
                      subtitle: s.importStandardHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap:
                          _busy ||
                              _standardImport != null ||
                              _accountInit != null
                          ? null
                          : _importStandard,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Tokens.s48,
                        0,
                        Tokens.s16,
                        Tokens.s12,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Icon(
                            Icons.info_outline,
                            size: Tokens.iconSm,
                            color: neutral,
                          ),
                          const SizedBox(width: Tokens.s8),
                          Expanded(
                            child: Text(
                              s.importCsvUnsupported,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: neutral,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    _divider(),
                    GroupedListTile(
                      key: const ValueKey<String>('account_init_import_entry'),
                      icon: Icons.account_balance_wallet_outlined,
                      iconColor: neutral,
                      title: s.accountInitImportTitle,
                      subtitle: s.accountInitImportHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap:
                          _busy ||
                              _standardImport != null ||
                              _accountInit != null
                          ? null
                          : _importAccountInit,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.photo_library_outlined,
                      iconColor: neutral,
                      title: s.photoImportTitle,
                      subtitle: s.photoImportHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap:
                          _busy ||
                              _standardImport != null ||
                              _accountInit != null
                          ? null
                          : _importPhotoPackage,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.cleaning_services_outlined,
                      iconColor: neutral,
                      title: s.photoImportCleanupAction,
                      onTap:
                          _busy ||
                              _standardImport != null ||
                              _accountInit != null
                          ? null
                          : _cleanupPhotoImportOrphans,
                    ),
                  ],
                ),
              ),
              if (_standardImport != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _standardImportSection(s, _standardImport!),
              ],
              if (_accountInit != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _accountInitSection(s, _accountInit!),
              ],
              if (_accountInitResult != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _accountInitResultCard(s, _accountInitResult!),
              ],
              const SizedBox(height: Tokens.s8),
              _importFormatDetails(s),
              if (_photoImportProbing) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoLoadingCard(
                  s.photoImportProbing,
                  onCancel: _cancelPhotoImportProbe,
                ),
              ],
              if (_photoImportProgress != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoImportProgressCard(s, _photoImportProgress!),
              ],
              if (_photoImportNotice != null &&
                  _photoImportReport == null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _noticeCard(s, _photoImportNotice!),
              ],
              if (_photoImportReport != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoImportResultCard(s, _photoImportReport!),
              ],
              SectionHeader(s.skillDownloadTitle),
              SkillLinksCard(
                links: widget.skillLinks,
                copyText: widget.copySkillLink,
              ),
            ],
            if (_showExport) ...<Widget>[
              SectionHeader(s.exportOptionsTitle),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    GroupedListTile(
                      icon: Icons.upload_file_outlined,
                      iconColor: neutral,
                      title: s.exportCsvTitle,
                      subtitle: s.exportCsvHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportCsv,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.table_chart_outlined,
                      iconColor: neutral,
                      title: s.exportXlsxTitle,
                      subtitle: s.exportXlsxHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportXlsx,
                    ),
                    _divider(),
                    GroupedListTile(
                      key: const ValueKey<String>('account_init_export_entry'),
                      icon: Icons.account_balance_wallet_outlined,
                      iconColor: neutral,
                      title: s.accountInitExportTitle,
                      subtitle: s.accountInitExportHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportAccountInit,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.photo_library_outlined,
                      iconColor: neutral,
                      title: s.exportPhotosZip,
                      subtitle: s.exportPhotosZipHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportPhotos,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.inventory_2_outlined,
                      iconColor: neutral,
                      title: s.photoExportPackageTitle,
                      subtitle: s.photoExportPackageHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportPhotoPackage,
                    ),
                  ],
                ),
              ),
              if (_exportNotice != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _exportNoticeCard(s, _exportNotice!),
              ],
              if (_photoExportProgress != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoExportProgressCard(s, _photoExportProgress!),
              ],
              if (_photoExportNotice != null &&
                  _photoExportReport == null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _noticeCard(s, _photoExportNotice!),
              ],
              if (_photoExportReport != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoExportResultCard(s, _photoExportReport!),
              ],
            ],
            if (report != null) ...<Widget>[
              SectionHeader(s.importResultTitle),
              _importResultCard(s, report),
            ],
            if (_batches.isNotEmpty) ...<Widget>[
              SectionHeader(s.importBatches),
              AppCard(
                padding: EdgeInsets.zero,
                child: Column(
                  children: <Widget>[
                    for (var i = 0; i < _batches.length; i++) ...<Widget>[
                      if (i > 0) _divider(),
                      Builder(
                        builder: (_) {
                          final batch = _batches[i];
                          final legacyReadOnly = batch.source.startsWith(
                            'xxjz-',
                          );
                          final title = batch.fileName.isEmpty
                              ? batch.source
                              : batch.fileName;
                          final statusNote = legacyReadOnly
                              ? ' · ${s.importLegacyReadOnlyBatch}'
                              : (batch.status == 2
                                    ? ' · ${s.batchUndone}'
                                    : '');
                          return GroupedListTile(
                            icon: Icons.inventory_2_outlined,
                            iconColor: neutral,
                            title: title,
                            subtitle:
                                '${s.importCsvReport(batch.imported, batch.skipped)}'
                                '$statusNote',
                            onTap: _busy
                                ? null
                                : () => _showPhotoSupplements(batch),
                            trailing: (!legacyReadOnly && batch.status == 1)
                                ? ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 112,
                                    ),
                                    child: TextButton(
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: Tokens.s4,
                                        ),
                                        minimumSize: const Size(
                                          0,
                                          Tokens.touchTarget,
                                        ),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: _busy
                                          ? null
                                          : () => _undoBatch(batch),
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          s.undoImport,
                                          style: const TextStyle(
                                            fontSize: Tokens.fontLabel,
                                          ),
                                        ),
                                      ),
                                    ),
                                  )
                                : null,
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _importFormatDetails(RstarStrings s) {
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Theme(
        data: theme.copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: const ValueKey<String>('import_format_details'),
          tilePadding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
          childrenPadding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            0,
            Tokens.s16,
            Tokens.s16,
          ),
          iconColor: neutral,
          collapsedIconColor: neutral,
          title: Text(
            s.importStandardColumnsTitle,
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text(
            s.importFormatDetailsSubtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: neutral),
          ),
          children: <Widget>[
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.importStandardColumnsBody,
                style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
              ),
            ),
            const SizedBox(height: Tokens.s12),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.importStandardNotRoundTrippedBody,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _standardImportSection(RstarStrings s, _StandardImportState st) {
    final enabled = !st.submitting && !_busy;
    Widget content;
    if (st.error != null) {
      content = _standardErrorCard(s, st);
    } else {
      final pre = st.preflight;
      final canSubmit = _canSubmitStandardImport(s, st);
      final skipUnits = _skipUnits(st);
      final hasSkipContent =
          pre.invalidRows.toInt() > 0 ||
          pre.issuesTruncated ||
          skipUnits.isNotEmpty;
      final hasMissingContent =
          pre.missingItemsTruncated || pre.missingItems.isNotEmpty;
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _standardInfoCard(s, st, enabled: enabled),
          if (hasSkipContent) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            _skipSection(s, st, skipUnits: skipUnits, enabled: enabled),
          ],
          if (hasMissingContent) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            _missingSection(s, st, enabled: enabled),
          ],
          const SizedBox(height: Tokens.s8),
          _standardActionsCard(
            s,
            st,
            enabled: enabled,
            canSubmit: canSubmit,
            skipAllCovered: _allBadRowsCovered(st),
            missingHandled: _allMissingItemsHandled(s, st),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[SectionHeader(s.importPreflightTitle), content],
    );
  }

  Widget _standardInfoCard(
    RstarStrings s,
    _StandardImportState st, {
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final pre = st.preflight;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Text(
              s.importPreflightTargetBook(pre.bookName),
              key: const ValueKey<String>('import_preflight_target_book'),
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              0,
              Tokens.s16,
              Tokens.s4,
            ),
            child: CheckboxListTile(
              key: const ValueKey<String>('import_preflight_confirm_book'),
              value: st.targetConfirmed,
              onChanged: enabled
                  ? (value) =>
                        setState(() => st.targetConfirmed = value ?? false)
                  : null,
              title: Text(s.importPreflightConfirmTarget),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
              dense: true,
            ),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('import_preflight_file_name'),
            child: _kvRow(s.importResultFile, st.displayName),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('import_preflight_format_version'),
            child: _kvRow(
              s.importFormatVersionLabel,
              s.importPreflightFormat(pre.formatVersion),
            ),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('import_preflight_total'),
            child: _kvRow(s.importPreflightTotal(pre.total.toInt()), ''),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('import_preflight_valid'),
            child: _kvRow(s.importPreflightValid(pre.validRows.toInt()), ''),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('import_preflight_needs_mapping'),
            child: _kvRow(
              s.importPreflightNeedsMapping(pre.needsMappingRows.toInt()),
              '',
            ),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('import_preflight_invalid'),
            child: _kvRow(
              s.importPreflightInvalid(pre.invalidRows.toInt()),
              '',
            ),
          ),
          if (pre.duplicateBatchId.toInt() != 0) ...<Widget>[
            _divider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                0,
              ),
              child: Text(
                s.importDuplicateBatch(pre.duplicateBatchId.toInt()),
                key: const ValueKey<String>('import_duplicate_batch_warning'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s8,
                0,
                Tokens.s16,
                Tokens.s4,
              ),
              child: CheckboxListTile(
                key: const ValueKey<String>('import_preflight_allow_duplicate'),
                value: st.duplicateConfirmed,
                onChanged: enabled
                    ? (value) =>
                          setState(() => st.duplicateConfirmed = value ?? false)
                    : null,
                title: Text(s.importAllowDuplicateAgain),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                dense: true,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _standardErrorCard(RstarStrings s, _StandardImportState st) {
    final theme = Theme.of(context);
    final message = st.error!;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.error_outline,
                size: Tokens.iconMd,
                color: theme.colorScheme.error,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: KeyedSubtree(
                  key: message == s.accountInitErrVersionUnsupported
                      ? const ValueKey<String>('version_rejected_notice')
                      : null,
                  child: Text(
                    message,
                    key: const ValueKey<String>('import_preflight_error'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            children: <Widget>[
              TextButton(
                key: const ValueKey<String>('import_preflight_error_copy'),
                onPressed: () => _copyPreflightError(s, st),
                child: Text(s.importCopyError),
              ),
              TextButton(
                key: const ValueKey<String>('import_preflight_close'),
                onPressed: _cancelStandardImport,
                child: Text(s.close),
              ),
              FilledButton(
                key: const ValueKey<String>('import_preflight_repreflight'),
                onPressed: _repreflightStandard,
                child: Text(s.importRepreflight),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<_SkipUnit> _skipUnits(_StandardImportState st) {
    final pre = st.preflight;
    final mandatoryLines = <int>{};
    final groupIndexes = <int>[];
    for (var i = 0; i < pre.groups.length; i++) {
      final group = pre.groups[i];
      if (!group.hasInvalidLine) continue;
      groupIndexes.add(i);
      for (final line in group.lines) {
        mandatoryLines.add(line.toInt());
      }
    }
    final units = <_SkipUnit>[];
    for (final issue in pre.issues) {
      final line = issue.line.toInt();
      if (mandatoryLines.contains(line)) continue;
      units.add(_SkipUnit.issue(issue));
    }
    for (final gi in groupIndexes) {
      final group = pre.groups[gi];
      final groupLines = group.lines.map((e) => e.toInt()).toSet();
      final memberIssues =
          pre.issues
              .where((issue) => groupLines.contains(issue.line.toInt()))
              .toList()
            ..sort((a, b) => a.line.toInt().compareTo(b.line.toInt()));
      final firstLine = groupLines.isEmpty
          ? 0
          : groupLines.reduce((a, b) => a < b ? a : b);
      units.add(_SkipUnit.group(gi, group, memberIssues, firstLine));
    }
    units.sort((a, b) => a.firstLine.compareTo(b.firstLine));
    return units;
  }

  Widget _skipSection(
    RstarStrings s,
    _StandardImportState st, {
    required List<_SkipUnit> skipUnits,
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final pre = st.preflight;
    final truncated = pre.issuesTruncated;
    final interactive = enabled && !truncated;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Text(
              s.importSkipSectionTitle,
              style: theme.textTheme.titleSmall,
            ),
          ),
          if (truncated)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                s.importIssuesTruncatedNotice,
                key: const ValueKey<String>('import_issues_truncated_warning'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            )
          else if (skipUnits.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                s.importSkipSectionHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          for (final unit in skipUnits) ...<Widget>[
            _divider(),
            if (unit.isGroup)
              _skipGroupTile(s, st, unit, interactive)
            else
              _skipIssueTile(s, st, unit.issue!, interactive),
          ],
        ],
      ),
    );
  }

  Widget _skipIssueTile(
    RstarStrings s,
    _StandardImportState st,
    CsvRowIssueDto issue,
    bool interactive,
  ) {
    final line = issue.line.toInt();
    final checked = st.skippedIssueLines.contains(line);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s8,
        Tokens.s4,
        Tokens.s16,
        Tokens.s4,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Checkbox(
            key: ValueKey<String>('import_skip_issue_$line'),
            value: checked,
            onChanged: interactive
                ? (value) => setState(() {
                    if (value == true) {
                      st.skippedIssueLines.add(line);
                    } else {
                      st.skippedIssueLines.remove(line);
                    }
                  })
                : null,
          ),
          Expanded(
            child: _IssueDetailView(issue: issue, keyPrefix: 'import_issue'),
          ),
        ],
      ),
    );
  }

  Widget _skipGroupTile(
    RstarStrings s,
    _StandardImportState st,
    _SkipUnit unit,
    bool interactive,
  ) {
    final groupIndex = unit.groupIndex!;
    final group = unit.group!;
    final checked = st.skippedGroupKeys.contains(groupIndex);
    final kindLabel = group.kind == 'combo'
        ? s.importGroupKindCombo
        : s.importGroupKindRefund;
    final lines = group.lines.map((e) => e.toInt()).toList()..sort();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        CheckboxListTile(
          key: ValueKey<String>('import_skip_group_$groupIndex'),
          value: checked,
          onChanged: interactive
              ? (value) => setState(() {
                  if (value == true) {
                    st.skippedGroupKeys.add(groupIndex);
                  } else {
                    st.skippedGroupKeys.remove(groupIndex);
                  }
                })
              : null,
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
          title: Text(
            s.importGroupSummary(kindLabel, lines.length, lines.join(', ')),
          ),
          subtitle: Text(s.importGroupMemberSkipHint),
        ),
        for (final issue in unit.memberIssues)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s32,
              Tokens.s4,
              Tokens.s16,
              Tokens.s4,
            ),
            child: _IssueDetailView(
              issue: issue,
              keyPrefix: 'import_group_$groupIndex',
            ),
          ),
      ],
    );
  }

  Widget _missingSection(
    RstarStrings s,
    _StandardImportState st, {
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final pre = st.preflight;
    if (pre.missingItemsTruncated) {
      return AppCard(
        child: Text(
          s.importMissingTruncatedNotice,
          key: const ValueKey<String>('import_missing_truncated_warning'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      );
    }
    const order = <String>[
      'account',
      'group',
      'category',
      'member',
      'currency',
    ];
    final grouped = <String, List<int>>{};
    for (var i = 0; i < pre.missingItems.length; i++) {
      final kind = pre.missingItems[i].kind;
      grouped.putIfAbsent(kind, () => <int>[]).add(i);
    }
    final kinds = <String>[
      ...order.where(grouped.containsKey),
      ...grouped.keys.where((kind) => !order.contains(kind)),
    ];
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Text(
              s.importMissingSectionTitle(pre.missingItems.length),
              style: theme.textTheme.titleSmall,
            ),
          ),
          for (var ki = 0; ki < kinds.length; ki++) ...<Widget>[
            if (ki > 0) _divider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                Tokens.s4,
              ),
              child: Text(
                s.importMissingGroupHeader(
                  s.importMissingKindName(kinds[ki]),
                  grouped[kinds[ki]]!.length,
                ),
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            for (var j = 0; j < grouped[kinds[ki]]!.length; j++) ...<Widget>[
              if (j > 0) _divider(),
              _missingItemCard(s, st, grouped[kinds[ki]]![j], enabled),
            ],
          ],
        ],
      ),
    );
  }

  Widget _missingItemCard(
    RstarStrings s,
    _StandardImportState st,
    int index,
    bool enabled,
  ) {
    final theme = Theme.of(context);
    final choice = st.choices[index];
    final item = choice.item;
    final canMap = item.candidates.isNotEmpty;
    final canCreate = item.kind != 'currency' && !item.ambiguous;
    final conflict =
        item.kind == 'category' &&
        (item.nameConflict || item.conflictingParentGroups.isNotEmpty);
    final meta = _missingItemMeta(s, item);
    final choiceError = _missingChoiceError(s, st, index);
    return Padding(
      key: ValueKey<String>('import_missing_item_$index'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.importMissingItemTitle(
              s.importMissingKindName(item.kind),
              item.name,
            ),
            key: ValueKey<String>('import_missing_item_title_$index'),
            style: theme.textTheme.bodyLarge,
          ),
          if (meta.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                meta,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (item.ambiguous)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.importMissingAmbiguousHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (item.kind == 'currency')
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.importMissingCurrencyHint,
                key: ValueKey<String>('import_missing_currency_hint_$index'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (conflict)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.importMissingNameConflict(
                  item.conflictingParentGroups.join(', '),
                ),
                key: ValueKey<String>('import_missing_conflict_$index'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          const SizedBox(height: Tokens.s8),
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              ChoiceChip(
                key: ValueKey<String>('import_missing_map_$index'),
                label: Text(s.importMissingActionMap),
                selected: choice.action == 'map_existing',
                onSelected: enabled && canMap
                    ? (selected) => setState(() {
                        choice.action = selected ? 'map_existing' : null;
                      })
                    : null,
              ),
              ChoiceChip(
                key: ValueKey<String>('import_missing_create_$index'),
                label: Text(s.importMissingActionCreate),
                selected: choice.action == 'create',
                onSelected: enabled && canCreate
                    ? (selected) => setState(() {
                        choice.action = selected ? 'create' : null;
                      })
                    : null,
              ),
              if (choice.action != null)
                TextButton(
                  key: ValueKey<String>('import_missing_reset_$index'),
                  onPressed: enabled
                      ? () => setState(() => choice.reset())
                      : null,
                  child: Text(s.reset),
                ),
            ],
          ),
          if (choice.action == 'map_existing') ...<Widget>[
            const SizedBox(height: Tokens.s4),
            AbsorbPointer(
              absorbing: !enabled,
              child: RadioGroup<int>(
                groupValue: choice.candidateId ?? 0,
                onChanged: (value) {
                  if (!enabled) return;
                  setState(() {
                    choice.candidateId = value == null || value == 0
                        ? null
                        : value;
                  });
                },
                child: Column(
                  children: <Widget>[
                    for (var ci = 0; ci < item.candidates.length; ci++)
                      RadioListTile<int>(
                        key: ValueKey<String>(
                          'import_missing_candidate_${index}_${item.candidates[ci].id.toInt()}',
                        ),
                        value: item.candidates[ci].id.toInt(),
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          _candidateLabel(
                            s,
                            item.candidates[ci],
                            ci,
                            item.candidates.length,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (choice.action == 'create') ...<Widget>[
            const SizedBox(height: Tokens.s8),
            TextField(
              key: ValueKey<String>('import_missing_name_$index'),
              controller: choice.nameController,
              enabled: enabled,
              decoration: InputDecoration(
                labelText: s.importMissingCreateName,
                errorText: choiceError,
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (item.kind == 'account') ...<Widget>[
              const SizedBox(height: Tokens.s8),
              Row(
                children: <Widget>[
                  Text(
                    s.importMissingAccountType,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: DropdownButton<int>(
                      key: ValueKey<String>(
                        'import_missing_account_type_$index',
                      ),
                      value: choice.accountType,
                      isExpanded: true,
                      onChanged: enabled
                          ? (value) => setState(() {
                              if (value != null) choice.accountType = value;
                            })
                          : null,
                      items: <DropdownMenuItem<int>>[
                        for (var kind = 0; kind < 8; kind++)
                          DropdownMenuItem<int>(
                            value: kind,
                            child: Text(s.accountKindName(kind)),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: ValueKey<String>('import_missing_icon_$index'),
                controller: choice.iconController,
                enabled: enabled,
                maxLength: 64,
                decoration: InputDecoration(
                  labelText: s.importMissingAccountIcon,
                  counterText: '',
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.importMissingAccountDefaultsHint,
                key: ValueKey<String>('import_missing_account_hint_$index'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  String _missingItemMeta(RstarStrings s, ImportMissingItemDto item) {
    final parts = <String>[];
    final detailType = item.detailType.toInt();
    if ((item.kind == 'group' || item.kind == 'category') &&
        detailType >= 0 &&
        detailType <= 3) {
      parts.add(s.importMissingTypeLabel(detailTypeName(detailType, s)));
    }
    if (item.kind == 'category' && item.parentGroupName.trim().isNotEmpty) {
      parts.add(s.importMissingParentGroup(item.parentGroupName.trim()));
    }
    return parts.join(' · ');
  }

  String _candidateLabel(
    RstarStrings s,
    ImportEntityOptionDto option,
    int index,
    int total,
  ) {
    final parts = <String>[option.name, s.importMissingKindName(option.kind)];
    final detailType = option.detailType.toInt();
    if ((option.kind == 'group' || option.kind == 'category') &&
        detailType >= 0 &&
        detailType <= 3) {
      parts.add(detailTypeName(detailType, s));
    }
    if (option.kind == 'category' && option.parentGroupName.trim().isNotEmpty) {
      parts.add(s.importMissingParentGroup(option.parentGroupName.trim()));
    }
    if (total > 1) parts.add(s.importMissingCandidateOrdinal(index + 1));
    return parts.join(' · ');
  }

  Widget _standardActionsCard(
    RstarStrings s,
    _StandardImportState st, {
    required bool enabled,
    required bool canSubmit,
    required bool skipAllCovered,
    required bool missingHandled,
  }) {
    final theme = Theme.of(context);
    final pre = st.preflight;
    final hasBad = pre.invalidRows.toInt() > 0;
    String? hint;
    if (!pre.issuesTruncated && !pre.missingItemsTruncated) {
      if (hasBad && !skipAllCovered) {
        hint = s.importSkipAllHint;
      } else if (!missingHandled) {
        hint = s.importMissingIncompleteHint;
      }
    }
    final confirmLabel = hasBad
        ? s.importConfirmSkipImport
        : s.importConfirmImport;
    final showSkipHint = hasBad && !skipAllCovered;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (st.submitting)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                0,
              ),
              child: Row(
                children: <Widget>[
                  const SizedBox(
                    width: Tokens.iconMd,
                    height: Tokens.iconMd,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Text(
                      '${s.importCommitting}…',
                      key: const ValueKey<String>(
                        'import_preflight_submitting',
                      ),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                0,
              ),
              child: Text(
                hint,
                key: ValueKey<String>(
                  showSkipHint
                      ? 'import_skip_all_hint'
                      : 'import_missing_incomplete_hint',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
              Tokens.s8,
            ),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                TextButton(
                  key: const ValueKey<String>('import_preflight_copy'),
                  onPressed: enabled
                      ? () => unawaited(_copyText(_preflightCopyText(s, st), s))
                      : null,
                  child: Text(s.importCopyReport),
                ),
                TextButton(
                  key: const ValueKey<String>('import_preflight_cancel'),
                  onPressed: enabled ? _cancelStandardImport : null,
                  child: Text(s.cancel),
                ),
                FilledButton(
                  key: const ValueKey<String>('import_preflight_confirm'),
                  onPressed: canSubmit ? _submitStandardImport : null,
                  child: Text(confirmLabel),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _accountInitSection(RstarStrings s, _AccountInitState st) {
    final enabled = !st.submitting && !_busy;
    final Widget content;
    if (st.error != null) {
      content = _accountInitErrorCard(s, st, enabled: enabled);
    } else {
      final pre = st.preflight;
      final canSubmit = _canSubmitAccountInit(s, st);
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _accountInitInfoCard(s, st, enabled: enabled),
          if (pre.invalidRows.toInt() > 0) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            _accountInitIssuesCard(s, pre.issues),
          ],
          if (pre.items.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            _accountInitItemsCard(s, st, enabled: enabled),
          ],
          const SizedBox(height: Tokens.s8),
          _accountInitActionsCard(
            s,
            st,
            enabled: enabled,
            canSubmit: canSubmit,
          ),
        ],
      );
    }
    return Column(
      key: const ValueKey<String>('account_init_review_section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[SectionHeader(s.accountInitReviewTitle), content],
    );
  }

  Widget _accountInitInfoCard(
    RstarStrings s,
    _AccountInitState st, {
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final pre = st.preflight;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Text(
              s.accountInitTargetBook(pre.bookName),
              key: const ValueKey<String>('account_init_target_book'),
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              0,
              Tokens.s16,
              Tokens.s4,
            ),
            child: CheckboxListTile(
              key: const ValueKey<String>('account_init_confirm_target'),
              value: st.targetConfirmed,
              onChanged: enabled
                  ? (value) =>
                        setState(() => st.targetConfirmed = value ?? false)
                  : null,
              title: Text(s.accountInitConfirmTarget),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
              dense: true,
            ),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('account_init_file_name'),
            child: _kvRow(s.importResultFile, st.displayName),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('account_init_count_total'),
            child: _kvRow(s.accountInitTotalCount(pre.total.toInt()), ''),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('account_init_count_create'),
            child: _kvRow(
              s.accountInitCreateCount(pre.createCount.toInt()),
              '',
            ),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('account_init_count_keep'),
            child: _kvRow(s.accountInitKeepCount(pre.keepCount.toInt()), ''),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('account_init_count_update_candidate'),
            child: _kvRow(
              s.accountInitUpdateCount(pre.updateCandidateCount.toInt()),
              '',
            ),
          ),
          _divider(),
          KeyedSubtree(
            key: const ValueKey<String>('account_init_count_invalid'),
            child: _kvRow(
              s.accountInitInvalidCount(pre.invalidRows.toInt()),
              '',
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s16,
              Tokens.s12,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  Icons.info_outline,
                  size: Tokens.iconSm,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Text(
                    s.accountInitSequentialHint,
                    key: const ValueKey<String>('account_init_sequential_hint'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (pre.invalidRows.toInt() > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s12,
              ),
              child: Text(
                s.accountInitInvalidNotice,
                key: const ValueKey<String>('account_init_invalid_notice'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          if (pre.total.toInt() <= 0 || pre.items.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s12,
              ),
              child: Text(
                s.accountInitEmptyNotice,
                key: const ValueKey<String>('account_init_empty_notice'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _accountInitIssuesCard(RstarStrings s, List<CsvRowIssueDto> issues) {
    final theme = Theme.of(context);
    return AppCard(
      key: const ValueKey<String>('account_init_issues_card'),
      padding: EdgeInsets.zero,
      child: Column(
        key: const ValueKey<String>('account_init_issues_list'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Text(
              s.accountInitInvalidCount(issues.length),
              style: theme.textTheme.titleSmall,
            ),
          ),
          for (var i = 0; i < issues.length && i < 200; i++)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: _AccountInitIssueDetail(issue: issues[i]),
            ),
        ],
      ),
    );
  }

  Widget _accountInitItemsCard(
    RstarStrings s,
    _AccountInitState st, {
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final items = st.preflight.items;
    final height = (items.length * 230.0).clamp(140.0, 420.0);
    return AppCard(
      key: const ValueKey<String>('account_init_items_card'),
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Text(
              s.accountInitItemsTitle(items.length),
              key: const ValueKey<String>('account_init_items_title'),
              style: theme.textTheme.titleSmall,
            ),
          ),
          SizedBox(
            height: height,
            child: ListView.builder(
              key: const ValueKey<String>('account_init_items_list'),
              primary: false,
              padding: EdgeInsets.zero,
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (index > 0) _divider(),
                    _accountInitItemRow(s, st, item, enabled: enabled),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _accountInitItemRow(
    RstarStrings s,
    _AccountInitState st,
    AccountInitPlanItemDto item, {
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final line = item.line.toInt();
    final name = item.name.trim();
    final kind = item.kind.toInt();
    final icon = item.icon.trim();
    final actionText = switch (item.action) {
      AccountInitActionDto.create => s.accountInitActionCreate,
      AccountInitActionDto.keepExisting => s.accountInitActionKeep,
      AccountInitActionDto.updateCandidate => s.accountInitActionUpdate,
    };
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final opening = moneyInputTextOf(
      item.openingBalanceCents.toInt(),
      currency: currency,
    );
    final limitCents = item.limitCents.toInt();
    final limit = limitCents == 0
        ? s.accountInitNone
        : moneyInputTextOf(limitCents, currency: currency);
    final selected = st.selectedUpdateNames.contains(name);
    final metaStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Padding(
      key: ValueKey<String>('account_init_item_$line'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (icon.isNotEmpty) ...<Widget>[
                Container(
                  padding: const EdgeInsets.all(Tokens.s4),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest,
                    borderRadius: Tokens.br8,
                  ),
                  child: Text(
                    icon,
                    key: ValueKey<String>('account_init_item_icon_$line'),
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                const SizedBox(width: Tokens.s8),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      name,
                      key: ValueKey<String>('account_init_item_name_$line'),
                      style: theme.textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.accountInitItemLine(line),
                      key: ValueKey<String>('account_init_item_line_$line'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Tokens.s8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s8,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.secondaryContainer,
                  borderRadius: Tokens.br8,
                ),
                child: Text(
                  actionText,
                  key: ValueKey<String>('account_init_action_$line'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Wrap(
            spacing: Tokens.s12,
            runSpacing: Tokens.s4,
            children: <Widget>[
              Text(
                s.accountKindName(kind),
                key: ValueKey<String>('account_init_item_kind_$line'),
                style: metaStyle,
              ),
              Text(
                s.accountInitCurrency(item.currencyCode),
                key: ValueKey<String>('account_init_item_currency_$line'),
                style: metaStyle,
              ),
              Text(
                s.accountInitOpeningLabel(opening),
                key: ValueKey<String>('account_init_item_opening_$line'),
                style: metaStyle,
              ),
              Text(
                s.accountInitLimitLabel(limit),
                key: ValueKey<String>('account_init_item_limit_$line'),
                style: metaStyle,
              ),
              Text(
                s.accountInitBillingDay(item.billingDate.toInt()),
                key: ValueKey<String>('account_init_item_billing_$line'),
                style: metaStyle,
              ),
              Text(
                s.accountInitRepayDay(item.repayDate.toInt()),
                key: ValueKey<String>('account_init_item_repay_$line'),
                style: metaStyle,
              ),
              Text(
                s.accountInitIncludeInNet(item.includeInNet),
                key: ValueKey<String>('account_init_item_in_net_$line'),
                style: metaStyle,
              ),
            ],
          ),
          if (item.openingIgnored)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s8,
                  vertical: Tokens.s4,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer.withValues(
                    alpha: 0.45,
                  ),
                  borderRadius: Tokens.br8,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.warning_amber_outlined,
                      size: Tokens.iconSm,
                      color: theme.colorScheme.error,
                    ),
                    const SizedBox(width: Tokens.s4),
                    Expanded(
                      child: Text(
                        s.accountInitOpeningIgnored,
                        key: ValueKey<String>(
                          'account_init_opening_ignored_$line',
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (item.action == AccountInitActionDto.updateCandidate)
            CheckboxListTile(
              key: ValueKey<String>('account_init_update_$line'),
              value: selected,
              onChanged: enabled
                  ? (value) => setState(() {
                      if (value == true) {
                        st.selectedUpdateNames.add(name);
                      } else {
                        st.selectedUpdateNames.remove(name);
                      }
                    })
                  : null,
              title: Text(s.accountInitUpdateExisting),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
              dense: true,
            ),
        ],
      ),
    );
  }

  Widget _accountInitActionsCard(
    RstarStrings s,
    _AccountInitState st, {
    required bool enabled,
    required bool canSubmit,
  }) {
    final theme = Theme.of(context);
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (st.submitting)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                0,
              ),
              child: Row(
                children: <Widget>[
                  const SizedBox(
                    width: Tokens.iconMd,
                    height: Tokens.iconMd,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Text(
                      '${s.accountInitApplying}…',
                      key: const ValueKey<String>('account_init_submitting'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
              Tokens.s8,
            ),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                TextButton(
                  key: const ValueKey<String>('account_init_repreflight'),
                  onPressed: enabled ? _repreflightAccountInit : null,
                  child: Text(s.importRepreflight),
                ),
                TextButton(
                  key: const ValueKey<String>('account_init_cancel'),
                  onPressed: enabled ? _cancelAccountInit : null,
                  child: Text(s.cancel),
                ),
                FilledButton(
                  key: const ValueKey<String>('account_init_confirm'),
                  onPressed: canSubmit ? _submitAccountInit : null,
                  child: Text(s.accountInitApply),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _accountInitErrorCard(
    RstarStrings s,
    _AccountInitState st, {
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final message = st.error!;
    final versionRejected = message == s.accountInitErrVersionUnsupported;
    return AppCard(
      key: const ValueKey<String>('account_init_error_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.error_outline,
                size: Tokens.iconMd,
                color: theme.colorScheme.error,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: KeyedSubtree(
                  key: versionRejected
                      ? const ValueKey<String>('version_rejected_notice')
                      : null,
                  child: Text(
                    message,
                    key: const ValueKey<String>('account_init_error'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (st.errorIssues.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            _AccountInitIssueList(issues: st.errorIssues),
          ],
          const SizedBox(height: Tokens.s8),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            children: <Widget>[
              TextButton(
                key: const ValueKey<String>('account_init_error_copy'),
                onPressed: enabled
                    ? () => unawaited(
                        _copyText('${s.accountInitReviewTitle}：$message', s),
                      )
                    : null,
                child: Text(s.importCopyError),
              ),
              TextButton(
                key: const ValueKey<String>('account_init_close'),
                onPressed: enabled ? _cancelAccountInit : null,
                child: Text(s.close),
              ),
              FilledButton(
                key: const ValueKey<String>('account_init_repreflight'),
                onPressed: enabled ? _repreflightAccountInit : null,
                child: Text(s.importRepreflight),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _accountInitResultCard(RstarStrings s, AccountInitReportDto report) {
    final theme = Theme.of(context);
    final name = _accountInitResultName;
    return AppCard(
      key: const ValueKey<String>('account_init_result_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.check_circle_outline,
                size: Tokens.iconMd,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: Text(
                  s.accountInitResultTitle,
                  key: const ValueKey<String>('account_init_result_title'),
                  style: theme.textTheme.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Text(
            s.accountInitResultSummary(
              report.created.toInt(),
              report.updated.toInt(),
              report.kept.toInt(),
            ),
            key: const ValueKey<String>('account_init_result_summary'),
            style: theme.textTheme.bodyLarge,
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.accountInitResultTotal(report.total.toInt()),
            key: const ValueKey<String>('account_init_result_total'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (name != null && name.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.exportNoticeFile(name),
              key: const ValueKey<String>('account_init_result_file'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey<String>('account_init_result_close'),
              onPressed: _dismissAccountInitResult,
              child: Text(s.close),
            ),
          ),
        ],
      ),
    );
  }

  Widget _runningCard(RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: Tokens.iconMd,
            height: Tokens.iconMd,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              '${_running ?? s.importStandardTitle}…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _errorCard(RstarStrings s, String message) {
    final scheme = Theme.of(context).colorScheme;
    final versionRejected = message == s.accountInitErrVersionUnsupported;
    final display = _isBareErrorText(s, message)
        ? message
        : '${s.importExportFailed}：$message';
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.error_outline,
                size: Tokens.iconMd,
                color: scheme.error,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: KeyedSubtree(
                  key: versionRejected
                      ? const ValueKey<String>('version_rejected_notice')
                      : null,
                  child: Text(
                    display,
                    key: const ValueKey<String>('page_error_message'),
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.error),
                  ),
                ),
              ),
            ],
          ),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              spacing: Tokens.s4,
              children: <Widget>[
                TextButton(
                  key: const ValueKey<String>('import_error_copy'),
                  onPressed: _busy ? null : () => _copyError(s, message),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, Tokens.touchTarget),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(s.importCopyError),
                ),
                TextButton(
                  onPressed: _busy ? null : _retry,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, Tokens.touchTarget),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(s.retry),
                ),
              ],
            ),
          ),
          if (_errorDiagnostic != null)
            Padding(
              padding: const EdgeInsets.only(left: Tokens.s32),
              child: _DiagnosticsExpansion(
                title: s.photoDiagnosticsTitle,
                code: _errorDiagnostic!,
              ),
            ),
        ],
      ),
    );
  }

  Widget _photoLoadingCard(String message, {VoidCallback? onCancel}) {
    final theme = Theme.of(context);
    return AppCard(
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: Tokens.iconMd,
            height: Tokens.iconMd,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (onCancel != null)
            TextButton(
              onPressed: onCancel,
              child: Text(stringsOf(context).cancel),
            ),
        ],
      ),
    );
  }

  Widget _noticeCard(RstarStrings s, String message) {
    final theme = Theme.of(context);
    return AppCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.info_outline,
            size: Tokens.iconMd,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: Tokens.s8),
          Expanded(child: Text(message, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }

  String _exportNoticeCopyText(RstarStrings s, _ExportNotice notice) {
    final b = StringBuffer()
      ..writeln(s.exportNoticesTitle)
      ..writeln(s.exportNoticeFile(notice.fileName));
    if (notice.formatVersion.trim().isNotEmpty) {
      b.writeln(s.exportNoticeFormat(notice.formatVersion));
    }
    if (notice.needsV2) {
      b.writeln(s.exportNeedsNewRstar);
      if (notice.v2Reasons.isNotEmpty) {
        b.writeln(s.exportV2ReasonsTitle);
        for (final code in notice.v2Reasons) {
          b.writeln('- ${exportV2ReasonText(code, s)}');
        }
      }
    }
    if (notice.warnings.isNotEmpty) {
      b.writeln(s.exportWarningsTitle);
      for (final warning in notice.warnings) {
        final count = warning.count > 0
            ? '（${s.exportWarningCount(warning.count)}）'
            : '';
        b.writeln('- ${exportWarningText(warning.code, s)}$count');
      }
    }
    if (notice.issuesTruncated) b.writeln(s.exportIssuesTruncatedNotice);
    if (!notice.reimportable) b.writeln(s.exportNotReimportable);
    return b.toString().trim();
  }

  Widget _exportNoticeCard(RstarStrings s, _ExportNotice notice) {
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      key: const ValueKey<String>('export_notice_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                notice.needsV2
                    ? Icons.warning_amber_outlined
                    : Icons.info_outline,
                size: Tokens.iconMd,
                color: notice.needsV2 ? theme.colorScheme.error : neutral,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      s.exportNoticesTitle,
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.exportNoticeFile(notice.fileName),
                      key: const ValueKey<String>('export_notice_file'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                    if (notice.formatVersion.trim().isNotEmpty)
                      Text(
                        s.exportNoticeFormat(notice.formatVersion),
                        key: const ValueKey<String>('export_notice_format'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: neutral,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (notice.needsV2) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              s.exportNeedsNewRstar,
              key: const ValueKey<String>('export_notice_needs_v2'),
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.error,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (notice.v2Reasons.isNotEmpty) ...<Widget>[
              const SizedBox(height: Tokens.s4),
              Text(
                s.exportV2ReasonsTitle,
                key: const ValueKey<String>('export_notice_v2_reasons_title'),
                style: theme.textTheme.labelLarge,
              ),
              for (var i = 0; i < notice.v2Reasons.length; i++)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '• ${exportV2ReasonText(notice.v2Reasons[i], s)}',
                    key: ValueKey<String>('export_notice_reason_$i'),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ],
          if (notice.warnings.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              s.exportWarningsTitle,
              key: const ValueKey<String>('export_notice_warnings_title'),
              style: theme.textTheme.labelLarge,
            ),
            for (var i = 0; i < notice.warnings.length; i++)
              Padding(
                padding: const EdgeInsets.only(top: Tokens.s4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        exportWarningText(notice.warnings[i].code, s),
                        key: ValueKey<String>('export_notice_warning_$i'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    if (notice.warnings[i].count > 0) ...<Widget>[
                      const SizedBox(width: Tokens.s8),
                      Text(
                        s.exportWarningCount(notice.warnings[i].count),
                        key: ValueKey<String>('export_notice_warning_count_$i'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: neutral,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
          if (notice.issuesTruncated)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Text(
                s.exportIssuesTruncatedNotice,
                key: const ValueKey<String>('export_notice_truncated'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          if (!notice.reimportable)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Text(
                s.exportNotReimportable,
                key: const ValueKey<String>('export_notice_not_reimportable'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          const SizedBox(height: Tokens.s4),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Tokens.s8,
            children: <Widget>[
              TextButton(
                key: const ValueKey<String>('export_notice_copy'),
                onPressed: () => unawaited(
                  _copyText(
                    _exportNoticeCopyText(s, notice),
                    s,
                    copiedToast: s.exportNoticeCopied,
                  ),
                ),
                child: Text(s.exportCopyNotice),
              ),
              TextButton(
                key: const ValueKey<String>('export_notice_close'),
                onPressed: () => setState(() => _exportNotice = null),
                child: Text(s.close),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _photoImportProgressCard(
    RstarStrings s,
    PhotoImportProgressDto progress,
  ) {
    final theme = Theme.of(context);
    final stateText = switch (progress.state) {
      PhotoImportStateDto.running => s.photoImportRunning,
      PhotoImportStateDto.canceling => s.photoImportCanceling,
      PhotoImportStateDto.finalizing => s.photoImportFinalizing,
      PhotoImportStateDto.done => s.photoImportDoneState,
      PhotoImportStateDto.failed => s.photoImportFailedState,
      PhotoImportStateDto.canceled => s.photoImportCanceled,
    };
    final canCancel = progress.state == PhotoImportStateDto.running;
    final showCancel =
        progress.state == PhotoImportStateDto.running ||
        progress.state == PhotoImportStateDto.canceling ||
        progress.state == PhotoImportStateDto.finalizing;
    final totalPhotos = progress.totalPhotos.toInt();
    final processedPhotos = progress.processedPhotos.toInt();
    final totalRows = progress.totalRows.toInt();
    final processedRows = progress.processedRows.toInt();
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              if (progress.state == PhotoImportStateDto.running ||
                  progress.state == PhotoImportStateDto.canceling ||
                  progress.state == PhotoImportStateDto.finalizing)
                const SizedBox(
                  width: Tokens.iconMd,
                  height: Tokens.iconMd,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  progress.state == PhotoImportStateDto.done
                      ? Icons.check_circle_outline
                      : progress.state == PhotoImportStateDto.canceled
                      ? Icons.cancel_outlined
                      : Icons.error_outline,
                  size: Tokens.iconMd,
                ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Text(stateText, style: theme.textTheme.bodyMedium),
              ),
            ],
          ),
          if (totalPhotos > 0) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            LinearProgressIndicator(
              value: (processedPhotos / totalPhotos).clamp(0.0, 1.0),
            ),
            const SizedBox(height: Tokens.s4),
            Text(
              s.photoImportProgressPhotos(processedPhotos, totalPhotos),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          if (totalRows > 0)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.photoImportProgressRows(processedRows, totalRows),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (showCancel)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: canCancel ? _cancelPhotoImport : null,
                child: Text(s.photoImportCancel),
              ),
            ),
        ],
      ),
    );
  }

  Widget _photoExportProgressCard(
    RstarStrings s,
    PhotoExportProgressDto progress,
  ) {
    final theme = Theme.of(context);
    final stateText = switch (progress.state) {
      PhotoExportStateDto.running => s.photoExportRunning,
      PhotoExportStateDto.canceling => s.photoExportCanceling,
      PhotoExportStateDto.finalizing => s.photoExportFinalizing,
      PhotoExportStateDto.done => s.photoImportDoneState,
      PhotoExportStateDto.failed => s.photoImportFailedState,
      PhotoExportStateDto.canceled => s.photoExportCanceled,
    };
    final canCancel = progress.state == PhotoExportStateDto.running;
    final showCancel =
        progress.state == PhotoExportStateDto.running ||
        progress.state == PhotoExportStateDto.canceling ||
        progress.state == PhotoExportStateDto.finalizing;
    final totalPhotos = progress.totalPhotos.toInt();
    final processedPhotos = progress.processedPhotos.toInt();
    final totalRows = progress.totalRows.toInt();
    final processedRows = progress.processedRows.toInt();
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              if (progress.state == PhotoExportStateDto.running ||
                  progress.state == PhotoExportStateDto.canceling ||
                  progress.state == PhotoExportStateDto.finalizing)
                const SizedBox(
                  width: Tokens.iconMd,
                  height: Tokens.iconMd,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  progress.state == PhotoExportStateDto.done
                      ? Icons.check_circle_outline
                      : progress.state == PhotoExportStateDto.canceled
                      ? Icons.cancel_outlined
                      : Icons.error_outline,
                  size: Tokens.iconMd,
                ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Text(stateText, style: theme.textTheme.bodyMedium),
              ),
            ],
          ),
          if (totalPhotos > 0) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            LinearProgressIndicator(
              value: (processedPhotos / totalPhotos).clamp(0.0, 1.0),
            ),
            const SizedBox(height: Tokens.s4),
            Text(
              s.photoExportProgressPhotos(processedPhotos, totalPhotos),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          if (totalRows > 0)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.photoExportProgressRows(processedRows, totalRows),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (showCancel)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: canCancel ? _cancelPhotoExport : null,
                child: Text(s.photoExportCancel),
              ),
            ),
        ],
      ),
    );
  }

  Widget _photoImportResultCard(RstarStrings s, PhotoImportReportDto report) {
    final theme = Theme.of(context);
    final isSupplement = report.mode == PhotoImportModeDto.supplementExisting;
    final imported = report.imported.toInt();
    final skipped = report.skipped.toInt();
    final partial = !isSupplement && imported > 0 && skipped > 0;
    final mainText = isSupplement
        ? s.photoImportSupplementResult(
            report.affectedRows.toInt(),
            report.photosLinked.toInt(),
          )
        : imported == 0
        ? s.photoImportNothingImported(skipped)
        : skipped > 0
        ? s.photoImportPartialSuccess(imported, skipped)
        : s.photoImportFullSuccess(imported);
    final target = _photoImportTarget;
    final undone =
        _photoImportUndoneSupplementId == report.supplementId.toInt();
    return Column(
      children: <Widget>[
        AppCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.all(Tokens.s16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      partial || (isSupplement && skipped > 0)
                          ? Icons.warning_amber_outlined
                          : Icons.check_circle_outline,
                      size: Tokens.iconMd,
                      color: partial || (isSupplement && skipped > 0)
                          ? theme.colorScheme.tertiary
                          : theme.colorScheme.primary,
                    ),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: Text(
                        isSupplement
                            ? s.photoImportSupplementDoneTitle
                            : mainText,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                  ],
                ),
              ),
              if (_photoImportSourceName != null) ...<Widget>[
                _divider(),
                _kvRow(s.importResultFile, _photoImportSourceName!),
              ],
              if (isSupplement) ...<Widget>[
                _divider(),
                _kvRow(mainText, ''),
                if (target != null) ...<Widget>[
                  _divider(),
                  _kvRow(
                    s.photoImportSupplementTargetMeta(
                      target.fileName,
                      localMmddHhmm(target.importedAtMs),
                      target.rowCount,
                    ),
                    '',
                  ),
                ],
              ] else ...<Widget>[
                _divider(),
                _kvRow(s.importTotalRows(report.total.toInt()), ''),
                _divider(),
                _kvRow(s.importImportedRows(imported), ''),
                _divider(),
                _kvRow(s.importSkippedRows(skipped), ''),
              ],
              _divider(),
              _kvRow(
                s.photoImportPhotosLinked(
                  report.photosLinked.toInt(),
                  report.photosWritten.toInt(),
                  report.photosReused.toInt(),
                ),
                '',
              ),
              if (report.issues.isNotEmpty) ...<Widget>[
                _divider(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s8,
                    Tokens.s16,
                    Tokens.s4,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      s.importIssuesTitle(report.issues.length),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                ),
                for (final issue in report.issues)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Tokens.s16,
                      Tokens.s4,
                      Tokens.s16,
                      Tokens.s4,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        s.importIssueLine(
                          issue.line.toInt(),
                          s.csvRowIssueText(
                            issue.code.isNotEmpty ? issue.code : issue.reason,
                          ),
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
              ] else if (skipped > 0)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s8,
                    Tokens.s16,
                    Tokens.s12,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      s.importRowDetailsUnavailable,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (isSupplement && report.supplementId.toInt() != 0) ...<Widget>[
          const SizedBox(height: Tokens.s8),
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (_photoImportUndoMessage != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: Tokens.s8),
                    child: Text(
                      _photoImportUndoMessage!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: undone
                            ? theme.colorScheme.onSurfaceVariant
                            : theme.colorScheme.error,
                      ),
                    ),
                  ),
                if (!undone)
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.tonal(
                      onPressed: _busy
                          ? null
                          : () => _confirmUndoSupplement(
                              report.supplementId.toInt(),
                              report.affectedRows.toInt(),
                            ),
                      child: Text(s.photoImportSupplementUndoButton),
                    ),
                  ),
                if (_photoImportDiagnostic != null)
                  _DiagnosticsExpansion(
                    title: s.photoDiagnosticsTitle,
                    code: _photoImportDiagnostic!,
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _photoExportSkippedSection(
    RstarStrings s,
    PhotoExportReportDto report,
  ) {
    final theme = Theme.of(context);
    Widget group(String title, List<PhotoExportSkippedPhotoDto> items) {
      if (items.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s4,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: Tokens.s4),
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: Tokens.s4),
                child: Text(
                  photoExportSkipLineText(item, s),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s16,
            Tokens.s16,
            0,
          ),
          child: Text(
            s.photoExportSkippedSectionTitle,
            style: theme.textTheme.titleSmall,
          ),
        ),
        group(
          s.photoExportMissingTitle(report.missingPhotos.length),
          report.missingPhotos,
        ),
        group(
          s.photoExportUnsupportedTitle(report.unsupportedPhotos.length),
          report.unsupportedPhotos,
        ),
        group(
          s.photoExportInvalidTitle(report.invalidRefs.length),
          report.invalidRefs,
        ),
        _divider(),
      ],
    );
  }

  Widget _photoExportResultCard(RstarStrings s, PhotoExportReportDto report) {
    final theme = Theme.of(context);
    final probe = _photoExportProbe;
    if (probe == null) return const SizedBox.shrink();
    final skipped =
        report.photosSkippedMissing.toInt() +
        report.photosSkippedUnsupported.toInt() +
        report.photosSkippedInvalid.toInt();
    final hasSkipped = skipped > 0;
    final partial = report.photosIncluded.toInt() > 0 && hasSkipped;
    final mainText = photoExportResultText(report, probe, s);
    final saved = _photoExportSaved;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (hasSkipped) _photoExportSkippedSection(s, report),
          Padding(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  hasSkipped
                      ? Icons.warning_amber_outlined
                      : Icons.check_circle_outline,
                  size: Tokens.iconMd,
                  color: hasSkipped
                      ? theme.colorScheme.tertiary
                      : theme.colorScheme.primary,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(mainText, style: theme.textTheme.titleSmall),
                      if (partial)
                        Padding(
                          padding: const EdgeInsets.only(top: Tokens.s4),
                          child: Text(
                            s.photoExportPartialNote,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          _divider(),
          _kvRow(s.photoExportRows(report.ledgerRows.toInt()), ''),
          _divider(),
          _kvRow(
            s.photoExportPhotosSummary(
              probe.referencedPhotos.toInt(),
              report.photosIncluded.toInt(),
            ),
            '',
          ),
          if (hasSkipped) ...<Widget>[
            _divider(),
            _kvRow(
              s.photoExportSkippedSummary(
                report.photosSkippedMissing.toInt(),
                report.photosSkippedUnsupported.toInt(),
                report.photosSkippedInvalid.toInt(),
              ),
              '',
            ),
          ],
          _divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Text(
              s.photoExportPrivacy,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (_photoExportNotice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s4,
              ),
              child: Text(
                _photoExportNotice!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: saved == true
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
              Tokens.s8,
            ),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                TextButton(
                  onPressed: _busy ? null : _restartPhotoExport,
                  child: Text(s.photoExportRestart),
                ),
                if (saved != true)
                  FilledButton(
                    onPressed: _busy ? null : _savePhotoExport,
                    child: Text(
                      _photoExportNotice == null
                          ? s.photoExportSaveAction
                          : s.photoExportSaveAgain,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _importResultCard(RstarStrings s, ImportReportDto report) {
    final theme = Theme.of(context);
    final name = _importName;
    final created = s.importCreatedSummary(
      _importCreatedAccounts,
      _importCreatedGroups,
      _importCreatedCategories,
      _importCreatedMembers,
    );
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: <Widget>[
          if (name != null) ...<Widget>[
            _kvRow(s.importResultFile, name),
            _divider(),
          ],
          _kvRow(s.importTotalRows(report.total.toInt()), ''),
          _divider(),
          _kvRow(s.importImportedRows(report.imported.toInt()), ''),
          _divider(),
          _kvRow(s.importSkippedRows(report.skipped.toInt()), ''),
          if (report.batchId.toInt() > 0) ...<Widget>[
            _divider(),
            KeyedSubtree(
              key: const ValueKey<String>('import_result_batch_id'),
              child: _kvRow(s.importBatchId(report.batchId.toInt()), ''),
            ),
          ],
          if (created.isNotEmpty) ...<Widget>[
            _divider(),
            KeyedSubtree(
              key: const ValueKey<String>('import_result_created'),
              child: _kvRow(created, ''),
            ),
          ],
          if (report.issues.isNotEmpty) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s4,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  s.importIssuesTitle(report.issues.length),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            ),
            for (final issue in report.issues)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s4,
                  Tokens.s16,
                  Tokens.s4,
                ),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    s.importIssueLine(
                      issue.line.toInt(),
                      s.csvRowIssueText(
                        issue.code.isNotEmpty ? issue.code : issue.reason,
                      ),
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            const SizedBox(height: Tokens.s8),
          ] else if (report.skipped > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s12,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  s.importRowDetailsUnavailable,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
              Tokens.s4,
            ),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey<String>('import_result_copy'),
                onPressed: () =>
                    unawaited(_copyText(_resultCopyText(s, report), s)),
                child: Text(s.importCopyReport),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _kvRow(String label, String value, {TextStyle? valueStyle}) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s16,
          vertical: Tokens.s12,
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: valueStyle ?? theme.textTheme.bodyMedium,
              ),
            ),
            if (value.isNotEmpty)
              Flexible(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}

class _PhotoImportTargetInfo {
  const _PhotoImportTargetInfo({
    required this.batchId,
    required this.rowCount,
    required this.fileName,
    required this.importedAtMs,
  });

  final int batchId;
  final int rowCount;
  final String fileName;
  final int importedAtMs;
}

class _PhotoImportDecision {
  const _PhotoImportDecision({
    required this.mode,
    required this.allowDuplicate,
  });

  final PhotoImportModeDto mode;
  final bool allowDuplicate;
}

class _PhotoImportConfirmDialog extends StatelessWidget {
  const _PhotoImportConfirmDialog({
    required this.sourceName,
    required this.probe,
    required this.target,
    required this.availableBytes,
    required this.requiredBytes,
  });

  final String sourceName;
  final PhotoImportProbeDto probe;
  final _PhotoImportTargetInfo? target;
  final int availableBytes;
  final int requiredBytes;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final conflictRows = probe.conflictRows.toInt();
    final invalidRows = probe.invalidImgRows.toInt();
    final hasConflict = conflictRows > 0 || invalidRows > 0;
    final target = this.target;
    return AlertDialog(
      title: Text(s.photoImportConfirmTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('${s.importResultFile}：$sourceName'),
              const SizedBox(height: Tokens.s8),
              Text(
                s.photoImportPhotosLine(
                  probe.totalPhotos.toInt(),
                  _formatBytes(probe.totalUncompressedBytes.toInt()),
                ),
              ),
              const SizedBox(height: Tokens.s8),
              Text(
                s.photoImportSpaceLine(
                  _formatBytes(availableBytes),
                  _formatBytes(requiredBytes),
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (target != null) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(
                  s.photoImportTargetTitle,
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: Tokens.s4),
                Text(
                  s.photoImportTargetLine(
                    target.fileName,
                    localMmddHhmm(target.importedAtMs),
                    target.rowCount,
                  ),
                ),
              ],
              if (hasConflict) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(
                  s.photoSupplementConflict(conflictRows, invalidRows),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
                if (conflictRows > 200) ...<Widget>[
                  const SizedBox(height: Tokens.s8),
                  Text(
                    s.photoImportConflictTruncated,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (probe.conflictItems.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Tokens.s4),
                  Theme(
                    data: theme.copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      childrenPadding: EdgeInsets.zero,
                      title: Text(
                        s.photoImportConflictListTitle,
                        style: theme.textTheme.bodyMedium,
                      ),
                      children: <Widget>[
                        for (final item in probe.conflictItems.take(200))
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: Tokens.s4),
                              child: Text(
                                s.photoImportConflictRowLine(
                                  item.dataRow.toInt(),
                                  item.existingPhotoCount.toInt(),
                                ),
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ] else if (target != null) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(
                  s.photoImportNewBatchNote,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: Tokens.s12),
              Text(
                s.photoImportPrivacy,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        if (hasConflict) ...<Widget>[
          FilledButton(
            onPressed: null,
            child: Text(s.photoImportSupplementAction),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.new_,
                allowDuplicate: true,
              ),
            ),
            child: Text(s.photoImportNewDuplicateAction),
          ),
        ] else if (target != null) ...<Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.new_,
                allowDuplicate: true,
              ),
            ),
            child: Text(s.photoImportNewDuplicateAction),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.supplementExisting,
                allowDuplicate: false,
              ),
            ),
            child: Text(s.photoImportSupplementAction),
          ),
        ] else
          FilledButton(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.new_,
                allowDuplicate: false,
              ),
            ),
            child: Text(s.photoImportNewAction),
          ),
      ],
    );
  }
}

class _PhotoDuplicateBatchDialog extends StatelessWidget {
  const _PhotoDuplicateBatchDialog({required this.batch});

  final ImportBatchDto batch;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.photoImportDuplicateExistingTitle),
      content: Text(
        s.photoImportDuplicateExistingLine(
          batch.fileName.isEmpty ? batch.source : batch.fileName,
          localMmddHhmm(batch.createdMs.toInt()),
          batch.total.toInt(),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(
            const _PhotoImportDecision(
              mode: PhotoImportModeDto.new_,
              allowDuplicate: true,
            ),
          ),
          child: Text(s.photoImportDuplicateChooseNew),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            const _PhotoImportDecision(
              mode: PhotoImportModeDto.supplementExisting,
              allowDuplicate: false,
            ),
          ),
          child: Text(s.photoImportDuplicateChooseSupplement),
        ),
      ],
    );
  }
}

class _PhotoFallbackConflictDialog extends StatelessWidget {
  const _PhotoFallbackConflictDialog({required this.sourceName});

  final String sourceName;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.photoImportFallbackConflictTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('${s.importResultFile}：$sourceName'),
          const SizedBox(height: Tokens.s8),
          Text(s.photoSupplementConflictFallback),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s.photoImportNewDuplicateAction),
        ),
      ],
    );
  }
}

class _PhotoExportConfirmDialog extends StatelessWidget {
  const _PhotoExportConfirmDialog({
    required this.probe,
    required this.availableBytes,
    required this.requiredBytes,
  });

  final PhotoExportProbeDto probe;
  final int availableBytes;
  final int requiredBytes;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(s.photoExportConfirmTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(s.photoExportScopeTitle, style: theme.textTheme.titleSmall),
              const SizedBox(height: Tokens.s4),
              Text(s.photoExportScopeBody),
              const SizedBox(height: Tokens.s12),
              Text(s.photoExportRows(probe.ledgerRows.toInt())),
              const SizedBox(height: Tokens.s4),
              Text(
                s.photoExportPhotosSummary(
                  probe.referencedPhotos.toInt(),
                  probe.includedPhotos.toInt(),
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.photoExportSkippedSummary(
                  probe.missingPhotos.toInt(),
                  probe.unsupportedPhotos.toInt(),
                  probe.invalidRefs.toInt(),
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.photoExportSpaceLine(
                  _formatBytes(availableBytes),
                  _formatBytes(requiredBytes),
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Tokens.s12),
              Text(
                s.photoExportPrivacy,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s.photoExportAction),
        ),
      ],
    );
  }
}

class _PhotoSupplementsDialog extends StatefulWidget {
  const _PhotoSupplementsDialog({
    required this.gateway,
    required this.batch,
    required this.onChanged,
  });

  final PhotoPackageGateway gateway;
  final ImportBatchDto batch;
  final Future<void> Function() onChanged;

  @override
  State<_PhotoSupplementsDialog> createState() =>
      _PhotoSupplementsDialogState();
}

class _PhotoSupplementsDialogState extends State<_PhotoSupplementsDialog> {
  bool _loading = true;
  List<PhotoSupplementDto> _items = const <PhotoSupplementDto>[];
  String? _error;
  String? _notice;
  String? _diagnostic;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await widget.gateway.listSupplements(
        widget.batch.id.toInt(),
      );
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _error = errorText(e).contains('PHOTO_PKG_ERR:')
            ? photoImportErrorText(e, s)
            : s.importExportFailed;
        _diagnostic = photoPackageDiagnosticCode(e);
      });
    }
  }

  Future<void> _undo(PhotoSupplementDto item) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoImportAuditUndoAction),
        content: Text(s.photoUndoConfirm(item.affectedRows.toInt())),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.photoImportAuditUndoAction),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final result = await widget.gateway.undoSupplement(
        item.supplementId.toInt(),
        widget.gateway.nowMs(),
      );
      await widget.onChanged();
      if (!mounted) return;
      setState(() {
        _notice = s.photoImportUndoDone(
          result.affectedRows.toInt(),
          result.removedKeys.toInt(),
          result.removedFiles.toInt(),
        );
        _diagnostic = null;
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _notice = photoUndoErrorText(e, s);
        _diagnostic = photoPackageDiagnosticCode(e);
      });
      if (_isPhotoErrorCode(e, 'supplement_already_undone')) {
        await _load();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(s.photoImportAuditTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.photoImportTargetLine(
                    widget.batch.fileName.isEmpty
                        ? widget.batch.source
                        : widget.batch.fileName,
                    localMmddHhmm(widget.batch.createdMs.toInt()),
                    widget.batch.total.toInt(),
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Tokens.s12),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: Tokens.s16),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_error != null)
                  Text(
                    _error!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  )
                else if (_items.isEmpty)
                  Text(s.photoImportUndoNoRecords)
                else
                  for (var i = 0; i < _items.length; i++) ...<Widget>[
                    if (i > 0) const Divider(height: Tokens.s16),
                    Builder(
                      builder: (_) {
                        final item = _items[i];
                        final undoneAt = item.undoneAtMs;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              s.photoImportAuditRecordLine(
                                localMmddHhmm(item.createdAtMs.toInt()),
                                item.affectedRows.toInt(),
                                item.sourceFileName.isEmpty
                                    ? s.photoExportUnknownFile
                                    : item.sourceFileName,
                              ),
                              style: theme.textTheme.bodyMedium,
                            ),
                            const SizedBox(height: Tokens.s4),
                            Text(
                              undoneAt == null
                                  ? s.photoImportAuditStatusActive
                                  : s.photoImportAuditStatusUndone(
                                      localMmddHhmm(undoneAt.toInt()),
                                    ),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: undoneAt == null
                                    ? theme.colorScheme.primary
                                    : theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            if (undoneAt == null)
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton(
                                  onPressed: () => _undo(item),
                                  child: Text(s.photoImportAuditUndoAction),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ],
                if (_notice != null) ...<Widget>[
                  const SizedBox(height: Tokens.s12),
                  Text(_notice!, style: theme.textTheme.bodySmall),
                ],
                if (_diagnostic != null)
                  _DiagnosticsExpansion(
                    title: s.photoDiagnosticsTitle,
                    code: _diagnostic!,
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.close),
        ),
      ],
    );
  }
}

class _DiagnosticsExpansion extends StatefulWidget {
  const _DiagnosticsExpansion({required this.title, required this.code});

  final String title;
  final String code;

  @override
  State<_DiagnosticsExpansion> createState() => _DiagnosticsExpansionState();
}

class _DiagnosticsExpansionState extends State<_DiagnosticsExpansion> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        TextButton(
          onPressed: () => setState(() => _expanded = !_expanded),
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, Tokens.touchTarget),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(widget.title),
        ),
        if (_expanded)
          SelectableText(
            widget.code,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontFamily: 'monospace',
            ),
          ),
      ],
    );
  }
}

class _AccountInitState {
  _AccountInitState({
    required this.path,
    required this.displayName,
    required this.cacheCopy,
    required this.preflight,
  });

  final String path;
  final String displayName;
  final bool cacheCopy;
  final AccountInitPreflightDto preflight;
  final Set<String> selectedUpdateNames = <String>{};
  bool targetConfirmed = false;
  bool submitting = false;
  String? error;
  List<CsvRowIssueDto> errorIssues = const <CsvRowIssueDto>[];
}

class _ExportWarning {
  const _ExportWarning({required this.code, required this.count});

  final String code;
  final int count;
}

class _ExportNotice {
  const _ExportNotice({
    required this.fileName,
    required this.formatVersion,
    required this.needsV2,
    required this.v2Reasons,
    required this.warnings,
    required this.issuesTruncated,
    required this.reimportable,
  });

  factory _ExportNotice.fromCsv(CsvExportDto dto, String fileName) =>
      _ExportNotice(
        fileName: fileName,
        formatVersion: dto.formatVersion,
        needsV2: dto.needsV2,
        v2Reasons: dto.v2Reasons,
        warnings: <_ExportWarning>[
          for (final issue in dto.issues)
            _ExportWarning(code: issue.code, count: issue.count.toInt()),
        ],
        issuesTruncated: dto.issuesTruncated,
        reimportable: dto.reimportable,
      );

  factory _ExportNotice.fromXlsx(ExportFileDto dto, String fileName) =>
      _ExportNotice(
        fileName: fileName,
        formatVersion: dto.formatVersion,
        needsV2: dto.needsV2,
        v2Reasons: dto.v2Reasons,
        warnings: <_ExportWarning>[
          for (final issue in dto.issues)
            _ExportWarning(code: issue.code, count: issue.count.toInt()),
        ],
        issuesTruncated: dto.issuesTruncated,
        reimportable: dto.reimportable,
      );

  final String fileName;
  final String formatVersion;
  final bool needsV2;
  final List<String> v2Reasons;
  final List<_ExportWarning> warnings;
  final bool issuesTruncated;
  final bool reimportable;

  bool get hasNotice =>
      needsV2 || warnings.isNotEmpty || issuesTruncated || !reimportable;
}

class _AccountInitIssueList extends StatelessWidget {
  const _AccountInitIssueList({required this.issues});

  final List<CsvRowIssueDto> issues;

  @override
  Widget build(BuildContext context) {
    final sorted = <CsvRowIssueDto>[...issues]
      ..sort((a, b) => a.line.toInt().compareTo(b.line.toInt()));
    return Column(
      key: const ValueKey<String>('account_init_issues_list'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (var i = 0; i < sorted.length && i < 200; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s4),
            child: _AccountInitIssueDetail(issue: sorted[i]),
          ),
      ],
    );
  }
}

class _AccountInitIssueDetail extends StatefulWidget {
  const _AccountInitIssueDetail({required this.issue});

  final CsvRowIssueDto issue;

  @override
  State<_AccountInitIssueDetail> createState() =>
      _AccountInitIssueDetailState();
}

class _AccountInitIssueDetailState extends State<_AccountInitIssueDetail> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final line = widget.issue.line.toInt();
    final code = widget.issue.code.trim();
    final localized = accountInitIssueText(code, widget.issue.reason, s);
    final reason = widget.issue.reason.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: Tokens.s8),
          child: Text(
            s.importIssueLine(line, localized),
            key: ValueKey<String>('account_init_issue_title_$line'),
            style: theme.textTheme.bodyMedium,
          ),
        ),
        TextButton(
          key: ValueKey<String>('account_init_issue_toggle_$line'),
          onPressed: () => setState(() => _expanded = !_expanded),
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, Tokens.touchTarget),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(s.importIssueDetails),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s4),
            child: Text(
              reason.isEmpty
                  ? s.importIssueReasonUnavailable
                  : s.importIssueReasonDetail(reason),
              key: ValueKey<String>('account_init_issue_reason_$line'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}

class _StandardImportState {
  _StandardImportState({
    required this.path,
    required this.displayName,
    required this.cacheCopy,
    required this.preflight,
  }) : choices = <_MissingItemChoice>[
         for (final item in preflight.missingItems) _MissingItemChoice(item),
       ];

  final String path;
  final String displayName;
  final bool cacheCopy;
  final ImportPreflightDto preflight;
  final List<_MissingItemChoice> choices;
  final Set<int> skippedIssueLines = <int>{};
  final Set<int> skippedGroupKeys = <int>{};
  bool targetConfirmed = false;
  bool duplicateConfirmed = false;
  bool submitting = false;
  String? error;
}

class _MissingItemChoice {
  _MissingItemChoice(this.item)
    : nameController = TextEditingController(text: item.name),
      iconController = TextEditingController();

  final ImportMissingItemDto item;
  final TextEditingController nameController;
  final TextEditingController iconController;
  String? action;
  int? candidateId;
  int accountType = 0;

  void reset() {
    action = null;
    candidateId = null;
    nameController.text = item.name;
    accountType = 0;
    iconController.clear();
  }

  void dispose() {
    nameController.dispose();
    iconController.dispose();
  }
}

class _SkipUnit {
  _SkipUnit._({
    this.issue,
    this.groupIndex,
    this.group,
    this.memberIssues = const <CsvRowIssueDto>[],
    required this.firstLine,
  });

  factory _SkipUnit.issue(CsvRowIssueDto issue) =>
      _SkipUnit._(issue: issue, firstLine: issue.line.toInt());

  factory _SkipUnit.group(
    int groupIndex,
    ImportRowGroupDto group,
    List<CsvRowIssueDto> memberIssues,
    int firstLine,
  ) => _SkipUnit._(
    groupIndex: groupIndex,
    group: group,
    memberIssues: memberIssues,
    firstLine: firstLine,
  );

  final CsvRowIssueDto? issue;
  final int? groupIndex;
  final ImportRowGroupDto? group;
  final List<CsvRowIssueDto> memberIssues;
  final int firstLine;

  bool get isGroup => group != null;
}

class _IssueDetailView extends StatefulWidget {
  const _IssueDetailView({required this.issue, required this.keyPrefix});

  final CsvRowIssueDto issue;
  final String keyPrefix;

  @override
  State<_IssueDetailView> createState() => _IssueDetailViewState();
}

class _IssueDetailViewState extends State<_IssueDetailView> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final line = widget.issue.line.toInt();
    final localized = s.csvRowIssueText(
      widget.issue.code.isNotEmpty ? widget.issue.code : widget.issue.reason,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: Tokens.s12),
          child: Text(
            s.importIssueLine(line, localized),
            key: ValueKey<String>('${widget.keyPrefix}_title_$line'),
            style: theme.textTheme.bodyMedium,
          ),
        ),
        TextButton(
          key: ValueKey<String>('${widget.keyPrefix}_toggle_$line'),
          onPressed: () => setState(() => _expanded = !_expanded),
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, Tokens.touchTarget),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(s.importIssueDetails),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s4),
            child: Text(
              widget.issue.reason.isEmpty
                  ? s.importIssueReasonUnavailable
                  : s.importIssueReasonDetail(widget.issue.reason),
              key: ValueKey<String>('${widget.keyPrefix}_reason_$line'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}
