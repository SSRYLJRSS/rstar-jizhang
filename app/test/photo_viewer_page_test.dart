// 只读查看器：空态、左右滑动、底部缩略条点选、分享失败提示、缺图兜底。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/photo/photo_viewer_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('en'),
  theme: buildLightTheme(),
  home: child,
);

void main() {
  setUp(resetPhotoPathCacheForTest);
  tearDown(resetPhotoPathCacheForTest);

  testWidgets('空态：显示「No photos」，不挂 PageView', (tester) async {
    await tester.pumpWidget(
      _host(const PhotoViewerPage(bookId: 1, photos: <String>[])),
    );

    expect(find.text('No photos'), findsOneWidget);
    expect(find.byType(PageView), findsNothing);
  });

  testWidgets('大图左右滑动切换并更新计数', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    await tester.pumpWidget(
      _host(
        const PhotoViewerPage(
          bookId: 1,
          photos: <String>['book_1/a.jpg', 'book_1/b.jpg'],
        ),
      ),
    );
    expect(find.text('1 / 2'), findsOneWidget);

    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();

    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets('底部缩略条点选切换大图', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    await tester.pumpWidget(
      _host(
        const PhotoViewerPage(
          bookId: 1,
          photos: <String>['book_1/a.jpg', 'book_1/b.jpg', 'book_1/c.jpg'],
        ),
      ),
    );
    expect(find.text('1 / 3'), findsOneWidget);

    await tester.tap(find.byKey(photoViewerThumbKey(2)));
    await tester.pumpAndSettle();

    expect(find.text('3 / 3'), findsOneWidget);
  });

  testWidgets('分享失败：整体 try/catch 后提示失败文案', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-viewer-test-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.jpg')
      ..writeAsStringSync('not-a-real-jpeg');

    await tester.pumpWidget(
      _host(
        PhotoViewerPage(
          bookId: 1,
          photos: <String>[file.path],
          shareFile: (path, mime) async => false,
        ),
      ),
    );

    await tester.tap(find.byKey(photoViewerShareKey));
    await tester.pumpAndSettle();

    expect(find.text('Share failed'), findsOneWidget);
  });

  testWidgets('图片文件被移走：显示破图占位，不崩', (tester) async {
    await tester.pumpWidget(
      _host(
        const PhotoViewerPage(
          bookId: 1,
          photos: <String>['/definitely/missing/photo.jpg'],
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
}
