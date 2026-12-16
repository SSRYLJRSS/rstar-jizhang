// B3b：小星六表导入 Flutter 界面回归。
//
// 使用假的 [XxjzSheetImportService]，不加载原生库、不接触文件系统；覆盖预览
// 渲染、同名提示、缺图两选、提交成功结果页与撤销。

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/xxjz_sheet_import_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/xxjz_sheet_import_service.dart';

Widget _app(Widget home) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    theme: buildLightTheme(),
    locale: const Locale('en'),
    home: home,
  ),
);

/// 竖长画布：让预览页的底部按钮进入可命中范围。
void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

XxjzSheetPreviewDto _preview({
  bool sameName = true,
  int refs = 0,
  int missing = 0,
  List<String> warnings = const <String>[],
  int entries = -1,
}) => XxjzSheetPreviewDto(
  ticket: 'ticket-1',
  sourceFileName: 'synthetic.xls',
  sourceFingerprint: 'fingerprint-1',
  photoGeneration: 'gen-test',
  requestedBookName: '合成账本',
  suggestedBookName: sameName ? '合成账本 (2)' : '合成账本',
  sameNameExisting: sameName,
  rowsTotal: 3,
  expenseCount: 1,
  expenseTotalCents: 846,
  incomeCount: 1,
  incomeTotalCents: 10000,
  transferCount: 1,
  transferTotalCents: 500,
  preferentialCount: 0,
  preferentialTotalCents: 0,
  dateMinMs: 0,
  dateMaxMs: 0,
  accountTotals: const <XxjzSheetAccountTotalDto>[
    XxjzSheetAccountTotalDto(account: '现金', count: 2, totalCents: 1346),
  ],
  imageEntries: entries >= 0 ? entries : refs,
  imageRefs: refs,
  imageUniqueContents: refs,
  missingImages: missing,
  imageSameNameConflicts: 0,
  imageUnreferenced: 0,
  allowMissingImages: true,
  warnings: warnings,
);

XxjzSheetCommitDto _commit() => const XxjzSheetCommitDto(
  bookId: 9,
  batchId: 7,
  requestedBookName: '合成账本',
  bookName: '合成账本 (2)',
  sameNameExisting: true,
  nameAdjusted: true,
  imported: 3,
  skipped: 0,
  amountSumCents: 11346,
  sourceFingerprint: 'fingerprint-1',
  photoGeneration: 'gen-test',
  photosCopied: 2,
  photosReused: 1,
  photosRenamed: 0,
  missingImages: 0,
  warnings: <String>[],
);

XxjzSheetUndoDto _undo() => const XxjzSheetUndoDto(
  bookId: 9,
  batchId: 7,
  deletedDetails: 3,
  deletedPhotos: 3,
  leftoverPhotoFiles: 0,
  photoError: '',
);

class _FakeService implements XxjzSheetImportService {
  _FakeService({
    XxjzSheetCommitDto? commit,
    XxjzSheetUndoDto? undo,
    XxjzSheetPreviewDto? preview,
    this.commitError,
  }) : commitResult = commit ?? _commit(),
       undoResult = undo ?? _undo(),
       previewResult = preview ?? _preview();

  static const String generation = 'gen-test';
  final XxjzSheetCommitDto commitResult;
  final XxjzSheetUndoDto undoResult;
  final XxjzSheetPreviewDto previewResult;
  final Object? commitError;

  String? committedTicket;
  int? undoneBookId;
  int? undoneBatchId;
  bool cancelCalled = false;

  @override
  Future<String> photoRoot() async => '/tmp/rstar-photos';

  @override
  Future<String> currentGeneration() async => generation;

  @override
  Future<XxjzSheetPreviewDto> inspect({
    required List<int> xlsBytes,
    Uint8List? imageZip,
    required String photoRoot,
    required String sourceFileName,
    required bool allowMissingImages,
    required int nowMs,
  }) async => previewResult;

  @override
  Future<XxjzSheetCommitDto> commit({
    required String ticket,
    required int nowMs,
  }) async {
    committedTicket = ticket;
    final error = commitError;
    if (error != null) throw error;
    return commitResult;
  }

  @override
  Future<void> cancel({required String ticket}) async {
    cancelCalled = true;
  }

  @override
  Future<XxjzSheetUndoDto> undo({
    required int bookId,
    required int batchId,
    required String photoRoot,
  }) async {
    undoneBookId = bookId;
    undoneBatchId = batchId;
    return undoResult;
  }
}

