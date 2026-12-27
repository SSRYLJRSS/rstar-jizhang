// 图文包 79-D 互导/冲突/导出明细 UI 回归（合成数据，不含真实账单）。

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

PhotoImportProbeDto _importProbe({
  int totalPhotos = 2,
  int totalUncompressedBytes = 1024,
  int targetBatchId = 0,
  int targetRowCount = 0,
  String targetFileName = '',
  int targetImportedAtMs = 0,
  int conflictRows = 0,
  List<PhotoImportConflictRowDto> conflictItems = const [],
  int invalidImgRows = 0,
}) => PhotoImportProbeDto(
  totalPhotos: totalPhotos,
  totalUncompressedBytes: totalUncompressedBytes,
  supplementTargetBatchId: targetBatchId,
  supplementTargetRowCount: targetRowCount,
  supplementTargetFileName: targetFileName,
  supplementTargetImportedAtMs: targetImportedAtMs,
  conflictRows: conflictRows,
  conflictItems: conflictItems,
  invalidImgRows: invalidImgRows,
);

PhotoImportSessionDto _importSession() => const PhotoImportSessionDto(
  sessionId: 1,
  supplementTargetBatchId: 0,
  supplementTargetRowCount: 0,
  supplementTargetFileName: '',
  supplementTargetImportedAtMs: 0,
);

PhotoImportReportDto _importReport() => const PhotoImportReportDto(
  total: 1,
  imported: 1,
  skipped: 0,
  batchId: 1,
  issues: <CsvRowIssueDto>[],
  photosLinked: 1,
  photosWritten: 1,
  photosReused: 0,
  mode: PhotoImportModeDto.new_,
  affectedRows: 1,
  supplementedBatchId: 0,
  supplementId: 0,
);

PhotoImportProgressDto _importProgress(
  PhotoImportStateDto state, {
  PhotoImportReportDto? result,
}) => PhotoImportProgressDto(
  state: state,
  processedPhotos: 1,
  totalPhotos: 1,
  processedRows: 1,
  totalRows: 1,
  result: result,
  errorCode: null,
);

