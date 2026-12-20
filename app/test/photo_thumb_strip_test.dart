// 缩略条：张数、+N、零高度、批量态、320dp、占位/破图与换代重建。

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/list_page.dart' show DetailListRow;
import 'package:rstar_flutter/src/photo/photo_thumb_strip.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('en'),
  theme: buildLightTheme(),
  home: Scaffold(body: child),
);

DetailDto _detail({int photoCount = 0, String imgJson = ''}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: 1,
  detailType: 0,
  timeMs: 1000,
  amountCents: 100,
  sign: '-',
  categoryName: 'Food',
  accountName: 'Cash',
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: 1,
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

  comboName: '',

  splitParentId: 0,

  mergedIntoId: 0,

  importBatchId: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

void _prewarm(String genDir, {String name = 'gen-1'}) =>
    debugSetPhotoPathCacheForTest(genDir, generationName: name);

/// 同步失败的图片源：不碰真实文件 IO，错误在下一帧前确定触发。
class _FailingImageProvider extends ImageProvider<_FailingImageProvider> {
  const _FailingImageProvider();

  @override
  Future<_FailingImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_FailingImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _FailingImageProvider key,
    ImageDecoderCallback decode,
  ) => _FailingImageCompleter();
}

class _FailingImageCompleter extends ImageStreamCompleter {
  _FailingImageCompleter() {
    Future<void>.microtask(() {
      reportError(
        exception: StateError('missing file'),
        stack: StackTrace.current,
      );
    });
  }
}

void main() {
  setUp(resetPhotoPathCacheForTest);
  tearDown(() {
    resetPhotoPathCacheForTest();
    photoThumbImageProviderForTest = null;
  });

  group('PhotoThumbStrip', () {
    testWidgets('0 张：零高度且不占位', (tester) async {
      await tester.pumpWidget(_host(const PhotoThumbStrip(photos: <String>[])));

      expect(tester.getSize(find.byType(PhotoThumbStrip)).height, 0);
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('1 张 / 2 张：按数量渲染，超过 2 张才出现 +N', (tester) async {
      _prewarm('C:/tmp/gen-1');

      await tester.pumpWidget(
        _host(const PhotoThumbStrip(photos: <String>['book_1/a.jpg'])),
      );
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('+0'), findsNothing);

      await tester.pumpWidget(
        _host(
          const PhotoThumbStrip(
            photos: <String>['book_1/a.jpg', 'book_1/b.jpg'],
          ),
        ),
      );
      expect(find.byType(Image), findsNWidgets(2));
      expect(find.textContaining('+'), findsNothing);
    });

    testWidgets('4 张：只外显 2 张，第二张叠 +2', (tester) async {
      _prewarm('C:/tmp/gen-1');
      await tester.pumpWidget(
        _host(
          const PhotoThumbStrip(
            photos: <String>[
              'book_1/a.jpg',
              'book_1/b.jpg',
              'book_1/c.jpg',
              'book_1/d.jpg',
            ],
          ),
        ),
      );

      expect(find.byType(Image), findsNWidgets(2));
      expect(find.text('+2'), findsOneWidget);
      // 解码宽度按 64dp × DPR 3 的上限截断，不按原图分辨率解码。
      final provider = tester.widget<Image>(find.byType(Image).first).image;
      expect(provider, isA<ResizeImage>());
      expect((provider as ResizeImage).width, 192);
    });

    testWidgets('点按缩略图回调带正确下标', (tester) async {
      _prewarm('C:/tmp/gen-1');
      final taps = <int>[];
      await tester.pumpWidget(
        _host(
          PhotoThumbStrip(
            photos: const <String>[
              'book_1/a.jpg',
              'book_1/b.jpg',
              'book_1/c.jpg',
            ],
            onPhotoTap: taps.add,
          ),
        ),
      );

      await tester.tap(find.byKey(photoThumbKey(1)));
      expect(taps, <int>[1]);
    });

    testWidgets('未预热：中性占位而非破图', (tester) async {
      await tester.pumpWidget(
        _host(
          const PhotoThumbStrip(
            photos: <String>['book_1/a.jpg', 'book_1/b.jpg'],
          ),
        ),
      );

      expect(find.byType(Image), findsNothing);
      expect(find.byIcon(Icons.image_outlined), findsNWidgets(2));
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
    });

    testWidgets('文件缺失：走 errorBuilder 破图', (tester) async {
      // 代目录已预热，但文件不存在；用可控失败源替代真实文件 IO 的时序。
      _prewarm('C:/tmp/does-not-exist/gen-1');
      photoThumbImageProviderForTest = (_) => const _FailingImageProvider();
      await tester.pumpWidget(
        _host(
          const PhotoThumbStrip(
            photos: <String>['book_1/a.jpg', 'book_1/b.jpg'],
          ),
        ),
      );
      // microtask 报告错误 → setState → 下一帧渲染破图占位。
      await tester.pump();

      expect(find.byIcon(Icons.broken_image_outlined), findsNWidgets(2));
    });

    testWidgets('revision bump 后重建为新代路径', (tester) async {
      _prewarm('C:/tmp/gen-1');
      await tester.pumpWidget(
        _host(const PhotoThumbStrip(photos: <String>['book_1/a.jpg'])),
      );
      FileImage imageOf() {
        final provider = tester.widget<Image>(find.byType(Image)).image;
        final resize = provider as ResizeImage;
        return resize.imageProvider as FileImage;
      }

      expect(imageOf().file.path, contains('gen-1'));

      _prewarm('C:/tmp/gen-2', name: 'gen-2');
      await tester.pump();

      expect(imageOf().file.path, contains('gen-2'));
    });
  });

  group('DetailRow 接入', () {
    testWidgets('有图：缩略条在主行下方，320dp 不溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      _prewarm('C:/tmp/gen-1');

      await tester.pumpWidget(
        _host(
          DetailRow(
            avatar: const SizedBox(width: 40, height: 40),
            title: 'Food',
            subtitle: '12:30 · shop',
            amountCents: 1234,
            photos: const <String>['book_1/a.jpg', 'book_1/b.jpg'],
          ),
        ),
      );

      expect(find.byType(PhotoThumbStrip), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('无图：不占位、不渲染缩略条', (tester) async {
      await tester.pumpWidget(
        _host(const DetailRow(title: 'Food', amountCents: 1234)),
      );

      expect(find.byType(PhotoThumbStrip), findsNothing);
    });

    testWidgets('批量态：即使传入图片也不渲染缩略条', (tester) async {
      _prewarm('C:/tmp/gen-1');
      await tester.pumpWidget(
        _host(
          DetailListRow(
            detail: _detail(
              photoCount: 2,
              imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
            ),
            selectable: true,
            selected: false,
            onSelectChanged: () {},
            photos: const <String>['book_1/a.jpg', 'book_1/b.jpg'],
          ),
        ),
      );

      expect(find.byType(PhotoThumbStrip), findsNothing);
    });
  });

  testWidgets('超过 2 张的 +N 叠层文字恒用 onScrim，与主题 primary 解耦', (tester) async {
    _prewarm('C:/tmp/gen-1');
    await tester.pumpWidget(
      _host(
        const PhotoThumbStrip(
          photos: <String>[
            'book_1/a.jpg',
            'book_1/b.jpg',
            'book_1/c.jpg',
            'book_1/d.jpg',
          ],
        ),
      ),
    );
    final plus = tester.widget<Text>(find.text('+2'));
    expect(plus.style?.color, Tokens.onScrim);
  });
}
