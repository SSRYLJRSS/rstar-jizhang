// 文案表单测（WP-12）：中英两套字段齐全 + 语言分派对齐 Rust Lang::from_tag。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';

/// 抽象类声明的全部 getter 名（反射式遍历用 const 构造逐项断言）。
const zh = RstarStringsZh();
const en = RstarStringsEn();

void main() {
  test('中英两套均非空且互不相同', () {
    // 抽查关键字段（编译期已保证字段齐全：两个 const 实现少一个 getter 都过不了编译）
    for (final s in [zh, en]) {
      expect(s.appName, isNotEmpty);
      expect(s.createTitle, isNotEmpty);
      expect(s.msgEnterAmount, isNotEmpty);
      expect(s.weekday(0), isNotEmpty);
      expect(s.weekday(6), isNotEmpty);
    }
    expect(zh.createTitle, '记一笔');
    expect(en.createTitle, 'New entry');
    expect(zh.weekday(5), '周六');
    expect(en.weekday(5), 'Sat');
  });

  test('fromTag 语言分派（zh* → 中文，其它 → 英文；对齐 i18n.rs Lang::from_tag）', () {
    expect(RstarStrings.fromTag('zh'), isA<RstarStringsZh>());
    expect(RstarStrings.fromTag('zh-CN'), isA<RstarStringsZh>());
    expect(RstarStrings.fromTag('ZH'), isA<RstarStringsZh>());
    expect(RstarStrings.fromTag('en'), isA<RstarStringsEn>());
    expect(RstarStrings.fromTag(''), isA<RstarStringsZh>()); // 空 → 默认中文
  });
}
