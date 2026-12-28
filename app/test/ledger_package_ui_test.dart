// 统一账单包导入导出工作台 UI 回归（合成数据）。

import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const int _fixedNow = 1766300000000;
const int _offsetMs = 8 * 3600 * 1000;

RstarStrings _strings(String locale) =>
    locale == 'zh' ? const RstarStringsZh() : const RstarStringsEn();

AppInfo _appInfo() => const AppInfo(
  bookId: 1,
  bookName: '日常账本',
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
  List<ImportMissingItemDto> missingItems = const <ImportMissingItemDto>[],
  List<ImportRowGroupDto> groups = const <ImportRowGroupDto>[],
}) => ImportPreflightDto(
  bookId: 1,
  bookName: '日常账本',
  formatVersion: 'v2',
  sourceSha256: 'ledger-sha',
  total: total,
  validRows: validRows,
  needsMappingRows: needsMappingRows,
  invalidRows: invalidRows,
  duplicateBatchId: 0,
  groups: groups,
  issues: issues ?? <CsvRowIssueDto>[_issue(9, 'date_invalid')],
  issuesTruncated: false,
  missingItems: missingItems,
  missingItemsTruncated: false,
);

LedgerPackagePreflightDto _packagePreflight({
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
  packageFormat: 'rstar-ledger-package-v1',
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
}) => LedgerPackageImportReportDto(
  accountsCreated: 1,
  accountsUpdated: 1,
  accountsKept: 1,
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
  includedPhotoBytes: 300,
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
  List<PhotoExportSkippedPhotoDto> skipped = const [],
  List<PhotoExportSkippedPhotoDto> unsupported = const [],
  List<PhotoExportSkippedPhotoDto> invalid = const [],
}) => LedgerPackageExportReportDto(
  path: path,
  accountRows: 2,
  ledgerRows: 4,
  ledgerFormat: 'standard-ledger-v2',
  photosIncluded: 2,
  photoBytes: 300,
  photosSkippedMissing: skipped.length,
  photosSkippedUnsupported: unsupported.length,
  photosSkippedInvalid: invalid.length,
  missingPhotos: skipped,
  unsupportedPhotos: unsupported,
  invalidRefs: invalid,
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

ImportBatchDto _batch({int id = 91}) => ImportBatchDto(
  id: id,
  source: 'ledger_package',
  fileName: '标准账单包.zip',
  createdMs: _fixedNow,
  total: 3,
  imported: 2,
  skipped: 1,
  status: 1,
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

class _Capture {
  final List<_ImportCall> importBegins = <_ImportCall>[];
  final List<_ExportCall> exportBegins = <_ExportCall>[];
  final List<String> savedPaths = <String>[];
  final List<String> savedNames = <String>[];
  int importPreflights = 0;
  int importPolls = 0;
  int importCancels = 0;
  int exportProbes = 0;
  int exportPolls = 0;
  int exportCancels = 0;
  int listBatches = 0;
  int refreshCalls = 0;
  int cleanupCalls = 0;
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

String _conversionCardText(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(
        of: find.byKey(
          const ValueKey<String>('ledger_package_conversion_card'),
        ),
        matching: find.byType(Text),
      ),
    )
    .map((Text text) => text.data ?? text.textSpan?.toPlainText() ?? '')
    .join('\n');

PhotoPackageGateway _gateway(
  _Capture cap, {
  required Future<PickedFile> Function() pickFile,
  required Future<LedgerPackagePreflightDto> Function(String path) preflight,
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
  Future<String> Function()? tempDir,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: (_, _) async {
    cap.listBatches++;
    return batches == null ? const <ImportBatchDto>[] : batches();
  },
  refreshPhotoCacheFn: () async {
    cap.refreshCalls++;
  },
  pickFileFn: pickFile,
  storageFreeBytesFn: freeBytes ?? (_) async => 200 * 1024 * 1024,
  tempDirFn: tempDir ?? () async => Directory.systemTemp.path,
  photoRootFn: () async => '${Directory.systemTemp.path}/rstar-photos',
  ledgerImportPreflightFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
      }) async {
        cap.importPreflights++;
        return preflight(path);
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
        return probeExport?.call(exportedAtMs) ??
            _exportProbe(exportedAtMs: exportedAtMs);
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
        return beginExport?.call(call) ??
            const LedgerPackageExportSessionDto(sessionId: 8);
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
  cleanupOrphansFn: () async {
    cap.cleanupCalls++;
    return 0;
  },
  nowMsFn: () => _fixedNow,
  utcOffsetMsFn: () => _offsetMs,
);

void main() {
  testWidgets('完整工作台：分区、转换摘要、Q3 映射新建跳过、提交计划、结果刷新与撤销保留账户', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-ledger-ui-flow-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final picked = File('${dir.path}/标准账单包.zip')
      ..writeAsStringSync('synthetic zip');
    final cap = _Capture();
    var batchCallsBefore = 0;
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
      conversion: LedgerPackageConversionDto(
        toolVersion: '2.0.0',
        sourceKind: 'wechat',
        sourceFileSha256: 'f' * 64,
        missingFieldsDeclared: <String>['account', 'category'],
        inferredCount: 3,
        excludedRowsCount: 1,
      ),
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
        batchCallsBefore++;
        return batchCallsBefore == 1
            ? const <ImportBatchDto>[]
            : <ImportBatchDto>[_batch()];
      },
    );
    await _openWorkbench(tester, gateway);
    const s = RstarStringsZh();

    expect(
      find.byKey(const ValueKey<String>('ledger_package_workbench')),
      findsOneWidget,
    );
    expect(find.textContaining('日常账本'), findsOneWidget);
    expect(find.text(s.ledgerPackageConversionTitle), findsOneWidget);
    final conversionText = _conversionCardText(tester);
    expect(conversionText, contains('转换工具 2.0.0 · 来源 微信支付'));
    expect(conversionText, contains('缺失字段：账户、分类'));
    expect(conversionText, contains('按规则归一 3 项 · 排除 1 行'));
    for (final raw in <String>[
      'wechat',
      'generic_csv',
      'account',
      'category',
      'account_opening',
    ]) {
      expect(conversionText, isNot(contains(raw)), reason: raw);
    }
    expect(find.textContaining('f' * 64), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('ledger_package_date_only')),
      findsOneWidget,
    );
    expect(find.text(s.ledgerPackageDateOnlyHint(2)), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('ledger_package_accounts_section')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ledger_package_ledger_section')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ledger_package_photos_section')),
      findsOneWidget,
    );

    final submit = find.byKey(const ValueKey<String>('ledger_package_submit'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
    );
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_account_update_4')),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_account_kind_5')),
    );
    await tester.tap(find.text(const RstarStringsZh().accountKindName(1)).last);
    await tester.pumpAndSettle();

    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_skip_line_9')),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_missing_map_0')),
    );
    await _tap(
      tester,
      find.byKey(
        const ValueKey<String>('ledger_package_missing_candidate_0_41'),
      ),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_blank_create_0')),
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('ledger_package_blank_name_0')),
      '新建账户',
    );
    await tester.pump();
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_blank_skip_1')),
    );
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

    await _tap(tester, submit);
    await _flush(tester);

    expect(cap.importBegins, hasLength(1));
    final plan = cap.importBegins.single.plan;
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
    expect(plan.blankFieldResolutions[0].action, 'create');
    expect(plan.blankFieldResolutions[0].createName, '新建账户');
    expect(plan.blankFieldResolutions[1].action, 'skip');
    expect(plan.skippedLines.map((e) => e.toInt()).toList(), <int>[9]);

    expect(
      find.byKey(const ValueKey<String>('ledger_package_import_result')),
      findsOneWidget,
    );
    expect(
      find.textContaining(s.ledgerPackageUndoKeepsAccounts),
      findsOneWidget,
    );
    expect(cap.refreshCalls, 1);
    expect(cap.listBatches, greaterThanOrEqualTo(2));
    expect(picked.existsSync(), isFalse);
    expect(find.text('标准账单包.zip'), findsWidgets);
    expect(find.text(s.undoImport), findsOneWidget);

    await _tap(tester, find.text(s.undoImport));
    await tester.pumpAndSettle();
    expect(find.text(s.undoImportConfirm), findsOneWidget);
    expect(find.textContaining('保留，不会删除'), findsOneWidget);
    await tester.tap(find.text(s.cancel).last);
    await tester.pumpAndSettle();
  });

  testWidgets('重复导入两种模式：作为新记录可重复，补图跳过账户并禁用账户更新', (tester) async {
    for (final (chooseNew, expectedMode, expectedDuplicate)
        in <(bool, PhotoImportModeDto, bool)>[
          (true, PhotoImportModeDto.new_, true),
          (false, PhotoImportModeDto.supplementExisting, false),
        ]) {
      final dir = Directory.systemTemp.createTempSync('rstar-ledger-dup-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/duplicate.zip')
        ..writeAsStringSync('synthetic zip');
      final cap = _Capture();
      final gateway = _gateway(
        cap,
        pickFile: () async =>
            PickedFile(path: file.path, name: '重复包.zip', cacheCopy: false),
        preflight: (_) async => _packagePreflight(
          targetBatchId: 77,
          ledger: _ledgerPreflight(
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
            supplementedBatchId: expectedDuplicate ? 0 : 77,
            supplementId: expectedDuplicate ? 0 : 33,
          ),
        ),
      );
      await _openWorkbench(tester, gateway);
      const s = RstarStringsZh();
      expect(
        find.byKey(const ValueKey<String>('ledger_package_conversion_card')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('ledger_package_duplicate_prompt')),
        findsOneWidget,
      );
      final submit = find.byKey(
        const ValueKey<String>('ledger_package_submit'),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
      );
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await _tap(
        tester,
        find.byKey(
          ValueKey<String>(
            chooseNew
                ? 'ledger_package_duplicate_new'
                : 'ledger_package_duplicate_supplement',
          ),
        ),
      );
      if (!chooseNew) {
        expect(
          find.byKey(
            const ValueKey<String>('ledger_package_supplement_skips_accounts'),
          ),
          findsOneWidget,
        );
        final update = tester.widget<CheckboxListTile>(
          find.byKey(const ValueKey<String>('ledger_package_account_update_3')),
        );
        expect(update.onChanged, isNull);
      }
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      await _tap(tester, submit);
      await _flush(tester);
      final plan = cap.importBegins.single.plan;
      expect(plan.mode, expectedMode);
      expect(plan.allowDuplicate, expectedDuplicate);
      expect(
        find.byKey(const ValueKey<String>('ledger_package_import_result')),
        findsOneWidget,
      );
      if (!chooseNew) {
        expect(find.textContaining('77'), findsOneWidget);
        expect(find.text(s.photoImportSupplementUndoButton), findsOneWidget);
      }
    }
  });

  testWidgets('空间不足、预检失败和取消均保留工作台状态且不误报成功', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-ledger-guards-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/guard.zip')..writeAsStringSync('zip');

    final spaceCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        spaceCap,
        pickFile: () async => PickedFile(path: file.path, name: 'guard.zip'),
        preflight: (_) async => _packagePreflight(
          requiredImportBytes: 99 * 1024 * 1024,
          ledger: _ledgerPreflight(
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
          hasAccounts: false,
        ),
        freeBytes: (_) async => 10 * 1024 * 1024,
      ),
    );
    const s = RstarStringsZh();
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
    );
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('ledger_package_submit')),
          )
          .onPressed,
      isNull,
    );
    expect(
      find.textContaining(
        s.ledgerPackageSpaceInsufficient('10.0 MB', '99.0 MB'),
      ),
      findsWidgets,
    );

    final failCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        failCap,
        pickFile: () async => PickedFile(path: file.path, name: 'guard.zip'),
        preflight: (_) async => _packagePreflight(
          ledger: _ledgerPreflight(
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
          hasAccounts: false,
        ),
        beginImport: (_) async => throw const BridgeError(
          message: 'LEDGER_PKG_ERR:preflight_stale: /secret/path',
        ),
      ),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_submit')),
    );
    await _flush(tester);
    expect(find.text(s.ledgerPackageErrPreflightStale), findsOneWidget);
    expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing);
    expect(find.textContaining('/secret/path'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('ledger_package_workbench')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ledger_package_import_result')),
      findsNothing,
    );

    var polls = 0;
    var cancelled = false;
    final cancelCap = _Capture();
    await _openWorkbench(
      tester,
      _gateway(
        cancelCap,
        pickFile: () async => PickedFile(path: file.path, name: 'guard.zip'),
        preflight: (_) async => _packagePreflight(
          ledger: _ledgerPreflight(
            validRows: 4,
            needsMappingRows: 0,
            invalidRows: 0,
            issues: const <CsvRowIssueDto>[],
          ),
          hasAccounts: false,
        ),
        beginImport: (_) async => const LedgerPackageImportSessionDto(
          sessionId: 12,
          supplementTargetBatchId: 0,
        ),
        pollImport: (_) async {
          polls++;
          if (!cancelled || polls < 3) {
            return _importProgress(
              cancelled
                  ? PhotoImportStateDto.canceling
                  : PhotoImportStateDto.running,
              processedPhotos: 1,
              processedRows: 1,
            );
          }
          return _importProgress(PhotoImportStateDto.canceled);
        },
        cancelImport: (_) async {
          cancelled = true;
          return false;
        },
      ),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_submit')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.byKey(const ValueKey<String>('ledger_package_import_progress')),
      findsOneWidget,
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_cancel_session')),
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(cancelCap.importCancels, 1);
    expect(find.text(s.ledgerPackageCanceled), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('ledger_package_workbench')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ledger_package_import_result')),
      findsNothing,
    );
  });

  testWidgets('统一 ZIP 导出：探针确认、同 exported_at、进度、结果脱敏、保存清理与跳过清单', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-ledger-export-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/export.zip')..writeAsStringSync('zip');
    final cap = _Capture();
    String? capturedOutPath;
    var polls = 0;
    final skipped = <PhotoExportSkippedPhotoDto>[
      _skip(dataRow: 7, key: 'book/secret/receipt.png'),
    ];
    final gateway = PhotoPackageGateway(
      openDbFn: () async => _appInfo(),
      listBatchesFn: (_, _) async => const <ImportBatchDto>[],
      refreshPhotoCacheFn: () async {},
      pickFileFn: () async =>
          PickedFile(path: file.path, name: '标准账单包.zip', cacheCopy: false),
      storageFreeBytesFn: (_) async => 200 * 1024 * 1024,
      tempDirFn: () async => dir.path,
      photoRootFn: () async => '${dir.path}/photos',
      saveFileAsFn: (path, name) async {
        cap.savedPaths.add(path);
        cap.savedNames.add(name);
        return true;
      },
      ledgerExportProbeFn:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
          }) async {
            cap.exportProbes++;
            cap.exportProbeExportedAtMs = exportedAtMs;
            return _exportProbe(exportedAtMs: exportedAtMs);
          },
      ledgerExportBeginFn:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
            required photoRoot,
            required outPath,
            required availableBytes,
          }) async {
            cap.exportBegins.add(
              _ExportCall(
                bookId: bookId,
                utcOffsetMs: utcOffsetMs,
                exportedAtMs: exportedAtMs,
                photoRoot: photoRoot,
                outPath: outPath,
                availableBytes: availableBytes,
              ),
            );
            cap.exportBeginExportedAtMs = exportedAtMs;
            capturedOutPath = outPath;
            return const LedgerPackageExportSessionDto(sessionId: 8);
          },
      ledgerExportPollFn: (_) async {
        polls++;
        if (polls == 1) {
          return _exportProgress(
            PhotoExportStateDto.running,
            processedPhotos: 1,
            processedRows: 2,
          );
        }
        final path = capturedOutPath ?? '';
        if (path.isNotEmpty) File(path).writeAsStringSync('synthetic zip');
        return _exportProgress(
          PhotoExportStateDto.done,
          processedPhotos: 2,
          processedRows: 4,
          result: _exportReport(path: path, skipped: skipped),
        );
      },
      ledgerExportCancelFn: (_) async {
        cap.exportCancels++;
        return true;
      },
      nowMsFn: () => _fixedNow,
      utcOffsetMsFn: () => _offsetMs,
    );
    const s = RstarStringsZh();
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('export_ledger_package_entry')),
    );
    await tester.pumpAndSettle();

    expect(find.text(s.ledgerPackageExportConfirmTitle), findsOneWidget);
    expect(find.text(s.ledgerPackageExportProbeAccounts(2)), findsOneWidget);
    expect(find.text(s.ledgerPackageExportProbeEntries(4)), findsOneWidget);
    expect(find.text(s.ledgerPackageExportPrivacy), findsOneWidget);
    expect(
      find.text(s.ledgerPackageExportProbeSkipped(1, 1, 1)),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('ledger_export_confirm_action')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(cap.exportBegins, hasLength(1));
    expect(cap.exportBegins.single.exportedAtMs, _fixedNow);
    expect(cap.exportBeginExportedAtMs, cap.exportProbeExportedAtMs);
    expect(cap.exportBegins.single.availableBytes, 200 * 1024 * 1024);
    expect(
      find.byKey(const ValueKey<String>('ledger_package_export_progress')),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('ledger_package_export_result')),
      findsOneWidget,
    );
    expect(find.text(s.ledgerPackageExportDone(2, 4, 2)), findsOneWidget);
    expect(find.textContaining(dir.path), findsNothing);
    expect(find.textContaining('secret'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(find.textContaining('Dp'), findsNothing);
    final resolvedOutPath = cap.exportBegins.single.outPath;
    expect(File(resolvedOutPath).existsSync(), isTrue);

    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_export_save')),
    );
    await tester.pumpAndSettle();
    expect(cap.savedPaths, <String>[resolvedOutPath]);
    expect(cap.savedNames.single, endsWith('.zip'));
    expect(File(resolvedOutPath).existsSync(), isFalse);
    expect(find.text(s.ledgerPackageExportSaved), findsOneWidget);
  });

  testWidgets('导出阻断与时间不一致均零开始零文件，并映射裸码而不回显技术码', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-ledger-block-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cases =
        <
          (
            String,
            Future<LedgerPackageExportProbeDto> Function(int exportedAtMs),
            String,
          )
        >[
          (
            '同名账户',
            (_) async => throw const BridgeError(
              message: 'account_export_duplicate_name: /secret/path',
            ),
            const RstarStringsZh().accountInitErrExportDuplicateName,
          ),
          (
            '外币账户',
            (_) async => throw const BridgeError(
              message: 'account_export_foreign_currency: /secret/path',
            ),
            const RstarStringsZh().accountInitErrExportForeignCurrency,
          ),
          (
            '导出上限',
            (_) async => throw const BridgeError(
              message: 'LEDGER_PKG_ERR:export_limit_exceeded: /secret/path',
            ),
            const RstarStringsZh().ledgerPackageErrExportLimitExceeded,
          ),
          (
            '空账本',
            (exportedAtMs) async => _exportProbe(
              exportedAtMs: exportedAtMs,
              accounts: 0,
              ledgerRows: 0,
            ),
            const RstarStringsZh().ledgerPackageErrEmptyPackage,
          ),
          (
            '时间不一致',
            (_) async => _exportProbe(exportedAtMs: _fixedNow - 1),
            const RstarStringsZh().ledgerPackageErrExportedAtMismatch,
          ),
        ];
    for (final (name, probe, expected) in cases) {
      final cap = _Capture();
      await _pumpPage(
        tester,
        _gateway(
          cap,
          pickFile: () async => PickedFile(path: '${dir.path}/unused.zip'),
          preflight: (_) async => _packagePreflight(),
          probeExport: probe,
          tempDir: () async => dir.path,
        ),
      );
      const s = RstarStringsZh();
      await tester.tap(find.text(s.ioTabExport));
      await tester.pumpAndSettle();
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('export_ledger_package_entry')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(expected), findsOneWidget, reason: name);
      expect(cap.exportBegins, isEmpty, reason: name);
      expect(find.textContaining('LEDGER_PKG_ERR'), findsNothing, reason: name);
      expect(
        find.textContaining('account_export_'),
        findsNothing,
        reason: name,
      );
      expect(find.textContaining('/secret/path'), findsNothing, reason: name);
      expect(
        Directory(dir.path)
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.zip') || f.path.endsWith('.part')),
        isEmpty,
        reason: name,
      );
    }
  });

  testWidgets('导出取消与失败保留页面并可恢复，退出时调用取消并清理临时输出', (tester) async {
    final dir = Directory.systemTemp.createTempSync(
      'rstar-ledger-export-cancel-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final cap = _Capture();
    String? capturedOutPath;
    var cancelled = false;
    var polls = 0;
    final gateway = PhotoPackageGateway(
      openDbFn: () async => _appInfo(),
      listBatchesFn: (_, _) async => const <ImportBatchDto>[],
      refreshPhotoCacheFn: () async {},
      storageFreeBytesFn: (_) async => 200 * 1024 * 1024,
      tempDirFn: () async => dir.path,
      photoRootFn: () async => '${dir.path}/photos',
      ledgerExportProbeFn: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => _exportProbe(exportedAtMs: exportedAtMs),
      ledgerExportBeginFn:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
            required photoRoot,
            required outPath,
            required availableBytes,
          }) async {
            capturedOutPath = outPath;
            File(outPath).writeAsStringSync('zip');
            return const LedgerPackageExportSessionDto(sessionId: 8);
          },
      ledgerExportPollFn: (_) async {
        polls++;
        if (!cancelled || polls < 3) {
          return _exportProgress(
            cancelled
                ? PhotoExportStateDto.canceling
                : PhotoExportStateDto.running,
            processedPhotos: 1,
            processedRows: 1,
          );
        }
        return _exportProgress(PhotoExportStateDto.canceled);
      },
      ledgerExportCancelFn: (_) async {
        cap.exportCancels++;
        cancelled = true;
        return false;
      },
      nowMsFn: () => _fixedNow,
      utcOffsetMsFn: () => _offsetMs,
    );
    const s = RstarStringsZh();
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('export_ledger_package_entry')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('ledger_export_confirm_action')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_export_cancel')),
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(cap.exportCancels, 1);
    expect(find.text(s.ledgerPackageExportCanceled), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('ledger_package_export_result')),
      findsNothing,
    );
    expect(File(capturedOutPath!).existsSync(), isFalse);

    final cap2 = _Capture();
    await _pumpPage(
      tester,
      _gateway(
        cap2,
        pickFile: () async => PickedFile(path: '${dir.path}/unused.zip'),
        preflight: (_) async => _packagePreflight(),
        probeExport: (_) async => throw const BridgeError(
          message: 'LEDGER_PKG_ERR:export_write_error: /secret/path',
        ),
        tempDir: () async => dir.path,
      ),
    );
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('export_ledger_package_entry')),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining(s.ledgerPackageErrExportWriteError),
      findsOneWidget,
    );
    expect(find.textContaining('/secret/path'), findsNothing);
    expect(cap2.exportBegins, isEmpty);
  });

  testWidgets('中英文 320×640 + 2.0x 文本下工作台与导出确认均无溢出', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-ledger-small-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/small.zip')..writeAsStringSync('zip');
    final cap = _Capture();
    for (final locale in <String>['zh', 'en']) {
      await _openWorkbench(
        tester,
        _gateway(
          cap,
          pickFile: () async => PickedFile(path: file.path, name: 'small.zip'),
          preflight: (_) async => _packagePreflight(
            missingAccountKinds: const <LedgerPackageMissingAccountKindDto>[
              LedgerPackageMissingAccountKindDto(
                line: 5,
                name: 'Long synthetic account name',
                openingBalanceCents: 0,
                includeInNet: true,
              ),
            ],
            ledger: _ledgerPreflight(
              missingItems: <ImportMissingItemDto>[_missing()],
            ),
            blankFieldItems: <LedgerPackageBlankFieldItemDto>[
              LedgerPackageBlankFieldItemDto(
                kind: 'group',
                detailType: 0,
                affectedRows: 1,
                sampleLines: Int64List(0),
              ),
            ],
            conversion: LedgerPackageConversionDto(
              toolVersion: '2.0.0',
              sourceKind: 'alipan',
              sourceFileSha256: 'f' * 64,
              missingFieldsDeclared: <String>['account', 'category'],
              inferredCount: 1,
              excludedRowsCount: 0,
            ),
          ),
          probeExport: (exportedAtMs) async =>
              _exportProbe(exportedAtMs: exportedAtMs),
        ),
        locale: locale,
        size: const Size(320, 640),
        textScale: 2,
      );
      expect(tester.takeException(), isNull, reason: locale);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final s = _strings(locale);
      await _pumpPage(
        tester,
        _gateway(
          _Capture(),
          pickFile: () async => PickedFile(path: file.path, name: 'small.zip'),
          preflight: (_) async => _packagePreflight(),
        ),
        locale: locale,
        size: const Size(320, 640),
        textScale: 2,
      );
      await tester.tap(find.text(s.ioTabExport));
      await tester.pumpAndSettle();
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('export_ledger_package_entry')),
      );
      await tester.pumpAndSettle();
      expect(find.text(s.ledgerPackageExportConfirmTitle), findsOneWidget);
      expect(tester.takeException(), isNull, reason: locale);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('转换来源摘要按中英白名单映射，未知来源/字段降级且原始标识不外泄', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-ledger-conv-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/conversion.zip')
      ..writeAsStringSync('synthetic zip');
    const sources = <String>['wechat', 'alipan', 'generic_csv', 'unknown_slug'];
    const zhSources = <String>['微信支付', '阿里云盘', '通用 CSV 文件', '其他来源'];
    const enSources = <String>[
      'WeChat Pay',
      'Aliyun Drive',
      'Generic CSV',
      'Other source',
    ];
    const rawMissing = <String>[
      'account',
      'category',
      'account_opening',
      'unknown_field',
    ];
    const sha =
        'a23456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0';

    for (final locale in <String>['zh', 'en']) {
      final s = _strings(locale);
      for (var i = 0; i < sources.length; i++) {
        await _openWorkbench(
          tester,
          _gateway(
            _Capture(),
            pickFile: () async =>
                PickedFile(path: file.path, name: 'conversion.zip'),
            preflight: (_) async => _packagePreflight(
              conversion: LedgerPackageConversionDto(
                toolVersion: '2.0.0',
                sourceKind: sources[i],
                sourceFileSha256: sha,
                missingFieldsDeclared: rawMissing,
                inferredCount: 4,
                excludedRowsCount: 2,
              ),
            ),
          ),
          locale: locale,
        );
        final text = _conversionCardText(tester);
        expect(text, contains('2.0.0'), reason: locale);
        expect(
          text,
          contains(locale == 'zh' ? zhSources[i] : enSources[i]),
          reason: '$locale:${sources[i]}',
        );
        expect(
          text,
          contains(
            locale == 'zh'
                ? '缺失字段：账户、分类、账户期初、其他字段'
                : 'Missing fields: Account, Category, Account opening balance, '
                      'Other field',
          ),
          reason: locale,
        );
        expect(
          text,
          contains(s.ledgerPackageConversionCounts(4, 2)),
          reason: locale,
        );
        for (final raw in <String>[...sources, ...rawMissing, sha]) {
          expect(text, isNot(contains(raw)), reason: '$locale:$raw');
        }
        expect(text, isNot(contains('LEDGER_PKG_ERR')), reason: locale);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    }
  });

  testWidgets('导出跳过清单三类各自 201 条：显示总数与截断说明，不静默丢失', (tester) async {
    final cases =
        <
          (
            String,
            List<PhotoExportSkippedPhotoDto> Function(),
            String Function(RstarStrings),
            String Function(RstarStrings, int),
          )
        >[
          (
            'missing',
            () => List<PhotoExportSkippedPhotoDto>.generate(
              201,
              (i) => _skip(
                dataRow: i + 1,
                key: 'book/missing_$i.png',
                reason: 'missing_file',
              ),
            ),
            (s) => s.ledgerPackageExportMissingTitle(201),
            (s, n) => s.ledgerPackageExportSkippedSummary(201, 0, 0),
          ),
          (
            'unsupported',
            () => List<PhotoExportSkippedPhotoDto>.generate(
              201,
              (i) => _skip(
                dataRow: i + 1,
                key: 'book/unsupported_$i.gif',
                reason: 'unsupported_format',
              ),
            ),
            (s) => s.ledgerPackageExportUnsupportedTitle(201),
            (s, n) => s.ledgerPackageExportSkippedSummary(0, 201, 0),
          ),
          (
            'invalid',
            () => List<PhotoExportSkippedPhotoDto>.generate(
              201,
              (i) => _skip(
                dataRow: i + 1,
                key: 'book/invalid_$i.png',
                reason: 'invalid_img_json',
              ),
            ),
            (s) => s.ledgerPackageExportInvalidTitle(201),
            (s, n) => s.ledgerPackageExportSkippedSummary(0, 0, 201),
          ),
        ];
    const s = RstarStringsZh();
    for (final (kind, buildItems, title, summary) in cases) {
      final dir = Directory.systemTemp.createTempSync(
        'rstar-ledger-skip-$kind-',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final cap = _Capture();
      final items = buildItems();
      final report = _exportReport(
        path: '${dir.path}/export.zip',
        skipped: kind == 'missing' ? items : const [],
        unsupported: kind == 'unsupported' ? items : const [],
        invalid: kind == 'invalid' ? items : const [],
      );
      await _pumpPage(
        tester,
        _gateway(
          cap,
          pickFile: () async => const PickedFile(),
          preflight: (_) async => _packagePreflight(),
          tempDir: () async => dir.path,
          beginExport: (call) async {
            File(call.outPath).writeAsStringSync('synthetic zip');
            return const LedgerPackageExportSessionDto(sessionId: 8);
          },
          pollExport: (_) async => _exportProgress(
            PhotoExportStateDto.done,
            processedPhotos: 2,
            processedRows: 4,
            result: report,
          ),
        ),
      );
      await tester.tap(find.text(s.ioTabExport));
      await tester.pumpAndSettle();
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('export_ledger_package_entry')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('ledger_export_confirm_action')),
      );
      await tester.pump();
      await _flush(tester);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('ledger_package_export_result')),
        findsOneWidget,
        reason: kind,
      );
      expect(find.text(title(s)), findsOneWidget, reason: kind);
      expect(find.text(summary(s, 201)), findsOneWidget, reason: kind);
      expect(
        find.byKey(ValueKey<String>('ledger_export_truncated_$kind')),
        findsOneWidget,
        reason: kind,
      );
      expect(
        find.text(s.ledgerPackageExportTruncated(200, 201)),
        findsOneWidget,
        reason: kind,
      );
      expect(find.text(photoExportSkipLineText(items[199], s)), findsOneWidget);
      expect(find.text(photoExportSkipLineText(items[200], s)), findsNothing);
      for (final other in <String>['missing', 'unsupported', 'invalid']) {
        expect(
          find.byKey(ValueKey<String>('ledger_export_truncated_$other')),
          other == kind ? findsOneWidget : findsNothing,
          reason: '$kind:$other',
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });
}
