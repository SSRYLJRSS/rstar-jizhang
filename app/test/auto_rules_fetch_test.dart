// 订阅 URL 工具与抓取错误映射测试（ADR-0082 §5.2/§5.3）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';
import 'package:rstar_flutter/src/platform/channel.dart';

import 'support/network_gate_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(useNetworkGateForTest);

  test('仅接受 https 链接，拒绝 http/file/content/空白/超长', () {
    expect(isValidHttpsUrl('https://example.com/rules.json'), isTrue);
    expect(isValidHttpsUrl('  https://example.com/rules.json  '), isTrue);
    expect(isValidHttpsUrl('https://example.com:8443/a?x=1'), isTrue);
    expect(isValidHttpsUrl('http://example.com/rules.json'), isFalse);
    expect(isValidHttpsUrl('file:///sdcard/rules.json'), isFalse);
    expect(isValidHttpsUrl('content://media/1'), isFalse);
    expect(isValidHttpsUrl('example.com/rules.json'), isFalse);
    expect(isValidHttpsUrl('https://example.com/a b'), isFalse);
    expect(isValidHttpsUrl('https://example.com/\n'), isFalse);
    expect(isValidHttpsUrl(''), isFalse);
    expect(isValidHttpsUrl(null), isFalse);
    expect(isValidHttpsUrl('https://example.com/${'a' * 2048}'), isFalse);
  });

  test('host/端口归一化', () {
    expect(hostOfUrl('https://Example.COM:443/a'), 'example.com');
    expect(hostOfUrl('not a url'), isNull);
    expect(
      normalizeHostPort(Uri.parse('https://example.com/a')),
      'example.com',
    );
    expect(
      normalizeHostPort(Uri.parse('https://example.com:443/a')),
      'example.com',
    );
    expect(
      normalizeHostPort(Uri.parse('https://example.com:8443/a')),
      'example.com:8443',
    );
  });

  test('checkUpdateUrl 相对解析：仅同 host https，绝对/协议相对/跨 host 无效', () {
    final base = Uri.parse('https://example.com/rules.json');
    expect(
      resolveSameHostCheckUrl('check.json', base).toString(),
      'https://example.com/check.json',
    );
    expect(
      resolveSameHostCheckUrl('/v1/check', base).toString(),
      'https://example.com/v1/check',
    );
    expect(
      resolveSameHostCheckUrl('https://example.com/check.json', base),
      isNull,
    );
    expect(resolveSameHostCheckUrl('//example.com/check.json', base), isNull);
    expect(
      resolveSameHostCheckUrl('https://other.example.com/check.json', base),
      isNull,
    );
    expect(
      resolveSameHostCheckUrl('http://example.com/check.json', base),
      isNull,
    );
    expect(resolveSameHostCheckUrl('  ', base), isNull);
    expect(resolveSameHostCheckUrl(null, base), isNull);
    expect(
      resolveSameHostCheckUrl(
        'check.json',
        Uri.parse('https://example.com:8443/rules.json'),
      ).toString(),
      'https://example.com:8443/check.json',
    );
    expect(
      resolveSameHostCheckUrl(
        'check.json',
        Uri.parse('https://example.com:8443/rules.json'),
      )!.host,
      'example.com',
    );
  });

  test('脱敏 URL：隐藏 query/fragment 与长 token path 段', () {
    final redacted = redactUrlForDisplay(
      'https://raw.githubusercontent.com/user/repo/main/'
      'AbCdEfGhIjKlMnOpQrStUvWx1234/rules.json?token=SECRET#frag',
    );
    expect(redacted, contains('raw.githubusercontent.com'));
    expect(redacted, contains('/main/…/rules.json'));
    expect(redacted, contains('?…'));
    expect(redacted, contains('#…'));
    expect(redacted, isNot(contains('SECRET')));
    expect(redacted, isNot(contains('AbCdEf')));
    expect(redacted, isNot(contains('frag')));

    expect(
      redactUrlForDisplay('https://example.com/v1/AbCdEfGhIjKlMnOp.json'),
      'https://example.com/v1/…',
    );
    expect(
      redactUrlForDisplay('https://example.com/v1/rules.json'),
      'https://example.com/v1/rules.json',
    );
    expect(redactUrlForDisplay('not a url'), '');
  });

  test('检查更新响应严格解析与抓取错误码', () {
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"example.pack","version":3}')),
      (id: 'example.pack', version: 3),
    );
    // 单个开头 BOM 合法；version 按数学整数解释（-0/1.0）。
    expect(
      parseCheckUpdatePayload(<int>[
        0xef,
        0xbb,
        0xbf,
        ...utf8.encode('{"id":"a","version":0}'),
      ]),
      (id: 'a', version: 0),
    );
    expect(parseCheckUpdatePayload(utf8.encode('{"id":"a","version":3.0}')), (
      id: 'a',
      version: 3,
    ));
    // 未知键/多键/缺键/非对象一律 null。
    expect(
      parseCheckUpdatePayload(
        utf8.encode('{"id":"example.pack","version":3,"extra":1}'),
      ),
      isNull,
    );
    expect(parseCheckUpdatePayload(utf8.encode('{"id":"a"}')), isNull);
    expect(parseCheckUpdatePayload(utf8.encode('[]')), isNull);
    expect(parseCheckUpdatePayload(utf8.encode('{')), isNull);
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":1,"version":3}')),
      isNull,
    );
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"a","version":"3"}')),
      isNull,
    );
    // 严格 JSON 共享层：重复键/指数/前导零/尾垃圾/孤立代理/JSON5/UTF-8。
    for (final raw in <String>[
      '{"id":"a","id":"b","version":3}',
      '{"id":"a","version":1e2}',
      '{"id":"a","version":03}',
      '{"id":"a","version":3} x',
      '{"id":"\\ud800","version":3}',
      '{"id":"a","version":3,}',
      "// c\n{\"id\":\"a\",\"version\":3}",
      '\u000b{"id":"a","version":3}',
      '{"id":"a","version":3}\u000c',
      '{"id":"a",\u000b"version":3}',
      '{"id":"a",\u000c"version":3}',
    ]) {
      expect(parseCheckUpdatePayload(utf8.encode(raw)), isNull, reason: raw);
    }
    expect(parseCheckUpdatePayload(<int>[0xff, 0xfe]), isNull);
    // id 长度/控制字符；version 负值/小数；超 64 KiB。
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"","version":3}')),
      isNull,
    );
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"${'a' * 129}","version":3}')),
      isNull,
    );
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"a\\u0001b","version":3}')),
      isNull,
    );
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"a","version":-1}')),
      isNull,
    );
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"a","version":1.5}')),
      isNull,
    );
    final padded = <int>[
      ...utf8.encode('{"id":"a","version":3}'),
      ...List<int>.filled(kMaxCheckUpdateBytes, 0x20),
    ];
    expect(parseCheckUpdatePayload(padded), isNull);
    expect(fetchErrorCode(const FetchedBytes(status: 200)), isNull);
    expect(fetchErrorCode(const FetchedBytes(status: 404)), 'network_error');
    expect(fetchErrorCode(const FetchedBytes(errorCode: 'timeout')), 'timeout');
    expect(
      fetchErrorCode(const FetchedBytes(errorCode: 'file_too_large')),
      'file_too_large',
    );
  });

  test('HttpSubscriptionFetcher 拒绝非 https 输入且不抛异常', () async {
    final fetcher = HttpSubscriptionFetcher(
      overallTimeout: const Duration(milliseconds: 200),
    );
    final result = await fetcher.fetch('http://example.com/rules.json');
    expect(result.errorCode, 'network_error');
    final invalid = await fetcher.fetch('not a url');
    expect(invalid.errorCode, 'network_error');
  });

  test('HttpSubscriptionFetcher 总开关关闭时零 HTTP 直接返回 network_disabled', () async {
    NetworkGate.instance.overrideForTest(enabled: false);
    var clients = 0;
    final result = await HttpOverrides.runZoned(
      () => HttpSubscriptionFetcher().fetch('https://example.com/rules.json'),
      createHttpClient: (SecurityContext? _) {
        clients++;
        throw StateError('关闭时不应创建 HttpClient');
      },
    );
    expect(result.errorCode, 'network_disabled');
    expect(result.status, 0);
    expect(result.bytes, isEmpty);
    expect(clients, 0);
  });

  test('safeSourceHostLabel 回退', () {
    expect(
      safeSourceHostLabel('https://example.com/a?token=x', 'fallback'),
      'example.com',
    );
    expect(safeSourceHostLabel(null, 'fallback'), 'fallback');
  });

  test(
    'openHttpsSupportUri：总开关关闭返回 networkDisabled 不调原生；开启才走 openUrlResult',
    () async {
      const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var nativeCalls = 0;
      messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
        if (call.method == 'openUrl') nativeCalls++;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      addTearDown(NetworkGate.instance.resetForTest);

      // 非 https：直接 failed，不碰平台通道。
      expect(
        await openHttpsSupportUri('http://example.com/support'),
        PlatformActionResult.failed,
      );
      expect(await openHttpsSupportUri(null), PlatformActionResult.failed);
      expect(nativeCalls, 0);

      // 总开关关闭：专属结果，不调原生。
      NetworkGate.instance.overrideForTest(enabled: false);
      expect(
        await openHttpsSupportUri('https://example.com/support'),
        PlatformActionResult.networkDisabled,
      );
      expect(nativeCalls, 0);

      // 总开关开启：详细结果透传 ok。
      NetworkGate.instance.overrideForTest(enabled: true);
      expect(
        await openHttpsSupportUri('https://example.com/support'),
        PlatformActionResult.ok,
      );
      expect(nativeCalls, 1);
    },
  );
}
