// 平台通道边界回归：openUrl 在平台通道无响应时必须超时返回 false，
// 让「去下载」走可复制链接兜底，而不是一直无响应。

import 'dart:async';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/platform/channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.cxincx.rstar_flutter/platform');

  TestDefaultBinaryMessenger messenger() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test('平台通道无响应时超时返回 false', () async {
    final binaryMessenger = messenger();
    binaryMessenger.setMockMethodCallHandler(channel, (_) {
      // 永不回复：模拟个别 ROM 上平台通道不返回结果。
      return Completer<Object?>().future;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    final opened = await PlatformChannel.openUrl(
      'https://example.com/',
      timeout: const Duration(milliseconds: 20),
    );
    expect(opened, isFalse);
  });

  test('平台返回值原样透传', () async {
    final binaryMessenger = messenger();
    binaryMessenger.setMockMethodCallHandler(
      channel,
      (MethodCall call) async =>
          call.arguments is Map && call.method == 'openUrl' ? true : false,
    );
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    expect(await PlatformChannel.openUrl('https://example.com/'), isTrue);
  });
}
