// 官方规则源常量、镜像链顺序、请求头与 §0.1 高风险文案回归（77-A）。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';

import 'support/network_gate_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('官方源常量与镜像链', () {
    test('固定 id/显示名/UA/Accept 与 4 条白名单顺序', () {
      expect(kOfficialPackId, 'rstar.official');
      expect(kOfficialPackDisplayName, 'Rstar 官方规则');
      expect(kRulesFeedUserAgent, 'Rstar-Android (SSRYLJRSS/rstar-jizhang)');
      expect(kRulesFeedAccept, 'application/json');
      expect(kRulesFeedConsentVersion, 1);
      expect(kOfficialFeedUrls, hasLength(4));
      expect(kOfficialFeedUrls, <String>[
        'https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json',
        'https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json',
        'https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json',
        'https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json',
      ]);
      expect(
        officialUrl,
        'https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json',
      );
      expect(kOfficialFeedUrls[2], officialUrl);
      expect(kKnownOfficialSourceUrls, kOfficialFeedUrls);
      for (final url in kOfficialFeedUrls) {
        expect(isKnownOfficialSourceUrl(url), isTrue, reason: url);
      }
    });

    test('URL 规范化：scheme/host 小写、去默认 443，保留精确 path/query', () {
      expect(
        normalizeOfficialUrl(
          '  HTTPS://CDN.JSDELIVR.NET:443/gh/SSRYLJRSS/rstar-jizhang@main/'
          'rules-feed/v2/official.json  ',
        ),
        kOfficialFeedUrls[0],
      );
      expect(normalizeOfficialUrl('http://example.com/a.json'), isNull);
      expect(
        normalizeOfficialUrl('https://example.com:8443/a.json'),
        'https://example.com:8443/a.json',
      );
      expect(normalizeOfficialUrl('https://example.com/a?x=1'), isNotNull);
      expect(
        normalizeOfficialUrl('https://example.com/a/'),
        isNot(normalizeOfficialUrl('https://example.com/a')),
      );
      expect(normalizeOfficialUrl(''), isNull);
      expect(normalizeOfficialUrl(null), isNull);
      expect(normalizeOfficialUrl('https://example.com/${'a' * 2048}'), isNull);
      // 含 userinfo（@）的 URL 必须拒绝，不能剥离后伪装成官方同源（N2）。
      expect(
        normalizeOfficialUrl(
          'https://attacker@raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json',
        ),
        isNull,
      );
      expect(
        normalizeOfficialUrl(
          'https://user:pass@cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json',
        ),
        isNull,
      );
      expect(normalizeOfficialUrl('https://@example.com/a.json'), isNull);
      expect(
        isOfficialSubscription(
          kOfficialPackId,
          'https://attacker@raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json',
        ),
        isFalse,
      );
      // 非白名单（http、其它 host、额外 query/fragment）不得识别为官方源。
      expect(isKnownOfficialSourceUrl('http://cdn.jsdelivr.net/x'), isFalse);
      expect(
        isKnownOfficialSourceUrl('https://example.com/official.json'),
        isFalse,
      );
      expect(
        isKnownOfficialSourceUrl('${kOfficialFeedUrls[0]}?raw=1'),
        isFalse,
      );
      expect(
        isKnownOfficialSourceUrl(
          'https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json',
        ),
        isFalse,
      );
      expect(isKnownOfficialSourceUrl(null), isFalse);
    });

    test('官方身份判定要求固定 id + 白名单来源（4 条任一）', () {
      for (final url in kKnownOfficialSourceUrls) {
        expect(isOfficialSubscription('rstar.official', url), isTrue);
        expect(isOfficialSubscription('example.pack', url), isFalse);
      }
      expect(
        isOfficialSubscription('rstar.official', 'https://example.com/a.json'),
        isFalse,
      );
      expect(isOfficialSubscription(null, kOfficialFeedUrls[0]), isFalse);
      expect(isOfficialSubscription('rstar.official', null), isFalse);
    });
  });

  test('规则抓取只发 GET，显式请求头仅固定 UA 与 Accept，无标识/凭据/条件头', () async {
    useNetworkGateForTest();
    final client = _RecordingHttpClient();
    final fetcher = HttpSubscriptionFetcher(
      httpClientFactory: () => client,
      overallTimeout: const Duration(seconds: 5),
    );
    final result = await fetcher.fetch(kOfficialFeedUrls[0]);
    expect(result.isOk, isTrue);
    expect(result.bytes, isNotEmpty);
    expect(client.requests, hasLength(1));
    final request = client.requests.single;
    expect(request.method, 'GET');
    expect(request.uri.toString(), kOfficialFeedUrls[0]);
    expect(request.followRedirects, isFalse);
    final headers = (request.headers as _RecordingHeaders).values;
    expect(headers['user-agent'], kRulesFeedUserAgent);
    expect(headers['accept'], kRulesFeedAccept);
    expect(headers.keys.toSet(), <String>{
      HttpHeaders.userAgentHeader,
      HttpHeaders.acceptHeader,
    });
    const forbidden = <String>[
      'cookie',
      'authorization',
      'referer',
      'if-none-match',
      'if-modified-since',
      'range',
      'x-device-id',
      'x-install-id',
      'x-app-version',
      'x-account',
    ];
    for (final key in forbidden) {
      expect(headers.containsKey(key), isFalse, reason: key);
    }
    expect(client.closed, isTrue);
  });

  group('§0.1 冻结文案关键事实（中英文）', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();

    test('订阅控制文案：联网总开关暂停说明与 24 小时自动更新副标题', () {
      expect(zh.autoSubThirdPartyTag, '第三方');
      expect(en.autoSubThirdPartyTag, 'Third-party');
      expect(zh.autoSubDisabledTag, '已停用');
      expect(en.autoSubDisabledTag, 'Disabled');
      expect(zh.autoSubDetailAutoUpdateSubtitle, contains('每 24 小时'));
      expect(zh.autoSubDetailAutoUpdateSubtitle, contains('允许联网'));
      expect(en.autoSubDetailAutoUpdateSubtitle, contains('24 hours'));
      expect(en.autoSubDetailAutoUpdateSubtitle, contains('network'));
      expect(zh.autoSubDetailEnableSubtitle, contains('关闭后'));
      expect(en.autoSubDetailEnableSubtitle, isNotEmpty);
      expect(zh.autoSubDetailSceneCount(5), '5 个场景');
      expect(en.autoSubDetailSceneCount(5), '5 scenes');

      expect(zh.rulesNetworkPaused, contains('联网总开关已关闭'));
      expect(zh.rulesNetworkPaused, contains('不会发起请求或推进重试'));
      expect(en.rulesNetworkPaused, contains('main Network switch is off'));
      expect(
        en.rulesNetworkPaused,
        contains('will not send requests or advance retries'),
      );
    });

    test('来源与隐私折叠项键均为本地化日常语言', () {
      expect(zh.rulesOfficialMirrorListTitle, contains('4 个下载服务'));
      expect(zh.rulesOfficialCacheNote, contains('12 小时'));
      expect(zh.rulesOfficialRequestNoIds, contains('IP 地址'));
      expect(zh.rulesOfficialRequestNoIds, contains('Cookie'));
      expect(zh.rulesOfficialStorageNote, contains('不读取账单'));
      expect(zh.rulesOfficialStorageNote, contains('也不会发送'));
      expect(zh.rulesOfficialScopeNote, contains('10 个应用'));
      expect(zh.rulesOfficialScopeNote, contains('29 个场景'));
      expect(zh.rulesOfficialScopeNote, contains('38 条规则'));
      expect(zh.rulesOfficialScopeNote, contains('/rules-feed/v2/'));
      expect(en.rulesOfficialScopeNote, contains('10 apps'));
      expect(en.rulesOfficialScopeNote, contains('29 scenes'));
      expect(en.rulesOfficialScopeNote, contains('38 rules'));
      expect(en.rulesOfficialScopeNote, contains('/rules-feed/v2/'));
    });
  });
}

class _RecordingHttpClient implements HttpClient {
  final List<_RecordingRequest> requests = <_RecordingRequest>[];
  bool closed = false;

  @override
  Duration? connectionTimeout;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final request = _RecordingRequest(url);
    requests.add(request);
    return request;
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingRequest implements HttpClientRequest {
  _RecordingRequest(this.uri);

  @override
  final Uri uri;

  @override
  final String method = 'GET';

  @override
  bool followRedirects = true;

  final _RecordingHeaders _headers = _RecordingHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<HttpClientResponse> close() async => _FakeResponse();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingHeaders implements HttpHeaders {
  final Map<String, String> values = <String, String>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = '$value';
  }

  @override
  String? value(String name) => values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  @override
  int get statusCode => 200;

  @override
  int get contentLength => _body.length;

  final List<int> _body = <int>[123, 125];

  final _RecordingHeaders _headers = _RecordingHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable(<List<int>>[_body]).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
