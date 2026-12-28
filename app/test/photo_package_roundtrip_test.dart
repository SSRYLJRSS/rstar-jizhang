// 旧图片包 ZIP 经统一预检工作台与标准账单包导出的 UI 回归（合成数据）。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const _platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');
const int _fixedNow = 1766300000000;

AppInfo _appInfo() => const AppInfo(
  bookId: 1,
  bookName: 'test',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

LedgerPackagePreflightDto _photoPackagePreflight({
  int totalPhotos = 2,
  int totalUncompressedBytes = 1024,
  int targetBatchId = 0,
  int targetRowCount = 0,
  String targetFileName = '',
  int targetImportedAtMs = 0,
  int conflictRows = 0,
  List<PhotoImportConflictRowDto> conflictItems = const [],
  int invalidImgRows = 0,
}) => LedgerPackagePreflightDto(
  bookId: 1,
  bookName: 'test',
  packageFormat: 'photo-package-v2',
  sourceSha256: 'photo-package-sha',
  hasAccounts: false,
  hasLedger: true,
  hasPhotos: true,
  accounts: null,
  missingAccountKinds: const <LedgerPackageMissingAccountKindDto>[],
  ledger: ImportPreflightDto(
    bookId: 1,
    bookName: 'test',
    formatVersion: 'v2',
    sourceSha256: 'ledger-sha',
    total: targetRowCount > 0 ? targetRowCount : 1,
    validRows: targetRowCount > 0 ? targetRowCount : 1,
    needsMappingRows: 0,
    invalidRows: 0,
    duplicateBatchId: targetBatchId,
    groups: const <ImportRowGroupDto>[],
    issues: const <CsvRowIssueDto>[],
    issuesTruncated: false,
    missingItems: const <ImportMissingItemDto>[],
    missingItemsTruncated: false,
  ),
  dateOnlyRows: 0,
  blankFieldItems: const <LedgerPackageBlankFieldItemDto>[],
  totalPhotos: totalPhotos,
  totalPhotoUncompressedBytes: totalUncompressedBytes,
  requiredImportBytes: 4096,
  supplementTargetBatchId: targetBatchId,
  supplementTargetRowCount: targetRowCount,
  supplementTargetFileName: targetFileName,
  supplementTargetImportedAtMs: targetImportedAtMs,
  conflictRows: conflictRows,
  conflictItems: conflictItems,
  invalidImgRows: invalidImgRows,
  conversion: null,
);

LedgerPackageImportSessionDto _importSession() =>
    const LedgerPackageImportSessionDto(
      sessionId: 1,
      supplementTargetBatchId: 0,
    );

LedgerPackageImportReportDto _importReport({
  PhotoImportModeDto mode = PhotoImportModeDto.new_,
}) => LedgerPackageImportReportDto(
  accountsCreated: 0,
  accountsUpdated: 0,
  accountsKept: 0,
  ledgerReport: ImportReportDto(
    total: 1,
    imported: 1,
    skipped: 0,
    batchId: 1,
    issues: const <CsvRowIssueDto>[],
    skippedMemberSplitCount: 0,
    droppedTagsCount: 0,
    droppedShopsCount: 0,
  ),
  createdAccounts: 0,
  createdGroups: 0,
  createdCategories: 0,
  createdMembers: 0,
  photosLinked: 1,
  photosWritten: 1,
  photosReused: 0,
  mode: mode,
  affectedRows: 1,
  supplementedBatchId: 0,
  supplementId: 0,
);

LedgerPackageImportProgressDto _importProgress(
  PhotoImportStateDto state, {
  LedgerPackageImportReportDto? result,
}) => LedgerPackageImportProgressDto(
  state: state,
  processedPhotos: 1,
  totalPhotos: 1,
  processedRows: 1,
  totalRows: 1,
  result: result,
  errorCode: null,
);

LedgerPackageExportProbeDto _ledgerExportProbe({
  int exportedAtMs = _fixedNow,
  int accountRows = 0,
  int ledgerRows = 1,
  int referencedPhotos = 1,
  int includedPhotos = 0,
  int missingPhotos = 0,
  int unsupportedPhotos = 0,
  int invalidRefs = 0,
}) => LedgerPackageExportProbeDto(
  exportedAtMs: exportedAtMs,
  accountRows: accountRows,
  ledgerRows: ledgerRows,
  ledgerFormat: 'standard-ledger-v2',
  v2Reasons: const <String>[],
  warnings: const <String>[],
  referencedPhotos: referencedPhotos,
  includedPhotos: includedPhotos,
  missingPhotos: missingPhotos,
  unsupportedPhotos: unsupportedPhotos,
  invalidRefs: invalidRefs,
  accountsCsvBytes: 0,
  ledgerCsvBytes: 200,
  includedPhotoBytes: 0,
  manifestBytes: 500,
  requiredExportBytes: 8 * 1024 * 1024 + 200,
);

PhotoExportSkippedPhotoDto _exportSkip({
  int dataRow = 1,
  int? sourceOrder,
  int? sourceIndex,
  String key = '',
  String reason = 'invalid_img_json',
}) => PhotoExportSkippedPhotoDto(
  dataRow: dataRow,
  sourceOrder: sourceOrder,
  sourceIndex: sourceIndex,
  detailId: 11,
  sourceBatchId: 0,
  key: key,
  reason: reason,
);

LedgerPackageExportReportDto _exportReport({
  required String path,
  int accountRows = 0,
  int ledgerRows = 1,
  int photosIncluded = 0,
  int skippedInvalid = 0,
  List<PhotoExportSkippedPhotoDto> invalidRefs = const [],
}) => LedgerPackageExportReportDto(
  path: path,
  accountRows: accountRows,
  ledgerRows: ledgerRows,
  ledgerFormat: 'standard-ledger-v2',
  photosIncluded: photosIncluded,
  photosSkippedMissing: 0,
  photosSkippedUnsupported: 0,
  photosSkippedInvalid: skippedInvalid,
  photoBytes: 0,
  missingPhotos: const <PhotoExportSkippedPhotoDto>[],
  unsupportedPhotos: const <PhotoExportSkippedPhotoDto>[],
  invalidRefs: invalidRefs,
);

LedgerPackageExportProgressDto _exportProgress(
  PhotoExportStateDto state, {
  LedgerPackageExportReportDto? result,
}) => LedgerPackageExportProgressDto(
  state: state,
  processedPhotos: 0,
  totalPhotos: 1,
  processedRows: 1,
  totalRows: 1,
  result: result,
  errorCode: null,
);

PhotoPackageGateway _gateway({
  required String tempDir,
  Future<LedgerPackagePreflightDto> Function(String path)? preflight,
  Future<LedgerPackageImportSessionDto> Function({
    required String path,
    required String sourceFileName,
    required String photoRoot,
    required int nowMs,
    required int utcOffsetMs,
    required int availableBytes,
    required LedgerPackageImportPlanDto plan,
  })?
  importBegin,
  Future<LedgerPackageImportProgressDto> Function(int sessionId)? importPoll,
  Future<LedgerPackageExportProbeDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  })?
  exportProbe,
  Future<LedgerPackageExportSessionDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
    required String photoRoot,
    required String outPath,
    required int availableBytes,
  })?
  exportBegin,
  Future<LedgerPackageExportProgressDto> Function(int sessionId)? exportPoll,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: (_, _) async => const <ImportBatchDto>[],
  refreshPhotoCacheFn: () async {},
  storageFreeBytesFn: (_) async => 200 * 1024 * 1024,
  saveFileAsFn: (_, _) async => true,
  tempDirFn: () async => tempDir,
  photoRootFn: () async => '$tempDir/rstar-photos',
  ledgerImportPreflightFn: ({
    required String path,
    required int nowMs,
    required int utcOffsetMs,
  }) async => (preflight ?? (_) async => _photoPackagePreflight())(path),
  ledgerImportBeginFn:
      ({
        required String path,
        required String sourceFileName,
        required String photoRoot,
        required int nowMs,
        required int utcOffsetMs,
        required int availableBytes,
        required LedgerPackageImportPlanDto plan,
      }) async => importBegin != null
      ? importBegin(
          path: path,
          sourceFileName: sourceFileName,
          photoRoot: photoRoot,
          nowMs: nowMs,
          utcOffsetMs: utcOffsetMs,
          availableBytes: availableBytes,
          plan: plan,
        )
      : _importSession(),
  ledgerImportPollFn:
      importPoll ??
      (_) async =>
          _importProgress(PhotoImportStateDto.done, result: _importReport()),
  ledgerImportCancelFn: (_) async => true,
  ledgerExportProbeFn:
      exportProbe ??
      ({required bookId, required utcOffsetMs, required exportedAtMs}) async =>
          _ledgerExportProbe(exportedAtMs: exportedAtMs),
  ledgerExportBeginFn:
      ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
        required photoRoot,
        required outPath,
        required availableBytes,
      }) async => exportBegin != null
      ? exportBegin(
          bookId: bookId,
          utcOffsetMs: utcOffsetMs,
          exportedAtMs: exportedAtMs,
          photoRoot: photoRoot,
          outPath: outPath,
          availableBytes: availableBytes,
        )
      : const LedgerPackageExportSessionDto(sessionId: 1),
  ledgerExportPollFn:
      exportPoll ??
      (_) async => _exportProgress(
        PhotoExportStateDto.done,
        result: _exportReport(path: '$tempDir/result.zip'),
      ),
  ledgerExportCancelFn: (_) async => true,
  listSupplementsFn: (_) async => const <PhotoSupplementDto>[],
  undoSupplementFn: (id, now) async => PhotoImportUndoReportDto(
    supplementId: id,
    affectedRows: 1,
    removedKeys: 1,
    removedFiles: 1,
  ),
  cleanupOrphansFn: () async => 0,
  nowMsFn: () => _fixedNow,
  utcOffsetMsFn: () => 8 * 3600 * 1000,
);

