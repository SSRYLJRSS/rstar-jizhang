// RP-42：OAuth 回调 state 绑定与授权码提取的纯 Dart 测试。
//
// 不访问网络、不依赖 Flutter 引擎；原生侧校验逻辑见
// app/android/.../AlipanAuthActivity.kt（instrumentation 手测）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';

void main() {
  group('authStateMatches（一次性 state 校验）', () {
    test('相同非空 state 匹配', () {
      expect(AlipanClient.authStateMatches('abc123', 'abc123'), isTrue);
    });

    test('不同 state 拒绝', () {
      expect(AlipanClient.authStateMatches('abc123', 'abc124'), isFalse);
    });

    test('空 state 一律拒绝', () {
      expect(AlipanClient.authStateMatches('', ''), isFalse);
      expect(AlipanClient.authStateMatches('abc', ''), isFalse);
      expect(AlipanClient.authStateMatches('', 'abc'), isFalse);
    });
  });

  group('extractCode（授权码提取）', () {
    test('裸 code 原样返回', () {
      expect(AlipanClient.extractCode('  abcDEF123  '), 'abcDEF123');
    });

    test('完整回调 URL 提取 code', () {
      expect(
        AlipanClient.extractCode('ypauthdemo://callback?code=xyz789&state=s1'),
        'xyz789',
      );
    });

    test('query 串提取 code', () {
      expect(AlipanClient.extractCode('code=xyz789&state=s1'), 'xyz789');
    });

    test('空文本返回空串', () {
      expect(AlipanClient.extractCode('   '), '');
    });
  });
}
