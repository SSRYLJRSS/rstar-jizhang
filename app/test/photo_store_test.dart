import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/calendar_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';

void main() {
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
}