void _mockPickFile({required String path, String name = '合成包.zip'}) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_platformChannel, (call) async {
    if (call.method == 'pickFile') {
      return <String, Object?>{'path': path, 'name': name, 'cached': false};
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_platformChannel, null));
}

Future<void> _pumpPage(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  bool zh = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      locale: zh ? const Locale('zh') : const Locale('en'),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      theme: buildLightTheme(),
      home: ImportExportPage(gateway: gateway),
    ),
  );
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _openPhotoWorkbench(
  WidgetTester tester,
  PhotoPackageGateway gateway,
) async {
  await _pumpPage(tester, gateway);
  await _tap(
    tester,
    find.text(const RstarStringsZh().ledgerPackageImportTitle),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
}

void main() {
  const zh = RstarStringsZh();
  const en = RstarStringsEn();

  testWidgets('真实 201 个有效冲突行主文案 N=201，恰 200 行不标截断', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-200-201-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '冲突包.zip');
    final items200 = List<PhotoImportConflictRowDto>.generate(
      200,
      (index) =>
          PhotoImportConflictRowDto(dataRow: index + 1, existingPhotoCount: 1),
    );

    await _openPhotoWorkbench(
      tester,
      _gateway(
        tempDir: dir.path,
        preflight: (_) async => _photoPackagePreflight(
          targetBatchId: 7,
          targetRowCount: 200,
          targetFileName: '原账单.csv',
          targetImportedAtMs: _fixedNow,
          conflictRows: 200,
          conflictItems: items200,
          invalidImgRows: 1,
        ),
      ),
    );

    expect(find.text(zh.photoSupplementConflict(200, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictTruncated), findsNothing);
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(
              const ValueKey<String>('ledger_package_duplicate_supplement'),
            ),
          )
          .onSelected,
      isNull,
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_conflict_list')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.photoImportConflictRowLine(200, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictRowLine(201, 1)), findsNothing);
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_close')),
    );
    await tester.pumpAndSettle();

    await _openPhotoWorkbench(
      tester,
      _gateway(
        tempDir: dir.path,
        preflight: (_) async => _photoPackagePreflight(
          targetBatchId: 7,
          targetRowCount: 201,
          targetFileName: '原账单.csv',
          targetImportedAtMs: _fixedNow,
          conflictRows: 201,
          conflictItems: items200,
          invalidImgRows: 2,
        ),
      ),
    );

    expect(find.text(zh.photoSupplementConflict(201, 2)), findsOneWidget);
    expect(find.text(zh.photoImportConflictTruncated), findsOneWidget);
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_conflict_list')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.photoImportConflictRowLine(200, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictRowLine(201, 1)), findsNothing);
  });

  // UI 层只消费 storage probe 已算好的 DTO 计数；原始 img_json 的混合/空引用解析由 storage 回归覆盖。
  testWidgets('UI 层：混合行 DTO 计数 N/M 各加一，空引用不计数且只给异常总数', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-mixed-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '混合包.zip');
    final mixedItems = <PhotoImportConflictRowDto>[
      const PhotoImportConflictRowDto(dataRow: 4, existingPhotoCount: 1),
    ];

    await _openPhotoWorkbench(
      tester,
      _gateway(
        tempDir: dir.path,
        preflight: (_) async => _photoPackagePreflight(
          targetBatchId: 7,
          targetRowCount: 1,
          targetFileName: '原账单.csv',
          targetImportedAtMs: _fixedNow,
          conflictRows: 1,
          conflictItems: mixedItems,
          invalidImgRows: 1,
        ),
      ),
    );

    expect(find.text(zh.photoSupplementConflict(1, 1)), findsOneWidget);
    expect(find.textContaining('1 行图片记录异常（无法读取图片记录）'), findsOneWidget);
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(
              const ValueKey<String>('ledger_package_duplicate_supplement'),
            ),
          )
          .onSelected,
      isNull,
    );
    expect(find.textContaining('/绝对路径'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(zh.photoSupplementConflict(1, 1), isNot(contains('异常行')));
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_conflict_list')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.photoImportConflictRowLine(4, 1)), findsOneWidget);
    expect(find.textContaining('异常行号'), findsNothing);
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_close')),
    );
    await tester.pumpAndSettle();

    await _openPhotoWorkbench(
      tester,
      _gateway(
        tempDir: dir.path,
        preflight: (_) async => _photoPackagePreflight(
          targetBatchId: 7,
          targetRowCount: 1,
          targetFileName: '原账单.csv',
          targetImportedAtMs: _fixedNow,
          conflictRows: 0,
          conflictItems: const <PhotoImportConflictRowDto>[],
          invalidImgRows: 0,
        ),
      ),
    );

    expect(find.text(zh.photoSupplementConflict(0, 0)), findsNothing);
    expect(find.textContaining('0 行已有图片'), findsNothing);
    expect(find.text(zh.photoImportConflictListTitle), findsNothing);
    expect(find.text(zh.photoImportConflictTruncated), findsNothing);
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
    );
    final supplementChip = find.byKey(
      const ValueKey<String>('ledger_package_duplicate_supplement'),
    );
    expect(tester.widget<ChoiceChip>(supplementChip).onSelected, isNotNull);
    await _tap(tester, supplementChip);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('ledger_package_submit')),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('begin 竞争命中补图冲突时只显示通用兜底，不伪造 N/M', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-race-d-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '竞争包.zip');
    var beginCalls = 0;
    await _openPhotoWorkbench(
      tester,
      _gateway(
        tempDir: dir.path,
        preflight: (_) async => _photoPackagePreflight(
          targetBatchId: 7,
          targetRowCount: 2,
          targetFileName: '原账单.csv',
          targetImportedAtMs: _fixedNow,
        ),
        importBegin:
            ({
              required path,
              required sourceFileName,
              required photoRoot,
              required nowMs,
              required utcOffsetMs,
              required availableBytes,
              required plan,
            }) async {
              beginCalls++;
              expect(plan.mode, PhotoImportModeDto.supplementExisting);
              throw const BridgeError(
                message: 'PHOTO_PKG_ERR:supplement_target_has_photos: race',
              );
            },
      ),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_confirm_target')),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_duplicate_supplement')),
    );
    await _tap(
      tester,
      find.byKey(const ValueKey<String>('ledger_package_submit')),
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();

    expect(beginCalls, 1);
    expect(find.text(zh.photoSupplementConflictFallback), findsOneWidget);
    expect(find.text(zh.photoSupplementConflict(0, 0)), findsNothing);
    expect(find.textContaining('其中 0 行已有图片'), findsNothing);
    expect(find.text(zh.ledgerPackageDuplicateNew), findsOneWidget);
    expect(find.textContaining('PHOTO_PKG_ERR'), findsNothing);
  });

  testWidgets('纯损坏行只显示异常总数并禁用补图', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-damaged-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '损坏包.zip');
    await _openPhotoWorkbench(
      tester,
      _gateway(
        tempDir: dir.path,
        preflight: (_) async => _photoPackagePreflight(
          targetBatchId: 7,
          targetRowCount: 1,
          targetFileName: '原账单.csv',
          targetImportedAtMs: _fixedNow,
          conflictRows: 0,
          conflictItems: const <PhotoImportConflictRowDto>[],
          invalidImgRows: 1,
        ),
      ),
    );

    expect(find.text(zh.photoSupplementConflict(0, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictListTitle), findsNothing);
    expect(find.text(zh.photoImportConflictTruncated), findsNothing);
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(
              const ValueKey<String>('ledger_package_duplicate_supplement'),
            ),
          )
          .onSelected,
      isNull,
    );
    expect(zh.photoSupplementConflict(0, 1), isNot(contains('异常行')));
    expect(find.textContaining('异常行号'), findsNothing);
    expect(
      en.photoSupplementConflict(0, 1),
      contains(
        '1 rows have damaged photo records (photo records could not be read)',
      ),
    );
  });

  test('整行图片记录损坏固定为整句位置未知，不出现第 位置未知…张', () {
    final item = _exportSkip(
      dataRow: 7,
      key: 'book_1/receipt.png',
      reason: 'invalid_img_json',
    );
    final zhLine = photoExportSkipLineText(item, zh);
    final enLine = photoExportSkipLineText(item, en);
    expect(zhLine, '导出的第 7 条流水 · 位置未知（图片记录损坏） · receipt.png · 图片记录损坏');
    expect(
      enLine,
      'Exported entry 7 · Position unknown (photo record damaged) · receipt.png · Photo info damaged',
    );
    expect(zhLine, isNot(contains('第 位置未知')));
    expect(zhLine, isNot(contains('张')));
    expect(enLine, isNot(contains('Photo Position unknown')));

    final indexed = _exportSkip(
      dataRow: 2,
      sourceIndex: 0,
      key: 'book_1/anim.gif',
      reason: 'unsupported_format',
    );
    expect(
      photoExportSkipLineText(indexed, zh),
      '导出的第 2 条流水 · 第 1 张 · anim.gif · 格式不支持',
    );
  });

  testWidgets('导出结果页完整渲染损坏位置整句，不拼接错误句式', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-export-zh-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath = '${dir.path}${Platform.pathSeparator}result.zip';
    String? capturedOutPath;
    final invalid = _exportSkip(
      dataRow: 7,
      key: 'book_1/receipt.png',
      reason: 'invalid_img_json',
    );
    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        exportProbe:
            ({
              required bookId,
              required utcOffsetMs,
              required exportedAtMs,
            }) async => _ledgerExportProbe(
              exportedAtMs: exportedAtMs,
              ledgerRows: 7,
              referencedPhotos: 1,
              invalidRefs: 1,
            ),
        exportBegin:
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
              return const LedgerPackageExportSessionDto(sessionId: 1);
            },
        exportPoll: (_) async => _exportProgress(
          PhotoExportStateDto.done,
          result: _exportReport(
            path: capturedOutPath ?? outPath,
            ledgerRows: 7,
            skippedInvalid: 1,
            invalidRefs: <PhotoExportSkippedPhotoDto>[invalid],
          ),
        ),
      ),
    );
    await tester.tap(find.text(zh.ioTabExport));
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
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();

    const invalidLine = '导出的第 7 条流水 · 位置未知（图片记录损坏） · receipt.png · 图片记录损坏';
    expect(find.text(invalidLine), findsOneWidget);
    expect(
      find.text(zh.ledgerPackageExportSkippedSummary(0, 0, 1)),
      findsOneWidget,
    );
    expect(find.textContaining('第 位置未知'), findsNothing);
    expect(find.textContaining('位置未知（图片记录损坏） 张'), findsNothing);
    expect(find.textContaining('book_1/receipt.png'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(File(capturedOutPath ?? outPath).existsSync(), isTrue);
  });
}
