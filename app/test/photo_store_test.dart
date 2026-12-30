import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/calendar_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';

Future<Directory> _supportWithCurrent(String gen) async {
  final support = await Directory.systemTemp.createTemp('rstar-photo-test-');
  final root = Directory('${support.path}/$photoRootName');
  await root.create(recursive: true);
  await File('${root.path}/CURRENT').writeAsString(gen);
  return support;
}

Future<List<int>> _syntheticPng() async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    const ui.Rect.fromLTWH(0, 0, 4, 2),
    ui.Paint()..color = const ui.Color(0xFF336699),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(4, 2);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

void _mockSupportDirectory(Directory support) {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async => support.path);
  addTearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );
}

void main() {
  setUp(resetPhotoPathCacheForTest);
  tearDown(resetPhotoPathCacheForTest);

  test('img_json 编解码往返（含引号/反斜杠）', () {
    const paths = <String>[
      'rstar-photos/book_1/a.jpg',
      'rstar-photos/book_1/b "x".png',
      r'rstar-photos/book_1/c\d.jpg',
    ];
    final encoded = encodePhotoPaths(paths);
    expect(encoded, startsWith('{"s":['));
    expect(parsePhotoPaths(encoded), paths);
    expect(encodePhotoPaths(const <String>[]), '');
    expect(parsePhotoPaths(''), isEmpty);
    expect(parsePhotoPaths('not json'), isEmpty);
  });

  test('空/非法 img_json 返回可增长列表（可继续添加照片）', () {
    // 编辑回填与组合账户分支把解析结果直接赋给页面状态，之后拍照/删图/排序
    // 会原地修改；返回不可变列表会让这些操作抛 UnsupportedError。
    for (final raw in <String>['', '   ', 'not json', '{"other":1}']) {
      final paths = parsePhotoPaths(raw);
      expect(paths, isEmpty, reason: 'raw=$raw');
      expect(
        () => paths.add('book_1/a.jpg'),
        returnsNormally,
        reason: 'raw=$raw 的解析结果必须可增长',
      );
    }
  });

  test('旧版 img_json 只取 s 数组', () {
    expect(parsePhotoPaths('{"other":[1],"s":["a.jpg","b.jpg"]}'), <String>[
      'a.jpg',
      'b.jpg',
    ]);
  });

  test('农历标签：春节为月名，平日为非空农历日', () {
    // 2026-02-17 为农历正月初一。
    expect(lunarLabelOf(DateTime(2026, 2, 17)), contains('正'));
    expect(lunarLabelOf(DateTime(2026, 2, 18)), isNotEmpty);
    // 节气当天返回节气名（清明 2026-04-05）。
    expect(lunarLabelOf(DateTime(2026, 4, 5)), '清明');
  });

  test('宽图按 1:1 居中裁剪', () {
    final rect = centerCropRect(400, 200, 1);
    expect(rect.left, 100);
    expect(rect.top, 0);
    expect(rect.width, 200);
    expect(rect.height, 200);
  });

  test('高图按 16:9 居中裁剪', () {
    final rect = centerCropRect(300, 600, 16 / 9);
    expect(rect.width, 300);
    expect(rect.height, closeTo(168.75, 0.01));
    expect(rect.top, closeTo((600 - 168.75) / 2, 0.01));
  });

  test('非法比例回退 1:1', () {
    final rect = centerCropRect(400, 200, double.nan);
    expect(rect.width, 200);
    expect(rect.height, 200);
  });

  testWidgets('cropStoredPhoto 正常图片会写出 PNG 并释放解码资源', (tester) async {
    final support = (await tester.runAsync(
      () => _supportWithCurrent('gen-1'),
    ))!;
    addTearDown(() async {
      if (await support.exists()) await support.delete(recursive: true);
    });
    _mockSupportDirectory(support);
    await tester.runAsync(() => refreshPhotoPathCache(supportDir: support));
    final source = File(
      '${support.path}/$photoRootName/gen-1/photos/book_1/input.png',
    );
    await tester.runAsync(() async {
      await source.parent.create(recursive: true);
      await source.writeAsBytes(await _syntheticPng(), flush: true);
      final cropped = await cropStoredPhoto('book_1/input.png', 1);
      expect(cropped, startsWith('book_1/'));
      final output = File(
        '${support.path}/$photoRootName/gen-1/photos/$cropped',
      );
      expect(await output.exists(), isTrue);
      final bytes = await output.readAsBytes();
      expect(bytes.take(8), <int>[137, 80, 78, 71, 13, 10, 26, 10]);
      expect(await source.exists(), isTrue, reason: '裁剪不应删除原图');
    });
  });

  testWidgets('cropStoredPhoto 损坏字节返回 null 且不泄漏资源', (tester) async {
    final support = (await tester.runAsync(
      () => _supportWithCurrent('gen-1'),
    ))!;
    addTearDown(() async {
      if (await support.exists()) await support.delete(recursive: true);
    });
    _mockSupportDirectory(support);
    await tester.runAsync(() => refreshPhotoPathCache(supportDir: support));
    final source = File(
      '${support.path}/$photoRootName/gen-1/photos/book_1/corrupt.png',
    );
    await tester.runAsync(() async {
      await source.parent.create(recursive: true);
      await source.writeAsBytes(<int>[0, 1, 2, 3], flush: true);
      expect(await cropStoredPhoto('book_1/corrupt.png', 1), isNull);
    });
  });

  test('refreshPhotoPathCache：无 CURRENT 时置空、不抛错、不建代', () async {
    final support = await Directory.systemTemp.createTemp('rstar-photo-test-');
    addTearDown(() => support.delete(recursive: true));

    await refreshPhotoPathCache(supportDir: support);

    expect(photoAbsolutePathSync('book_1/a.jpg'), isNull);
    expect(
      Directory('${support.path}/$photoRootName').existsSync(),
      isFalse,
      reason: '刷新只读 CURRENT，不应凭空创建照片目录',
    );
  });

  test('refreshPhotoPathCache：读 CURRENT，代变化 bump、同代不重复 bump', () async {
    final support = await _supportWithCurrent('gen-1');
    addTearDown(() => support.delete(recursive: true));
    final current = File('${support.path}/$photoRootName/CURRENT');
    final base = photoPathRevision.value;

    await refreshPhotoPathCache(supportDir: support);
    expect(photoPathRevision.value, base + 1);

    await refreshPhotoPathCache(supportDir: support);
    expect(photoPathRevision.value, base + 1, reason: '同代不重复 bump');

    await current.writeAsString('gen-2');
    await refreshPhotoPathCache(supportDir: support);
    expect(photoPathRevision.value, base + 2, reason: '切代必须 bump');
    expect(
      photoAbsolutePathSync('book_1/a.jpg'),
      '${support.path}/$photoRootName/gen-2/photos/book_1/a.jpg',
    );
  });

  test('refreshPhotoPathCacheFromPlatform 无平台目录时静默保持现有缓存', () async {
    debugSetPhotoPathCacheForTest('/keep/gen-1', generationName: 'gen-1');
    await refreshPhotoPathCacheFromPlatform();
    // 测试环境无 path_provider 平台通道：异常被吞掉，缓存不被清空也不抛错。
    expect(
      photoAbsolutePathSync('book_1/a.jpg'),
      '/keep/gen-1/photos/book_1/a.jpg',
    );
  });

  test('启动/resume 的平台刷新读到新代时 bump 并切换解析路径', () async {
    final support = await _supportWithCurrent('gen-1');
    addTearDown(() => support.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getApplicationSupportDirectory') {
            return support.path;
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final current = File('${support.path}/$photoRootName/CURRENT');
    final base = photoPathRevision.value;

    // 启动路径：_startupTasks 调 refreshPhotoPathCacheFromPlatform()。
    await refreshPhotoPathCacheFromPlatform();
    expect(photoPathRevision.value, base + 1);
    expect(
      photoAbsolutePathSync('book_1/a.jpg'),
      '${support.path}/$photoRootName/gen-1/photos/book_1/a.jpg',
    );

    // resume 路径：原生面板保存可能已切换照片代，同函数刷新应 bump 到新代。
    await current.writeAsString('gen-2');
    await refreshPhotoPathCacheFromPlatform();
    expect(photoPathRevision.value, base + 2);
    expect(
      photoAbsolutePathSync('book_1/a.jpg'),
      '${support.path}/$photoRootName/gen-2/photos/book_1/a.jpg',
    );
  });

  test('同步解析：未预热/相对键/前缀/绝对路径', () async {
    expect(photoAbsolutePathSync('book_1/a.jpg'), isNull, reason: '未预热返回 null');
    expect(
      photoAbsolutePathSync('/abs/x.jpg'),
      '/abs/x.jpg',
      reason: '绝对路径无需缓存，原样返回',
    );
    expect(photoAbsolutePathSync('   '), isNull);

    final support = await _supportWithCurrent('gen-7');
    addTearDown(() => support.delete(recursive: true));
    await refreshPhotoPathCache(supportDir: support);

    final genDir = '${support.path}/$photoRootName/gen-7';
    expect(
      photoAbsolutePathSync('book_1/a.jpg'),
      '$genDir/photos/book_1/a.jpg',
    );
    expect(
      photoAbsolutePathSync('$photoRootName/book_1/a.jpg'),
      '$genDir/photos/book_1/a.jpg',
      reason: '历史相对键带 rstar-photos/ 前缀时要剥掉',
    );
    expect(photoAbsolutePathSync('/abs/x.jpg'), '/abs/x.jpg');
  });

  testWidgets('已挂载组件在 revision bump 后重建为新代路径', (tester) async {
    // testWidgets 默认在 fake async 区运行，真实文件 IO 必须放进 runAsync。
    final support = (await tester.runAsync(
      () => _supportWithCurrent('gen-1'),
    ))!;
    final current = File('${support.path}/$photoRootName/CURRENT');
    await tester.runAsync(() => refreshPhotoPathCache(supportDir: support));

    var builds = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: ValueListenableBuilder<int>(
          valueListenable: photoPathRevision,
          builder: (context, revision, child) {
            builds++;
            return Text(
              photoAbsolutePathSync('book_1/a.jpg') ?? 'none',
              textDirection: TextDirection.ltr,
            );
          },
        ),
      ),
    );
    final first = '${support.path}/$photoRootName/gen-1/photos/book_1/a.jpg';
    expect(find.text(first), findsOneWidget);
    final buildsBefore = builds;

    await tester.runAsync(() async {
      await current.writeAsString('gen-2');
      await refreshPhotoPathCache(supportDir: support);
    });
    await tester.pump();

    final second = '${support.path}/$photoRootName/gen-2/photos/book_1/a.jpg';
    expect(find.text(second), findsOneWidget);
    expect(find.text(first), findsNothing);
    expect(builds, greaterThan(buildsBefore), reason: '版本通知应触发重建');

    await tester.runAsync(() => support.delete(recursive: true));
  });

  test('img_json 解析对齐 Rust：方括号/引号/反斜杠按转义语义保留', () {
    expect(
      parsePhotoPaths(
        r'{"s":["book_1/a]b.jpg","rstar-photos/book_2/c\"d.jpg","book_1/e\\f.png"]}',
      ),
      <String>[
        'book_1/a]b.jpg',
        'rstar-photos/book_2/c"d.jpg',
        r'book_1/e\f.png',
      ],
    );
    // 其余反斜杠序列原样保留，不当成 JSON 控制转义吞掉。
    expect(
      parsePhotoPaths(r'{"s":["book_1/a\nb.jpg","book_1/c\"d.jpg"]}'),
      <String>[r'book_1/a\nb.jpg', 'book_1/c"d.jpg'],
    );
    // 空字符串条目不产出空路径。
    expect(parsePhotoPaths('{"s":["","book_1/a.jpg",""]}'), <String>[
      'book_1/a.jpg',
    ]);
  });

  test('照片代名严格校验 gen- + 1..124 个 ASCII 字母数字/下划线/连字符', () async {
    final support = await Directory.systemTemp.createTemp('rstar-photo-gen-');
    addTearDown(() => support.delete(recursive: true));
    final current = File('${support.path}/$photoRootName/CURRENT');
    await current.parent.create(recursive: true);

    Future<String?> resolveFor(String gen) async {
      resetPhotoPathCacheForTest();
      await current.writeAsString(gen);
      await refreshPhotoPathCache(supportDir: support);
      return photoAbsolutePathSync('book_1/a.jpg');
    }

    final maxName = 'gen-${'a' * 124}';
    expect(await resolveFor('gen-a'), isNotNull);
    expect(await resolveFor(maxName), isNotNull);

    for (final invalid in <String>[
      'book_1',
      'gen-',
      'gen-1.2',
      'gen-1/2',
      'gen-1 2',
      'gen-${'a' * 125}',
    ]) {
      expect(await resolveFor(invalid), isNull, reason: '应拒绝代名：$invalid');
    }
  });
}
