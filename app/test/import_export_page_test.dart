// 导入导出页单入口、统一预检工作台与严格 3 项导出回归（合成数据）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const int _fixedNow = 1766300000000;
const int _offsetMs = 8 * 3600 * 1000;

RstarStrings _strings(String locale) =>
    locale == 'zh' ? const RstarStringsZh() : const RstarStringsEn();

AppInfo _appInfo({int bookId = 1, String bookName = '日常账本'}) => AppInfo(
  bookId: bookId,
  bookName: bookName,
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

CsvRowIssueDto _issue(int line, String code, {String reason = ''}) =>
    CsvRowIssueDto(line: line, code: code, reason: reason);

AccountInitPlanItemDto _accountItem(
  int line,
  String name, {
  int kind = 0,
  AccountInitActionDto action = AccountInitActionDto.create,
}) => AccountInitPlanItemDto(
  line: line,
  name: name,
  kind: kind,
  icon: '',
  currencyCode: 'CNY',
  openingBalanceCents: 0,
  limitCents: 0,
  billingDate: 0,
  repayDate: 0,
  includeInNet: true,
  action: action,
  openingIgnored: false,
);

AccountInitPreflightDto _accountPreflight({
  List<AccountInitPlanItemDto>? items,
  int create = 1,
  int keep = 0,
  int update = 0,
}) {
  final resolved = items ?? <AccountInitPlanItemDto>[_accountItem(3, '现金账户')];
  return AccountInitPreflightDto(
    bookId: 1,
    bookName: '日常账本',
    formatVersion: 'rstar-account-init-v1',
    sourceSha256: 'accounts-sha',
    total: resolved.length,
    createCount: create,
    keepCount: keep,
    updateCandidateCount: update,
    invalidRows: 0,
    issues: const <CsvRowIssueDto>[],
    items: resolved,
  );
}

ImportEntityOptionDto _option(int id, String name) => ImportEntityOptionDto(
  id: id,
  name: name,
  kind: 'group',
  detailType: 0,
  parentGroupName: '',
);

ImportMissingItemDto _missing({
  String kind = 'group',
  String name = '餐饮',
  int detailType = 0,
  List<ImportEntityOptionDto>? candidates,
  bool ambiguous = false,
}) => ImportMissingItemDto(
  kind: kind,
  name: name,
  detailType: detailType,
  parentGroupName: '',
  ambiguous: ambiguous,
  candidates: candidates ?? <ImportEntityOptionDto>[_option(41, '伙食')],
  nameConflict: false,
  conflictingParentGroups: const <String>[],
);

ImportPreflightDto _ledgerPreflight({
  int total = 4,
  int validRows = 2,
  int needsMappingRows = 1,
  int invalidRows = 1,
  List<CsvRowIssueDto>? issues,
  bool issuesTruncated = false,
  List<ImportMissingItemDto> missingItems = const <ImportMissingItemDto>[],
  bool missingItemsTruncated = false,
  List<ImportRowGroupDto> groups = const <ImportRowGroupDto>[],
  int duplicateBatchId = 0,
}) => ImportPreflightDto(
  bookId: 1,
  bookName: '日常账本',
  formatVersion: 'v2',
  sourceSha256: 'ledger-sha',
  total: total,
  validRows: validRows,
  needsMappingRows: needsMappingRows,
  invalidRows: invalidRows,
  duplicateBatchId: duplicateBatchId,
  groups: groups,
  issues: issues ?? <CsvRowIssueDto>[_issue(9, 'date_invalid')],
  issuesTruncated: issuesTruncated,
  missingItems: missingItems,
  missingItemsTruncated: missingItemsTruncated,
);

LedgerPackagePreflightDto _packagePreflight({
  String packageFormat = 'rstar-ledger-package-v1',
  bool hasAccounts = true,
  AccountInitPreflightDto? accounts,
  List<LedgerPackageMissingAccountKindDto> missingAccountKinds =
      const <LedgerPackageMissingAccountKindDto>[],
  ImportPreflightDto? ledger,
  int dateOnlyRows = 0,
  List<LedgerPackageBlankFieldItemDto> blankFieldItems =
      const <LedgerPackageBlankFieldItemDto>[],
  int totalPhotos = 2,
  int photoBytes = 1024,
  int requiredImportBytes = 4096,
  int targetBatchId = 0,
  int conflictRows = 0,
  List<PhotoImportConflictRowDto> conflictItems =
      const <PhotoImportConflictRowDto>[],
  int invalidImgRows = 0,
  LedgerPackageConversionDto? conversion,
}) => LedgerPackagePreflightDto(
  bookId: 1,
  bookName: '日常账本',
  packageFormat: packageFormat,
  sourceSha256: 'package-sha',
  hasAccounts: hasAccounts,
  hasLedger: ledger != null,
  hasPhotos: totalPhotos > 0,
  accounts: hasAccounts ? (accounts ?? _accountPreflight()) : null,
  missingAccountKinds: missingAccountKinds,
  ledger: ledger,
  dateOnlyRows: dateOnlyRows,
  blankFieldItems: blankFieldItems,
  totalPhotos: totalPhotos,
  totalPhotoUncompressedBytes: photoBytes,
  requiredImportBytes: requiredImportBytes,
  supplementTargetBatchId: targetBatchId,
  supplementTargetRowCount: targetBatchId == 0 ? 0 : 4,
  supplementTargetFileName: targetBatchId == 0 ? '' : '原账单.csv',
  supplementTargetImportedAtMs: targetBatchId == 0 ? 0 : _fixedNow - 60000,
  conflictRows: conflictRows,
  conflictItems: conflictItems,
  invalidImgRows: invalidImgRows,
  conversion: conversion,
);

ImportReportDto _importReport({
  int total = 3,
  int imported = 2,
  int skipped = 1,
  int batchId = 91,
}) => ImportReportDto(
  total: total,
  imported: imported,
  skipped: skipped,
  batchId: batchId,
  issues: <CsvRowIssueDto>[_issue(9, 'date_invalid')],
  skippedMemberSplitCount: 0,
  droppedTagsCount: 0,
  droppedShopsCount: 0,
);

LedgerPackageImportReportDto _importResult({
  PhotoImportModeDto mode = PhotoImportModeDto.new_,
  int supplementedBatchId = 0,
  int supplementId = 0,
  int accountsCreated = 1,
  int accountsUpdated = 1,
  int accountsKept = 1,
}) => LedgerPackageImportReportDto(
  accountsCreated: accountsCreated,
  accountsUpdated: accountsUpdated,
  accountsKept: accountsKept,
  ledgerReport: mode == PhotoImportModeDto.new_ ? _importReport() : null,
  createdAccounts: 2,
  createdGroups: 1,
  createdCategories: 1,
  createdMembers: 0,
  photosLinked: 2,
  photosWritten: 1,
  photosReused: 1,
  mode: mode,
  affectedRows: 2,
  supplementedBatchId: supplementedBatchId,
  supplementId: supplementId,
);

LedgerPackageImportProgressDto _importProgress(
  PhotoImportStateDto state, {
  int processedPhotos = 0,
  int processedRows = 0,
  LedgerPackageImportReportDto? result,
  String? errorCode,
}) => LedgerPackageImportProgressDto(
  state: state,
  processedPhotos: processedPhotos,
  totalPhotos: 2,
  processedRows: processedRows,
  totalRows: 4,
  result: result,
  errorCode: errorCode,
);

LedgerPackageExportProbeDto _exportProbe({
  int exportedAtMs = _fixedNow,
  int accounts = 2,
  int ledgerRows = 4,
  int includedPhotos = 2,
  int missing = 1,
  int unsupported = 1,
  int invalid = 1,
  int requiredBytes = 10 * 1024 * 1024,
}) => LedgerPackageExportProbeDto(
  exportedAtMs: exportedAtMs,
  accountRows: accounts,
  ledgerRows: ledgerRows,
  ledgerFormat: 'standard-ledger-v2',
  v2Reasons: const <String>[],
  warnings: const <String>[],
  referencedPhotos: 5,
  includedPhotos: includedPhotos,
  missingPhotos: missing,
  unsupportedPhotos: unsupported,
  invalidRefs: invalid,
  accountsCsvBytes: 100,
  ledgerCsvBytes: 200,
  includedPhotoBytes: 2 * 1024 * 1024,
  manifestBytes: 400,
  requiredExportBytes: requiredBytes,
);

PhotoExportSkippedPhotoDto _skip({
  int dataRow = 7,
  String key = 'book_1/receipt.png',
  String reason = 'invalid_img_json',
}) => PhotoExportSkippedPhotoDto(
  dataRow: dataRow,
  sourceOrder: null,
  sourceIndex: null,
  detailId: 11,
  sourceBatchId: 0,
  key: key,
  reason: reason,
);

LedgerPackageExportReportDto _exportReport({
  required String path,
  int accountRows = 2,
  int ledgerRows = 4,
  int photosIncluded = 2,
  int photosSkippedMissing = 0,
  int photosSkippedUnsupported = 0,
  int photosSkippedInvalid = 0,
  List<PhotoExportSkippedPhotoDto> missingPhotos = const [],
  List<PhotoExportSkippedPhotoDto> unsupportedPhotos = const [],
  List<PhotoExportSkippedPhotoDto> invalidRefs = const [],
}) => LedgerPackageExportReportDto(
  path: path,
  accountRows: accountRows,
  ledgerRows: ledgerRows,
  ledgerFormat: 'standard-ledger-v2',
  photosIncluded: photosIncluded,
  photoBytes: 300,
  photosSkippedMissing: photosSkippedMissing,
  photosSkippedUnsupported: photosSkippedUnsupported,
  photosSkippedInvalid: photosSkippedInvalid,
  missingPhotos: missingPhotos,
  unsupportedPhotos: unsupportedPhotos,
  invalidRefs: invalidRefs,
);

LedgerPackageExportProgressDto _exportProgress(
  PhotoExportStateDto state, {
  int processedPhotos = 0,
  int processedRows = 0,
  LedgerPackageExportReportDto? result,
  String? errorCode,
}) => LedgerPackageExportProgressDto(
  state: state,
  processedPhotos: processedPhotos,
  totalPhotos: 2,
  processedRows: processedRows,
  totalRows: 4,
  result: result,
  errorCode: errorCode,
);

ImportBatchDto _batch({int id = 91, String fileName = '标准账单包.zip'}) =>
    ImportBatchDto(
      id: id,
      source: 'ledger_package',
      fileName: fileName,
      createdMs: _fixedNow,
      total: 3,
      imported: 2,
      skipped: 1,
      status: 1,
    );

CsvExportDto _csvDto(String path, {int rows = 3}) => CsvExportDto(
  path: path,
  rows: rows,
  amountSumCents: 12345,
  formatVersion: 'v2',
  needsV2: false,
  v2Reasons: const <String>[],
  reimportable: true,
  issues: const <ExportIssueDto>[],
  issuesTruncated: false,
);

ExportFileDto _xlsxDto(String path, {int rows = 5}) => ExportFileDto(
  path: path,
  rows: rows,
  formatVersion: 'v2',
  needsV2: false,
  v2Reasons: const <String>[],
  reimportable: true,
  issues: const <ExportIssueDto>[],
  issuesTruncated: false,
);

class _ImportCall {
  _ImportCall({
    required this.path,
    required this.sourceFileName,
    required this.photoRoot,
    required this.nowMs,
    required this.utcOffsetMs,
    required this.availableBytes,
    required this.plan,
  });

  final String path;
  final String sourceFileName;
  final String photoRoot;
  final int nowMs;
  final int utcOffsetMs;
  final int availableBytes;
  final LedgerPackageImportPlanDto plan;
}

class _ExportCall {
  _ExportCall({
    required this.bookId,
    required this.utcOffsetMs,
    required this.exportedAtMs,
    required this.photoRoot,
    required this.outPath,
    required this.availableBytes,
  });

  final int bookId;
  final int utcOffsetMs;
  final int exportedAtMs;
  final String photoRoot;
  final String outPath;
  final int availableBytes;
}

class _RangeCall {
  _RangeCall({
    required this.dir,
    required this.bookId,
    required this.startMs,
    required this.endMs,
    required this.utcOffsetMs,
  });

  final String dir;
  final int bookId;
  final int startMs;
  final int endMs;
  final int utcOffsetMs;
}

class _Capture {
  final List<_ImportCall> importBegins = <_ImportCall>[];
  final List<_ExportCall> exportBegins = <_ExportCall>[];
  final List<_RangeCall> csvCalls = <_RangeCall>[];
  final List<_RangeCall> xlsxCalls = <_RangeCall>[];
  final List<String> savedPaths = <String>[];
  final List<String> savedNames = <String>[];
  final List<int> undoneSupplements = <int>[];
  int ledgerPreflights = 0;
  int standardPreflights = 0;
  int accountPreflights = 0;
  int importPolls = 0;
  int importCancels = 0;
  int exportProbes = 0;
  int exportPolls = 0;
  int exportCancels = 0;
  int listBatches = 0;
  int refreshCalls = 0;
  int cleanupCalls = 0;
  int listSupplementsCalls = 0;
  int? exportProbeExportedAtMs;
  int? exportBeginExportedAtMs;
}

Future<void> _pumpPage(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      theme: buildLightTheme(),
      locale: Locale(locale),
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: ImportExportPage(gateway: gateway),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _openWorkbench(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
  double textScale = 1,
}) async {
  final s = _strings(locale);
  await _pumpPage(
    tester,
    gateway,
    locale: locale,
    size: size,
    textScale: textScale,
  );
  await tester.tap(find.text(s.ledgerPackageImportTitle));
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Finder _key(String key) => find.byKey(ValueKey<String>(key));

PhotoPackageGateway _gateway(
  _Capture cap, {
  Future<PickedFile> Function()? pickFile,
  Future<LedgerPackagePreflightDto> Function(String path)? preflight,
  Future<ImportPreflightDto> Function(String path)? preflightStandard,
  Future<AccountInitPreflightDto> Function(String path)? preflightAccountInit,
  Future<List<ImportBatchDto>> Function()? batches,
  Future<int?> Function(String path)? freeBytes,
  Future<List<AccountDto>> Function(int bookId)? accounts,
  Future<List<CategoryGroupDto>> Function(int bookId, int detailType)? groups,
  Future<LedgerPackageImportSessionDto> Function(_ImportCall call)? beginImport,
  Future<LedgerPackageImportProgressDto> Function(int sessionId)? pollImport,
  Future<bool> Function(int sessionId)? cancelImport,
  Future<LedgerPackageExportProbeDto> Function(int exportedAtMs)? probeExport,
  Future<LedgerPackageExportSessionDto> Function(_ExportCall call)? beginExport,
  Future<LedgerPackageExportProgressDto> Function(int sessionId)? pollExport,
  Future<bool> Function(int sessionId)? cancelExport,
  Future<bool?> Function(String path, String name)? saveFile,
  Future<String> Function()? backupDir,
  Future<CsvExportDto> Function(_RangeCall call)? exportCsv,
  Future<ExportFileDto> Function(_RangeCall call)? exportXlsx,
  Future<List<PhotoSupplementDto>> Function(int batchId)? supplements,
  Future<PhotoImportUndoReportDto> Function(int id, int nowMs)? undoSupplement,
  Future<String> Function()? tempDir,
  int cleanupRemoved = 0,
  int Function()? nowMs,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: (_, _) async {
    cap.listBatches++;
    return batches == null ? const <ImportBatchDto>[] : batches();
  },
  refreshPhotoCacheFn: () async {
    cap.refreshCalls++;
  },
  pickFileFn: pickFile ?? () async => const PickedFile(),
  storageFreeBytesFn: freeBytes ?? (_) async => 200 * 1024 * 1024,
  tempDirFn: tempDir ?? () async => Directory.systemTemp.path,
  photoRootFn: () async => '${Directory.systemTemp.path}/rstar-photos',
  backupDirFn: backupDir,
  exportCsvFn:
      ({
        required String dir,
        required int bookId,
        required int startMs,
        required int endMs,
        required int utcOffsetMs,
      }) async {
        final call = _RangeCall(
          dir: dir,
          bookId: bookId,
          startMs: startMs,
          endMs: endMs,
          utcOffsetMs: utcOffsetMs,
        );
        cap.csvCalls.add(call);
        final handler = exportCsv;
        if (handler == null) {
          throw StateError('unexpected CSV export');
        }
        return handler(call);
      },
  exportXlsxFn:
      ({
        required String dir,
        required int bookId,
        required int startMs,
        required int endMs,
        required int utcOffsetMs,
      }) async {
        final call = _RangeCall(
          dir: dir,
          bookId: bookId,
          startMs: startMs,
          endMs: endMs,
          utcOffsetMs: utcOffsetMs,
        );
        cap.xlsxCalls.add(call);
        final handler = exportXlsx;
        if (handler == null) {
          throw StateError('unexpected XLSX export');
        }
        return handler(call);
      },
  importPreflightFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
      }) async {
        cap.standardPreflights++;
        final handler = preflightStandard;
        if (handler == null) {
          throw StateError('unexpected standard import preflight');
        }
        return handler(path);
      },
  accountInitPreflightFn: (path) async {
    cap.accountPreflights++;
    final handler = preflightAccountInit;
    if (handler == null) {
      throw StateError('unexpected account init preflight');
    }
    return handler(path);
  },
  ledgerImportPreflightFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
      }) async {
        cap.ledgerPreflights++;
        final handler = preflight;
        if (handler == null) {
          throw StateError('unexpected ledger package preflight');
        }
        return handler(path);
      },
  ledgerImportBeginFn:
      ({
        required String path,
        required String sourceFileName,
        required String photoRoot,
        required int nowMs,
        required int utcOffsetMs,
        required int availableBytes,
        required LedgerPackageImportPlanDto plan,
      }) async {
        final call = _ImportCall(
          path: path,
          sourceFileName: sourceFileName,
          photoRoot: photoRoot,
          nowMs: nowMs,
          utcOffsetMs: utcOffsetMs,
          availableBytes: availableBytes,
          plan: plan,
        );
        cap.importBegins.add(call);
        final handler = beginImport;
        if (handler == null) {
          return const LedgerPackageImportSessionDto(
            sessionId: 5,
            supplementTargetBatchId: 0,
          );
        }
        return handler(call);
      },
  ledgerImportPollFn: (sessionId) async {
    cap.importPolls++;
    final handler = pollImport;
    if (handler == null) {
      return _importProgress(
        PhotoImportStateDto.done,
        processedPhotos: 2,
        processedRows: 4,
        result: _importResult(),
      );
    }
    return handler(sessionId);
  },
  ledgerImportCancelFn: (sessionId) async {
    cap.importCancels++;
    return cancelImport?.call(sessionId) ?? true;
  },
  listAccountsFn: ({required int bookId}) async =>
      accounts?.call(bookId) ?? const <AccountDto>[],
  listGroupsFn: ({required int bookId, required int detailType}) async =>
      groups?.call(bookId, detailType) ?? const <CategoryGroupDto>[],
  ledgerExportProbeFn:
      ({
        required int bookId,
        required int utcOffsetMs,
        required int exportedAtMs,
      }) async {
        cap.exportProbes++;
        cap.exportProbeExportedAtMs = exportedAtMs;
        final handler = probeExport;
        if (handler == null) {
          return _exportProbe(exportedAtMs: exportedAtMs);
        }
        return handler(exportedAtMs);
      },
  ledgerExportBeginFn:
      ({
        required int bookId,
        required int utcOffsetMs,
        required int exportedAtMs,
        required String photoRoot,
        required String outPath,
        required int availableBytes,
      }) async {
        final call = _ExportCall(
          bookId: bookId,
          utcOffsetMs: utcOffsetMs,
          exportedAtMs: exportedAtMs,
          photoRoot: photoRoot,
          outPath: outPath,
          availableBytes: availableBytes,
        );
        cap.exportBegins.add(call);
        cap.exportBeginExportedAtMs = exportedAtMs;
        final handler = beginExport;
        if (handler == null) {
          return const LedgerPackageExportSessionDto(sessionId: 8);
        }
        return handler(call);
      },
  ledgerExportPollFn: (sessionId) async {
    cap.exportPolls++;
    final handler = pollExport;
    if (handler != null) return handler(sessionId);
    final out = cap.exportBegins.lastOrNull;
    final path = out?.outPath ?? '';
    if (path.isNotEmpty) File(path).writeAsStringSync('synthetic zip');
    return _exportProgress(
      PhotoExportStateDto.done,
      processedPhotos: 2,
      processedRows: 4,
      result: _exportReport(path: path),
    );
  },
  ledgerExportCancelFn: (sessionId) async {
    cap.exportCancels++;
    return cancelExport?.call(sessionId) ?? true;
  },
  saveFileAsFn: (path, name) async {
    cap.savedPaths.add(path);
    cap.savedNames.add(name);
    return saveFile?.call(path, name) ?? true;
  },
  listSupplementsFn: (batchId) async {
    cap.listSupplementsCalls++;
    return supplements?.call(batchId) ?? const <PhotoSupplementDto>[];
  },
  undoSupplementFn: (id, nowMs) async {
    cap.undoneSupplements.add(id);
    final handler = undoSupplement;
    if (handler != null) return handler(id, nowMs);
    return PhotoImportUndoReportDto(
      supplementId: id,
      affectedRows: 2,
      removedKeys: 2,
      removedFiles: 2,
    );
  },
  cleanupOrphansFn: () async {
    cap.cleanupCalls++;
    return cleanupRemoved;
  },
  nowMsFn: nowMs ?? () => _fixedNow,
  utcOffsetMsFn: () => _offsetMs,
);