PhotoExportProbeDto _exportProbe({
  int exportedAtMs = _fixedNow,
  int ledgerRows = 1,
  int referencedPhotos = 1,
  int includedPhotos = 0,
  int missingPhotos = 0,
  int unsupportedPhotos = 0,
  int invalidRefs = 0,
}) => PhotoExportProbeDto(
  exportedAtMs: exportedAtMs,
  ledgerRows: ledgerRows,
  referencedPhotos: referencedPhotos,
  includedPhotos: includedPhotos,
  missingPhotos: missingPhotos,
  unsupportedPhotos: unsupportedPhotos,
  invalidRefs: invalidRefs,
  includedPhotoBytes: 0,
  ledgerCsvBytes: 200,
  requiredExportBytes: 8 * 1024 * 1024 + 200,
  manifestBytes: 500,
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

PhotoExportReportDto _exportReport({
  required String path,
  int ledgerRows = 1,
  int photosIncluded = 0,
  int skippedInvalid = 0,
  List<PhotoExportSkippedPhotoDto> invalidRefs = const [],
}) => PhotoExportReportDto(
  path: path,
  ledgerRows: ledgerRows,
  photosIncluded: photosIncluded,
  photosSkippedMissing: 0,
  photosSkippedUnsupported: 0,
  photosSkippedInvalid: skippedInvalid,
  photoBytes: 0,
  missingPhotos: const <PhotoExportSkippedPhotoDto>[],
  unsupportedPhotos: const <PhotoExportSkippedPhotoDto>[],
  invalidRefs: invalidRefs,
);

PhotoExportProgressDto _exportProgress(
  PhotoExportStateDto state, {
  PhotoExportReportDto? result,
}) => PhotoExportProgressDto(
  state: state,
  processedPhotos: 0,
  totalPhotos: 1,
  processedRows: 1,
  totalRows: 1,
  result: result,
  errorCode: null,
);

Future<PhotoImportSessionDto> _defaultImportBegin({
  required String path,
  required String sourceFileName,
  required String photoRoot,
  required int nowMs,
  required int utcOffsetMs,
  required bool allowDuplicate,
  required PhotoImportModeDto mode,
  required int availableBytes,
}) async => _importSession();

PhotoPackageGateway _gateway({
  required String tempDir,
  Future<PhotoImportProbeDto> Function(String path)? importProbe,
  Future<PhotoImportSessionDto> Function({
    required String path,
    required String sourceFileName,
    required String photoRoot,
    required int nowMs,
    required int utcOffsetMs,
    required bool allowDuplicate,
    required PhotoImportModeDto mode,
    required int availableBytes,
  })?
  importBegin,
  Future<PhotoImportProgressDto> Function(int sessionId)? importPoll,
  Future<PhotoExportProbeDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  })?
  exportProbe,
  Future<PhotoExportProgressDto> Function(int sessionId)? exportPoll,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: (_, _) async => const <ImportBatchDto>[],
  refreshPhotoCacheFn: () async {},
  storageFreeBytesFn: (_) async => 200 * 1024 * 1024,
  saveFileAsFn: (_, _) async => true,
  tempDirFn: () async => tempDir,
  photoRootFn: () async => '$tempDir/rstar-photos',
  importProbeFn: importProbe ?? (_) async => _importProbe(),
  importBeginFn: importBegin ?? _defaultImportBegin,
  importPollFn:
      importPoll ??
      (_) async =>
          _importProgress(PhotoImportStateDto.done, result: _importReport()),
  importCancelFn: (_) async => true,
  exportProbeFn:
      exportProbe ??
      ({required bookId, required utcOffsetMs, required exportedAtMs}) async =>
          _exportProbe(exportedAtMs: exportedAtMs),
  exportBeginFn: ({
    required bookId,
    required utcOffsetMs,
    required exportedAtMs,
    required photoRoot,
    required outPath,
    required availableBytes,
  }) async => const PhotoExportSessionDto(sessionId: 1),
  exportPollFn:
      exportPoll ??
      (_) async => _exportProgress(
        PhotoExportStateDto.done,
        result: _exportReport(path: '$tempDir/result.zip'),
      ),
  exportCancelFn: (_) async => true,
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

Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    250,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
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

    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        importProbe: (_) async => _importProbe(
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
    await _scrollTo(tester, find.text(zh.photoImportTitle));
    await tester.tap(find.text(zh.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(zh.photoSupplementConflict(200, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictTruncated), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, zh.photoImportSupplementAction),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text(zh.photoImportConflictListTitle));
    await tester.pumpAndSettle();
    expect(find.text(zh.photoImportConflictRowLine(200, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictRowLine(201, 1)), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pumpAndSettle();

    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        importProbe: (_) async => _importProbe(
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
    await _scrollTo(tester, find.text(zh.photoImportTitle));
    await tester.tap(find.text(zh.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(zh.photoSupplementConflict(201, 2)), findsOneWidget);
    expect(find.text(zh.photoImportConflictTruncated), findsOneWidget);
    await tester.tap(find.text(zh.photoImportConflictListTitle));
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

    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        importProbe: (_) async => _importProbe(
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
    await _scrollTo(tester, find.text(zh.photoImportTitle));
    await tester.tap(find.text(zh.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(zh.photoSupplementConflict(1, 1)), findsOneWidget);
    expect(find.textContaining('1 行图片记录异常（无法读取图片记录）'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, zh.photoImportSupplementAction),
          )
          .onPressed,
      isNull,
    );
    expect(find.textContaining('/绝对路径'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(find.textContaining('异常行'), findsNothing);
    await tester.tap(find.text(zh.photoImportConflictListTitle));
    await tester.pumpAndSettle();
    expect(find.text(zh.photoImportConflictRowLine(4, 1)), findsOneWidget);
    expect(find.textContaining('异常行号'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pumpAndSettle();

    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        importProbe: (_) async => _importProbe(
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
    await _scrollTo(tester, find.text(zh.photoImportTitle));
    await tester.tap(find.text(zh.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(zh.photoSupplementConflict(0, 0)), findsNothing);
    expect(find.textContaining('0 行已有图片'), findsNothing);
    expect(find.text(zh.photoImportConflictListTitle), findsNothing);
    expect(find.text(zh.photoImportConflictTruncated), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, zh.photoImportSupplementAction),
          )
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pumpAndSettle();
  });

  testWidgets('begin 竞争命中补图冲突时只显示通用兜底，不伪造 N/M', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-race-d-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '竞争包.zip');
    var beginCalls = 0;
    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        importProbe: (_) async => _importProbe(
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
              required allowDuplicate,
              required mode,
              required availableBytes,
            }) async {
              beginCalls++;
              throw const BridgeError(
                message: 'PHOTO_PKG_ERR:supplement_target_has_photos: race',
              );
            },
      ),
    );
    await _scrollTo(tester, find.text(zh.photoImportTitle));
    await tester.tap(find.text(zh.photoImportTitle));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, zh.photoImportSupplementAction),
    );
    await tester.pumpAndSettle();

    expect(beginCalls, 1);
    expect(find.text(zh.photoSupplementConflictFallback), findsOneWidget);
    expect(find.text(zh.photoSupplementConflict(0, 0)), findsNothing);
    expect(find.textContaining('其中 0 行已有图片'), findsNothing);
    expect(find.text(zh.photoImportNewDuplicateAction), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pumpAndSettle();
  });

  testWidgets('纯损坏行只显示异常总数并禁用补图', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-damaged-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '损坏包.zip');
    await _pumpPage(
      tester,
      _gateway(
        tempDir: dir.path,
        importProbe: (_) async => _importProbe(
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
    await _scrollTo(tester, find.text(zh.photoImportTitle));
    await tester.tap(find.text(zh.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(zh.photoSupplementConflict(0, 1)), findsOneWidget);
    expect(find.text(zh.photoImportConflictListTitle), findsNothing);
    expect(find.text(zh.photoImportConflictTruncated), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, zh.photoImportSupplementAction),
          )
          .onPressed,
      isNull,
    );
    expect(find.textContaining('异常行'), findsNothing);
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
    final out = File(outPath)..writeAsStringSync('zip');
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
            }) async => _exportProbe(
              exportedAtMs: exportedAtMs,
              ledgerRows: 7,
              referencedPhotos: 1,
              invalidRefs: 1,
            ),
        exportPoll: (_) async => _exportProgress(
          PhotoExportStateDto.done,
          result: _exportReport(
            path: outPath,
            ledgerRows: 7,
            skippedInvalid: 1,
            invalidRefs: <PhotoExportSkippedPhotoDto>[invalid],
          ),
        ),
      ),
    );
    await tester.tap(find.text(zh.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(zh.photoExportPackageTitle));
    await tester.tap(find.text(zh.photoExportPackageTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, zh.photoExportAction));
    await tester.pumpAndSettle();

    const invalidLine = '导出的第 7 条流水 · 位置未知（图片记录损坏） · receipt.png · 图片记录损坏';
    expect(find.text(invalidLine), findsOneWidget);
    expect(find.text(zh.photoExportAllSkipped(1)), findsOneWidget);
    expect(find.textContaining('第 位置未知'), findsNothing);
    expect(find.textContaining('位置未知（图片记录损坏） 张'), findsNothing);
    expect(find.textContaining('book_1/receipt.png'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(out.existsSync(), isTrue);
  });
}
