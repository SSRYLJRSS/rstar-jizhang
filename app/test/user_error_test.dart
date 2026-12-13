// 用户可见错误文案（批次 5）：异常不得以类名 / 原始 toString 形式出现在提示里。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

void main() {
  test('BridgeError 与普通异常都不泄漏类名或原始异常串', () {
    final samples = <Object>[
      const BridgeError(message: '数据库错误: disk I/O error'),
      const BridgeError(message: '记录不存在: 表=detail id=7'),
      Exception('boom'),
      StateError('bad state'),
    ];
    for (final e in samples) {
      for (final s in <RstarStrings>[zh, en]) {
        final text = userError(e, s);
        expect(text, isNotEmpty);
        expect(text, isNot(contains('Instance of')));
        expect(text, isNot(contains('Exception:')));
        expect(text, isNot(contains('BridgeError')));
        expect(text, isNot(contains('StateError')));
        expect(text, isNot(contains('数据库错误')));
      }
    }
  });

  test('按网络 / 权限 / 存储 / 未知给出对应文案', () {
    expect(
      userError(const BridgeError(message: '数据库错误: x'), zh),
      zh.errStorage,
    );
    expect(userError(Exception('SocketException: failed'), zh), zh.errNetwork);
    expect(userError(const BridgeError(message: '连接超时'), zh), zh.errNetwork);
    expect(userError(Exception('Permission denied'), zh), zh.errPermission);
    expect(userError(const BridgeError(message: '其他问题'), zh), zh.errGeneric);
    expect(userError(Exception('boom'), en), en.errGeneric);
  });

  test('fallback 只在无法分类时替换通用文案', () {
    expect(
      userError(Exception('boom'), zh, fallback: zh.msgSaveFailed),
      zh.msgSaveFailed,
    );
    expect(
      userError(Exception('SocketException'), zh, fallback: zh.msgSaveFailed),
      zh.errNetwork,
    );
  });
}