void main() {
  testWidgets('预览页渲染账本、收支、图片与 UTC+8 口径', (tester) async {
    _tallSurface(tester);
    final service = _FakeService(preview: _preview(refs: 3));
    await tester.pumpWidget(
      _app(
        XxjzSheetPreviewPage(
          preview: service.previewResult,
          photoRoot: '/tmp/rstar-photos',
          service: service,
          nowMs: () => 1000,
        ),
      ),
    );

    expect(
      find.text(
        'A book with this name already exists; a new book will be created: 合成账本 (2)',
      ),
      findsOneWidget,
    );
    expect(find.text('Expenses'), findsOneWidget);
    expect(find.text('1 entry · 8.46 ¥ CNY'), findsOneWidget);
    expect(find.text('Income'), findsOneWidget);
    expect(find.text('1 entry · 100.00 ¥ CNY'), findsOneWidget);
    expect(find.text('Transfers'), findsOneWidget);
    expect(find.text('1 entry · 5.00 ¥ CNY'), findsOneWidget);
    expect(find.text('3 references, 0 missing'), findsOneWidget);
    expect(find.text('Times are interpreted as UTC+8'), findsOneWidget);
    expect(find.text('Start import'), findsOneWidget);
  });

  testWidgets('预览页显示跳过表与未提供图片提示', (tester) async {
    _tallSurface(tester);
    final service = _FakeService(
      preview: _preview(
        sameName: false,
        entries: 0,
        warnings: const <String>['跳过 借贷 217 行、跳过 应收款 2 行。'],
      ),
    );
    await tester.pumpWidget(
      _app(
        XxjzSheetPreviewPage(
          preview: service.previewResult,
          photoRoot: '/tmp/rstar-photos',
          service: service,
          nowMs: () => 1000,
        ),
      ),
    );

    expect(find.text('跳过 借贷 217 行、跳过 应收款 2 行。'), findsOneWidget);
    expect(find.text('No images (none provided)'), findsOneWidget);
  });

  testWidgets('同名空账本提示复用而不是新建 (2)', (tester) async {
    _tallSurface(tester);
    final preview = XxjzSheetPreviewDto(
      ticket: 'ticket-reuse',
      sourceFileName: 'synthetic.xls',
      sourceFingerprint: 'fingerprint-1',
      photoGeneration: 'gen-test',
      requestedBookName: '合成账本',
      suggestedBookName: '合成账本',
      sameNameExisting: true,
      rowsTotal: 1,
      expenseCount: 1,
      expenseTotalCents: 846,
      incomeCount: 0,
      incomeTotalCents: 0,
      transferCount: 0,
      transferTotalCents: 0,
      preferentialCount: 0,
      preferentialTotalCents: 0,
      dateMinMs: 0,
      dateMaxMs: 0,
      accountTotals: const <XxjzSheetAccountTotalDto>[],
      imageEntries: 0,
      imageRefs: 0,
      imageUniqueContents: 0,
      missingImages: 0,
      imageSameNameConflicts: 0,
      imageUnreferenced: 0,
      allowMissingImages: true,
      warnings: const <String>[],
    );
    final service = _FakeService(preview: preview);
    await tester.pumpWidget(
      _app(
        XxjzSheetPreviewPage(
          preview: preview,
          photoRoot: '/tmp/rstar-photos',
          service: service,
          nowMs: () => 1000,
        ),
      ),
    );

    expect(
      find.text(
        'An empty book with this name already exists; it will be reused: 合成账本',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('a new book will be created'), findsNothing);
  });

  testWidgets('缺图时给出取消与仅导入账务两选', (tester) async {
    _tallSurface(tester);
    final service = _FakeService(preview: _preview(refs: 3, missing: 2));
    await tester.pumpWidget(
      _app(
        XxjzSheetPreviewPage(
          preview: service.previewResult,
          photoRoot: '/tmp/rstar-photos',
          service: service,
          nowMs: () => 1000,
        ),
      ),
    );

    expect(find.text('3 references, 2 missing'), findsOneWidget);
    expect(
      find.text(
        '2 image references are missing. If you continue, those rows will import without images.',
      ),
      findsOneWidget,
    );
    expect(find.widgetWithText(OutlinedButton, 'Cancel'), findsOneWidget);
    expect(
      find.widgetWithText(FilledButton, 'Import transactions only'),
      findsOneWidget,
    );

    await tester.tap(find.text('Import transactions only'));
    await tester.pumpAndSettle();

    expect(service.committedTicket, 'ticket-1');
    expect(find.text('Import complete'), findsOneWidget);
  });

  testWidgets('提交成功后结果页显示条数、合计与图片数', (tester) async {
    final service = _FakeService();
    int? openedBook;
    await tester.pumpWidget(
      _app(
        XxjzSheetPreviewPage(
          preview: service.previewResult,
          photoRoot: '/tmp/rstar-photos',
          service: service,
          nowMs: () => 1000,
          onOpenBook: (id) async => openedBook = id,
        ),
      ),
    );

    await tester.tap(find.text('Start import'));
    await tester.pumpAndSettle();

    expect(find.text('Import complete'), findsOneWidget);
    expect(find.text('合成账本 (2)'), findsOneWidget);
    expect(find.text('Imported 3 entries'), findsOneWidget);
    expect(find.text('Total 113.46 ¥ CNY'), findsOneWidget);
    expect(find.text('3 photos'), findsOneWidget);
    expect(service.committedTicket, 'ticket-1');

    await tester.tap(find.text('Open book'));
    await tester.pumpAndSettle();
    expect(openedBook, 9);
  });

  testWidgets('提交失败原样展示 bridge 的具体原因', (tester) async {
    _tallSurface(tester);
    final service = _FakeService(
      commitError: const BridgeError(
        message: '数据库/文件错误: 非法数据: 成员分摊合计 22774 与明细金额 45692 不一致',
      ),
    );
    await tester.pumpWidget(
      _app(
        XxjzSheetPreviewPage(
          preview: service.previewResult,
          photoRoot: '/tmp/rstar-photos',
          service: service,
          nowMs: () => 1000,
        ),
      ),
    );

    await tester.tap(find.text('Start import'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Import failed. Go back and preview again, or try later.'
        '：数据库/文件错误: 非法数据: 成员分摊合计 22774 与明细金额 45692 不一致',
      ),
      findsOneWidget,
    );
  });

  testWidgets('结果页撤销需确认，成功后提示已撤销', (tester) async {
    final service = _FakeService();
    await tester.pumpWidget(
      _app(
        XxjzSheetResultPage(
          commit: service.commitResult,
          photoRoot: '/tmp/rstar-photos',
          service: service,
        ),
      ),
    );

    await tester.tap(find.widgetWithText(OutlinedButton, 'Undo this import'));
    await tester.pumpAndSettle();
    expect(find.textContaining('It cannot be undone'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Undo this import'));
    await tester.pumpAndSettle();

    expect(service.undoneBookId, 9);
    expect(service.undoneBatchId, 7);
    expect(find.text('Import undone'), findsOneWidget);
  });
}
