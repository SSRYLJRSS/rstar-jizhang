// 平台通道边界回归：openUrl 在平台通道无响应时必须超时返回 false，
// 让「去下载」走可复制链接兜底，而不是一直无响应。

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart' show BridgeError;

import 'support/network_gate_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    useNetworkGateForTest();
  });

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

  test('openUrlResult 区分 ok/failed/networkDisabled，关闭时不调原生', () async {
    final binaryMessenger = messenger();
    var calls = 0;
    Object? nextResult = true;
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'openUrl') return null;
      calls++;
      final value = nextResult;
      if (value is Exception) throw value;
      return value;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    expect(
      await PlatformChannel.openUrlResult('https://example.com/'),
      PlatformActionResult.ok,
    );
    nextResult = false;
    expect(
      await PlatformChannel.openUrlResult('https://example.com/'),
      PlatformActionResult.failed,
    );
    nextResult = PlatformException(code: 'no_browser');
    expect(
      await PlatformChannel.openUrlResult('https://example.com/'),
      PlatformActionResult.failed,
    );
    expect(calls, 3);

    NetworkGate.instance.overrideForTest(enabled: false);
    expect(
      await PlatformChannel.openUrlResult('https://example.com/'),
      PlatformActionResult.networkDisabled,
    );
    expect(await PlatformChannel.openUrl('https://example.com/'), isFalse);
    expect(calls, 3);
  });

  test('startAlipanAuthResult 区分 ok/failed/networkDisabled，关闭时不调原生', () async {
    final binaryMessenger = messenger();
    var calls = 0;
    Object? nextResult = true;
    Map<Object?, Object?>? lastArgs;
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'startAlipanAuth') return null;
      calls++;
      lastArgs = call.arguments as Map<Object?, Object?>?;
      final value = nextResult;
      if (value is Exception) throw value;
      return value;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    expect(
      await PlatformChannel.startAlipanAuthResult(
        'https://example.com/auth',
        state: 's1',
      ),
      PlatformActionResult.ok,
    );
    expect(lastArgs, <Object?, Object?>{
      'url': 'https://example.com/auth',
      'state': 's1',
    });
    nextResult = false;
    expect(
      await PlatformChannel.startAlipanAuthResult(
        'https://example.com/auth',
        state: 's2',
      ),
      PlatformActionResult.failed,
    );
    nextResult = PlatformException(code: 'auth_unavailable');
    expect(
      await PlatformChannel.startAlipanAuthResult(
        'https://example.com/auth',
        state: 's2',
      ),
      PlatformActionResult.failed,
    );
    expect(calls, 3);

    NetworkGate.instance.overrideForTest(enabled: false);
    expect(
      await PlatformChannel.startAlipanAuthResult(
        'https://example.com/auth',
        state: 's3',
      ),
      PlatformActionResult.networkDisabled,
    );
    expect(
      await PlatformChannel.startAlipanAuth(
        'https://example.com/auth',
        state: 's3',
      ),
      isFalse,
    );
    expect(calls, 3);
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

  test('storageFreeBytes 透传路径并返回可用字节，失败收敛为 null', () async {
    final binaryMessenger = messenger();
    Map<Object?, Object?>? args;
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'storageFreeBytes') return null;
      args = call.arguments as Map<Object?, Object?>?;
      final path = args?['path'];
      if (path == 'boom') throw PlatformException(code: 'stat_failed');
      if (path == 'null') return null;
      return 987654321;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    expect(
      await PlatformChannel.storageFreeBytes('  /data/user/0/app/files  '),
      987654321,
    );
    expect(args, <Object?, Object?>{'path': '/data/user/0/app/files'});
    expect(await PlatformChannel.storageFreeBytes('boom'), isNull);
    expect(await PlatformChannel.storageFreeBytes('null'), isNull);
    expect(await PlatformChannel.storageFreeBytes('   '), isNull);

    binaryMessenger.setMockMethodCallHandler(channel, null);
    expect(
      await PlatformChannel.storageFreeBytes('/data/user/0/app/files'),
      isNull,
    );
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

  test('matchInstalledApps 透传参数并解析 order/apps/warning', () async {
    final binaryMessenger = messenger();
    Map<Object?, Object?>? args;
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'matchInstalledApps') return null;
      args = call.arguments as Map<Object?, Object?>;
      return <String, Object?>{
        'order': <Object?>['wechat', 'alipay', 3],
        'apps': <Object?>[
          <String, Object?>{
            'key': 'wechat',
            'installed': true,
            'versionName': '8.0.50',
            'versionCode': 2800,
          },
          <String, Object?>{
            'key': 'alipay',
            'installed': false,
            'versionName': null,
            'versionCode': '2701',
          },
          <String, Object?>{'key': '', 'installed': true},
          <String, Object?>{'installed': true},
          'not-a-map',
          // 未知 key 原样透传。
          <String, Object?>{'key': 'future', 'installed': true},
        ],
        'warning': 'native_warning',
      };
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    final result = await PlatformChannel.matchInstalledApps(
      <Map<String, Object?>>[
        <String, Object?>{
          'key': 'wechat',
          'name': '微信',
          'probePackages': <String>['com.tencent.mm'],
        },
      ],
      forceRefresh: true,
    );
    expect(args, isNotNull);
    expect(args!['forceRefresh'], isTrue);
    expect(args!['apps'], hasLength(1));
    expect(result.failed, isFalse);
    expect(result.error, isEmpty);
    expect(result.warning, 'native_warning');
    expect(result.order, <String>['wechat', 'alipay', '3']);
    expect(result.apps.map((e) => e.key).toList(), <String>[
      'wechat',
      'alipay',
      'future',
    ]);
    expect(result.byKey['wechat']!.installed, isTrue);
    expect(result.byKey['wechat']!.versionName, '8.0.50');
    expect(result.byKey['wechat']!.versionCode, 2800);
    expect(result.byKey['alipay']!.installed, isFalse);
    expect(result.byKey['alipay']!.versionCode, 2701);
    expect(result.byKey['future']!.installed, isTrue);
  });

  test('matchInstalledApps 错误返回、平台异常与非 Map 均收敛为失败', () async {
    final binaryMessenger = messenger();
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    binaryMessenger.setMockMethodCallHandler(
      channel,
      (MethodCall call) async => <String, Object?>{
        'error': 'installed_apps_failed',
      },
    );
    final error = await PlatformChannel.matchInstalledApps(
      const <Map<String, Object?>>[],
    );
    expect(error.failed, isTrue);
    expect(error.error, 'installed_apps_failed');
    expect(error.apps, isEmpty);

    binaryMessenger.setMockMethodCallHandler(
      channel,
      (MethodCall call) async => 'unexpected',
    );
    final nonMap = await PlatformChannel.matchInstalledApps(
      const <Map<String, Object?>>[],
    );
    expect(nonMap.failed, isTrue);
    expect(nonMap.error, 'installed_apps_failed');

    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      throw PlatformException(code: 'installed_apps_failed');
    });
    final platform = await PlatformChannel.matchInstalledApps(
      const <Map<String, Object?>>[],
    );
    expect(platform.failed, isTrue);
    expect(platform.error, 'installed_apps_failed');

    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      throw PlatformException(code: '');
    });
    final emptyCode = await PlatformChannel.matchInstalledApps(
      const <Map<String, Object?>>[],
    );
    expect(emptyCode.error, 'installed_apps_failed');

    binaryMessenger.setMockMethodCallHandler(channel, null);
    final missing = await PlatformChannel.matchInstalledApps(
      const <Map<String, Object?>>[],
    );
    expect(missing.failed, isTrue);
    expect(missing.error, 'installed_apps_failed');
  });

  test('loadInstalledAppIcons 透传 items/forceRefresh 并解析 Uint8List', () async {
    final binaryMessenger = messenger();
    Map<Object?, Object?>? args;
    final wechatBytes = Uint8List.fromList(<int>[1, 2, 3]);
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'loadInstalledAppIcons') return null;
      args = call.arguments as Map<Object?, Object?>;
      return <String, Object?>{
        'icons': <String, Object?>{'wechat': wechatBytes},
      };
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    final result = await PlatformChannel.loadInstalledAppIcons(
      <Map<String, Object?>>[
        <String, Object?>{
          'key': 'wechat',
          'probePackages': <String>['com.tencent.mm'],
        },
        <String, Object?>{
          'key': 'alipay',
          'probePackages': <String>['com.eg.android.AlipayGphone'],
        },
      ],
      forceRefresh: true,
    );
    expect(args, isNotNull);
    expect(args!['forceRefresh'], isTrue);
    expect(args!['items'], hasLength(2));
    // 缺项（alipay 未返回）不补造，由 UI 回退内置图标。
    expect(result.keys, <String>['wechat']);
    expect(result['wechat'], wechatBytes);
  });

  test('loadInstalledAppIcons 错误/异常/畸形响应均收敛为空 map', () async {
    final binaryMessenger = messenger();
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    Future<Map<String, Uint8List>> callWith(Object? response) async {
      binaryMessenger.setMockMethodCallHandler(
        channel,
        (MethodCall call) async => response,
      );
      return PlatformChannel.loadInstalledAppIcons(
        const <Map<String, Object?>>[],
      );
    }

    expect(
      await callWith(<String, Object?>{'error': 'icons_unavailable'}),
      isEmpty,
    );
    expect(
      await callWith(<String, Object?>{'error': 'icons_invalid_request'}),
      isEmpty,
    );
    expect(await callWith('unexpected'), isEmpty);
    expect(await callWith(<String, Object?>{'icons': 'bad'}), isEmpty);
    expect(
      await callWith(<String, Object?>{
        'icons': <String, Object?>{'wechat': 'not-bytes'},
      }),
      isEmpty,
    );
    expect(
      await callWith(<String, Object?>{
        'icons': <String, Object?>{'wechat': Uint8List(0)},
      }),
      isEmpty,
    );
    expect(
      await callWith(<String, Object?>{
        'icons': <Object?, Object?>{
          1: Uint8List.fromList(<int>[1]),
        },
      }),
      isEmpty,
    );
    expect(
      await callWith(<String, Object?>{
        'icons': <String, Object?>{
          '': Uint8List.fromList(<int>[1]),
        },
      }),
      isEmpty,
    );

    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      throw PlatformException(code: 'icons_unavailable');
    });
    expect(
      await PlatformChannel.loadInstalledAppIcons(
        const <Map<String, Object?>>[],
      ),
      isEmpty,
    );

    binaryMessenger.setMockMethodCallHandler(channel, null);
    expect(
      await PlatformChannel.loadInstalledAppIcons(
        const <Map<String, Object?>>[],
      ),
      isEmpty,
    );
  });

  test('开发者采样通道方法透传参数并解析状态，异常回退安全默认', () async {
    final binaryMessenger = messenger();
    final calls = <MethodCall>[];
    var status = <String, Object?>{
      'enabled': true,
      'port': 18766,
      'noticeEnabled': true,
      'accessibilityRunning': true,
      'notificationListenerConnected': false,
      'ocrSupported': false,
      'ocrUnavailableReason': 'no_arm64',
    };
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (!call.method.startsWith('devCapture')) return null;
      calls.add(call);
      return status;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    final initial = await PlatformChannel.devCaptureStatus();
    expect(initial.enabled, isTrue);
    expect(initial.port, 18766);
    expect(initial.displayPort, 18766);
    expect(initial.noticeEnabled, isTrue);
    expect(initial.accessibilityRunning, isTrue);
    expect(initial.notificationListenerConnected, isFalse);
    expect(initial.ocrSupported, isFalse);
    expect(initial.ocrUnavailableReason, 'no_arm64');

    await PlatformChannel.devCaptureSetEnabled(true);
    await PlatformChannel.devCaptureSetNoticeEnabled(false);
    expect(calls.map((MethodCall call) => call.method).toList(), <String>[
      'devCaptureStatus',
      'devCaptureSetEnabled',
      'devCaptureSetNoticeEnabled',
    ]);
    expect(calls[1].arguments, <String, Object?>{'enabled': true});
    expect(calls[2].arguments, <String, Object?>{'enabled': false});

    // 未监听（port=0）时展示端口回落到默认 18765。
    status = <String, Object?>{
      'enabled': false,
      'port': 0,
      'noticeEnabled': false,
      'accessibilityRunning': false,
      'notificationListenerConnected': false,
      'ocrSupported': true,
      'ocrUnavailableReason': null,
    };
    final off = await PlatformChannel.devCaptureStatus();
    expect(off.enabled, isFalse);
    expect(off.displayPort, 18765);
    expect(off.ocrSupported, isTrue);
    expect(off.ocrUnavailableReason, isNull);

    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      throw PlatformException(code: 'boom');
    });
    final failed = await PlatformChannel.devCaptureStatus();
    expect(failed.enabled, isFalse);
    expect(failed.port, 0);
    expect(failed.displayPort, 18765);
    expect(failed.noticeEnabled, isFalse);
    expect(failed.accessibilityRunning, isFalse);
    expect(failed.notificationListenerConnected, isFalse);
    expect(failed.ocrSupported, isFalse);
    expect(failed.ocrUnavailableReason, 'unavailable');

    binaryMessenger.setMockMethodCallHandler(channel, null);
    final missing = await PlatformChannel.devCaptureSetEnabled(true);
    expect(missing.enabled, isFalse);
    expect(missing.ocrSupported, isFalse);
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

  test('isUnmeteredWifi 透传布尔值，异常/缺通道回退 false', () async {
    PlatformChannel.debugForceNative = true;
    addTearDown(() => PlatformChannel.debugForceNative = null);
    final binaryMessenger = messenger();
    var calls = 0;
    Object? next = true;
    binaryMessenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method != 'isUnmeteredWifi') return null;
      calls++;
      final value = next;
      if (value is Exception) throw value;
      return value;
    });
    addTearDown(() => binaryMessenger.setMockMethodCallHandler(channel, null));

    expect(await PlatformChannel.isUnmeteredWifi(), isTrue);
    next = false;
    expect(await PlatformChannel.isUnmeteredWifi(), isFalse);
    next = PlatformException(code: 'denied');
    expect(await PlatformChannel.isUnmeteredWifi(), isFalse);
    expect(calls, 3);

    binaryMessenger.setMockMethodCallHandler(channel, null);
    expect(await PlatformChannel.isUnmeteredWifi(), isFalse);
  });
}