File _file(Directory dir, String name, [String content = 'synthetic']) {
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  file.writeAsStringSync(content);
  return file;
}

File _utf8BomFile(Directory dir, String name, String content) {
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  file.writeAsBytesSync(<int>[0xEF, 0xBB, 0xBF, ...utf8.encode(content)]);
  return file;
}

void main() {
  const zh = RstarStringsZh();

  testWidgets('单入口标题/副标题、清理残留入口与仅转换 Skill GitHub 入口', (tester) async {
    final cap = _Capture();
    final semantics = tester.ensureSemantics();
    final gateway = _gateway(
      cap,
      pickFile: () async => const PickedFile(),
      cleanupRemoved: 3,
    );
    await _pumpPage(tester, gateway);

    expect(find.text('导入标准账单包（ZIP）'), findsOneWidget);
    expect(find.text('一次导入账户、账单和图片；也支持直接导入旧版账单与表格'), findsOneWidget);
    expect(_key('import_standard_entry'), findsOneWidget);
    expect(_key('photo_import_cleanup_entry'), findsOneWidget);
    expect(find.text(zh.photoImportCleanupAction), findsOneWidget);
    expect(find.text(zh.importCsvUnsupported), findsOneWidget);
    expect(
      tester.getSize(_key('import_standard_entry')).height,
      greaterThanOrEqualTo(48),
    );
    expect(
      tester.getSize(_key('photo_import_cleanup_entry')).height,
      greaterThanOrEqualTo(48),
    );
    expect(find.bySemanticsLabel(RegExp('导入标准账单包')), findsOneWidget);
    final entryInk = find
        .descendant(
          of: _key('import_standard_entry'),
          matching: find.byType(InkWell),
        )
        .first;
    expect(
      tester
          .getSemantics(entryInk)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );

    expect(find.text(zh.skillLedgerConverterTitle), findsOneWidget);
    expect(find.textContaining('v3.0.0'), findsOneWidget);
    expect(_key('skill_link_ledgerConverter_github'), findsOneWidget);
    expect(find.text('自动记账规则 Skill'), findsNothing);
    expect(find.textContaining('SkillHub'), findsNothing);
    expect(_key('skill_link_ruleAuthor_github'), findsNothing);

    await _tap(tester, _key('photo_import_cleanup_entry'));
    await tester.pump();
    expect(cap.cleanupCalls, 1);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.photoImportCleanupDone(3)),
      ),
      findsOneWidget,
    );
    semantics.dispose();
  });

  testWidgets('导入格式详情可折叠展开，显示 18 列清单与不随表导出的内容', (tester) async {
    await _pumpPage(tester, _gateway(_Capture()));
    expect(_key('import_format_details'), findsOneWidget);
    expect(find.text(zh.importStandardColumnsTitle), findsOneWidget);
    expect(find.text(zh.importStandardColumnsBody), findsNothing);
    expect(find.text(zh.importStandardNotRoundTrippedBody), findsNothing);

    await _tap(tester, find.text(zh.importStandardColumnsTitle));
    await tester.pumpAndSettle();
    expect(find.text(zh.importStandardColumnsBody), findsOneWidget);
    expect(find.text(zh.importStandardNotRoundTrippedBody), findsOneWidget);

    await _tap(tester, find.text(zh.importStandardColumnsTitle));
    await tester.pumpAndSettle();
    expect(find.text(zh.importStandardColumnsBody), findsNothing);
    expect(find.text(zh.importStandardNotRoundTrippedBody), findsNothing);
  });

  testWidgets('入口副标题均为单行（导入入口与导出三项）', (tester) async {
    await _pumpPage(tester, _gateway(_Capture()));
    var importTiles = 0;
    for (final tile in tester.widgetList<GroupedListTile>(
      find.byType(GroupedListTile),
    )) {
      if (tile.subtitle != null) {
        expect(tile.subtitleMaxLines, 1, reason: tile.title);
        importTiles++;
      }
    }
    expect(importTiles, greaterThanOrEqualTo(1));

    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    var exportTiles = 0;
    for (final tile in tester.widgetList<GroupedListTile>(
      find.byType(GroupedListTile),
    )) {
      if (tile.subtitle != null) {
        expect(tile.subtitleMaxLines, 1, reason: tile.title);
        exportTiles++;
      }
    }
    expect(exportTiles, greaterThanOrEqualTo(3));
  });

  testWidgets('文件选择失败只显示本地化短句，不回显平台稳定码', (tester) async {
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async => const PickedFile(errorCode: 'too_large'),
    );
    await _pumpPage(tester, gateway);

    await _tap(tester, _key('import_standard_entry'));
    await tester.pump();
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.pickFileFailed),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('too_large'), findsNothing);
    expect(cap.ledgerPreflights, 0);
    expect(cap.standardPreflights, 0);
    expect(cap.accountPreflights, 0);
  });

  testWidgets('Q2-A 分流：ZIP 统一包、旧图片包、版本不支持与无效 ZIP 隔离提示', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-routing-zip-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'picked.zip', 'synthetic zip');

    // 1) 统一包 → 统一预检工作台（含账户分区）。
    final unified = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        unified,
        pickFile: () async => PickedFile(path: file.path, name: '标准账单包.zip'),
        preflight: (_) async => _packagePreflight(
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
      ),
    );
    expect(unified.ledgerPreflights, 1);
    expect(unified.standardPreflights, 0);
    expect(unified.accountPreflights, 0);
    expect(_key('ledger_package_workbench'), findsOneWidget);
    expect(_key('ledger_package_accounts_section'), findsOneWidget);
    expect(_key('ledger_package_ledger_section'), findsOneWidget);
    expect(_key('ledger_package_photos_section'), findsOneWidget);

    // 2) 旧 photo-package ZIP → 同一工作台，但无 accounts 分区。
    final legacyPhoto = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        legacyPhoto,
        pickFile: () async => PickedFile(path: file.path, name: '旧图片账单包.zip'),
        preflight: (_) async => _packagePreflight(
          packageFormat: 'photo-package-v2',
          hasAccounts: false,
          ledger: _ledgerPreflight(
            total: 2,
            validRows: 2,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
      ),
    );
    expect(legacyPhoto.ledgerPreflights, 1);
    expect(legacyPhoto.standardPreflights, 0);
    expect(_key('ledger_package_workbench'), findsOneWidget);
    expect(_key('ledger_package_accounts_section'), findsNothing);
    expect(_key('ledger_package_ledger_section'), findsOneWidget);
    expect(_key('ledger_package_photos_section'), findsOneWidget);

    // 3) 未来版本统一包 → 升级提示，不泄露错误前缀。
    final unsupportedVersion = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        unsupportedVersion,
        pickFile: () async => PickedFile(path: file.path, name: '未来版本.zip'),
        preflight: (_) async => throw const BridgeError(
          message:
              'LEDGER_PKG_ERR:package_version_unsupported: /secret/raw detail',
        ),
      ),
    );
    expect(
      find.textContaining(zh.ledgerPackageErrPackageVersionUnsupported),
      findsOneWidget,
    );
    expect(find.textContaining('请升级到最新版 R星记账后再导入'), findsOneWidget);
    expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
    expect(find.textContaining('/secret/raw'), findsNothing);
    expect(_key('ledger_package_workbench'), findsNothing);

    // 4) 无 manifest 的其他 ZIP → 明确“不是有效的 R星标准账单包”。
    final invalidZip = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        invalidZip,
        pickFile: () async => PickedFile(path: file.path, name: '随便.zip'),
        preflight: (_) async => throw const BridgeError(
          message: 'LEDGER_PKG_ERR:missing_manifest: /secret/raw detail',
        ),
      ),
    );
    expect(
      find.textContaining(zh.ledgerPackageErrMissingManifest),
      findsOneWidget,
    );
    expect(zh.ledgerPackageErrMissingManifest, '这不是有效的 R星标准账单包，请确认压缩包来源');
    expect(find.textContaining('CSV_ERR'), findsNothing);
    expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
    expect(find.textContaining('/secret/raw'), findsNothing);
    expect(_key('ledger_package_workbench'), findsNothing);
  });

  testWidgets('Q2-A 分流：CSV 剥 BOM 识别账户初始化，普通 CSV/XLSX 走既有预检，其他扩展名拦截', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-routing-file-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final accountCsv = _utf8BomFile(
      dir,
      'account-init.csv',
      '#rstar-account-init-v1\r\n账户,类型\r\n现金,0\r\n',
    );
    final bomNormalCsv = _utf8BomFile(
      dir,
      'bom-normal.csv',
      '日期,类型,金额\r\n2026-01-01,支出,1\r\n',
    );
    final normalCsv = _file(
      dir,
      'normal.csv',
      '日期,类型,金额\r\n2026-01-01,支出,1\r\n',
    );
    final xlsx = _file(dir, 'normal.xlsx', 'PK synthetic xlsx');
    final other = _file(dir, 'notes.txt', 'plain');

    final accountCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        accountCap,
        pickFile: () async => PickedFile(path: accountCsv.path),
        preflightAccountInit: (_) async => _accountPreflight(),
      ),
    );
    expect(accountCap.accountPreflights, 1);
    expect(accountCap.standardPreflights, 0);
    expect(accountCap.ledgerPreflights, 0);
    expect(_key('account_init_review_section'), findsOneWidget);
    expect(_key('import_preflight_target_book'), findsNothing);

    for (final path in <String>[bomNormalCsv.path, normalCsv.path, xlsx.path]) {
      final cap = _Capture();
      await _openWorkbench(
        tester,
        _gateway(
          cap,
          pickFile: () async => PickedFile(path: path),
          preflightStandard: (_) async => _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
      );
      expect(cap.standardPreflights, 1, reason: path);
      expect(cap.accountPreflights, 0, reason: path);
      expect(cap.ledgerPreflights, 0, reason: path);
      expect(
        _key('import_preflight_target_book'),
        findsOneWidget,
        reason: path,
      );
      expect(_key('account_init_review_section'), findsNothing, reason: path);
    }

    final otherCap = _Capture();
    final otherGateway = _gateway(
      otherCap,
      pickFile: () async => PickedFile(path: other.path),
    );
    await _pumpPage(tester, otherGateway);
    await tester.tap(find.text(zh.ledgerPackageImportTitle));
    await tester.pump();
    await tester.pump();
    expect(
      find.textContaining(zh.ledgerPackageUnsupportedFile),
      findsOneWidget,
    );
    expect(otherCap.accountPreflights, 0);
    expect(otherCap.standardPreflights, 0);
    expect(otherCap.ledgerPreflights, 0);
    expect(find.textContaining('CSV_ERR'), findsNothing);
  });

  testWidgets('统一预检工作台：账户/流水/图片分区、Q3-B 映射/新建/跳过与提交计划', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-workbench-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final picked = _file(dir, 'full.zip', 'synthetic zip');
    final cap = _Capture();
    var batchCalls = 0;
    final pre = _packagePreflight(
      accounts: _accountPreflight(
        create: 1,
        keep: 1,
        update: 1,
        items: <AccountInitPlanItemDto>[
          _accountItem(3, '新现金'),
          _accountItem(
            4,
            '已有更新账户',
            action: AccountInitActionDto.updateCandidate,
          ),
          _accountItem(6, '已有保持账户', action: AccountInitActionDto.keepExisting),
        ],
      ),
      missingAccountKinds: const <LedgerPackageMissingAccountKindDto>[
        LedgerPackageMissingAccountKindDto(
          line: 5,
          name: '旅行现金',
          openingBalanceCents: 1000,
          includeInNet: true,
        ),
      ],
      ledger: _ledgerPreflight(
        total: 5,
        validRows: 3,
        needsMappingRows: 1,
        invalidRows: 1,
        issues: <CsvRowIssueDto>[_issue(9, 'date_invalid')],
        missingItems: <ImportMissingItemDto>[_missing()],
      ),
      dateOnlyRows: 2,
      blankFieldItems: <LedgerPackageBlankFieldItemDto>[
        LedgerPackageBlankFieldItemDto(
          kind: 'account',
          detailType: 0,
          affectedRows: 3,
          sampleLines: Int64List(0),
        ),
        LedgerPackageBlankFieldItemDto(
          kind: 'group',
          detailType: 0,
          affectedRows: 2,
          sampleLines: Int64List(0),
        ),
      ],
      totalPhotos: 2,
      photoBytes: 2 * 1024 * 1024,
      requiredImportBytes: 4 * 1024 * 1024,
    );
    final gateway = _gateway(
      cap,
      pickFile: () async =>
          PickedFile(path: picked.path, name: '标准账单包.zip', cacheCopy: true),
      preflight: (_) async => pre,
      accounts: (_) async => const <AccountDto>[
        AccountDto(id: 8, name: '现有账户', kind: 0, balanceCents: 0),
      ],
      groups: (_, _) async => const <CategoryGroupDto>[
        CategoryGroupDto(id: 42, name: '现有大类', detailType: 0),
      ],
      batches: () async {
        batchCalls++;
        return batchCalls == 1
            ? const <ImportBatchDto>[]
            : <ImportBatchDto>[_batch()];
      },
      freeBytes: (_) async => 100 * 1024 * 1024,
    );
    await _openWorkbench(tester, gateway);

    expect(_key('ledger_package_workbench'), findsOneWidget);
    expect(_key('ledger_package_target_book'), findsOneWidget);
    expect(find.textContaining('日常账本'), findsOneWidget);
    expect(
      find.text(zh.ledgerPackageSummary(3, 5, 2, '2.0 MB')),
      findsOneWidget,
    );

    final submit = _key('ledger_package_submit');
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await _tap(tester, _key('ledger_package_confirm_target'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    expect(find.text(zh.ledgerPackageAccountKindRequired), findsOneWidget);

    expect(
      find.text(zh.ledgerPackageAccountsSummary(1, 1, 1, 1)),
      findsOneWidget,
    );
    expect(find.text('新现金'), findsOneWidget);
    expect(find.text('已有更新账户'), findsOneWidget);
    expect(find.text('已有保持账户'), findsOneWidget);
    expect(
      find.text(zh.ledgerPackageAccountKindPrompt('旅行现金')),
      findsOneWidget,
    );

    expect(find.text(zh.ledgerPackageLedgerSummary(3, 1, 1)), findsOneWidget);
    expect(find.text(zh.ledgerPackageDateOnlyHint(2)), findsOneWidget);
    expect(_key('ledger_package_date_only'), findsOneWidget);
    expect(
      find.text(zh.importIssueLine(9, zh.csvRowIssueText('date_invalid'))),
      findsOneWidget,
    );
    expect(find.text(zh.ledgerPackageBlankAccountTitle(3)), findsOneWidget);
    expect(find.text(zh.ledgerPackageBlankGroupTitle(2)), findsOneWidget);
    expect(find.text(zh.ledgerPackagePhotosLine(2, '2.0 MB')), findsOneWidget);
    expect(
      find.text(zh.ledgerPackageSpaceOk('100.0 MB', '4.0 MB')),
      findsOneWidget,
    );

    // 逐项确认：更新候选勾选、缺失类型 0..7 选择、异常行勾选、缺项映射、空白字段映射/跳过。
    await _tap(tester, _key('ledger_package_account_update_4'));
    await _tap(tester, _key('ledger_package_account_kind_5'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.accountKindName(1)).last);
    await tester.pumpAndSettle();
    await _tap(tester, _key('ledger_package_skip_line_9'));
    await _tap(tester, _key('ledger_package_missing_map_0'));
    await _tap(tester, _key('ledger_package_missing_candidate_0_41'));
    await _tap(tester, _key('ledger_package_blank_map_0'));
    await _tap(tester, _key('ledger_package_blank_option_0_8'));
    await _tap(tester, _key('ledger_package_blank_skip_1'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

    await _tap(tester, submit);
    await _flush(tester);

    expect(cap.importBegins, hasLength(1));
    final call = cap.importBegins.single;
    expect(call.availableBytes, 100 * 1024 * 1024);
    final plan = call.plan;
    expect(plan.expectedSourceSha256, 'package-sha');
    expect(plan.mode, PhotoImportModeDto.new_);
    expect(plan.allowDuplicate, isFalse);
    expect(plan.updateExistingAccountNames, <String>['已有更新账户']);
    expect(plan.accountKindOverrides, hasLength(1));
    expect(plan.accountKindOverrides.single.name, '旅行现金');
    expect(plan.accountKindOverrides.single.kind.toInt(), 1);
    expect(plan.itemResolutions, hasLength(1));
    expect(plan.itemResolutions.single.action, 'map_existing');
    expect(plan.itemResolutions.single.existingId.toInt(), 41);
    expect(plan.blankFieldResolutions, hasLength(2));
    expect(plan.blankFieldResolutions[0].action, 'map_existing');
    expect(plan.blankFieldResolutions[0].existingId.toInt(), 8);
    expect(plan.blankFieldResolutions[1].action, 'skip');
    expect(plan.skippedLines.map((e) => e.toInt()).toList(), <int>[9]);

    expect(_key('ledger_package_import_result'), findsOneWidget);
    expect(cap.refreshCalls, 1);
    expect(cap.listBatches, greaterThanOrEqualTo(2));
    expect(picked.existsSync(), isFalse);
  });

  testWidgets('Q3-B 三种 resolution：map_existing/create/skip 与 200 行坏行上限阻断', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-q3b-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final picked = _file(dir, 'q3b.zip', 'synthetic zip');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async => PickedFile(path: picked.path, name: 'q3b.zip'),
      preflight: (_) async => _packagePreflight(
        hasAccounts: false,
        ledger: _ledgerPreflight(
          total: 3,
          validRows: 3,
          needsMappingRows: 0,
          invalidRows: 0,
          issues: const <CsvRowIssueDto>[],
        ),
        blankFieldItems: <LedgerPackageBlankFieldItemDto>[
          LedgerPackageBlankFieldItemDto(
            kind: 'account',
            detailType: 0,
            affectedRows: 2,
            sampleLines: Int64List(0),
          ),
          LedgerPackageBlankFieldItemDto(
            kind: 'account',
            detailType: 0,
            affectedRows: 1,
            sampleLines: Int64List(0),
          ),
          LedgerPackageBlankFieldItemDto(
            kind: 'group',
            detailType: 1,
            affectedRows: 1,
            sampleLines: Int64List(0),
          ),
        ],
      ),
      accounts: (_) async => const <AccountDto>[
        AccountDto(id: 8, name: '现有账户', kind: 0, balanceCents: 0),
      ],
      groups: (_, _) async => const <CategoryGroupDto>[
        CategoryGroupDto(id: 42, name: '现有大类', detailType: 1),
      ],
    );
    await _openWorkbench(tester, gateway);
    await _tap(tester, _key('ledger_package_confirm_target'));

    await _tap(tester, _key('ledger_package_blank_map_0'));
    await _tap(tester, _key('ledger_package_blank_option_0_8'));
    await _tap(tester, _key('ledger_package_blank_create_1'));
    await tester.enterText(_key('ledger_package_blank_name_1'), '新建账户');
    await tester.pump();
    await _tap(tester, _key('ledger_package_blank_account_type_1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.accountKindName(2)).last);
    await tester.pumpAndSettle();
    await _tap(tester, _key('ledger_package_blank_skip_2'));

    final submit = _key('ledger_package_submit');
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    await _tap(tester, submit);
    await _flush(tester);

    final plan = cap.importBegins.single.plan;
    expect(plan.blankFieldResolutions, hasLength(3));
    expect(plan.blankFieldResolutions[0].action, 'map_existing');
    expect(plan.blankFieldResolutions[0].existingId.toInt(), 8);
    expect(plan.blankFieldResolutions[1].action, 'create');
    expect(plan.blankFieldResolutions[1].createName, '新建账户');
    expect(plan.blankFieldResolutions[1].createAccountType.toInt(), 2);
    expect(plan.blankFieldResolutions[2].action, 'skip');
    expect(plan.blankFieldResolutions[2].kind, 'group');

    // 超过 200 条坏行：预检已截断 → 明示上限并阻断提交。
    final truncatedCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        truncatedCap,
        pickFile: () async => PickedFile(path: picked.path, name: 'bad.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          ledger: _ledgerPreflight(
            total: 300,
            validRows: 90,
            needsMappingRows: 0,
            invalidRows: 201,
            issues: const <CsvRowIssueDto>[],
            issuesTruncated: true,
          ),
        ),
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    expect(find.text(zh.ledgerPackageInvalidTruncated), findsWidgets);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    // 缺项超过上限同样阻断并给出固定文案。
    final tooManyMissingCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        tooManyMissingCap,
        pickFile: () async =>
            PickedFile(path: picked.path, name: 'missing.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          ledger: _ledgerPreflight(
            validRows: 10,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
            missingItemsTruncated: true,
          ),
        ),
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    expect(find.text(zh.ledgerPackageErrTooManyMissingItems), findsOneWidget);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
  });

  testWidgets('重复导入两模式：作为新记录 allowDuplicate=true，补图跳过账户并禁用账户更新', (
    tester,
  ) async {
    for (final (
          chooseNew,
          expectedMode,
          expectedDuplicate,
          resultBatch,
          resultId,
        )
        in <(bool, PhotoImportModeDto, bool, int, int)>[
          (true, PhotoImportModeDto.new_, true, 0, 0),
          (false, PhotoImportModeDto.supplementExisting, false, 77, 33),
        ]) {
      final dir = Directory.systemTemp.createTempSync('rstar-b3a-dup-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = _file(dir, 'duplicate.zip', 'synthetic zip');
      final cap = _Capture();
      await _openWorkbench(
        tester,
        _gateway(
          cap,
          pickFile: () async => PickedFile(path: file.path, name: '重复包.zip'),
          preflight: (_) async => _packagePreflight(
            targetBatchId: 77,
            ledger: _ledgerPreflight(
              total: 4,
              validRows: 4,
              needsMappingRows: 0,
              invalidRows: 0,
              issues: const <CsvRowIssueDto>[],
            ),
            accounts: _accountPreflight(
              items: <AccountInitPlanItemDto>[
                _accountItem(
                  3,
                  '更新候选',
                  action: AccountInitActionDto.updateCandidate,
                ),
              ],
              create: 0,
              update: 1,
            ),
          ),
          pollImport: (_) async => _importProgress(
            PhotoImportStateDto.done,
            result: _importResult(
              mode: expectedMode,
              supplementedBatchId: resultBatch,
              supplementId: resultId,
            ),
          ),
        ),
      );
      expect(_key('ledger_package_duplicate_prompt'), findsOneWidget);
      final submit = _key('ledger_package_submit');
      await _tap(tester, _key('ledger_package_confirm_target'));
      expect(find.text(zh.ledgerPackageDuplicateNeedsChoice), findsOneWidget);
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await _tap(
        tester,
        _key(
          chooseNew
              ? 'ledger_package_duplicate_new'
              : 'ledger_package_duplicate_supplement',
        ),
      );
      if (!chooseNew) {
        expect(
          _key('ledger_package_supplement_skips_accounts'),
          findsOneWidget,
        );
        final update = tester.widget<CheckboxListTile>(
          _key('ledger_package_account_update_3'),
        );
        expect(update.onChanged, isNull);
      }
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      await _tap(tester, submit);
      await _flush(tester);
      final plan = cap.importBegins.single.plan;
      expect(plan.mode, expectedMode);
      expect(plan.allowDuplicate, expectedDuplicate);
      if (!chooseNew) {
        expect(plan.updateExistingAccountNames, isEmpty);
        expect(
          find.text(zh.ledgerPackageResultSupplement(2, 77)),
          findsOneWidget,
        );
      }
    }
  });

  testWidgets('统一预检：预检失败/空间不足/提交失败/取消均保留状态且不误报成功', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-guards-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'guard.zip', 'synthetic zip');

    // 预检抛错：映射为本地化短句，缓存副本被清理，无工作台。
    final preflightFailCap = _Capture();
    final cacheCopy = _file(dir, 'cache.zip', 'zip');
    await _openWorkbench(
      tester,
      _gateway(
        preflightFailCap,
        pickFile: () async =>
            PickedFile(path: cacheCopy.path, name: '坏包.zip', cacheCopy: true),
        preflight: (_) async =>
            throw const BridgeError(message: 'LEDGER_PKG_ERR:invalid_zip: /x'),
      ),
    );
    expect(find.textContaining(zh.ledgerPackageErrInvalidZip), findsOneWidget);
    expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
    expect(find.textContaining('/x'), findsNothing);
    expect(_key('ledger_package_workbench'), findsNothing);
    expect(cacheCopy.existsSync(), isFalse);

    // 空间不足：确认后仍不可提交，提示可用/所需格式化差异。
    final spaceCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        spaceCap,
        pickFile: () async => PickedFile(path: file.path, name: 'guard.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          requiredImportBytes: 99 * 1024 * 1024,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        freeBytes: (_) async => 10 * 1024 * 1024,
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    expect(
      tester.widget<FilledButton>(_key('ledger_package_submit')).onPressed,
      isNull,
    );
    expect(
      find.textContaining(
        zh.ledgerPackageSpaceInsufficient('10.0 MB', '99.0 MB'),
      ),
      findsWidgets,
    );
    expect(spaceCap.importBegins, isEmpty);

    // 提交失败（preflight_stale）：保留工作台与已确认状态，不给成功结果。
    final failCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        failCap,
        pickFile: () async => PickedFile(path: file.path, name: 'guard.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        beginImport: (_) async => throw const BridgeError(
          message: 'LEDGER_PKG_ERR:preflight_stale: /secret/path',
        ),
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    await _tap(tester, _key('ledger_package_submit'));
    await _flush(tester);
    expect(
      find.textContaining(zh.ledgerPackageErrPreflightStale),
      findsOneWidget,
    );
    expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
    expect(find.textContaining('/secret/path'), findsNothing);
    expect(_key('ledger_package_workbench'), findsOneWidget);
    expect(_key('ledger_package_import_result'), findsNothing);
    expect(
      tester
          .widget<CheckboxListTile>(_key('ledger_package_confirm_target'))
          .value,
      isTrue,
    );
    expect(
      tester.widget<FilledButton>(_key('ledger_package_submit')).onPressed,
      isNotNull,
    );

    // 取消：显示已取消提示、保留工作台、不产生结果卡。
    var polls = 0;
    var cancelRequested = false;
    final cancelCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        cancelCap,
        pickFile: () async => PickedFile(path: file.path, name: 'guard.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        pollImport: (_) async {
          polls++;
          if (!cancelRequested || polls < 3) {
            return _importProgress(
              cancelRequested
                  ? PhotoImportStateDto.canceling
                  : PhotoImportStateDto.running,
              processedPhotos: 1,
              processedRows: 1,
            );
          }
          return _importProgress(PhotoImportStateDto.canceled);
        },
        cancelImport: (_) async {
          cancelRequested = true;
          return false;
        },
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    await _tap(tester, _key('ledger_package_submit'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(_key('ledger_package_import_progress'), findsOneWidget);
    expect(find.text(zh.ledgerPackageProgressPhotos(1, 2)), findsOneWidget);
    await _tap(tester, _key('ledger_package_cancel_session'));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(cancelCap.importCancels, 1);
    expect(find.text(zh.ledgerPackageCanceled), findsOneWidget);
    expect(_key('ledger_package_workbench_notice'), findsOneWidget);
    expect(_key('ledger_package_import_result'), findsNothing);
  });

  testWidgets('导入完成：进度/报告统计/补图与批次信息、刷新和撤销保留新建账户', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-result-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'result.zip', 'synthetic zip');

    // 新导入：进度 → 完成报告 → 刷新缓存与批次 → 撤销确认明示保留新建账户。
    final cap = _Capture();
    var polls = 0;
    final gateway = _gateway(
      cap,
      pickFile: () async => PickedFile(path: file.path, name: '标准账单包.zip'),
      preflight: (_) async => _packagePreflight(
        hasAccounts: false,
        ledger: _ledgerPreflight(
          total: 4,
          validRows: 4,
          needsMappingRows: 0,
          invalidRows: 0,
          issues: const <CsvRowIssueDto>[],
        ),
      ),
      pollImport: (_) async {
        polls++;
        if (polls == 1) {
          return _importProgress(
            PhotoImportStateDto.running,
            processedPhotos: 1,
            processedRows: 2,
          );
        }
        return _importProgress(
          PhotoImportStateDto.done,
          processedPhotos: 2,
          processedRows: 4,
          result: _importResult(),
        );
      },
      batches: () async => <ImportBatchDto>[_batch()],
    );
    await _openWorkbench(tester, gateway);
    await _tap(tester, _key('ledger_package_confirm_target'));
    await _tap(tester, _key('ledger_package_submit'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(_key('ledger_package_import_progress'), findsOneWidget);
    expect(find.text(zh.ledgerPackageRunning), findsOneWidget);
    expect(find.text(zh.ledgerPackageProgressRows(2, 4)), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(_key('ledger_package_import_result'), findsOneWidget);
    expect(find.text(zh.ledgerPackageResultTitle), findsOneWidget);
    expect(find.text(zh.ledgerPackageResultAccounts(1, 1, 1)), findsOneWidget);
    expect(find.text(zh.ledgerPackageResultEntries(2, 1)), findsOneWidget);
    expect(find.text(zh.ledgerPackageResultPhotos(2, 1, 1)), findsOneWidget);
    expect(find.text(zh.ledgerPackageUndoKeepsAccounts), findsOneWidget);
    expect(cap.refreshCalls, 1);
    expect(cap.listBatches, greaterThanOrEqualTo(2));
    expect(find.text('标准账单包.zip'), findsWidgets);

    await _tap(tester, find.text(zh.undoImport));
    await tester.pumpAndSettle();
    expect(find.text(zh.undoImportConfirm), findsOneWidget);
    expect(find.textContaining('保留，不会删除'), findsOneWidget);
    await tester.tap(find.text(zh.cancel).last);
    await tester.pumpAndSettle();

    // 补图导入：报告含批次信息；批次详情可查看并撤销补图记录。
    final cap2 = _Capture();
    String? supplementMessage;
    final gateway2 = _gateway(
      cap2,
      pickFile: () async => PickedFile(path: file.path, name: '补图包.zip'),
      preflight: (_) async => _packagePreflight(
        targetBatchId: 77,
        hasAccounts: false,
        ledger: _ledgerPreflight(
          total: 4,
          validRows: 4,
          needsMappingRows: 0,
          invalidRows: 0,
          issues: const <CsvRowIssueDto>[],
        ),
      ),
      pollImport: (_) async => _importProgress(
        PhotoImportStateDto.done,
        processedPhotos: 2,
        processedRows: 4,
        result: _importResult(
          mode: PhotoImportModeDto.supplementExisting,
          supplementedBatchId: 77,
          supplementId: 33,
        ),
      ),
      batches: () async => <ImportBatchDto>[
        _batch(id: 77, fileName: '原账单.csv'),
      ],
      supplements: (_) async => <PhotoSupplementDto>[
        const PhotoSupplementDto(
          supplementId: 33,
          batchId: 77,
          createdAtMs: _fixedNow - 60000,
          affectedRows: 2,
          sourceFileName: '补图包.zip',
        ),
        const PhotoSupplementDto(
          supplementId: 32,
          batchId: 77,
          createdAtMs: _fixedNow - 120000,
          affectedRows: 1,
          sourceFileName: '旧补图.zip',
          undoneAtMs: _fixedNow - 90000,
        ),
      ],
      undoSupplement: (id, nowMs) async {
        supplementMessage = zh.photoImportUndoDone(2, 2, 2);
        return const PhotoImportUndoReportDto(
          supplementId: 33,
          affectedRows: 2,
          removedKeys: 2,
          removedFiles: 2,
        );
      },
    );
    await _openWorkbench(tester, gateway2);
    await _tap(tester, _key('ledger_package_confirm_target'));
    await _tap(tester, _key('ledger_package_duplicate_supplement'));
    await _tap(tester, _key('ledger_package_submit'));
    await _flush(tester);
    expect(find.text(zh.ledgerPackageResultSupplement(2, 77)), findsOneWidget);
    final undoSupplement = _key('ledger_package_undo_supplement');
    expect(undoSupplement, findsOneWidget);
    await _tap(tester, undoSupplement);
    await tester.pumpAndSettle();
    expect(find.text(zh.photoUndoConfirm(2)), findsOneWidget);
    await tester.tap(
      find
          .widgetWithText(FilledButton, zh.photoImportSupplementUndoButton)
          .last,
    );
    await tester.pumpAndSettle();
    expect(cap2.undoneSupplements, <int>[33]);
    expect(find.text(supplementMessage!), findsWidgets);

    // 最近导入记录常驻入口：点击批次打开补图审计（含已撤销记录）。
    await _tap(tester, find.text('原账单.csv'));
    await tester.pumpAndSettle();
    expect(find.text(zh.photoImportAuditTitle), findsOneWidget);
    expect(_key('batch_details_keeps_accounts'), findsOneWidget);
    expect(find.textContaining('保留，不会删除'), findsOneWidget);
    expect(cap2.listSupplementsCalls, greaterThanOrEqualTo(1));
    expect(find.textContaining('旧补图.zip'), findsOneWidget);
    expect(
      find.textContaining(zh.photoImportAuditStatusUndone('')),
      findsOneWidget,
    );
    await tester.tap(find.text(zh.close).last);
    await tester.pumpAndSettle();
  });

  // 旧「零图/全跳过/正常旧图片 ZIP 导出结果卡」已由统一 ZIP 导出的结果卡与跳过
  // 汇总断言承接（本文件 ZIP 导出用例与 ledger_package_ui_test）；旧「双 Skill 入口」
  // 由仅转换 Skill 的 GitHub 单入口断言（本文件首例与 skill_links_test）承接。
  testWidgets('导出区严格 3 项（CSV/XLSX/标准 ZIP），旧账户导出与旧图片 ZIP 入口不存在', (tester) async {
    final cap = _Capture();
    final gateway = _gateway(cap);
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();

    expect(find.text(zh.exportCsvTitle), findsOneWidget);
    expect(find.text(zh.exportXlsxTitle), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportZipTitle), findsOneWidget);
    expect(_key('export_ledger_package_entry'), findsOneWidget);
    expect(_key('account_init_export_entry'), findsNothing);
    expect(find.text(zh.accountInitExportTitle), findsNothing);
    expect(find.text(zh.photoExportPackageTitle), findsNothing);
    expect(find.textContaining('导出账户初始化'), findsNothing);
    expect(find.textContaining('带图片的账单包'), findsNothing);

    final exportCard = find.ancestor(
      of: _key('export_ledger_package_entry'),
      matching: find.byType(AppCard),
    );
    expect(exportCard, findsOneWidget);
    expect(
      find.descendant(of: exportCard, matching: find.byType(GroupedListTile)),
      findsNWidgets(3),
    );
    expect(
      find.descendant(of: exportCard, matching: find.byType(Divider)),
      findsNWidgets(2),
    );
  });

  testWidgets('CSV/XLSX 导出仍走既有范围选择、保存与提示流程', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-csvxlsx-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      backupDir: () async => dir.path,
      exportCsv: (call) async {
        final path = '${dir.path}${Platform.pathSeparator}out.csv';
        File(path).writeAsStringSync('synthetic csv');
        return _csvDto(path, rows: 3);
      },
      exportXlsx: (call) async {
        final path = '${dir.path}${Platform.pathSeparator}out.xlsx';
        File(path).writeAsStringSync('synthetic xlsx');
        return _xlsxDto(path, rows: 5);
      },
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();

    await _tap(tester, find.text(zh.exportCsvTitle));
    await tester.pumpAndSettle();
    await _tap(tester, find.text(zh.exportRangeAll));
    await _flush(tester);
    await tester.pumpAndSettle();
    expect(cap.csvCalls, hasLength(1));
    expect(cap.csvCalls.single.utcOffsetMs, _offsetMs);
    expect(cap.savedNames.single, endsWith('.csv'));
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCsvDone(3)),
      ),
      findsOneWidget,
    );

    await _tap(tester, find.text(zh.exportXlsxTitle));
    await tester.pumpAndSettle();
    await _tap(tester, find.text(zh.exportRangeAll));
    await _flush(tester);
    await tester.pumpAndSettle();
    expect(cap.xlsxCalls, hasLength(1));
    expect(cap.savedNames.last, endsWith('.xlsx'));
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCsvDone(5)),
      ),
      findsOneWidget,
    );
    expect(
      Directory(dir.path)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.csv') || f.path.endsWith('.xlsx')),
      isEmpty,
    );
  });

  testWidgets('ZIP 导出探针：展示概要/跳过/隐私，取消确认与各类阻断均零开始零文件', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-export-guard-');
    addTearDown(() => dir.deleteSync(recursive: true));

    Future<_Capture> runProbeCase({
      required Future<LedgerPackageExportProbeDto> Function(int exportedAtMs)
      probe,
      required String expected,
      int? freeBytes,
      bool expectDialog = false,
    }) async {
      final cap = _Capture();
      await _pumpPage(
        tester,
        _gateway(
          cap,
          probeExport: probe,
          freeBytes: freeBytes == null ? null : (_) async => freeBytes,
          tempDir: () async => dir.path,
        ),
      );
      await tester.tap(find.text(zh.ioTabExport));
      await tester.pumpAndSettle();
      await _tap(tester, _key('export_ledger_package_entry'));
      await tester.pumpAndSettle();
      if (expectDialog) {
        expect(find.text(zh.ledgerPackageExportConfirmTitle), findsOneWidget);
        await tester.tap(find.text(zh.cancel).last);
        await tester.pumpAndSettle();
      } else {
        expect(find.textContaining(expected), findsOneWidget);
        expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
        expect(find.textContaining('account_export_'), findsNothing);
        expect(find.textContaining('EXPORT_ERR'), findsNothing);
        expect(find.textContaining('/secret/path'), findsNothing);
      }
      expect(cap.exportBegins, isEmpty);
      expect(cap.savedPaths, isEmpty);
      expect(
        Directory(dir.path)
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.zip') || f.path.endsWith('.part')),
        isEmpty,
      );
      return cap;
    }

    final errorCases =
        <(String, Future<LedgerPackageExportProbeDto> Function(int), String)>[
          (
            'EXPORT_ERR 预检阻断',
            (_) async => throw const BridgeError(
              message: 'EXPORT_ERR:export_ref_deleted: /secret/path',
            ),
            zh.exportErrRefDeleted,
          ),
          (
            '同名账户裸码',
            (_) async => throw const BridgeError(
              message: 'account_export_duplicate_name: /secret/path',
            ),
            zh.accountInitErrExportDuplicateName,
          ),
          (
            '非主币裸码',
            (_) async => throw const BridgeError(
              message: 'account_export_foreign_currency: /secret/path',
            ),
            zh.accountInitErrExportForeignCurrency,
          ),
          (
            '导出上限',
            (_) async => throw const BridgeError(
              message: 'LEDGER_PKG_ERR:export_limit_exceeded: /secret/path',
            ),
            zh.ledgerPackageErrExportLimitExceeded,
          ),
          (
            '导出进行中',
            (_) async => throw const BridgeError(
              message: 'LEDGER_PKG_ERR:export_busy: /secret/path',
            ),
            zh.ledgerPackageErrExportBusy,
          ),
          (
            '空账本',
            (exportedAtMs) async => _exportProbe(
              exportedAtMs: exportedAtMs,
              accounts: 0,
              ledgerRows: 0,
              includedPhotos: 0,
              missing: 0,
              unsupported: 0,
              invalid: 0,
            ),
            zh.ledgerPackageErrEmptyPackage,
          ),
          (
            '回显时间不一致',
            (_) async => _exportProbe(exportedAtMs: _fixedNow - 1),
            zh.ledgerPackageErrExportedAtMismatch,
          ),
        ];
    for (final (name, probe, expected) in errorCases) {
      final cap = await runProbeCase(probe: probe, expected: expected);
      expect(cap.exportProbes, 1, reason: name);
      expect(cap.exportProbeExportedAtMs, _fixedNow, reason: name);
      expect(cap.exportBegins, isEmpty, reason: name);
    }

    // 空间不足：探针通过也要在确认前阻断。
    await runProbeCase(
      probe: (exportedAtMs) async => _exportProbe(
        exportedAtMs: exportedAtMs,
        requiredBytes: 20 * 1024 * 1024,
      ),
      expected: zh.ledgerPackageErrInsufficientSpace,
      freeBytes: 1024 * 1024,
    );

    // 探针通过：确认框展示账户/流水/图片/跳过/空间与隐私说明；取消零开始。
    final cap = await runProbeCase(
      probe: (exportedAtMs) async => _exportProbe(exportedAtMs: exportedAtMs),
      expected: '',
      expectDialog: true,
    );
    expect(cap.exportProbes, 1);
  });

  testWidgets('ZIP 导出确认框：探针要点、同 exported_at、进度、完成统计/跳过清单/保存清理', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-export-ok-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cap = _Capture();
    String? outPath;
    var polls = 0;
    final missing = _skip(
      dataRow: 7,
      key: 'book/secret/missing.png',
      reason: 'missing_file',
    );
    final unsupported = _skip(
      dataRow: 8,
      key: 'book/secret/anim.gif',
      reason: 'unsupported_format',
    );
    final invalid = _skip(
      dataRow: 9,
      key: 'book/secret/damaged.png',
      reason: 'invalid_img_json',
    );
    final gateway = _gateway(
      cap,
      probeExport: (exportedAtMs) async =>
          _exportProbe(exportedAtMs: exportedAtMs),
      tempDir: () async => dir.path,
      beginExport: (call) async {
        outPath = call.outPath;
        File(call.outPath).writeAsStringSync('synthetic zip');
        return const LedgerPackageExportSessionDto(sessionId: 8);
      },
      pollExport: (_) async {
        polls++;
        if (polls == 1) {
          return _exportProgress(
            PhotoExportStateDto.running,
            processedPhotos: 1,
            processedRows: 2,
          );
        }
        return _exportProgress(
          PhotoExportStateDto.done,
          processedPhotos: 2,
          processedRows: 4,
          result: _exportReport(
            path: outPath!,
            photosSkippedMissing: 1,
            photosSkippedUnsupported: 1,
            photosSkippedInvalid: 1,
            missingPhotos: <PhotoExportSkippedPhotoDto>[missing],
            unsupportedPhotos: <PhotoExportSkippedPhotoDto>[unsupported],
            invalidRefs: <PhotoExportSkippedPhotoDto>[invalid],
          ),
        );
      },
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();

    expect(find.text(zh.ledgerPackageExportConfirmTitle), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportProbeAccounts(2)), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportProbeEntries(4)), findsOneWidget);
    expect(
      find.text(zh.ledgerPackageExportProbePhotos(2, '2.0 MB')),
      findsOneWidget,
    );
    expect(
      find.text(zh.ledgerPackageExportProbeSkipped(1, 1, 1)),
      findsOneWidget,
    );
    expect(
      find.text(zh.ledgerPackageExportSpace('200.0 MB', '10.0 MB')),
      findsOneWidget,
    );
    expect(find.text(zh.ledgerPackageExportPrivacy), findsOneWidget);

    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(cap.exportBegins, hasLength(1));
    expect(cap.exportBeginExportedAtMs, cap.exportProbeExportedAtMs);
    expect(cap.exportBegins.single.exportedAtMs, _fixedNow);
    expect(cap.exportBegins.single.utcOffsetMs, _offsetMs);
    expect(cap.exportBegins.single.availableBytes, 200 * 1024 * 1024);
    expect(_key('ledger_package_export_progress'), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportRunning), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(_key('ledger_package_export_result'), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportResultTitle), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportDone(2, 4, 2)), findsOneWidget);
    expect(
      find.text(
        zh.ledgerPackageExportFile('rstar-ledger-package-1-$_fixedNow.zip'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining(dir.path), findsNothing);
    expect(find.textContaining('secret'), findsNothing);
    expect(find.textContaining('missing_file'), findsNothing);
    expect(find.textContaining('unsupported_format'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(
      find.text(zh.ledgerPackageExportSkippedSummary(1, 1, 1)),
      findsOneWidget,
    );
    expect(find.text(zh.ledgerPackageExportMissingTitle(1)), findsOneWidget);
    expect(
      find.text(zh.ledgerPackageExportUnsupportedTitle(1)),
      findsOneWidget,
    );
    expect(find.text(zh.ledgerPackageExportInvalidTitle(1)), findsOneWidget);
    expect(find.text(photoExportSkipLineText(missing, zh)), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportPrivacy), findsOneWidget);

    await _tap(tester, _key('ledger_package_export_save'));
    await tester.pumpAndSettle();
    expect(cap.savedPaths, <String>[outPath!]);
    expect(cap.savedNames.single, endsWith('.zip'));
    expect(cap.savedNames.single, isNot(contains(dir.path)));
    expect(File(outPath!).existsSync(), isFalse);
    expect(find.text(zh.ledgerPackageExportSaved), findsOneWidget);
  });

  testWidgets('ZIP 导出：保存取消保留临时包，重新导出清理旧临时文件', (tester) async {
    final dir = Directory.systemTemp.createTempSync(
      'rstar-b3a-export-cancel-save-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final cap = _Capture();
    final paths = <String>[];
    var now = _fixedNow;
    final gateway = _gateway(
      cap,
      pickFile: () async => const PickedFile(),
      nowMs: () => now,
      tempDir: () async => dir.path,
      beginExport: (call) async {
        paths.add(call.outPath);
        now += 1000;
        File(call.outPath).writeAsStringSync('synthetic zip');
        return const LedgerPackageExportSessionDto(sessionId: 8);
      },
      saveFile: (_, _) async => false,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(File(paths.single).existsSync(), isTrue);

    await _tap(tester, _key('ledger_package_export_save'));
    await tester.pumpAndSettle();
    expect(find.textContaining(zh.ledgerPackageExportNotSaved), findsOneWidget);
    expect(
      find.textContaining(zh.ledgerPackageExportTempKeptNote),
      findsOneWidget,
    );
    expect(File(paths.single).existsSync(), isTrue);

    await _tap(tester, _key('ledger_package_export_restart'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(paths, hasLength(2));
    expect(File(paths.first).existsSync(), isFalse);
    expect(cap.exportBegins, hasLength(2));
  });

  testWidgets('ZIP 导出取消、失败与页面退出：调用 Cancel、清理临时输出、不误报成功', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-export-abort-');
    addTearDown(() => dir.deleteSync(recursive: true));

    // 取消：poll 先 running/canceling 后 canceled；确认取消后临时文件被清理。
    final cap = _Capture();
    String? cancelOut;
    var cancelRequested = false;
    var cancelPolls = 0;
    final cancelGateway = _gateway(
      cap,
      tempDir: () async => dir.path,
      beginExport: (call) async {
        cancelOut = call.outPath;
        File(call.outPath).writeAsStringSync('zip');
        return const LedgerPackageExportSessionDto(sessionId: 8);
      },
      pollExport: (_) async {
        cancelPolls++;
        if (!cancelRequested || cancelPolls < 3) {
          return _exportProgress(
            cancelRequested
                ? PhotoExportStateDto.canceling
                : PhotoExportStateDto.running,
            processedPhotos: 1,
            processedRows: 1,
          );
        }
        return _exportProgress(PhotoExportStateDto.canceled);
      },
      cancelExport: (_) async {
        cancelRequested = true;
        return true;
      },
    );
    await _pumpPage(tester, cancelGateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await _tap(tester, _key('ledger_package_export_cancel'));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(cap.exportCancels, 1);
    expect(find.text(zh.ledgerPackageExportCanceled), findsOneWidget);
    expect(_key('ledger_package_export_result'), findsNothing);
    expect(File(cancelOut!).existsSync(), isFalse);

    // 轮询失败：映射错误码，清理输出，不给成功结果。
    final failCap = _Capture();
    String? failOut;
    final failGateway = _gateway(
      failCap,
      tempDir: () async => dir.path,
      beginExport: (call) async {
        failOut = call.outPath;
        File(call.outPath).writeAsStringSync('zip');
        return const LedgerPackageExportSessionDto(sessionId: 9);
      },
      pollExport: (_) async => _exportProgress(
        PhotoExportStateDto.failed,
        errorCode: 'export_write_error',
      ),
    );
    await _pumpPage(tester, failGateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(
      find.textContaining(zh.ledgerPackageErrExportWriteError),
      findsOneWidget,
    );
    expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
    expect(_key('ledger_package_export_result'), findsNothing);
    expect(File(failOut!).existsSync(), isFalse);

    // 导出中退出页面：dispose 调 cancel 并清理临时输出与 .part。
    final disposeCap = _Capture();
    String? disposeOut;
    final disposeGateway = _gateway(
      disposeCap,
      tempDir: () async => dir.path,
      beginExport: (call) async {
        disposeOut = call.outPath;
        File(call.outPath).writeAsStringSync('zip');
        File('${call.outPath}.part').writeAsStringSync('part');
        return const LedgerPackageExportSessionDto(sessionId: 10);
      },
      pollExport: (_) async => _exportProgress(
        PhotoExportStateDto.running,
        processedPhotos: 1,
        processedRows: 1,
      ),
    );
    await _pumpPage(tester, disposeGateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(disposeOut, isNotNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(disposeCap.exportCancels, 1);
  });

  testWidgets('中英文 320×640 + 2.0x 下入口、工作台与导出确认无溢出', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-small-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'small.zip', 'synthetic zip');
    for (final locale in <String>['zh', 'en']) {
      final s = _strings(locale);
      await _openWorkbench(
        tester,
        _gateway(
          _Capture(),
          pickFile: () async => PickedFile(path: file.path, name: 'small.zip'),
          preflight: (_) async => _packagePreflight(
            hasAccounts: false,
            ledger: _ledgerPreflight(
              total: 4,
              validRows: 3,
              needsMappingRows: 0,
              invalidRows: 1,
              issues: <CsvRowIssueDto>[_issue(9, 'date_invalid')],
            ),
            missingAccountKinds: const <LedgerPackageMissingAccountKindDto>[
              LedgerPackageMissingAccountKindDto(
                line: 5,
                name: 'Long synthetic account name',
                openingBalanceCents: 0,
                includeInNet: true,
              ),
            ],
          ),
        ),
        locale: locale,
        size: const Size(320, 640),
        textScale: 2,
      );
      expect(tester.takeException(), isNull, reason: 'import-$locale');
      expect(find.text(s.ledgerPackageImportTitle), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      await _pumpPage(
        tester,
        _gateway(
          _Capture(),
          probeExport: (exportedAtMs) async =>
              _exportProbe(exportedAtMs: exportedAtMs),
          pickFile: () async => const PickedFile(),
        ),
        locale: locale,
        size: const Size(320, 640),
        textScale: 2,
      );
      await tester.tap(find.text(s.ioTabExport));
      await tester.pumpAndSettle();
      await _tap(tester, _key('export_ledger_package_entry'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'export-$locale');
      expect(find.text(s.ledgerPackageExportConfirmTitle), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('cancel()==false 后立即 poll 按五种即时状态显示，不误报取消成功', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-cancel-false-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'cancel.zip', 'synthetic zip');
    final cases = <PhotoImportStateDto>[
      PhotoImportStateDto.canceling,
      PhotoImportStateDto.finalizing,
      PhotoImportStateDto.done,
      PhotoImportStateDto.failed,
      PhotoImportStateDto.canceled,
    ];
    for (final immediate in cases) {
      final report = _importResult();
      final terminal = switch (immediate) {
        PhotoImportStateDto.canceling => _importProgress(
          PhotoImportStateDto.canceled,
        ),
        PhotoImportStateDto.finalizing || PhotoImportStateDto.done =>
          _importProgress(PhotoImportStateDto.done, result: report),
        PhotoImportStateDto.failed => _importProgress(
          PhotoImportStateDto.failed,
          errorCode: 'LEDGER_PKG_ERR:internal_error',
        ),
        PhotoImportStateDto.canceled => _importProgress(
          PhotoImportStateDto.canceled,
        ),
        PhotoImportStateDto.running => _importProgress(
          PhotoImportStateDto.running,
        ),
      };
      final immediateProgress = switch (immediate) {
        PhotoImportStateDto.done => _importProgress(immediate, result: report),
        PhotoImportStateDto.failed => _importProgress(
          immediate,
          errorCode: 'LEDGER_PKG_ERR:internal_error',
        ),
        _ => _importProgress(immediate),
      };
      final seq = <LedgerPackageImportProgressDto>[
        _importProgress(PhotoImportStateDto.running),
        immediateProgress,
        terminal,
      ];
      var pollIndex = 0;
      final cap = _Capture();
      final gateway = _gateway(
        cap,
        pickFile: () async => PickedFile(path: file.path, name: '取消包.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        pollImport: (_) async =>
            seq[pollIndex < seq.length ? pollIndex++ : seq.length - 1],
        cancelImport: (_) async => false,
      );
      await _openWorkbench(tester, gateway);
      await _tap(tester, _key('ledger_package_confirm_target'));
      await _tap(tester, _key('ledger_package_submit'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text(zh.ledgerPackageRunning), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(_key('ledger_package_cancel_session'))
            .onPressed,
        isNotNull,
      );

      await _tap(tester, _key('ledger_package_cancel_session'));
      await tester.pump(const Duration(milliseconds: 20));
      final expectedImmediate = switch (immediate) {
        PhotoImportStateDto.canceling => zh.ledgerPackageCanceling,
        PhotoImportStateDto.finalizing => zh.ledgerPackageFinalizing,
        PhotoImportStateDto.done => zh.ledgerPackageResultTitle,
        PhotoImportStateDto.failed => zh.ledgerPackageErrInternalError,
        PhotoImportStateDto.canceled => zh.ledgerPackageCanceled,
        PhotoImportStateDto.running => zh.ledgerPackageRunning,
      };
      expect(
        find.text(expectedImmediate),
        findsOneWidget,
        reason: '$immediate',
      );
      if (immediate != PhotoImportStateDto.canceled) {
        expect(find.text(zh.ledgerPackageCanceled), findsNothing);
      }
      if (immediate == PhotoImportStateDto.canceling ||
          immediate == PhotoImportStateDto.finalizing) {
        expect(
          tester
              .widget<TextButton>(_key('ledger_package_cancel_session'))
              .onPressed,
          isNull,
        );
      }
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
    }
  });

  testWidgets('导出 Finalizing 即时态不误报已取消，终态到达后再显示取消', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-finalizing-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cap = _Capture();
    final seq = <LedgerPackageExportProgressDto>[
      _exportProgress(
        PhotoExportStateDto.running,
        processedPhotos: 1,
        processedRows: 1,
      ),
      _exportProgress(
        PhotoExportStateDto.finalizing,
        processedPhotos: 2,
        processedRows: 4,
      ),
      _exportProgress(PhotoExportStateDto.canceled),
    ];
    var pollIndex = 0;
    final gateway = _gateway(
      cap,
      tempDir: () async => dir.path,
      beginExport: (call) async {
        File(call.outPath).writeAsStringSync('synthetic zip');
        return const LedgerPackageExportSessionDto(sessionId: 8);
      },
      pollExport: (_) async =>
          seq[pollIndex < seq.length ? pollIndex++ : seq.length - 1],
      cancelExport: (_) async => false,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text(zh.ledgerPackageExportRunning), findsOneWidget);

    await _tap(tester, _key('ledger_package_export_cancel'));
    await tester.pump(const Duration(milliseconds: 20));
    expect(cap.exportCancels, 1);
    expect(find.text(zh.ledgerPackageExportFinalizing), findsOneWidget);
    expect(find.text(zh.ledgerPackageExportCanceled), findsNothing);
    expect(_key('ledger_package_export_result'), findsNothing);
    expect(
      tester.widget<TextButton>(_key('ledger_package_export_cancel')).onPressed,
      isNull,
    );

    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(find.text(zh.ledgerPackageExportCanceled), findsOneWidget);
    expect(_key('ledger_package_export_result'), findsNothing);
  });

  testWidgets('导入进行中退出页面：调用 Cancel 并在终态后清理缓存副本', (tester) async {
    final dir = Directory.systemTemp.createTempSync(
      'rstar-b3a-import-dispose-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final cacheFile = _file(dir, 'picked-cache.zip', 'synthetic zip');
    final cap = _Capture();
    var pollCalls = 0;
    final gateway = _gateway(
      cap,
      pickFile: () async =>
          PickedFile(path: cacheFile.path, name: '退出包.zip', cacheCopy: true),
      preflight: (_) async => _packagePreflight(
        hasAccounts: false,
        ledger: _ledgerPreflight(
          total: 4,
          validRows: 4,
          needsMappingRows: 0,
          invalidRows: 0,
          issues: const <CsvRowIssueDto>[],
        ),
      ),
      pollImport: (_) async {
        pollCalls++;
        if (pollCalls <= 2) {
          return _importProgress(
            PhotoImportStateDto.running,
            processedPhotos: 1,
            processedRows: 1,
          );
        }
        return _importProgress(PhotoImportStateDto.canceled);
      },
    );
    await _openWorkbench(tester, gateway);
    await _tap(tester, _key('ledger_package_confirm_target'));
    await _tap(tester, _key('ledger_package_submit'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(_key('ledger_package_import_progress'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(cap.importCancels, 1);
    expect(cacheFile.existsSync(), isTrue);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(cacheFile.existsSync(), isFalse);
  });

  testWidgets('可用空间等于需求可通过（导入/导出），严格小于拒绝', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-space-eq-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'space.zip', 'synthetic zip');
    const required = 4096;

    // 导入：等于需求可通过并实际 begin。
    final importCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        importCap,
        pickFile: () async => PickedFile(path: file.path, name: 'space.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          requiredImportBytes: required,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        freeBytes: (_) async => required,
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    final submit = _key('ledger_package_submit');
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    await _tap(tester, submit);
    await _flush(tester);
    expect(importCap.importBegins, hasLength(1));
    expect(importCap.importBegins.single.availableBytes, required);
    expect(_key('ledger_package_import_result'), findsOneWidget);

    // 导入：严格小于需求拒绝。
    final importShortCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        importShortCap,
        pickFile: () async => PickedFile(path: file.path, name: 'space.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          requiredImportBytes: required,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        freeBytes: (_) async => required - 1,
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    expect(importShortCap.importBegins, isEmpty);

    // 导出：等于需求可通过并 begin。
    final exportCap = _Capture();
    await _pumpPage(
      tester,
      _gateway(
        exportCap,
        tempDir: () async => dir.path,
        probeExport: (exportedAtMs) async =>
            _exportProbe(exportedAtMs: exportedAtMs, requiredBytes: required),
        freeBytes: (_) async => required,
      ),
    );
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    expect(find.text(zh.ledgerPackageExportConfirmTitle), findsOneWidget);
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await _flush(tester);
    expect(exportCap.exportBegins, hasLength(1));
    expect(exportCap.exportBegins.single.availableBytes, required);
    expect(_key('ledger_package_export_result'), findsOneWidget);

    // 导出：严格小于需求拒绝，零 begin。
    final exportShortCap = _Capture();
    await _pumpPage(
      tester,
      _gateway(
        exportShortCap,
        tempDir: () async => dir.path,
        probeExport: (exportedAtMs) async =>
            _exportProbe(exportedAtMs: exportedAtMs, requiredBytes: required),
        freeBytes: (_) async => required - 1,
      ),
    );
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    expect(find.text(zh.ledgerPackageExportConfirmTitle), findsNothing);
    expect(
      find.textContaining(zh.ledgerPackageErrInsufficientSpace),
      findsOneWidget,
    );
    expect(exportShortCap.exportBegins, isEmpty);
  });

  testWidgets('标准账单包导出在 tempDir 完成后卸载不 setState', (tester) async {
    final dir = Directory.systemTemp.createTempSync(
      'rstar-ledger-export-unmount-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final tempDirGate = Completer<String>();
    var tempDirCalls = 0;
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      tempDir: () {
        tempDirCalls++;
        return tempDirGate.future;
      },
      freeBytes: (_) async => 0,
      probeExport: (exportedAtMs) async =>
          _exportProbe(exportedAtMs: exportedAtMs),
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await tester.tap(_key('export_ledger_package_entry'));
    for (var i = 0; i < 5 && tempDirCalls == 0; i++) {
      await tester.pump();
    }
    expect(tempDirCalls, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    tempDirGate.complete(dir.path);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出保存失败（null/抛异常）显示保存失败，区别于取消保存', (tester) async {
    final behaviors = <Future<bool?> Function()>[
      () async => null,
      () async => throw StateError('synthetic save failure'),
    ];
    for (var i = 0; i < behaviors.length; i++) {
      final dir = Directory.systemTemp.createTempSync(
        'rstar-b3a-save-fail-$i-',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final cap = _Capture();
      final gateway = _gateway(
        cap,
        tempDir: () async => dir.path,
        beginExport: (call) async {
          File(call.outPath).writeAsStringSync('synthetic zip');
          return const LedgerPackageExportSessionDto(sessionId: 8);
        },
        saveFile: (_, _) => behaviors[i](),
      );
      await _pumpPage(tester, gateway);
      await tester.tap(find.text(zh.ioTabExport));
      await tester.pumpAndSettle();
      await _tap(tester, _key('export_ledger_package_entry'));
      await tester.pumpAndSettle();
      await tester.tap(_key('ledger_export_confirm_action'));
      await tester.pump();
      await _flush(tester);
      await tester.pumpAndSettle();
      expect(_key('ledger_package_export_result'), findsOneWidget);
      final outPath = cap.exportBegins.single.outPath;
      expect(File(outPath).existsSync(), isTrue);

      await _tap(tester, _key('ledger_package_export_save'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(zh.ledgerPackageExportSaveFailed),
        findsOneWidget,
        reason: '$i',
      );
      expect(
        find.textContaining(zh.ledgerPackageExportNotSaved),
        findsNothing,
        reason: '$i',
      );
      expect(
        find.textContaining(zh.ledgerPackageExportTempKeptNote),
        findsOneWidget,
        reason: '$i',
      );
      expect(File(outPath).existsSync(), isTrue, reason: '$i');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('页面销毁后迟到的预检不 setState、不开工作台且清理缓存副本', (tester) async {
    final dir = Directory.systemTemp.createTempSync(
      'rstar-b3a-late-preflight-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final cacheFile = _file(dir, 'late-cache.zip', 'synthetic zip');
    final completer = Completer<LedgerPackagePreflightDto>();
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async =>
          PickedFile(path: cacheFile.path, name: '迟到包.zip', cacheCopy: true),
      preflight: (_) => completer.future,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(zh.ledgerPackageImportTitle));
    await tester.pump();
    expect(cap.ledgerPreflights, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    completer.complete(_packagePreflight());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(tester.takeException(), isNull);
    expect(_key('ledger_package_workbench'), findsNothing);
    expect(cacheFile.existsSync(), isFalse);
  });

  testWidgets('轮询抛异常时对已知会话 best-effort 调用 Cancel 并显示失败', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-b3a-poll-throw-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _file(dir, 'poll.zip', 'synthetic zip');

    // 导入：poll 抛错 → cancel 调用一次，工作台保留并显示失败。
    final importCap = _Capture();
    final importCancelIds = <int>[];
    await _openWorkbench(
      tester,
      _gateway(
        importCap,
        pickFile: () async => PickedFile(path: file.path, name: 'poll.zip'),
        preflight: (_) async => _packagePreflight(
          hasAccounts: false,
          ledger: _ledgerPreflight(
            total: 4,
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
        ),
        pollImport: (_) async =>
            throw const BridgeError(message: 'synthetic_poll_boom'),
        cancelImport: (id) async {
          importCancelIds.add(id);
          return true;
        },
      ),
    );
    await _tap(tester, _key('ledger_package_confirm_target'));
    await _tap(tester, _key('ledger_package_submit'));
    await _flush(tester);
    expect(importCap.importBegins, hasLength(1));
    expect(importCancelIds, <int>[5]);
    expect(importCap.importCancels, 1);
    expect(find.textContaining(zh.importExportFailed), findsOneWidget);
    expect(find.textContaining('synthetic_poll_boom'), findsNothing);
    expect(_key('ledger_package_workbench'), findsOneWidget);
    expect(_key('ledger_package_import_result'), findsNothing);

    // 导出：poll 抛错 → cancel 调用一次，临时输出清理并显示失败。
    final exportCap = _Capture();
    final exportCancelIds = <int>[];
    String? outPath;
    await _pumpPage(
      tester,
      _gateway(
        exportCap,
        tempDir: () async => dir.path,
        beginExport: (call) async {
          outPath = call.outPath;
          File(call.outPath).writeAsStringSync('synthetic zip');
          return const LedgerPackageExportSessionDto(sessionId: 8);
        },
        pollExport: (_) async =>
            throw const BridgeError(message: 'synthetic_poll_boom'),
        cancelExport: (id) async {
          exportCancelIds.add(id);
          return true;
        },
      ),
    );
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(tester, _key('export_ledger_package_entry'));
    await tester.pumpAndSettle();
    await tester.tap(_key('ledger_export_confirm_action'));
    await tester.pump();
    await _flush(tester);
    expect(exportCap.exportBegins, hasLength(1));
    expect(exportCancelIds, <int>[8]);
    expect(exportCap.exportCancels, 1);
    expect(find.textContaining(zh.importExportFailed), findsOneWidget);
    expect(find.textContaining('synthetic_poll_boom'), findsNothing);
    expect(_key('ledger_package_export_result'), findsNothing);
    expect(File(outPath!).existsSync(), isFalse);
  });
}
