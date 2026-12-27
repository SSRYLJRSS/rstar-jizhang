// 导入导出页 widget 测试：单一「导入标准账单（CSV / XLSX）」入口、导出 18 列单表文案与 cacheCopy 删除契约。

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/skill_links.dart';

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
  int totalPhotos = 0,
  int totalUncompressedBytes = 0,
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

PhotoImportSessionDto _importSession({
  int sessionId = 1,
  int batchId = 0,
  int rowCount = 0,
  String fileName = '',
  int importedAtMs = 0,
}) => PhotoImportSessionDto(
  sessionId: sessionId,
  supplementTargetBatchId: batchId,
  supplementTargetRowCount: rowCount,
  supplementTargetFileName: fileName,
  supplementTargetImportedAtMs: importedAtMs,
);

PhotoImportReportDto _importReport({
  int total = 0,
  int imported = 0,
  int skipped = 0,
  int batchId = 1,
  List<CsvRowIssueDto> issues = const [],
  int photosLinked = 0,
  int photosWritten = 0,
  int photosReused = 0,
  PhotoImportModeDto mode = PhotoImportModeDto.new_,
  int affectedRows = 0,
  int supplementedBatchId = 0,
  int supplementId = 0,
}) => PhotoImportReportDto(
  total: total,
  imported: imported,
  skipped: skipped,
  batchId: batchId,
  issues: issues,
  photosLinked: photosLinked,
  photosWritten: photosWritten,
  photosReused: photosReused,
  mode: mode,
  affectedRows: affectedRows,
  supplementedBatchId: supplementedBatchId,
  supplementId: supplementId,
);

PhotoImportProgressDto _importProgress(
  PhotoImportStateDto state, {
  int processedPhotos = 0,
  int totalPhotos = 2,
  int processedRows = 0,
  int totalRows = 3,
  PhotoImportReportDto? result,
  String? errorCode,
}) => PhotoImportProgressDto(
  state: state,
  processedPhotos: processedPhotos,
  totalPhotos: totalPhotos,
  processedRows: processedRows,
  totalRows: totalRows,
  result: result,
  errorCode: errorCode,
);

PhotoExportProbeDto _exportProbe({
  int exportedAtMs = _fixedNow,
  int ledgerRows = 3,
  int referencedPhotos = 1,
  int includedPhotos = 1,
  int missingPhotos = 0,
  int unsupportedPhotos = 0,
  int invalidRefs = 0,
  int includedPhotoBytes = 100,
  int ledgerCsvBytes = 200,
  int requiredExportBytes = 40 * 1024 * 1024 + 300,
  int manifestBytes = 500,
}) => PhotoExportProbeDto(
  exportedAtMs: exportedAtMs,
  ledgerRows: ledgerRows,
  referencedPhotos: referencedPhotos,
  includedPhotos: includedPhotos,
  missingPhotos: missingPhotos,
  unsupportedPhotos: unsupportedPhotos,
  invalidRefs: invalidRefs,
  includedPhotoBytes: includedPhotoBytes,
  ledgerCsvBytes: ledgerCsvBytes,
  requiredExportBytes: requiredExportBytes,
  manifestBytes: manifestBytes,
);

PhotoExportSkippedPhotoDto _skip({
  int dataRow = 1,
  int? sourceOrder,
  int? sourceIndex,
  int detailId = 11,
  int sourceBatchId = 0,
  String key = '',
  String reason = 'missing_file',
}) => PhotoExportSkippedPhotoDto(
  dataRow: dataRow,
  sourceOrder: sourceOrder,
  sourceIndex: sourceIndex,
  detailId: detailId,
  sourceBatchId: sourceBatchId,
  key: key,
  reason: reason,
);

PhotoExportReportDto _exportReport({
  String path = '',
  int ledgerRows = 3,
  int photosIncluded = 1,
  int skippedMissing = 0,
  int skippedUnsupported = 0,
  int skippedInvalid = 0,
  int photoBytes = 100,
  List<PhotoExportSkippedPhotoDto> missingPhotos = const [],
  List<PhotoExportSkippedPhotoDto> unsupportedPhotos = const [],
  List<PhotoExportSkippedPhotoDto> invalidRefs = const [],
}) => PhotoExportReportDto(
  path: path,
  ledgerRows: ledgerRows,
  photosIncluded: photosIncluded,
  photosSkippedMissing: skippedMissing,
  photosSkippedUnsupported: skippedUnsupported,
  photosSkippedInvalid: skippedInvalid,
  photoBytes: photoBytes,
  missingPhotos: missingPhotos,
  unsupportedPhotos: unsupportedPhotos,
  invalidRefs: invalidRefs,
);

PhotoExportProgressDto _exportProgress(
  PhotoExportStateDto state, {
  int processedPhotos = 0,
  int totalPhotos = 1,
  int processedRows = 0,
  int totalRows = 3,
  PhotoExportReportDto? result,
  String? errorCode,
}) => PhotoExportProgressDto(
  state: state,
  processedPhotos: processedPhotos,
  totalPhotos: totalPhotos,
  processedRows: processedRows,
  totalRows: totalRows,
  result: result,
  errorCode: errorCode,
);

PhotoSupplementDto _supplement({
  int supplementId = 11,
  int batchId = 7,
  int createdAtMs = _fixedNow,
  int affectedRows = 3,
  String sourceFileName = '补图包.zip',
  int? undoneAtMs,
}) => PhotoSupplementDto(
  supplementId: supplementId,
  batchId: batchId,
  createdAtMs: createdAtMs,
  affectedRows: affectedRows,
  sourceFileName: sourceFileName,
  undoneAtMs: undoneAtMs,
);

