// 平台通道边界回归：openUrl 在平台通道无响应时必须超时返回 false，
// 让「去下载」走可复制链接兜底，而不是一直无响应。

import 'dart:async';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart' show BridgeError;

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

  test('pickFile 透传 cache 副本标记与显示名', () async {
    final binaryMessenger = messenger();
    Map<String, Object?>? payload;
    binaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'pickFile') return null;
      return payload;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    payload = <String, Object?>{
      'path': '/cache/picked-1-0.rstar',
      'name': 'rstar-20261214-032018.rstar',
      'cached': true,
    };
    final copied = await PlatformChannel.pickFile();
    expect(copied.path, '/cache/picked-1-0.rstar');
    expect(copied.name, 'rstar-20261214-032018.rstar');
    expect(copied.cacheCopy, isTrue);
    expect(copied.errorCode, isEmpty);

    payload = <String, Object?>{
      'path': '/sdcard/Download/rstar-backup.db',
      'name': 'rstar-backup.db',
      'cached': false,
    };
    final real = await PlatformChannel.pickFile();
    expect(real.path, '/sdcard/Download/rstar-backup.db');
    expect(real.cacheCopy, isFalse);
  });

  test('writeDiagLog 透传单行诊断消息', () async {
    PlatformChannel.debugForceNative = true;
    addTearDown(() => PlatformChannel.debugForceNative = null);
    final binaryMessenger = messenger();
    String? logged;
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'writeDiagLog') return false;
      final args = call.arguments as Map;
      logged = args['message'] as String?;
      return true;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    expect(
      await PlatformChannel.writeDiagLog(
        '  migration_confirm stage=confirm err=x\n  ',
      ),
      isTrue,
    );
    expect(logged, 'migration_confirm stage=confirm err=x');
    expect(await PlatformChannel.writeDiagLog('   '), isFalse);
  });

  test('diagErrorSummary 压成单行并截断长数据', () {
    expect(
      diagErrorSummary(
        const BridgeError(message: 'MIGRATION_ERR:preview_changed: a\nb'),
      ),
      'MIGRATION_ERR:preview_changed: a b',
    );
    final long = diagErrorSummary('x' * 600, maxChars: 500);
    expect(long, '${'x' * 500}...');
    expect(diagErrorSummary(Exception('boom')), contains('boom'));
  });
}
