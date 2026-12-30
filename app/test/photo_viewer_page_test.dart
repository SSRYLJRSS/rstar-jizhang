// 查看器：增删排序写回（只传 detailId/photosJson）、守卫、回滚、分享与缺图兜底。

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/pickers/photo_source_sheet.dart';
import 'package:rstar_flutter/src/photo/photo_viewer_data_source.dart';
import 'package:rstar_flutter/src/photo/photo_viewer_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('en'),
  theme: buildLightTheme(),
  home: child,
);

DetailDto _detail({
  int id = 7,
  int comboGroupId = 0,
  int photoCount = 0,
  String imgJson = '',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  id: id,
  detailType: 0,
  timeMs: 0,
  amountCents: 100,
  sign: '-',
  categoryName: '',
  accountName: '',
  remark: '',
  groupId: 0,
  categoryId: 0,
  accountId: 0,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  comboGroupId: comboGroupId,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
  dueDateMs: 0,
  photoCount: photoCount,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: imgJson,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

DetailDto _withPaths(List<String> paths, {int id = 7}) =>
    _detail(id: id, photoCount: paths.length, imgJson: encodePhotoPaths(paths));

/// 记录写回参数；可按需返回 0 或抛错。
class _FakeSource implements PhotoViewerDataSource {
  _FakeSource({required this.details, this.saveResult = 1, this.saveError});

  final Map<int, DetailDto> details;
  int saveResult;
  Object? saveError;
  final List<({int detailId, String photosJson})> saves =
      <({int detailId, String photosJson})>[];

  @override
  Future<DetailDto> loadDetail(int id) async {
    final detail = details[id];
    if (detail == null) throw StateError('missing detail $id');
    return detail;
  }

  @override
  Future<int> savePhotos({
    required int detailId,
    required String photosJson,
  }) async {
    saves.add((detailId: detailId, photosJson: photosJson));
    if (saveError != null) throw saveError!;
    return saveResult;
  }
}

Future<void> _pump(WidgetTester tester, PhotoViewerPage page) async {
  await tester.pumpWidget(_host(page));
  await tester.pumpAndSettle();
}

IconButton _button(WidgetTester tester, Key key) =>
    tester.widget<IconButton>(find.byKey(key));

double _zoomScale(WidgetTester tester, int index) => tester
    .widget<InteractiveViewer>(find.byKey(photoViewerZoomKey(index)))
    .transformationController!
    .value
    .getMaxScaleOnAxis();

Future<void> _doubleTapZoom(WidgetTester tester, int index) async {
  final finder = find.byKey(photoViewerZoomKey(index));
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 50));
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(resetPhotoPathCacheForTest);
  tearDown(resetPhotoPathCacheForTest);

  testWidgets('空态：显示「No photos」，不挂 PageView', (tester) async {
    final source = _FakeSource(details: <int, DetailDto>{7: _detail()});
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: const <String>[],
        dataSource: source,
      ),
    );

    expect(find.text('No photos'), findsOneWidget);
    expect(find.byType(PageView), findsNothing);
  });

  testWidgets('大图左右滑动切换并更新计数', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
      ),
    );
    expect(find.text('1 / 2'), findsOneWidget);

    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();

    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets('底部缩略条点选切换大图', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg', 'book_1/c.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
      ),
    );
    expect(find.text('1 / 3'), findsOneWidget);

    await tester.tap(find.byKey(photoViewerThumbKey(2)));
    await tester.pumpAndSettle();

    expect(find.text('3 / 3'), findsOneWidget);
  });

  testWidgets('添加：追加到末尾并只写 (detailId, photosJson)', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    var cameraPicked = true;
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
        pickPhoto: ({required bookId, required camera}) async {
          cameraPicked = camera;
          return 'book_1/new.jpg';
        },
      ),
    );

    await tester.tap(find.byKey(photoViewerAddKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();

    expect(cameraPicked, isFalse);
    expect(find.text('3 / 3'), findsOneWidget);
    // 追加后大图也要跟到底部计数/选中项，不能停在旧页。
    final pageController = tester
        .widget<PageView>(find.byType(PageView))
        .controller!;
    expect(pageController.page!.round(), 2);
    expect(source.saves, hasLength(1));
    expect(source.saves.single.detailId, 7);
    expect(
      source.saves.single.photosJson,
      encodePhotoPaths(<String>[
        'book_1/a.jpg',
        'book_1/b.jpg',
        'book_1/new.jpg',
      ]),
    );
  });

  testWidgets('添加照片失败时页面已卸载则不读取已失效 context', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    final pickGate = Completer<String>();
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
        pickPhoto: ({required bookId, required camera}) => pickGate.future,
      ),
    );

    await tester.tap(find.byKey(photoViewerAddKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();
    expect(pickGate.isCompleted, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    pickGate.completeError(StateError('synthetic pick failure'));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('移除：二次确认后删除并把大图下标夹取到新范围', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg', 'book_1/c.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
      ),
    );
    await tester.tap(find.byKey(photoViewerThumbKey(2)));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(photoViewerDeleteKey));
    await tester.pumpAndSettle();
    expect(find.text('Remove this photo from the entry?'), findsOneWidget);
    expect(
      find.text(
        'Only removes it from the entry; the file stays on your phone.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(find.text('2 / 2'), findsOneWidget);
    expect(source.saves.single.detailId, 7);
    expect(
      source.saves.single.photosJson,
      encodePhotoPaths(<String>['book_1/a.jpg', 'book_1/b.jpg']),
    );
  });

  testWidgets('排序：拖动回调立即写回新顺序', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg', 'book_1/c.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
      ),
    );

    tester
        .widget<ReorderableListView>(find.byType(ReorderableListView))
        .onReorderItem!(0, 2);
    await tester.pumpAndSettle();

    expect(
      source.saves.single.photosJson,
      encodePhotoPaths(<String>[
        'book_1/b.jpg',
        'book_1/c.jpg',
        'book_1/a.jpg',
      ]),
    );
    expect(find.text('3 / 3'), findsOneWidget);
    // 写回结束后顶栏与拖动提示要恢复，不能停在写回中的禁用态。
    expect(_button(tester, photoViewerAddKey).onPressed, isNotNull);
    expect(_button(tester, photoViewerDeleteKey).onPressed, isNotNull);
    expect(
      find.text('Tap to switch, press and hold to reorder'),
      findsOneWidget,
    );
  });

  testWidgets('写回返回 0：提示「账单已删除或不可写」并回滚', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
      saveResult: 0,
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
        pickPhoto: ({required bookId, required camera}) async =>
            'book_1/new.jpg',
      ),
    );

    await tester.tap(find.byKey(photoViewerAddKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();

    expect(
      find.text('This entry was deleted or is no longer writable'),
      findsOneWidget,
    );
    expect(find.text('1 / 2'), findsOneWidget);
  });

  testWidgets('写回抛错：回滚本地顺序并提示', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
      saveError: Exception('boom'),
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
        pickPhoto: ({required bookId, required camera}) async =>
            'book_1/new.jpg',
      ),
    );

    await tester.tap(find.byKey(photoViewerAddKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();

    expect(find.text('1 / 2'), findsOneWidget);
    expect(find.text(RstarStringsEn().msgSaveFailed), findsOneWidget);
    expect(find.textContaining('boom'), findsNothing);
  });

  testWidgets('重复相对路径：缩略条 key 不冲突，排序不崩', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final photos = <String>['book_1/a.jpg', 'book_1/a.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
      ),
    );

    tester
        .widget<ReorderableListView>(find.byType(ReorderableListView))
        .onReorderItem!(1, 0);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      source.saves.single.photosJson,
      encodePhotoPaths(<String>['book_1/a.jpg', 'book_1/a.jpg']),
    );
  });

  testWidgets('只读态（图片数据异常）：增删按钮禁用，无写回', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    // Rust 精确计数 2，但解析只能得到 1：round-trip 守卫不通过。
    final source = _FakeSource(
      details: <int, DetailDto>{
        7: _detail(photoCount: 2, imgJson: '{"s":["book_1/a.jpg"]}'),
      },
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: const <String>['book_1/a.jpg'],
        dataSource: source,
      ),
    );

    expect(_button(tester, photoViewerAddKey).onPressed, isNull);
    expect(_button(tester, photoViewerDeleteKey).onPressed, isNull);
    expect(source.saves, isEmpty);
  });

  testWidgets('组合账单：显示组根图片，写回也写组根', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    final rootPhotos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{
        11: _detail(
          id: 11,
          comboGroupId: 11,
          photoCount: rootPhotos.length,
          imgJson: encodePhotoPaths(rootPhotos),
        ),
        12: _detail(id: 12, comboGroupId: 11),
      },
    );
    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 12,
        bookId: 1,
        photos: const <String>[],
        dataSource: source,
      ),
    );

    expect(find.text('1 / 2'), findsOneWidget);
    await tester.tap(find.byKey(photoViewerThumbKey(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoViewerDeleteKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(source.saves.single.detailId, 11);
    expect(
      source.saves.single.photosJson,
      encodePhotoPaths(<String>['book_1/a.jpg']),
    );
  });

  testWidgets('分享失败：整体 try/catch 后提示失败文案', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-viewer-test-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.jpg')
      ..writeAsStringSync('not-a-real-jpeg');
    final photos = <String>[file.path];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );

    await _pump(
      tester,
      PhotoViewerPage(
        detailId: 7,
        bookId: 1,
        photos: photos,
        dataSource: source,
        shareFile: (path, mime) async => false,
      ),
    );

    await tester.tap(find.byKey(photoViewerShareKey));
    // File.exists() 是真实 IO，fake-async 的 pumpAndSettle 不驱动它。
    // 循环 runAsync+pumpAndSettle，见到文案立即退出；上限 20 次（约 1 秒）兜底。
    for (
      var i = 0;
      i < 20 && find.text('Share failed').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
    }

    expect(find.text('Share failed'), findsOneWidget);
  });

  testWidgets('图片文件被移走：显示破图占位，不崩', (tester) async {
    final photos = <String>['/definitely/missing/photo.jpg'];
    final source = _FakeSource(
      details: <int, DetailDto>{7: _withPaths(photos)},
    );
    await tester.pumpWidget(
      _host(
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      ),
    );
    // 真实文件 IO 在 fake async 区不会自动完成，放 runAsync 等错误回调。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    expect(find.byIcon(Icons.broken_image_outlined), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  group('照片缩放（WP-15 C03）', () {
    testWidgets('InteractiveViewer 1.0–4.0x；双击 1.0↔2.5x 并锁住 PageView', (
      tester,
    ) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      );
      expect(find.text('1 / 2'), findsOneWidget);

      final zoomFinder = find.byKey(photoViewerZoomKey(0));
      final viewer = tester.widget<InteractiveViewer>(zoomFinder);
      expect(viewer.minScale, 1.0);
      expect(viewer.maxScale, 4.0);
      expect(viewer.panEnabled, isTrue);
      expect(viewer.scaleEnabled, isTrue);

      // 双击放大到 2.5x，PageView 锁定。
      await tester.tap(zoomFinder);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(zoomFinder);
      await tester.pumpAndSettle();
      final zoomedViewer = tester.widget<InteractiveViewer>(zoomFinder);
      expect(
        zoomedViewer.transformationController!.value.getMaxScaleOnAxis(),
        closeTo(2.5, 0.01),
      );
      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isA<NeverScrollableScrollPhysics>(),
      );

      // 放大态横向拖动只平移图片，不翻页。
      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);

      // 再次双击恢复 1.0x，解除翻页锁定。
      await tester.tap(zoomFinder);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(zoomFinder);
      await tester.pumpAndSettle();
      final resetViewer = tester.widget<InteractiveViewer>(zoomFinder);
      expect(
        resetViewer.transformationController!.value.getMaxScaleOnAxis(),
        closeTo(1.0, 0.001),
      );
      expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);

      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
    });

    testWidgets('双指捏合放大后锁 PageView，不误翻页', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      );

      final zoomFinder = find.byKey(photoViewerZoomKey(0));
      final center = tester.getCenter(zoomFinder);
      final first = await tester.startGesture(
        center - const Offset(30, 0),
        pointer: 1,
      );
      final second = await tester.startGesture(
        center + const Offset(30, 0),
        pointer: 2,
      );
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await first.moveBy(const Offset(-15, 0));
        await second.moveBy(const Offset(15, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await first.up();
      await second.up();
      await tester.pumpAndSettle();

      final viewer = tester.widget<InteractiveViewer>(zoomFinder);
      expect(
        viewer.transformationController!.value.getMaxScaleOnAxis(),
        greaterThan(1.01),
      );
      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isA<NeverScrollableScrollPhysics>(),
      );

      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
    });

    testWidgets('缩放态新增照片：新图 1.0x、解除锁页并可翻页', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
          pickPhoto: ({required bookId, required camera}) async =>
              'book_1/new.jpg',
        ),
      );

      await _doubleTapZoom(tester, 0);
      expect(_zoomScale(tester, 0), closeTo(2.5, 0.01));
      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isA<NeverScrollableScrollPhysics>(),
      );

      await tester.tap(find.byKey(photoViewerAddKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(photoSourceGalleryKey));
      await tester.pumpAndSettle();

      expect(find.text('3 / 3'), findsOneWidget);
      expect(_zoomScale(tester, 2), closeTo(1.0, 0.001));
      expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);
      await tester.drag(find.byType(PageView), const Offset(500, 0));
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
    });

    testWidgets('缩放态移除当前照片：复用位置的新图从 1.0x 开始且可翻页', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg', 'book_1/c.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      );

      await _doubleTapZoom(tester, 0);
      expect(_zoomScale(tester, 0), closeTo(2.5, 0.01));

      await tester.tap(find.byKey(photoViewerDeleteKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(find.text('1 / 2'), findsOneWidget);
      expect(_zoomScale(tester, 0), closeTo(1.0, 0.001));
      expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);
      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
    });

    testWidgets('缩放态重排照片：当前图换位后 1.0x、解除锁页并可翻页', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg', 'book_1/c.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      );

      await _doubleTapZoom(tester, 0);
      expect(_zoomScale(tester, 0), closeTo(2.5, 0.01));

      tester
          .widget<ReorderableListView>(find.byType(ReorderableListView))
          .onReorderItem!(0, 2);
      await tester.pumpAndSettle();

      expect(find.text('3 / 3'), findsOneWidget);
      expect(_zoomScale(tester, 2), closeTo(1.0, 0.001));
      expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);
      await tester.drag(find.byType(PageView), const Offset(500, 0));
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
    });

    testWidgets('缩放态图源换代刷新：旧变换释放、解除锁页', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      );

      await _doubleTapZoom(tester, 0);
      expect(_zoomScale(tester, 0), closeTo(2.5, 0.01));
      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isA<NeverScrollableScrollPhysics>(),
      );

      debugSetPhotoPathCacheForTest('C:/tmp/gen-2', generationName: 'gen-2');
      await tester.pumpAndSettle();

      expect(_zoomScale(tester, 0), closeTo(1.0, 0.001));
      expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);
      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
    });

    testWidgets('缩放态缩略条切页：新旧页变换都重置为 1.0x', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final photos = <String>['book_1/a.jpg', 'book_1/b.jpg'];
      final source = _FakeSource(
        details: <int, DetailDto>{7: _withPaths(photos)},
      );
      await _pump(
        tester,
        PhotoViewerPage(
          detailId: 7,
          bookId: 1,
          photos: photos,
          dataSource: source,
        ),
      );

      await _doubleTapZoom(tester, 0);
      expect(_zoomScale(tester, 0), closeTo(2.5, 0.01));

      await tester.tap(find.byKey(photoViewerThumbKey(1)));
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      expect(_zoomScale(tester, 1), closeTo(1.0, 0.001));
      expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);

      await tester.tap(find.byKey(photoViewerThumbKey(0)));
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
      expect(_zoomScale(tester, 0), closeTo(1.0, 0.001));
    });
  });
}