ImportBatchDto _batch({
  int id = 7,
  String source = 'csv',
  String fileName = '原账单.csv',
  int createdMs = _fixedNow,
  int total = 3,
  int imported = 3,
  int skipped = 0,
  int status = 1,
}) => ImportBatchDto(
  id: id,
  source: source,
  fileName: fileName,
  createdMs: createdMs,
  total: total,
  imported: imported,
  skipped: skipped,
  status: status,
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

Future<PhotoExportSessionDto> _defaultExportBegin({
  required int bookId,
  required int utcOffsetMs,
  required int exportedAtMs,
  required String photoRoot,
  required String outPath,
  required int availableBytes,
}) async => const PhotoExportSessionDto(sessionId: 1);

PhotoPackageGateway _gateway({
  required String tempDir,
  String? photoRoot,
  int freeBytes = 200 * 1024 * 1024,
  Future<int?> Function(String path)? storageFreeBytes,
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
  Future<bool> Function(int sessionId)? importCancel,
  Future<PhotoExportProbeDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  })?
  exportProbe,
  Future<PhotoExportSessionDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
    required String photoRoot,
    required String outPath,
    required int availableBytes,
  })?
  exportBegin,
  Future<PhotoExportProgressDto> Function(int sessionId)? exportPoll,
  Future<bool> Function(int sessionId)? exportCancel,
  Future<bool?> Function(String path, String name)? saveFileAs,
  Future<List<ImportBatchDto>> Function(int bookId, int limit)? listBatches,
  Future<List<PhotoSupplementDto>> Function(int batchId)? listSupplements,
  Future<PhotoImportUndoReportDto> Function(int supplementId, int nowMs)?
  undoSupplement,
  Future<int> Function()? cleanupOrphans,
  int Function()? nowMs,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: listBatches ?? (_, _) async => const <ImportBatchDto>[],
  refreshPhotoCacheFn: () async {},
  storageFreeBytesFn: storageFreeBytes ?? (path) async => freeBytes,
  saveFileAsFn: saveFileAs ?? (path, name) async => true,
  tempDirFn: () async => tempDir,
  photoRootFn: () async => photoRoot ?? tempDir,
  importProbeFn: importProbe ?? (path) async => _importProbe(),
  importBeginFn: importBegin ?? _defaultImportBegin,
  importPollFn:
      importPoll ??
      (id) async => _importProgress(
        PhotoImportStateDto.done,
        result: _importReport(total: 3, imported: 3, affectedRows: 3),
      ),
  importCancelFn: importCancel ?? (id) async => true,
  exportProbeFn:
      exportProbe ??
      ({required bookId, required utcOffsetMs, required exportedAtMs}) async =>
          _exportProbe(),
  exportBeginFn: exportBegin ?? _defaultExportBegin,
  exportPollFn:
      exportPoll ??
      (id) async => _exportProgress(
        PhotoExportStateDto.done,
        result: _exportReport(
          path:
              '$tempDir${Platform.pathSeparator}rstar-photo-package-1-$_fixedNow.zip',
        ),
      ),
  exportCancelFn: exportCancel ?? (id) async => true,
  listSupplementsFn:
      listSupplements ?? (batchId) async => const <PhotoSupplementDto>[],
  undoSupplementFn:
      undoSupplement ??
      (supplementId, nowMs) async => PhotoImportUndoReportDto(
        supplementId: supplementId,
        affectedRows: 3,
        removedKeys: 4,
        removedFiles: 2,
      ),
  cleanupOrphansFn: cleanupOrphans ?? () async => 0,
  nowMsFn: nowMs ?? () => _fixedNow,
  utcOffsetMsFn: () => 8 * 3600 * 1000,
);

void _mockPickFile({
  required String path,
  String name = '',
  bool cached = false,
}) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_platformChannel, (call) async {
    if (call.method == 'pickFile') {
      return <String, Object?>{'path': path, 'name': name, 'cached': cached};
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_platformChannel, null));
}

Future<void> _pumpPage(WidgetTester tester, PhotoPackageGateway gateway) async {
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      theme: buildLightTheme(),
      home: ImportExportPage(gateway: gateway),
    ),
  );
  await tester.pump();
}

Future<void> _flushIo(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 120)),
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

Future<void> _ensureVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
}

Future<void> _scrollToTop(WidgetTester tester) async {
  final scrollable = tester.state<ScrollableState>(
    find.byType(Scrollable).first,
  );
  scrollable.position.jumpTo(0);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('导入页精简为短说明，18 列清单与往返限制可展开查看', (tester) async {
    const s = RstarStringsEn();
    const zh = RstarStringsZh();
    await tester.pumpWidget(
      MaterialApp(theme: buildLightTheme(), home: const ImportExportPage()),
    );
    await tester.pump();

    expect(find.text(s.importStandardTitle), findsOneWidget);
    expect(find.text(s.importStandardColumnsTitle), findsOneWidget);
    expect(find.text(s.importStandardColumnsBody), findsNothing);
    expect(find.text(s.importStandardNotRoundTrippedBody), findsNothing);
    expect(find.textContaining('photo-package-v1'), findsNothing);
    expect(find.text('Import Alipay bill'), findsNothing);
    expect(find.text('Field mapping'), findsNothing);
    expect(find.text('Import from Xiaoxing'), findsNothing);
    expect(find.text('导入支付宝账单'), findsNothing);
    expect(find.text('自定义列映射导入'), findsNothing);
    expect(find.text('从小星导入'), findsNothing);
    expect(zh.importStandardTitle, '导入标准账单（CSV / XLSX）');
    expect(zh.importStandardColumnsTitle, '标准表列（18 列）');
    expect(zh.importStandardHint, '18 列 CSV / XLSX，可重新导入');
    expect(find.text(s.importCsvUnsupported), findsOneWidget);

    await tester.tap(find.text(s.importStandardColumnsTitle));
    await tester.pumpAndSettle();
    expect(find.text(s.importStandardColumnsBody), findsOneWidget);
    expect(find.text(s.importStandardNotRoundTrippedBody), findsOneWidget);
  });

  testWidgets('导入导出入口副标题均为单行，导出保留 18 列 XLSX 说明', (tester) async {
    const s = RstarStringsEn();
    await tester.pumpWidget(
      MaterialApp(theme: buildLightTheme(), home: const ImportExportPage()),
    );
    await tester.pump();

    for (final tile in tester.widgetList<GroupedListTile>(
      find.byType(GroupedListTile),
    )) {
      if (tile.subtitle != null) {
        expect(tile.subtitleMaxLines, 1, reason: tile.title);
      }
    }

    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();

    expect(find.text(s.exportOptionsTitle), findsOneWidget);
    expect(find.text(s.exportXlsxTitle), findsOneWidget);
    expect(find.text(s.exportXlsxHint), findsOneWidget);
    expect(find.textContaining('six sheets'), findsNothing);
    for (final tile in tester.widgetList<GroupedListTile>(
      find.byType(GroupedListTile),
    )) {
      if (tile.subtitle != null) {
        expect(tile.subtitleMaxLines, 1, reason: tile.title);
      }
    }
  });

  testWidgets('导入页预留两个 Skill 入口，URL 为空时各一个 GitHub 按钮不可点', (tester) async {
    const s = RstarStringsEn();
    const links = <SkillDownloadLink>[
      SkillDownloadLink(
        kind: SkillKind.ruleAuthor,
        version: '1.0.0',
        githubUrl: null,
      ),
      SkillDownloadLink(
        kind: SkillKind.ledgerConverter,
        version: '1.5.0',
        githubUrl: null,
      ),
    ];
    final dir = Directory.systemTemp.createTempSync('rstar-skill-placeholder-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var copyCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: ImportExportPage(
          gateway: _gateway(tempDir: dir.path),
          skillLinks: links,
          copySkillLink: (url) async {
            copyCalls++;
          },
        ),
      ),
    );
    await tester.pump();
    await _scrollTo(tester, find.text(s.skillDownloadTitle));

    expect(find.text(s.skillRuleAuthorTitle), findsOneWidget);
    expect(find.text(s.skillLedgerConverterTitle), findsOneWidget);
    expect(find.text('v1.0.0'), findsOneWidget);
    expect(find.text('v1.5.0'), findsOneWidget);
    expect(
      find.textContaining(s.skillSourcePreparing('GitHub')),
      findsNWidgets(2),
    );
    expect(find.textContaining('SkillHub'), findsNothing);
    for (final key in <String>[
      'skill_link_ruleAuthor_github',
      'skill_link_ledgerConverter_github',
    ]) {
      final button = tester.widget<OutlinedButton>(
        find.byKey(ValueKey<String>(key)),
      );
      expect(button.onPressed, isNull, reason: key);
    }
    for (final key in <String>[
      'skill_link_ruleAuthor_skillhub',
      'skill_link_ledgerConverter_skillhub',
    ]) {
      expect(find.byKey(ValueKey<String>(key)), findsNothing, reason: key);
    }
    expect(copyCalls, 0);
  });

  testWidgets('导入页默认 Skill 入口：每个 Skill 只显示一个 GitHub 按钮并复制独立仓库链接', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-skill-default-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final copied = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: ImportExportPage(
          gateway: _gateway(tempDir: dir.path),
          copySkillLink: (url) async {
            copied.add(url);
          },
        ),
      ),
    );
    await tester.pump();
    await _scrollTo(tester, find.text(s.skillDownloadTitle));

    expect(find.text('v1.1.0'), findsOneWidget);
    expect(find.text('v1.5.0'), findsOneWidget);
    expect(find.textContaining(s.skillSourcePreparing('GitHub')), findsNothing);
    expect(find.textContaining('SkillHub'), findsNothing);

    final ruleGithub = find.byKey(
      const ValueKey<String>('skill_link_ruleAuthor_github'),
    );
    final convGithub = find.byKey(
      const ValueKey<String>('skill_link_ledgerConverter_github'),
    );
    expect(tester.widget<OutlinedButton>(ruleGithub).onPressed, isNotNull);
    expect(tester.widget<OutlinedButton>(convGithub).onPressed, isNotNull);
    await _scrollTo(tester, ruleGithub);
    await tester.tap(ruleGithub);
    await tester.pump();
    await _scrollTo(tester, convGithub);
    await tester.tap(convGithub);
    await tester.pump();
    expect(copied, <String>[
      kRuleAuthorSkillGithubUrl,
      kLedgerConverterSkillGithubUrl,
    ]);
    expect(copied, <String>[
      'https://github.com/SSRYLJRSS/rstar-rule-author',
      'https://github.com/SSRYLJRSS/rstar-ledger-converter',
    ]);

    for (final key in <String>[
      'skill_link_ruleAuthor_skillhub',
      'skill_link_ledgerConverter_skillhub',
    ]) {
      expect(find.byKey(ValueKey<String>(key)), findsNothing, reason: key);
    }
  });

  testWidgets('pickFile cacheCopy=false 不删除用户原文件，cacheCopy=true 删除缓存副本', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-ie-cache-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(
      () => messenger.setMockMethodCallHandler(_platformChannel, null),
    );

    for (final isCacheCopy in <bool>[false, true]) {
      final f = File(
        '${dir.path}/${isCacheCopy ? 'cached.csv' : 'user-original.csv'}',
      );
      f.writeAsStringSync('header\r\n');
      messenger.setMockMethodCallHandler(_platformChannel, (call) async {
        if (call.method == 'pickFile') {
          return <String, Object?>{
            'path': f.path,
            'name': f.uri.pathSegments.last,
            'cached': isCacheCopy,
          };
        }
        return null;
      });

      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(isCacheCopy),
          theme: buildLightTheme(),
          home: const ImportExportPage(),
        ),
      );
      await tester.pump();
      await tester.tap(find.text(s.importStandardTitle));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        f.existsSync(),
        isCacheCopy ? isFalse : isTrue,
        reason: isCacheCopy ? '缓存副本用完应删除' : '真实路径原文件绝不能删除',
      );
    }
  });

  testWidgets('图文包导入确认页展示目标批次并传 PickedFile.name 作为 source_file_name', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-import-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked-1.zip')
      ..writeAsStringSync('synthetic zip placeholder');
    _mockPickFile(path: file.path, name: '显示名.zip');
    String? begunName;
    PhotoImportModeDto? begunMode;
    var beginCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      photoRoot: '${dir.path}/rstar-photos',
      importProbe: (path) async => _importProbe(
        totalPhotos: 2,
        totalUncompressedBytes: 1024,
        targetBatchId: 7,
        targetRowCount: 3,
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
            begunName = sourceFileName;
            begunMode = mode;
            return _importSession(
              sessionId: 1,
              batchId: 7,
              rowCount: 3,
              fileName: '原账单.csv',
              importedAtMs: _fixedNow,
            );
          },
      importPoll: (id) async => _importProgress(
        PhotoImportStateDto.done,
        result: _importReport(
          mode: PhotoImportModeDto.supplementExisting,
          affectedRows: 3,
          photosLinked: 2,
          photosWritten: 1,
          photosReused: 1,
          supplementedBatchId: 7,
          supplementId: 99,
        ),
      ),
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(s.photoImportConfirmTitle), findsOneWidget);
    expect(find.textContaining('显示名.zip'), findsWidgets);
    expect(find.textContaining('原账单.csv'), findsWidgets);
    expect(find.textContaining('Total rows: 3'), findsWidgets);
    expect(find.text(s.photoImportPhotosLine(2, '1.0 KB')), findsOneWidget);
    expect(find.text(s.photoImportPrivacy), findsOneWidget);
    expect(find.text(s.photoImportSupplementAction), findsOneWidget);

    await tester.tap(
      find.widgetWithText(FilledButton, s.photoImportSupplementAction),
    );
    await tester.pumpAndSettle();
    expect(beginCalls, 1);
    expect(begunName, '显示名.zip');
    expect(begunMode, PhotoImportModeDto.supplementExisting);
    expect(find.text(s.photoImportSupplementDoneTitle), findsOneWidget);
    expect(find.text(s.photoImportSupplementUndoButton), findsOneWidget);

    await _ensureVisible(tester, find.text(s.photoImportSupplementUndoButton));
    await tester.tap(find.text(s.photoImportSupplementUndoButton));
    await tester.pumpAndSettle();
    expect(find.text(s.photoUndoConfirm(3)), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(
          FilledButton,
          s.photoImportSupplementUndoButton,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(s.photoImportUndoDone(3, 4, 2)), findsWidgets);
  });

  testWidgets('补图冲突 200 行不标截断、201 行仅列前 200 行且禁用补图主操作', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-conflict-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '冲突包.zip');

    final items200 = List<PhotoImportConflictRowDto>.generate(
      200,
      (i) => PhotoImportConflictRowDto(dataRow: i + 1, existingPhotoCount: 1),
    );
    var beginCalls = 0;
    Future<PhotoImportSessionDto> failBegin({
      required String path,
      required String sourceFileName,
      required String photoRoot,
      required int nowMs,
      required int utcOffsetMs,
      required bool allowDuplicate,
      required PhotoImportModeDto mode,
      required int availableBytes,
    }) async {
      beginCalls++;
      return _importSession();
    }

    var gateway = _gateway(
      tempDir: dir.path,
      importProbe: (path) async => _importProbe(
        totalPhotos: 2,
        targetBatchId: 7,
        targetRowCount: 200,
        targetFileName: '原账单.csv',
        targetImportedAtMs: _fixedNow,
        conflictRows: 200,
        conflictItems: items200,
        invalidImgRows: 1,
      ),
      importBegin: failBegin,
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(s.photoSupplementConflict(200, 1)), findsOneWidget);
    expect(find.text(s.photoImportConflictTruncated), findsNothing);
    final disabled200 = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, s.photoImportSupplementAction),
    );
    expect(disabled200.onPressed, isNull);
    expect(find.text(s.photoImportNewDuplicateAction), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, s.cancel));
    await tester.pumpAndSettle();
    expect(beginCalls, 0);

    final items201 = items200;
    gateway = _gateway(
      tempDir: dir.path,
      importProbe: (path) async => _importProbe(
        totalPhotos: 2,
        targetBatchId: 7,
        targetRowCount: 201,
        targetFileName: '原账单.csv',
        targetImportedAtMs: _fixedNow,
        conflictRows: 201,
        conflictItems: items201,
        invalidImgRows: 2,
      ),
      importBegin: failBegin,
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(s.photoSupplementConflict(201, 2)), findsOneWidget);
    expect(find.text(s.photoImportConflictTruncated), findsOneWidget);
    expect(
      find.widgetWithText(FilledButton, s.photoImportSupplementAction),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, s.photoImportSupplementAction),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.widgetWithText(TextButton, s.cancel));
    await tester.pumpAndSettle();
  });

  testWidgets('纯图片记录损坏冲突展示 N=0/M 总数、不列有效冲突行且禁用补图', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync(
      'rstar-photo-invalid-only-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '损坏记录包.zip');
    var beginCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      importProbe: (path) async => _importProbe(
        totalPhotos: 2,
        targetBatchId: 7,
        targetRowCount: 3,
        targetFileName: '原账单.csv',
        targetImportedAtMs: _fixedNow,
        conflictRows: 0,
        conflictItems: const <PhotoImportConflictRowDto>[],
        invalidImgRows: 2,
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
            return _importSession();
          },
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.text(s.photoSupplementConflict(0, 2)), findsOneWidget);
    expect(find.text(s.photoSupplementConflictFallback), findsNothing);
    expect(find.text(s.photoImportConflictTruncated), findsNothing);
    expect(find.text(s.photoImportConflictListTitle), findsNothing);
    expect(find.text(s.photoImportConflictRowLine(1, 1)), findsNothing);
    expect(
      find.widgetWithText(FilledButton, s.photoImportNewDuplicateAction),
      findsOneWidget,
    );
    expect(find.widgetWithText(TextButton, s.cancel), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, s.photoImportSupplementAction),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.widgetWithText(TextButton, s.cancel));
    await tester.pumpAndSettle();
    expect(beginCalls, 0);
  });

  testWidgets('probe 加载可取消，迟到结果不会弹确认页或调用 begin', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-probe-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked-cache.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '探测包.zip', cached: true);
    final probeCompleter = Completer<PhotoImportProbeDto>();
    var beginCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      importProbe: (path) => probeCompleter.future,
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
            return _importSession();
          },
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text(s.photoImportProbing), findsOneWidget);
    await _ensureVisible(tester, find.text(s.photoImportProbing));
    await tester.tap(find.widgetWithText(TextButton, s.cancel));
    await tester.pump();
    expect(find.text(s.photoImportProbing), findsNothing);

    probeCompleter.complete(_importProbe(totalPhotos: 2));
    await tester.pumpAndSettle();
    expect(find.text(s.photoImportConfirmTitle), findsNothing);
    expect(beginCalls, 0);
    expect(file.existsSync(), isFalse);
  });

  testWidgets('begin 竞争命中补图冲突时用通用兜底并允许作为新账单导入', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-race-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '竞争包.zip');
    var beginCalls = 0;
    PhotoImportModeDto? secondMode;
    bool? secondAllow;
    final gateway = _gateway(
      tempDir: dir.path,
      importProbe: (path) async => _importProbe(
        totalPhotos: 1,
        targetBatchId: 7,
        targetRowCount: 3,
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
            if (beginCalls == 1) {
              throw const BridgeError(
                message: 'PHOTO_PKG_ERR:supplement_target_has_photos: race',
              );
            }
            secondMode = mode;
            secondAllow = allowDuplicate;
            return _importSession();
          },
      importPoll: (id) async => _importProgress(
        PhotoImportStateDto.done,
        result: _importReport(total: 3, imported: 3, photosLinked: 1),
      ),
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, s.photoImportSupplementAction),
    );
    await tester.pumpAndSettle();

    expect(find.text(s.photoSupplementConflictFallback), findsOneWidget);
    expect(find.text(s.photoSupplementConflict(0, 0)), findsNothing);
    expect(find.text(s.photoImportNewDuplicateAction), findsOneWidget);
    expect(find.widgetWithText(TextButton, s.cancel), findsOneWidget);

    await tester.tap(
      find.widgetWithText(FilledButton, s.photoImportNewDuplicateAction),
    );
    await tester.pumpAndSettle();
    expect(beginCalls, 2);
    expect(secondMode, PhotoImportModeDto.new_);
    expect(secondAllow, isTrue);
    expect(find.text(s.photoImportFullSuccess(3)), findsOneWidget);
  });

  testWidgets('New+allowDuplicate=false 重复时展示既有批次并主操作进入补图', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-dup-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '重复包.zip');
    var beginCalls = 0;
    final modes = <PhotoImportModeDto>[];
    final allows = <bool>[];
    final gateway = _gateway(
      tempDir: dir.path,
      listBatches: (bookId, limit) async => <ImportBatchDto>[_batch()],
      importProbe: (path) async => _importProbe(totalPhotos: 1),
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
            modes.add(mode);
            allows.add(allowDuplicate);
            if (beginCalls == 1) {
              throw const BridgeError(message: 'CSV_ERR:duplicate: 7');
            }
            return _importSession(
              batchId: 7,
              rowCount: 3,
              fileName: '原账单.csv',
              importedAtMs: _fixedNow,
            );
          },
      importPoll: (id) async => _importProgress(
        PhotoImportStateDto.done,
        result: _importReport(
          mode: PhotoImportModeDto.supplementExisting,
          affectedRows: 3,
          photosLinked: 1,
          supplementedBatchId: 7,
          supplementId: 55,
        ),
      ),
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoImportNewAction));
    await tester.pumpAndSettle();

    expect(find.text(s.photoImportDuplicateExistingTitle), findsOneWidget);
    expect(find.textContaining('Existing batch: 原账单.csv'), findsOneWidget);
    expect(find.textContaining('3 rows'), findsOneWidget);
    expect(find.widgetWithText(TextButton, s.cancel), findsOneWidget);
    expect(find.text(s.photoImportDuplicateChooseNew), findsOneWidget);
    await tester.tap(
      find.widgetWithText(FilledButton, s.photoImportDuplicateChooseSupplement),
    );
    await tester.pumpAndSettle();

    expect(beginCalls, 2);
    expect(modes, <PhotoImportModeDto>[
      PhotoImportModeDto.new_,
      PhotoImportModeDto.supplementExisting,
    ]);
    expect(allows, <bool>[false, false]);
    expect(find.text(s.photoImportSupplementDoneTitle), findsOneWidget);
  });

  testWidgets('cancel()==false 后立即 poll 按五种即时状态显示，不误报取消成功', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-cancel-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '取消包.zip');

    final cases = <PhotoImportStateDto>[
      PhotoImportStateDto.canceling,
      PhotoImportStateDto.finalizing,
      PhotoImportStateDto.done,
      PhotoImportStateDto.failed,
      PhotoImportStateDto.canceled,
    ];
    for (final immediate in cases) {
      final report = _importReport(total: 3, imported: 3);
      final terminal = switch (immediate) {
        PhotoImportStateDto.canceling => _importProgress(
          PhotoImportStateDto.canceled,
          errorCode: 'PHOTO_PKG_ERR:canceled',
        ),
        PhotoImportStateDto.finalizing || PhotoImportStateDto.done =>
          _importProgress(PhotoImportStateDto.done, result: report),
        PhotoImportStateDto.failed => _importProgress(
          PhotoImportStateDto.failed,
          errorCode: 'PHOTO_PKG_ERR:internal_error',
        ),
        PhotoImportStateDto.canceled => _importProgress(
          PhotoImportStateDto.canceled,
          errorCode: 'PHOTO_PKG_ERR:canceled',
        ),
        PhotoImportStateDto.running => _importProgress(
          PhotoImportStateDto.running,
        ),
      };
      final immediateProgress = switch (immediate) {
        PhotoImportStateDto.done => _importProgress(immediate, result: report),
        PhotoImportStateDto.failed => _importProgress(
          immediate,
          errorCode: 'PHOTO_PKG_ERR:internal_error',
        ),
        _ => _importProgress(immediate),
      };
      final seq = <PhotoImportProgressDto>[
        _importProgress(PhotoImportStateDto.running),
        immediateProgress,
        terminal,
      ];
      var pollIndex = 0;
      final gateway = _gateway(
        tempDir: dir.path,
        importProbe: (path) async => _importProbe(totalPhotos: 2),
        importBegin: ({
          required path,
          required sourceFileName,
          required photoRoot,
          required nowMs,
          required utcOffsetMs,
          required allowDuplicate,
          required mode,
          required availableBytes,
        }) async => _importSession(),
        importPoll: (id) async =>
            seq[pollIndex < seq.length ? pollIndex++ : seq.length - 1],
        importCancel: (id) async => false,
      );
      await _pumpPage(tester, gateway);
      await _scrollTo(tester, find.text(s.photoImportTitle));
      await tester.tap(find.text(s.photoImportTitle));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(FilledButton, s.photoImportNewAction),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text(s.photoImportRunning), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(
              find.widgetWithText(TextButton, s.photoImportCancel),
            )
            .onPressed,
        isNotNull,
      );

      await _ensureVisible(
        tester,
        find.widgetWithText(TextButton, s.photoImportCancel),
      );
      await tester.tap(find.widgetWithText(TextButton, s.photoImportCancel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final expectedImmediate = switch (immediate) {
        PhotoImportStateDto.canceling => s.photoImportCanceling,
        PhotoImportStateDto.finalizing => s.photoImportFinalizing,
        PhotoImportStateDto.done => s.photoImportDoneState,
        PhotoImportStateDto.failed => s.photoImportFailedState,
        PhotoImportStateDto.canceled => s.photoImportCanceled,
        PhotoImportStateDto.running => s.photoImportRunning,
      };
      expect(find.text(expectedImmediate), findsOneWidget);
      if (immediate != PhotoImportStateDto.canceled) {
        expect(find.text(s.photoImportCanceled), findsNothing);
      }
      if (immediate == PhotoImportStateDto.canceling ||
          immediate == PhotoImportStateDto.finalizing) {
        expect(
          tester
              .widget<TextButton>(
                find.widgetWithText(TextButton, s.photoImportCancel),
              )
              .onPressed,
          isNull,
        );
      }
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
    }
  });

  testWidgets('页面退出调用导入 cancel 并在终态后清理缓存副本', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-dispose-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked-cache.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '退出包.zip', cached: true);
    var cancelCalls = 0;
    var pollCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      importProbe: (path) async => _importProbe(totalPhotos: 2),
      importBegin: ({
        required path,
        required sourceFileName,
        required photoRoot,
        required nowMs,
        required utcOffsetMs,
        required allowDuplicate,
        required mode,
        required availableBytes,
      }) async => _importSession(),
      importPoll: (id) async {
        pollCalls++;
        if (pollCalls == 1) {
          return _importProgress(PhotoImportStateDto.running);
        }
        return _importProgress(
          PhotoImportStateDto.canceled,
          errorCode: 'PHOTO_PKG_ERR:canceled',
        );
      },
      importCancel: (id) async {
        cancelCalls++;
        return true;
      },
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoImportNewAction));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text(s.photoImportRunning), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(cancelCalls, 1);
    await tester.pump(const Duration(milliseconds: 250));
    await _flushIo(tester);
    expect(file.existsSync(), isFalse);
  });

  testWidgets('批次补图审计展示含已撤销记录并可从长期入口撤销', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-audit-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var undone = false;
    final gateway = _gateway(
      tempDir: dir.path,
      listBatches: (bookId, limit) async => <ImportBatchDto>[_batch()],
      listSupplements: (batchId) async => <PhotoSupplementDto>[
        _supplement(
          supplementId: 11,
          undoneAtMs: undone ? _fixedNow + 1000 : null,
        ),
        _supplement(
          supplementId: 10,
          createdAtMs: _fixedNow - 1000,
          sourceFileName: '旧补图.zip',
          undoneAtMs: _fixedNow - 500,
        ),
      ],
      undoSupplement: (id, now) async {
        undone = true;
        return PhotoImportUndoReportDto(
          supplementId: id,
          affectedRows: 3,
          removedKeys: 4,
          removedFiles: 2,
        );
      },
    );
    await _pumpPage(tester, gateway);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('原账单.csv'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('原账单.csv'));
    await tester.pumpAndSettle();

    expect(find.text(s.photoImportAuditTitle), findsOneWidget);
    expect(find.text(s.photoImportAuditStatusActive), findsOneWidget);
    expect(find.textContaining('Undone at'), findsOneWidget);
    expect(find.textContaining('旧补图.zip'), findsOneWidget);

    await tester.tap(find.text(s.photoImportAuditUndoAction));
    await tester.pumpAndSettle();
    expect(find.text(s.photoUndoConfirm(3)), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(
          FilledButton,
          s.photoImportAuditUndoAction,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(s.photoImportUndoDone(3, 4, 2)), findsOneWidget);
    expect(find.text(s.photoImportAuditStatusActive), findsNothing);
  });

  testWidgets('导入空间不足拒绝 begin，等于需求边界可通过', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-space-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    _mockPickFile(path: file.path, name: '空间包.zip');
    final required = requiredPhotoImportBytes(4096);
    var beginCalls = 0;
    Future<PhotoImportSessionDto> begin({
      required String path,
      required String sourceFileName,
      required String photoRoot,
      required int nowMs,
      required int utcOffsetMs,
      required bool allowDuplicate,
      required PhotoImportModeDto mode,
      required int availableBytes,
    }) async {
      beginCalls++;
      return _importSession();
    }

    var gateway = _gateway(
      tempDir: dir.path,
      freeBytes: required - 1,
      importProbe: (path) async =>
          _importProbe(totalPhotos: 1, totalUncompressedBytes: 4096),
      importBegin: begin,
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.photoImportSpaceInsufficient), findsOneWidget);
    expect(find.text(s.photoImportConfirmTitle), findsNothing);
    expect(beginCalls, 0);

    gateway = _gateway(
      tempDir: dir.path,
      freeBytes: required,
      importProbe: (path) async =>
          _importProbe(totalPhotos: 1, totalUncompressedBytes: 4096),
      importBegin: begin,
    );
    await _pumpPage(tester, gateway);
    await _scrollTo(tester, find.text(s.photoImportTitle));
    await tester.tap(find.text(s.photoImportTitle));
    await tester.pumpAndSettle();
    expect(find.text(s.photoImportConfirmTitle), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, s.cancel));
    await tester.pumpAndSettle();
  });

  testWidgets('保留旧导出图片 ZIP 入口并新增图文包导出入口', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-io-entry-');
    addTearDown(() => dir.deleteSync(recursive: true));
    await _pumpPage(tester, _gateway(tempDir: dir.path));
    await _scrollTo(tester, find.text(s.photoImportTitle));
    expect(find.text(s.photoImportTitle), findsOneWidget);
    await _scrollToTop(tester);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    expect(find.text(s.exportPhotosZip), findsOneWidget);
    expect(find.text(s.exportPhotosZipHint), findsOneWidget);
    expect(
      s.exportPhotosZipHint,
      'Photos and manifest only; no entries or mapping',
    );
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    expect(find.text(s.photoExportPackageTitle), findsOneWidget);
  });

  testWidgets('导出 probe 0 行不调 begin 不写文件，超限显示固定上限文案', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-export-zero-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var beginCalls = 0;
    Future<PhotoExportSessionDto> begin({
      required int bookId,
      required int utcOffsetMs,
      required int exportedAtMs,
      required String photoRoot,
      required String outPath,
      required int availableBytes,
    }) async {
      beginCalls++;
      return const PhotoExportSessionDto(sessionId: 1);
    }

    var gateway = _gateway(
      tempDir: dir.path,
      exportProbe:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
          }) async => _exportProbe(
            exportedAtMs: exportedAtMs,
            ledgerRows: 0,
            referencedPhotos: 0,
            includedPhotos: 0,
          ),
      exportBegin: begin,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    expect(find.text(s.photoExportNoLedgerRows), findsOneWidget);
    expect(find.text(s.photoExportConfirmTitle), findsNothing);
    expect(beginCalls, 0);
    expect(dir.listSync(), isEmpty);

    gateway = _gateway(
      tempDir: dir.path,
      exportProbe:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
          }) async {
            throw const BridgeError(
              message: 'PHOTO_EXPORT_ERR:export_limit_exceeded: detail',
            );
          },
      exportBegin: begin,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.photoExportLimitExceeded), findsOneWidget);
    expect(find.textContaining('PHOTO_EXPORT_ERR'), findsNothing);
    expect(find.text(s.photoExportConfirmTitle), findsNothing);
    expect(beginCalls, 0);
  });

  testWidgets('导出 probe 回显时间不一致时 begin 前报 exported_at_mismatch', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync(
      'rstar-photo-export-mismatch-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    var beginCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => _exportProbe(exportedAtMs: exportedAtMs + 1),
      exportBegin:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
            required photoRoot,
            required outPath,
            required availableBytes,
          }) async {
            beginCalls++;
            return const PhotoExportSessionDto(sessionId: 1);
          },
    );
    expect(
      photoExportTimestampMismatch(
        capturedExportedAtMs: _fixedNow,
        probe: _exportProbe(exportedAtMs: _fixedNow + 1),
        beginExportedAtMs: _fixedNow,
      ),
      'PHOTO_EXPORT_ERR:exported_at_mismatch',
    );
    expect(
      photoExportTimestampMismatch(
        capturedExportedAtMs: _fixedNow,
        probe: _exportProbe(exportedAtMs: _fixedNow),
        beginExportedAtMs: _fixedNow,
      ),
      isNull,
    );
    expect(
      photoExportTimestampMismatch(
        capturedExportedAtMs: _fixedNow,
        probe: _exportProbe(exportedAtMs: _fixedNow),
        beginExportedAtMs: _fixedNow + 1,
      ),
      'PHOTO_EXPORT_ERR:exported_at_mismatch',
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.photoExportMismatch), findsOneWidget);
    expect(find.text(s.photoExportConfirmTitle), findsNothing);
    expect(beginCalls, 0);
  });

  testWidgets('导出空间严格小于拒绝、等于通过，确认页展示三类跳过与隐私并传同一 exported_at_ms', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync(
      'rstar-photo-export-confirm-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final probe = _exportProbe(
      ledgerRows: 4,
      referencedPhotos: 3,
      includedPhotos: 1,
      missingPhotos: 1,
      unsupportedPhotos: 1,
      invalidRefs: 1,
      requiredExportBytes: 1024,
    );
    var beginCalls = 0;
    int? begunExportedAt;
    int? begunAvailable;
    Future<PhotoExportSessionDto> begin({
      required int bookId,
      required int utcOffsetMs,
      required int exportedAtMs,
      required String photoRoot,
      required String outPath,
      required int availableBytes,
    }) async {
      beginCalls++;
      begunExportedAt = exportedAtMs;
      begunAvailable = availableBytes;
      return const PhotoExportSessionDto(sessionId: 1);
    }

    var gateway = _gateway(
      tempDir: dir.path,
      freeBytes: 1023,
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => probe,
      exportBegin: begin,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(s.photoExportError('insufficient_space')),
      findsOneWidget,
    );
    expect(find.text(s.photoExportConfirmTitle), findsNothing);
    expect(beginCalls, 0);

    gateway = _gateway(
      tempDir: dir.path,
      freeBytes: 1024,
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => probe,
      exportBegin: begin,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    expect(find.text(s.photoExportConfirmTitle), findsOneWidget);
    expect(find.text(s.photoExportScopeBody), findsOneWidget);
    expect(find.text(s.photoExportRows(4)), findsOneWidget);
    expect(find.text(s.photoExportPhotosSummary(3, 1)), findsOneWidget);
    expect(find.text(s.photoExportSkippedSummary(1, 1, 1)), findsOneWidget);
    expect(find.text(s.photoExportPrivacy), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
    await tester.pumpAndSettle();
    expect(beginCalls, 1);
    expect(begunExportedAt, _fixedNow);
    expect(begunAvailable, 1024);
  });

  testWidgets('导出结果先列三类原因，整行损坏显示位置未知，正常 K 优先 source_order', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync(
      'rstar-photo-export-report-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath =
        '${dir.path}${Platform.pathSeparator}rstar-photo-package-1-$_fixedNow.zip';
    final out = File(outPath)..writeAsStringSync('zip');
    final part = File('$outPath.part')..writeAsStringSync('part');
    var saveResult = false;
    final gateway = _gateway(
      tempDir: dir.path,
      saveFileAs: (path, name) async => saveResult,
      exportProbe:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
          }) async => _exportProbe(
            exportedAtMs: exportedAtMs,
            ledgerRows: 3,
            referencedPhotos: 2,
            includedPhotos: 1,
            missingPhotos: 1,
            unsupportedPhotos: 1,
            invalidRefs: 1,
          ),
      exportPoll: (id) async => _exportProgress(
        PhotoExportStateDto.done,
        result: _exportReport(
          path: outPath,
          ledgerRows: 3,
          photosIncluded: 1,
          skippedMissing: 1,
          skippedUnsupported: 1,
          skippedInvalid: 1,
          missingPhotos: <PhotoExportSkippedPhotoDto>[
            _skip(
              dataRow: 1,
              sourceOrder: 2,
              key: 'book_1/missing.jpg',
              reason: 'missing_file',
            ),
          ],
          unsupportedPhotos: <PhotoExportSkippedPhotoDto>[
            _skip(
              dataRow: 2,
              sourceIndex: 0,
              key: 'book_1/anim.gif',
              reason: 'unsupported_format',
            ),
          ],
          invalidRefs: <PhotoExportSkippedPhotoDto>[
            _skip(dataRow: 3, key: '', reason: 'invalid_img_json'),
          ],
        ),
      ),
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
    await tester.pumpAndSettle();

    const missingLine =
        'Exported entry 1 · Photo 2 · missing.jpg · File missing';
    const unsupportedLine =
        'Exported entry 2 · Photo 1 · anim.gif · Unsupported format';
    const invalidLine =
        'Exported entry 3 · Position unknown (photo record damaged) · Photo · Photo info damaged';
    expect(find.text(missingLine), findsOneWidget);
    expect(find.text(unsupportedLine), findsOneWidget);
    expect(find.text(invalidLine), findsOneWidget);
    expect(find.textContaining('Photo Position unknown'), findsNothing);
    expect(find.textContaining('entry 3 · Photo Position'), findsNothing);
    expect(find.textContaining('book_1/missing.jpg'), findsNothing);
    expect(find.textContaining('missing_file'), findsNothing);
    expect(find.textContaining('invalid_img_json'), findsNothing);
    expect(find.textContaining('data_row'), findsNothing);
    expect(find.textContaining('detail_id'), findsNothing);
    expect(find.textContaining('source_batch_id'), findsNothing);
    expect(find.textContaining('PHOTO_EXPORT_ERR'), findsNothing);
    expect(find.text(s.photoExportDone(1)), findsOneWidget);
    expect(find.text(s.photoExportPartialNote), findsOneWidget);
    expect(find.byIcon(Icons.warning_amber_outlined), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_outline), findsNothing);
    final skipY = tester.getTopLeft(find.text(missingLine)).dy;
    final doneY = tester.getTopLeft(find.text(s.photoExportDone(1))).dy;
    expect(skipY, lessThan(doneY));

    await tester.ensureVisible(find.text(s.photoExportSaveAction));
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.photoExportSaveAction));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.photoExportNotSaved), findsOneWidget);
    expect(find.textContaining(s.photoExportCanceled), findsNothing);
    expect(out.existsSync(), isTrue);
    expect(find.text(s.photoExportSaveAgain), findsOneWidget);
    expect(find.text(s.photoExportRestart), findsOneWidget);

    saveResult = true;
    await tester.ensureVisible(find.text(s.photoExportSaveAgain));
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.photoExportSaveAgain));
    await tester.pumpAndSettle();
    await _flushIo(tester);
    expect(find.text(s.photoExportSaved), findsOneWidget);
    expect(out.existsSync(), isFalse);
    expect(part.existsSync(), isFalse);
  });

  testWidgets('导出零图、全跳过与正常结果使用不同冻结主文案', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-export-copy-');
    addTearDown(() => dir.deleteSync(recursive: true));

    Future<void> runCase({
      required PhotoExportProbeDto probe,
      required PhotoExportReportDto report,
    }) async {
      final gateway = _gateway(
        tempDir: dir.path,
        exportProbe: ({
          required bookId,
          required utcOffsetMs,
          required exportedAtMs,
        }) async => probe,
        exportPoll: (id) async =>
            _exportProgress(PhotoExportStateDto.done, result: report),
      );
      await _pumpPage(tester, gateway);
      await tester.tap(find.text(s.ioTabExport));
      await tester.pumpAndSettle();
      await _scrollTo(tester, find.text(s.photoExportPackageTitle));
      await tester.tap(find.text(s.photoExportPackageTitle));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
      await tester.pumpAndSettle();
    }

    final noPhotoPath = '${dir.path}/no-photo.zip';
    File(noPhotoPath).writeAsStringSync('zip');
    await runCase(
      probe: _exportProbe(
        ledgerRows: 2,
        referencedPhotos: 0,
        includedPhotos: 0,
      ),
      report: _exportReport(
        path: noPhotoPath,
        ledgerRows: 2,
        photosIncluded: 0,
      ),
    );
    expect(find.text(s.photoExportNoPhotos), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);

    final allSkippedPath = '${dir.path}/all-skipped.zip';
    File(allSkippedPath).writeAsStringSync('zip');
    await runCase(
      probe: _exportProbe(
        ledgerRows: 2,
        referencedPhotos: 1,
        includedPhotos: 0,
        missingPhotos: 1,
      ),
      report: _exportReport(
        path: allSkippedPath,
        ledgerRows: 2,
        photosIncluded: 0,
        skippedMissing: 1,
        missingPhotos: <PhotoExportSkippedPhotoDto>[
          _skip(key: 'book_1/lost.jpg', reason: 'missing_file'),
        ],
      ),
    );
    expect(find.text(s.photoExportAllSkipped(1)), findsOneWidget);
    expect(find.byIcon(Icons.warning_amber_outlined), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_outline), findsNothing);

    final donePath = '${dir.path}/done.zip';
    File(donePath).writeAsStringSync('zip');
    await runCase(
      probe: _exportProbe(
        ledgerRows: 2,
        referencedPhotos: 2,
        includedPhotos: 2,
      ),
      report: _exportReport(path: donePath, ledgerRows: 2, photosIncluded: 2),
    );
    expect(find.text(s.photoExportDone(2)), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
  });

  testWidgets('导出取消、SAF 取消与保存失败文案分开，成功前不清理、成功后清理临时文件', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-export-saf-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath =
        '${dir.path}${Platform.pathSeparator}rstar-photo-package-1-$_fixedNow.zip';
    File(outPath).writeAsStringSync('zip');
    File('$outPath.part').writeAsStringSync('part');
    var saveCalls = 0;
    bool? nextSave = false;
    final gateway = _gateway(
      tempDir: dir.path,
      saveFileAs: (path, name) async {
        saveCalls++;
        return nextSave;
      },
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => _exportProbe(exportedAtMs: exportedAtMs),
      exportPoll: (id) async => _exportProgress(
        PhotoExportStateDto.done,
        result: _exportReport(path: outPath),
      ),
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text(s.photoExportSaveAction));
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.photoExportSaveAction));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.photoExportNotSaved), findsOneWidget);
    expect(find.textContaining(s.photoExportCanceled), findsNothing);
    expect(File(outPath).existsSync(), isTrue);

    nextSave = null;
    await tester.ensureVisible(find.text(s.photoExportSaveAgain));
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.photoExportSaveAgain));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.photoExportSaveFailed), findsOneWidget);
    expect(find.textContaining(s.photoExportCanceled), findsNothing);
    expect(File(outPath).existsSync(), isTrue);
    expect(File('$outPath.part').existsSync(), isTrue);

    nextSave = true;
    await tester.ensureVisible(find.text(s.photoExportSaveAgain));
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.photoExportSaveAgain));
    await tester.pumpAndSettle();
    await _flushIo(tester);
    expect(saveCalls, 3);
    expect(find.text(s.photoExportSaved), findsOneWidget);
    expect(File(outPath).existsSync(), isFalse);
    expect(File('$outPath.part').existsSync(), isFalse);
  });

  testWidgets('导出进度取消成功与 SAF 未保存分开，并清理 .part 与临时输出', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync(
      'rstar-photo-export-cancel-',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath =
        '${dir.path}${Platform.pathSeparator}rstar-photo-package-1-$_fixedNow.zip';
    var saveCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      saveFileAs: (path, name) async {
        saveCalls++;
        return true;
      },
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => _exportProbe(exportedAtMs: exportedAtMs),
      exportBegin:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
            required photoRoot,
            required outPath,
            required availableBytes,
          }) async {
            File(outPath).writeAsStringSync('partial');
            File('$outPath.part').writeAsStringSync('part');
            return const PhotoExportSessionDto(sessionId: 1);
          },
      exportPoll: (id) async => _exportProgress(
        PhotoExportStateDto.canceled,
        errorCode: 'PHOTO_EXPORT_ERR:canceled',
      ),
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
    await tester.pumpAndSettle();
    await _flushIo(tester);
    expect(find.text(s.photoExportCanceled), findsOneWidget);
    expect(find.textContaining(s.photoExportNotSaved), findsNothing);
    expect(saveCalls, 0);
    expect(File(outPath).existsSync(), isFalse);
    expect(File('$outPath.part').existsSync(), isFalse);
  });

  testWidgets('导出 cancel()==false 后立即 poll 显示 Finalizing，终态 Canceled 才报取消成功', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-export-map-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath =
        '${dir.path}${Platform.pathSeparator}rstar-photo-package-1-$_fixedNow.zip';
    final seq = <PhotoExportProgressDto>[
      _exportProgress(PhotoExportStateDto.running),
      _exportProgress(PhotoExportStateDto.finalizing),
      _exportProgress(
        PhotoExportStateDto.canceled,
        errorCode: 'PHOTO_EXPORT_ERR:canceled',
      ),
    ];
    var pollIndex = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => _exportProbe(exportedAtMs: exportedAtMs),
      exportBegin:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
            required photoRoot,
            required outPath,
            required availableBytes,
          }) async {
            File(outPath).writeAsStringSync('zip');
            return const PhotoExportSessionDto(sessionId: 1);
          },
      exportPoll: (id) async =>
          seq[pollIndex < seq.length ? pollIndex++ : seq.length - 1],
      exportCancel: (id) async => false,
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text(s.photoExportRunning), findsOneWidget);

    await tester.ensureVisible(
      find.widgetWithText(TextButton, s.photoExportCancel),
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, s.photoExportCancel));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text(s.photoExportFinalizing), findsOneWidget);
    expect(find.text(s.photoExportCanceling), findsNothing);
    expect(find.text(s.photoExportCanceled), findsNothing);
    expect(
      tester
          .widget<TextButton>(
            find.widgetWithText(TextButton, s.photoExportCancel),
          )
          .onPressed,
      isNull,
    );

    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await _flushIo(tester);
    expect(find.text(s.photoExportCanceled), findsOneWidget);
    expect(File(outPath).existsSync(), isFalse);
  });

  testWidgets('导出进行中退出页面调用 exportCancel 并在终态后清理临时输出与 .part', (tester) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-photo-export-exit-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath =
        '${dir.path}${Platform.pathSeparator}rstar-photo-package-1-$_fixedNow.zip';
    var cancelCalls = 0;
    var pollCalls = 0;
    final gateway = _gateway(
      tempDir: dir.path,
      exportProbe: ({
        required bookId,
        required utcOffsetMs,
        required exportedAtMs,
      }) async => _exportProbe(exportedAtMs: exportedAtMs),
      exportBegin:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
            required photoRoot,
            required outPath,
            required availableBytes,
          }) async {
            File(outPath).writeAsStringSync('zip');
            File('$outPath.part').writeAsStringSync('part');
            return const PhotoExportSessionDto(sessionId: 1);
          },
      exportPoll: (id) async {
        pollCalls++;
        if (pollCalls == 1) {
          return _exportProgress(PhotoExportStateDto.running);
        }
        return _exportProgress(
          PhotoExportStateDto.canceled,
          errorCode: 'PHOTO_EXPORT_ERR:canceled',
        );
      },
      exportCancel: (id) async {
        cancelCalls++;
        return true;
      },
    );
    await _pumpPage(tester, gateway);
    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text(s.photoExportPackageTitle));
    await tester.tap(find.text(s.photoExportPackageTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, s.photoExportAction));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text(s.photoExportRunning), findsOneWidget);
    expect(File(outPath).existsSync(), isTrue);
    expect(File('$outPath.part').existsSync(), isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(cancelCalls, 1);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await _flushIo(tester);
    expect(pollCalls, greaterThanOrEqualTo(2));
    expect(File(outPath).existsSync(), isFalse);
    expect(File('$outPath.part').existsSync(), isFalse);
  });
}
