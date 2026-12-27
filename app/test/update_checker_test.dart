// 更新检查纯逻辑回归：解析/比对/三态/节流/状态文件，全部用 fake transport，
// 不联网；唯一真实 socket 用例只连本机 loopback，验证 256KB 上限。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';
import 'package:rstar_flutter/src/update/update_state.dart';

import 'support/network_gate_test_support.dart';

class _FakeTransport implements UpdateTransport {
  _FakeTransport(this.onGet);

  final Future<UpdateHttpResponse> Function(
    Uri uri,
    Map<String, String> headers,
    bool followRedirects,
  )
  onGet;

  int calls = 0;
  final List<bool> followRedirectFlags = <bool>[];
  Map<String, String> lastHeaders = const <String, String>{};

  @override
  Future<UpdateHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = true,
  }) {
    calls++;
    followRedirectFlags.add(followRedirects);
    lastHeaders = headers;
    return onGet(uri, headers, followRedirects);
  }
}

class _ThrowingLoadStore extends UpdateStateStore {
  _ThrowingLoadStore(String dir)
    : super(directoryProvider: () async => Directory(dir));

  int saves = 0;

  @override
  Future<UpdateState> load() async => throw const NetworkDisabledException();

  @override
  Future<void> save(UpdateState state) async {
    saves++;
  }
}

class _FlakySaveStore extends UpdateStateStore {
  _FlakySaveStore(String dir, {required this.failOnSave})
    : super(directoryProvider: () async => Directory(dir));

  final int failOnSave;
  int saves = 0;

  @override
  Future<void> save(UpdateState state) async {
    saves++;
    if (saves == failOnSave) {
      throw const NetworkDisabledException();
    }
    await super.save(state);
  }
}

class _FlippingSaveStore extends UpdateStateStore {
  _FlippingSaveStore(String dir)
    : super(directoryProvider: () async => Directory(dir));

  bool _flipped = false;

  @override
  Future<void> save(UpdateState state) async {
    if (!_flipped) {
      _flipped = true;
      NetworkGate.instance.overrideForTest(enabled: false);
    }
    await super.save(state);
  }
}

const String _tag = 'v1.2.0';
const String _tagPath = '/SSRYLJRSS/rstar-jizhang/releases/tag/$_tag';
const int _baseMs = 1764000000000;

Uri get _probeUri => Uri.parse(kLatestReleaseProbeUrl);

bool _isProbe(Uri uri) =>
    uri.host == 'github.com' && uri.path.startsWith('/SSRYLJRSS');

UpdateHttpResponse _redirect(String location, {int status = 302}) =>
    UpdateHttpResponse(
      statusCode: status,
      headers: <String, String>{'location': location},
    );

Map<String, Object?> _releaseJson({
  String assetName = 'rstar-$_tag.apk',
  int? assetSize = 12345,
  String? notes = 'Fixes',
  String tagName = _tag,
}) => <String, Object?>{
  'tag_name': tagName,
  'body': notes,
  'assets': <Object?>[
    if (assetSize != null)
      <String, Object?>{'name': assetName, 'size': assetSize},
  ],
};

UpdateHttpResponse _apiOk(
  Map<String, Object?> json, {
  String contentType = 'application/json; charset=utf-8',
  String? etag,
}) => UpdateHttpResponse(
  statusCode: 200,
  headers: <String, String>{'content-type': contentType, 'etag': ?etag},
  body: jsonEncode(json),
);

_FakeTransport _happy({
  int probeStatus = 302,
  String location =
      'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/$_tag',
  UpdateHttpResponse? api,
}) => _FakeTransport((Uri uri, _, _) async {
  if (_isProbe(uri)) {
    return _redirect(location, status: probeStatus);
  }
  return api ?? _apiOk(_releaseJson());
});

/// 探针不可用、只能靠 API 发现 tag 的传输层（用于验证 API 失败原因）。
_FakeTransport _probeFailed(UpdateHttpResponse api) =>
    _FakeTransport((Uri uri, _, _) async {
      if (_isProbe(uri)) return const UpdateHttpResponse(statusCode: 404);
      return api;
    });

UpdateAvailable _available(UpdateResult? result) {
  expect(result, isA<UpdateAvailable>());
  return result! as UpdateAvailable;
}

void main() {
  late Directory tempDir;
  late UpdateStateStore store;

  setUp(() async {
    useNetworkGateForTest();
    tempDir = await Directory.systemTemp.createTemp('rstar-update-test-');
    store = UpdateStateStore(directoryProvider: () async => tempDir);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言
    }
  });

  UpdateChecker checkerFor(
    UpdateTransport transport, {
    String? localVersion = '1.1.0',
    int nowMs = _baseMs,
    DateTime? nowLocal,
  }) => UpdateChecker(
    transport: transport,
    stateStore: store,
    localVersionName: () async => localVersion,
    now: () => nowLocal ?? DateTime.fromMillisecondsSinceEpoch(nowMs),
  );

  int msOf(DateTime local) => local.millisecondsSinceEpoch;

  group('版本解析与比较', () {
    test('本地 versionName 按点分数字段解析（段数不固定）', () {
      expect(parseVersion('1.50')!.numbers, <int>[1, 50]);
      expect(parseVersion(' 12.34.56 ')!.numbers, <int>[12, 34, 56]);
      expect(parseVersion('1.2.3.4')!.numbers, <int>[1, 2, 3, 4]);
      for (final bad in <String?>[
        'v1.50',
        '1.2.x',
        'release-1.2.0',
        '1..2',
        '1.2.',
        '',
        null,
      ]) {
        expect(parseVersion(bad), isNull, reason: 'input=$bad');
      }
    });

    test('预发布后缀被解析，且低于同数字正式版', () {
      final beta = parseVersion('1.50-beta')!;
      expect(beta.numbers, <int>[1, 50]);
      expect(beta.isPreRelease, isTrue);
      expect(beta.display, '1.50-beta');
      expect(compareVersions(beta, parseVersion('1.50')!), lessThan(0));
    });

    test('远端 tag 允许前导 v，格式不认识则拒绝', () {
      expect(parseTagVersion('v1.50')!.numbers, <int>[1, 50]);
      expect(parseTagVersion('1.50')!.numbers, <int>[1, 50]);
      expect(parseTagVersion('v1.2.1')!.numbers, <int>[1, 2, 1]);
      expect(parseTagVersion('v1.50-beta')!.isPreRelease, isTrue);
      for (final bad in <String?>['release-1.2.0', 'v1.2.x', 'v', '', null]) {
        expect(parseTagVersion(bad), isNull, reason: 'input=$bad');
      }
    });

    test('版本比较按段数字，不是字符串比较', () {
      int cmp(String a, String b) =>
          compareVersions(parseVersion(a)!, parseVersion(b)!);
      expect(cmp('1.50', '1.2.1'), greaterThan(0));
      expect(cmp('1.10', '1.9'), greaterThan(0));
      expect(cmp('1.50', '1.50'), 0);
      expect(cmp('1.50', '1.50.0'), 0);
      expect(cmp('1.50-beta', '1.50'), lessThan(0));
      expect(cmp('1.50-alpha', '1.50-beta'), lessThan(0));
    });
  });

  group('重定向校验', () {
    test('绝对与相对 Location 都解析到同一 tag', () {
      final expected = Uri.parse(
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/$_tag',
      );
      expect(tagFromRedirect(_probeUri, expected.toString()), _tag);
      expect(tagFromRedirect(_probeUri, _tagPath), _tag);
      expect(
        tagFromRedirect(
          _probeUri,
          'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/v1.50',
        ),
        'v1.50',
      );
      expect(
        tagFromRedirect(
          _probeUri,
          'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/v1.50-beta',
        ),
        'v1.50-beta',
      );
    });

    test('非 github host / http / 非 443 端口 / 用户信息一律拒绝', () {
      final findings = <String?>[
        'https://evil.example.com$_tagPath',
        'http://github.com$_tagPath',
        'https://github.com:8443$_tagPath',
        'https://someone@github.com$_tagPath',
      ];
      for (final location in findings) {
        expect(
          tagFromRedirect(_probeUri, location),
          isNull,
          reason: 'location=$location',
        );
      }
    });

    test('路径不符、/releases 无 tag、坏 tag、超长 Location 一律拒绝', () {
      final findings = <String?>[
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases',
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases/latest',
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/v1.2.x',
        'https://github.com/other/repo/releases/tag/$_tag',
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/',
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/v1.2.0?x=1/../',
        '',
        null,
        'https://github.com/'
            '${List<String>.filled(kMaxRedirectLocationLength + 1, 'a').join()}',
      ];
      for (final location in findings) {
        expect(
          tagFromRedirect(_probeUri, location),
          isNull,
          reason: 'location=$location',
        );
      }
    });
  });

  group('三态判定', () {
    test('探针 → API → 有新版本（版本/大小/说明/常量 URL）', () async {
      final result = await checkerFor(_happy()).check();
      final available = _available(result);
      expect(available.version, '1.2.0');
      expect(available.tag, _tag);
      expect(available.sizeBytes, 12345);
      expect(available.notes, 'Fixes');
      expect(available.url, kReleasePageUrl);
    });

    for (final status in <int>[301, 302, 303, 307, 308]) {
      test('接受重定向状态 $status', () async {
        final result = await checkerFor(_happy(probeStatus: status)).check();
        expect(_available(result).version, '1.2.0');
      });
    }

    test('相对 Location 也能判定', () async {
      final result = await checkerFor(_happy(location: _tagPath)).check();
      expect(_available(result).sizeBytes, 12345);
    });

    test('探针不跟随重定向', () async {
      final transport = _happy();
      await checkerFor(transport).check();
      expect(transport.followRedirectFlags.first, isFalse);
    });

    test('不可信的探针 Location 不采信，API tag_name 兜底仍可判定', () async {
      final locations = <String>[
        'https://evil.example.com$_tagPath',
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases',
        'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/v1.2.x',
      ];
      for (final location in locations) {
        final transport = _happy(location: location);
        // 手动检查：同一条测试里连续失败会命中自动重试静默期。
        final result = await checkerFor(transport).check(manual: true);
        expect(_available(result).tag, _tag, reason: location);
      }
    });

    test('探针镜像的带前缀 Location 可按直连规则采信', () async {
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (uri.host == 'github.com') {
          throw const SocketException('direct blocked');
        }
        if (uri.host == 'gh-proxy.com' &&
            uri.path.contains('/releases/latest')) {
          return _redirect('https://gh-proxy.com/https://github.com$_tagPath');
        }
        return _apiOk(_releaseJson());
      });
      final result = await checkerFor(transport).check(manual: true);
      expect(_available(result).version, '1.2.0');
    });

    test('探针 200 门户页视为响应异常', () async {
      final transport = _FakeTransport(
        (Uri uri, _, _) async => const UpdateHttpResponse(
          statusCode: 200,
          headers: <String, String>{'content-type': 'text/html'},
          body: '<html>login</html>',
        ),
      );
      final result = await checkerFor(transport).check();
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });

    test('探针 404 视为响应异常', () async {
      final transport = _FakeTransport(
        (Uri uri, _, _) async => const UpdateHttpResponse(statusCode: 404),
      );
      final result = await checkerFor(transport).check();
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });

    for (final local in <String?>['banana', '1.2.x', '', null]) {
      test('本地版本无法解析（$local）→ 无法确定且不联网', () async {
        final transport = _happy();
        final result = await checkerFor(transport, localVersion: local).check();
        expect(
          (result! as UpdateUnknown).reason,
          UpdateUnknownReason.versionUnknown,
        );
        expect(transport.calls, 0);
      });
    }

    test('本地版本更高 → 已是最新且不请求 API', () async {
      final transport = _happy();
      final result = await checkerFor(transport, localVersion: '1.3.0').check();
      expect(result, isA<UpToDate>());
      expect(transport.calls, 1);
    });

    test('远端与本地相同 → 已是最新', () async {
      final transport = _happy();
      final result = await checkerFor(transport, localVersion: '1.2.0').check();
      expect(result, isA<UpToDate>());
      expect(transport.calls, 1);
    });

    test('远端版本低于本地 → 已是最新，不提示更新', () async {
      // 本地 1.50（两段）高于远端 v1.2.1；字符串比较会误判 1.50 < 1.2.1。
      final transport = _happy(location: _tagPath.replaceFirst(_tag, 'v1.2.1'));
      final result = await checkerFor(transport, localVersion: '1.50').check();
      expect(result, isA<UpToDate>());
      expect(result, isNot(isA<UpdateAvailable>()));
    });

    test('两段/三段数字按段比较：1.9 → 远端 1.10 提示更新', () async {
      final transport = _happy(location: _tagPath.replaceFirst(_tag, 'v1.10'));
      final result = await checkerFor(transport, localVersion: '1.9').check();
      expect(_available(result).version, '1.10');
    });

    test('远端 tag 格式不认识 → 无法确定，绝不提示更新', () async {
      final transport = _happy(
        location: _tagPath.replaceFirst(_tag, 'nightly'),
        api: _apiOk(_releaseJson(tagName: 'nightly')),
      );
      final result = await checkerFor(transport).check();
      expect(result, isA<UpdateUnknown>());
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
      expect(result, isNot(isA<UpdateAvailable>()));
    });

    test('用户忽略的版本不再提示，结果带上被忽略的版本号', () async {
      await store.save(const UpdateState(skippedVersion: '1.2.0'));
      final transport = _happy();
      final result = await checkerFor(transport).check(manual: true);
      expect(result, isA<UpToDate>());
      expect((result! as UpToDate).skippedVersion, '1.2.0');
      expect(transport.calls, 1);
    });
  });

  group('镜像降级', () {
    _FakeTransport directBlocked({
      required UpdateHttpResponse Function(Uri uri) mirror,
    }) => _FakeTransport((Uri uri, _, _) async {
      if (uri.host == 'github.com' || uri.host == 'api.github.com') {
        throw const SocketException('direct blocked');
      }
      return mirror(uri);
    });

    bool isMirrorApi(Uri uri) => uri.path.contains('api.github.com');

    test('直连失败 → 镜像 API 成功判定有新版本', () async {
      final transport = directBlocked(
        mirror: (Uri uri) => isMirrorApi(uri)
            ? _apiOk(_releaseJson())
            : const UpdateHttpResponse(
                statusCode: 200,
                headers: <String, String>{'content-type': 'text/html'},
                body: '<html>proxy landing</html>',
              ),
      );
      final available = _available(
        await checkerFor(transport, localVersion: '1.1.0').check(manual: true),
      );
      expect(available.version, '1.2.0');
      expect(available.sizeBytes, 12345);
    });

    test('直连与镜像都失败 → 无法确定（网络不可用）', () async {
      final transport = _FakeTransport(
        (Uri uri, _, _) async => throw const SocketException('all blocked'),
      );
      final result = await checkerFor(transport).check(manual: true);
      expect((result! as UpdateUnknown).reason, UpdateUnknownReason.network);
    });

    test('镜像返回垃圾数据 → 无法确定（响应异常）', () async {
      final transport = directBlocked(
        mirror: (Uri uri) => isMirrorApi(uri)
            ? const UpdateHttpResponse(
                statusCode: 200,
                headers: <String, String>{'content-type': 'text/html'},
                body: '<html>not json</html>',
              )
            : const UpdateHttpResponse(statusCode: 200),
      );
      final result = await checkerFor(transport).check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });

    test('探针正常但 API 直连失败 → 镜像补详情', () async {
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (uri.host == 'github.com') {
          return _redirect('https://github.com$_tagPath');
        }
        if (uri.host == 'api.github.com') {
          throw const SocketException('api blocked');
        }
        if (isMirrorApi(uri)) return _apiOk(_releaseJson());
        return const UpdateHttpResponse(statusCode: 200);
      });
      final available = _available(
        await checkerFor(transport).check(manual: true),
      );
      expect(available.sizeBytes, 12345);
      expect(available.notes, 'Fixes');
    });
  });

  group('API 细节', () {
    test('资产缺失/大小为 0 → 仍有新版本，但 sizeBytes 为 null', () async {
      for (final sizes in <int?>[null, 0]) {
        final transport = _happy(api: _apiOk(_releaseJson(assetSize: sizes)));
        final available = _available(
          await checkerFor(transport).check(manual: true),
        );
        expect(available.sizeBytes, isNull, reason: 'size=$sizes');
      }
    });

    test('资产名必须严格是 rstar-<tag>.apk', () async {
      final transport = _happy(
        api: _apiOk(_releaseJson(assetName: 'rstar-1.2.0.apk')),
      );
      final available = _available(await checkerFor(transport).check());
      expect(available.sizeBytes, isNull);
    });

    test('304 且没有已知新版本 → 不发 If-None-Match，也不降级为已是最新', () async {
      // 探针已经证明远端 tag（v1.2.0）高于本地（1.1.0）；只有 ETag 而没有
      // 已知新版本缓存时不发条件请求（否则只能拿到一个没有详情的 304）。
      await store.save(const UpdateState(etag: '"abc123"'));
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) return _redirect('https://github.com$_tagPath');
        return const UpdateHttpResponse(statusCode: 304);
      });
      final available = _available(await checkerFor(transport).check());
      expect(available.tag, _tag);
      expect(available.version, '1.2.0');
      expect(available.sizeBytes, isNull);
      expect(available.notes, isNull);
      expect(transport.lastHeaders['if-none-match'], isNull);
    });

    test('有 ETag 但没有已知新版本 → 正常请求 200 补齐大小与说明', () async {
      await store.save(const UpdateState(etag: '"abc123"'));
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) return _redirect('https://github.com$_tagPath');
        return _apiOk(
          _releaseJson(assetSize: 12345, notes: 'Fixes'),
          etag: '"v2"',
        );
      });
      final available = _available(await checkerFor(transport).check());
      expect(available.sizeBytes, 12345);
      expect(available.notes, 'Fixes');
      expect(transport.lastHeaders['if-none-match'], isNull);
      expect((await store.load()).etag, '"v2"');
    });

    test('304 且状态里已知新版本 → 沿用缓存的大小与说明', () async {
      await store.save(
        const UpdateState(
          etag: '"abc123"',
          knownAvailableTag: _tag,
          knownAvailableSizeBytes: 12345,
          knownAvailableNotes: 'Fixes',
        ),
      );
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) return _redirect('https://github.com$_tagPath');
        return const UpdateHttpResponse(statusCode: 304);
      });
      final available = _available(await checkerFor(transport).check());
      expect(available.tag, _tag);
      expect(available.sizeBytes, 12345);
      expect(available.notes, 'Fixes');
    });

    test('200 后缓存新版本信息，后续 304 仍返回 Available', () async {
      var apiCalls = 0;
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) return _redirect('https://github.com$_tagPath');
        apiCalls++;
        if (apiCalls == 1) {
          return _apiOk(
            _releaseJson(assetSize: 12345, notes: 'Fixes'),
            etag: '"v1"',
          );
        }
        return const UpdateHttpResponse(statusCode: 304);
      });

      final first = _available(await checkerFor(transport).check(manual: true));
      expect(first.sizeBytes, 12345);
      final saved = await store.load();
      expect(saved.knownAvailableTag, _tag);
      expect(saved.knownAvailableSizeBytes, 12345);
      expect(saved.knownAvailableNotes, 'Fixes');

      final second = _available(
        await checkerFor(transport, nowMs: _baseMs + 10000).check(manual: true),
      );
      expect(second.tag, _tag);
      expect(second.sizeBytes, 12345);
      expect(second.notes, 'Fixes');
      expect(transport.lastHeaders['if-none-match'], '"v1"');
    });

    test('已是最新时清空旧的新版本缓存', () async {
      await store.save(
        const UpdateState(
          knownAvailableTag: _tag,
          knownAvailableSizeBytes: 12345,
          knownAvailableNotes: 'Fixes',
        ),
      );
      final transport = _happy();
      final result = await checkerFor(transport, localVersion: '1.3.0').check();
      expect(result, isA<UpToDate>());
      final state = await store.load();
      expect(state.knownAvailableTag, '');
      expect(state.knownAvailableSizeBytes, isNull);
      expect(state.knownAvailableNotes, isNull);
    });

    test('探针不可用 + 403 且 x-ratelimit-remaining=0 → 限流', () async {
      final transport = _probeFailed(
        const UpdateHttpResponse(
          statusCode: 403,
          headers: <String, String>{'x-ratelimit-remaining': '0'},
        ),
      );
      final result = await checkerFor(transport).check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.rateLimited,
      );
    });

    test('探针不可用 + 403 非限流 → 响应异常', () async {
      final transport = _probeFailed(
        const UpdateHttpResponse(
          statusCode: 403,
          headers: <String, String>{'x-ratelimit-remaining': '12'},
        ),
      );
      final result = await checkerFor(transport).check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });

    test('探针不可用 + 429 → 限流', () async {
      final transport = _probeFailed(const UpdateHttpResponse(statusCode: 429));
      final result = await checkerFor(transport).check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.rateLimited,
      );
    });

    test('探针不可用 + API 内容非 JSON → 响应异常', () async {
      final responses = <UpdateHttpResponse>[
        _apiOk(_releaseJson(), contentType: 'text/html'),
        const UpdateHttpResponse(
          statusCode: 200,
          headers: <String, String>{'content-type': 'application/json'},
          body: '[]',
        ),
      ];
      for (final api in responses) {
        final transport = _probeFailed(api);
        final result = await checkerFor(transport).check(manual: true);
        expect(
          (result! as UpdateUnknown).reason,
          UpdateUnknownReason.badResponse,
        );
      }
    });

    test('探针不可用 + API JSON 结构坏 → 响应异常', () async {
      final transport = _probeFailed(
        const UpdateHttpResponse(
          statusCode: 200,
          headers: <String, String>{'content-type': 'application/json'},
          body: '{not json',
        ),
      );
      final result = await checkerFor(transport).check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });

    test('探针不可用 + API 5xx → 响应异常', () async {
      final transport = _probeFailed(const UpdateHttpResponse(statusCode: 500));
      final result = await checkerFor(transport).check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });

    test('成功检查保存 ETag 并回传', () async {
      final transport = _happy(api: _apiOk(_releaseJson(), etag: '"v1"'));
      await checkerFor(transport).check();
      expect((await store.load()).etag, '"v1"');
    });
  });

  group('探针成功、详情失败', () {
    test('详情 API 失败仍返回有新版本，并推进检查点', () async {
      final now = DateTime(2026, 12, 14, 10);
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) return _redirect('https://github.com$_tagPath');
        throw const SocketException('api blocked');
      });
      final available = _available(
        await checkerFor(transport, nowLocal: now).check(),
      );
      expect(available.version, '1.2.0');
      expect(available.sizeBytes, isNull);
      expect(available.notes, isNull);
      final state = await store.load();
      expect(state.lastCheckMs, msOf(now));
      expect(state.pendingPromptVersion, '1.2.0');
    });

    test('详情失败但有同 tag 缓存 → 沿用大小与说明', () async {
      await store.save(
        const UpdateState(
          knownAvailableTag: _tag,
          knownAvailableSizeBytes: 12345,
          knownAvailableNotes: 'Fixes',
        ),
      );
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) return _redirect('https://github.com$_tagPath');
        throw const SocketException('api blocked');
      });
      final available = _available(
        await checkerFor(transport).check(manual: true),
      );
      expect(available.sizeBytes, 12345);
      expect(available.notes, 'Fixes');
    });
  });

  group('待投递提示与忽略', () {
    test('自动检查到新版本写 pending_prompt_version', () async {
      await checkerFor(_happy()).check();
      expect((await store.load()).pendingPromptVersion, '1.2.0');
    });

    test('自动检查已是最新清空 pending', () async {
      await store.save(const UpdateState(pendingPromptVersion: '1.1.0'));
      await checkerFor(_happy(), localVersion: '1.3.0').check();
      expect((await store.load()).pendingPromptVersion, '');
    });

    test('手动检查不写 pending（由关于页自己展示）', () async {
      await checkerFor(_happy()).check(manual: true);
      expect((await store.load()).pendingPromptVersion, '');
    });

    test('手动检查开始时清掉旧的 pending', () async {
      await store.save(const UpdateState(pendingPromptVersion: '1.0.0'));
      await checkerFor(_happy()).check(manual: true);
      expect((await store.load()).pendingPromptVersion, '');
    });

    test('忽略版本清空 pending，并让手动检查给出被忽略的版本号', () async {
      final checker = checkerFor(_happy());
      await checker.skipVersion('1.2.0');
      expect((await store.load()).pendingPromptVersion, '');

      final result = await checkerFor(_happy()).check(manual: true);
      expect(result, isA<UpToDate>());
      expect((result! as UpToDate).skippedVersion, '1.2.0');
    });

    test('忽略后出现更高版本重新提示', () async {
      await store.save(const UpdateState(skippedVersion: '1.1.0'));
      final transport = _happy();
      final result = await checkerFor(transport).check(manual: true);
      expect(_available(result).version, '1.2.0');
    });

    test('clearPendingPrompt 只清提示，不动 last_check_ms', () async {
      await store.save(
        UpdateState(
          lastCheckMs: msOf(DateTime(2026, 12, 14, 10)),
          pendingPromptVersion: '1.2.0',
        ),
      );
      await checkerFor(_happy()).clearPendingPrompt();
      final state = await store.load();
      expect(state.pendingPromptVersion, '');
      expect(state.lastCheckMs, msOf(DateTime(2026, 12, 14, 10)));
    });

    test('setAutoCheck 关闭清 pending，开启保留开关值', () async {
      await store.save(const UpdateState(pendingPromptVersion: '1.2.0'));
      final checker = checkerFor(_happy());
      await checker.setAutoCheck(false);
      var state = await store.load();
      expect(state.autoCheck, isFalse);
      expect(state.pendingPromptVersion, '');

      await checker.setAutoCheck(true);
      state = await store.load();
      expect(state.autoCheck, isTrue);
    });
  });

  group('异常归并', () {
    Future<UpdateResult?> runWithProbeError(Object error) {
      final transport = _FakeTransport((Uri uri, _, _) async => throw error);
      return checkerFor(transport).check(manual: true);
    }

    test('SocketException / HandshakeException / HttpException / TimeoutException → 网络不可用', () async {
      final errors = <Object>[
        SocketException('offline'),
        HandshakeException('tls'),
        HttpException('broken'),
        TimeoutException('slow'),
      ];
      for (final error in errors) {
        final result = await runWithProbeError(error);
        expect(
          (result! as UpdateUnknown).reason,
          UpdateUnknownReason.network,
          reason: '$error',
        );
      }
    });

    test('FormatException → 响应异常', () async {
      final result = await runWithProbeError(FormatException('bad'));
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.badResponse,
      );
    });
  });

  group('检查点节流与时钟', () {
    test('同一检查点内再打开不查（15:00 / 09:05 已查）', () async {
      final now = DateTime(2026, 12, 14, 15);
      await store.save(
        UpdateState(lastCheckMs: msOf(DateTime(2026, 12, 14, 9, 5))),
      );
      final transport = _happy();
      final result = await checkerFor(transport, nowLocal: now).check();
      expect(result, isNull);
      expect(transport.calls, 0);
    });

    test('16:05 打开补查 16:00 检查点', () async {
      final now = DateTime(2026, 12, 14, 16, 5);
      await store.save(
        UpdateState(lastCheckMs: msOf(DateTime(2026, 12, 14, 9, 5))),
      );
      final transport = _happy();
      expect(
        await checkerFor(transport, nowLocal: now).check(),
        isA<UpdateAvailable>(),
      );
      expect(transport.calls, 2);
    });

    test('21:00 两个点都错过只补最近一个（只查一轮）', () async {
      final now = DateTime(2026, 12, 14, 21);
      await store.save(
        UpdateState(lastCheckMs: msOf(DateTime(2026, 12, 13, 16, 5))),
      );
      final transport = _happy();
      expect(
        await checkerFor(transport, nowLocal: now).check(),
        isA<UpdateAvailable>(),
      );
      expect(transport.calls, 2);
      expect((await store.load()).lastCheckMs, msOf(now));
    });

    test('午夜 00:30：昨天 09:05 查过 → 补昨天 16:00', () async {
      final now = DateTime(2026, 12, 14, 0, 30);
      await store.save(
        UpdateState(lastCheckMs: msOf(DateTime(2026, 12, 13, 9, 5))),
      );
      final transport = _happy();
      expect(
        await checkerFor(transport, nowLocal: now).check(),
        isA<UpdateAvailable>(),
      );
      expect((await store.load()).lastCheckMs, msOf(now));
    });

    test('午夜 00:30：昨天 16:05 查过 → 不查', () async {
      final now = DateTime(2026, 12, 14, 0, 30);
      await store.save(
        UpdateState(lastCheckMs: msOf(DateTime(2026, 12, 13, 16, 5))),
      );
      final transport = _happy();
      expect(await checkerFor(transport, nowLocal: now).check(), isNull);
      expect(transport.calls, 0);
    });

    test('手动检查绕过检查点', () async {
      final now = DateTime(2026, 12, 14, 10);
      await store.save(
        UpdateState(lastCheckMs: msOf(DateTime(2026, 12, 14, 9, 5))),
      );
      final transport = _happy();
      expect(
        await checkerFor(transport, nowLocal: now).check(manual: true),
        isA<UpdateAvailable>(),
      );
    });

    test('手动成功推进检查点，随后自动路径不再查', () async {
      final now = DateTime(2026, 12, 14, 9, 30);
      final transport = _happy();
      final checker = checkerFor(transport, nowLocal: now);
      expect(await checker.check(manual: true), isA<UpdateAvailable>());
      expect((await store.load()).lastCheckMs, msOf(now));

      final autoTransport = _happy();
      expect(
        await checkerFor(
          autoTransport,
          nowLocal: DateTime(2026, 12, 14, 15),
        ).check(),
        isNull,
      );
      expect(autoTransport.calls, 0);
    });

    test('确定失败后 10 分钟内自动路径不再重试', () async {
      final now = DateTime(2026, 12, 14, 10);
      await store.save(
        UpdateState(lastAttemptMs: msOf(DateTime(2026, 12, 14, 9, 59))),
      );
      final transport = _happy();
      expect(await checkerFor(transport, nowLocal: now).check(), isNull);
      expect(transport.calls, 0);

      final laterTransport = _happy();
      final later = checkerFor(
        laterTransport,
        nowLocal: DateTime(2026, 12, 14, 10, 11),
      );
      expect(await later.check(), isA<UpdateAvailable>());
    });

    test('时钟回拨超过 1 小时视为记录不可信，补查一次', () async {
      final now = DateTime(2026, 12, 14, 10);
      await store.save(UpdateState(lastCheckMs: msOf(now) + 2 * 3600000));
      final transport = _happy();
      expect(
        await checkerFor(transport, nowLocal: now).check(),
        isA<UpdateAvailable>(),
      );
      expect((await store.load()).lastCheckMs, msOf(now));
    });

    test('时钟回拨小于容差：按检查点比较，不来回重查', () async {
      final now = DateTime(2026, 12, 14, 10);
      await store.save(UpdateState(lastCheckMs: msOf(now) + 10 * 60000));
      final transport = _happy();
      expect(await checkerFor(transport, nowLocal: now).check(), isNull);
      expect(transport.calls, 0);
    });

    test('auto_check=false 时自动路径不检查，手动仍可用', () async {
      await store.save(const UpdateState(autoCheck: false));
      final autoTransport = _happy();
      expect(await checkerFor(autoTransport).check(), isNull);
      expect(autoTransport.calls, 0);

      final manualTransport = _happy();
      expect(
        await checkerFor(manualTransport).check(manual: true),
        isA<UpdateAvailable>(),
      );
    });

    test('auto_check 缺省为开（无状态文件也自动检查）', () async {
      final transport = _happy();
      expect(await checkerFor(transport).check(), isA<UpdateAvailable>());
      expect(transport.calls, 2);
    });

    test('连续两次手动检查在 5s 内只发一轮请求', () async {
      final transport = _happy();
      final checker = checkerFor(transport);
      expect(await checker.check(manual: true), isA<UpdateAvailable>());
      expect(await checker.check(manual: true), isNull);
      expect(transport.calls, 2);
    });

    test('并发的进行中请求共享同一个 Future', () async {
      final gate = Completer<void>();
      final transport = _FakeTransport((Uri uri, _, _) async {
        if (_isProbe(uri)) {
          await gate.future;
          return _redirect('https://github.com$_tagPath');
        }
        return _apiOk(_releaseJson());
      });
      final checker = checkerFor(transport);
      final first = checker.check(manual: true);
      final second = checker.check(manual: true);
      gate.complete();
      final results = await Future.wait(<Future<UpdateResult?>>[first, second]);
      expect(identical(results[0], results[1]), isTrue);
      expect(transport.calls, 2);
    });
  });

  group('联网总开关翻转与快照恢复（ADR-0091）', () {
    test('入口关闭：check 顶部 guard 抛 NetworkDisabledException，零请求/零写入', () async {
      await store.save(
        const UpdateState(lastCheckMs: 111, pendingPromptVersion: '1.2.0'),
      );
      NetworkGate.instance.overrideForTest(enabled: false);
      final transport = _happy();
      await expectLater(
        checkerFor(transport).check(),
        throwsA(isA<NetworkDisabledException>()),
      );
      expect(transport.calls, 0);
      final state = await store.load();
      expect(state.lastCheckMs, 111);
      expect(state.pendingPromptVersion, '1.2.0');
    });

    test('transport 返回后翻转：返回 networkDisabled，不写状态/不推进 lastCheckMs', () async {
      await store.save(
        const UpdateState(lastCheckMs: 111, pendingPromptVersion: '1.2.0'),
      );
      final transport = _FakeTransport((Uri uri, _, _) async {
        NetworkGate.instance.overrideForTest(enabled: false);
        return _redirect('https://github.com$_tagPath');
      });
      final result = await checkerFor(transport).check();
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.networkDisabled,
      );
      final state = await store.load();
      expect(state.lastCheckMs, 111);
      expect(state.lastAttemptMs, 0);
      expect(state.pendingPromptVersion, '1.2.0');
    });

    test('本地版本读取期间翻转：返回 networkDisabled 且不写盘', () async {
      await store.save(const UpdateState(lastCheckMs: 111));
      final transport = _happy();
      final checker = UpdateChecker(
        transport: transport,
        stateStore: store,
        localVersionName: () async {
          NetworkGate.instance.overrideForTest(enabled: false);
          return '1.1.0';
        },
        now: () => DateTime.fromMillisecondsSinceEpoch(_baseMs),
      );
      final result = await checker.check();
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.networkDisabled,
      );
      expect(transport.calls, 0);
      final state = await store.load();
      expect(state.lastCheckMs, 111);
      expect(state.lastAttemptMs, 0);
    });

    test(
      'fetch 抛 NetworkDisabledException：返回 networkDisabled，不写 lastAttemptMs',
      () async {
        await store.save(
          const UpdateState(lastCheckMs: 111, pendingPromptVersion: '1.2.0'),
        );
        final transport = _FakeTransport(
          (Uri uri, _, _) async => throw const NetworkDisabledException(),
        );
        final result = await checkerFor(transport).check();
        expect(
          (result! as UpdateUnknown).reason,
          UpdateUnknownReason.networkDisabled,
        );
        final state = await store.load();
        expect(state.lastCheckMs, 111);
        expect(state.lastAttemptMs, 0);
        expect(state.pendingPromptVersion, '1.2.0');
      },
    );

    test(
      'store.load 抛 NetworkDisabledException：返回 networkDisabled，无保存',
      () async {
        final throwing = _ThrowingLoadStore(tempDir.path);
        final transport = _happy();
        final checker = UpdateChecker(
          transport: transport,
          stateStore: throwing,
          localVersionName: () async => '1.1.0',
        );
        final result = await checker.check(manual: true);
        expect(
          (result! as UpdateUnknown).reason,
          UpdateUnknownReason.networkDisabled,
        );
        expect(transport.calls, 0);
        expect(throwing.saves, 0);
      },
    );

    test(
      '手动清盘 save 抛 NetworkDisabledException：恢复 pendingPromptVersion 快照',
      () async {
        await store.save(
          const UpdateState(lastCheckMs: 111, pendingPromptVersion: '1.2.0'),
        );
        final flaky = _FlakySaveStore(tempDir.path, failOnSave: 1);
        final transport = _happy();
        final checker = UpdateChecker(
          transport: transport,
          stateStore: flaky,
          localVersionName: () async => '1.1.0',
        );
        final result = await checker.check(manual: true);
        expect(
          (result! as UpdateUnknown).reason,
          UpdateUnknownReason.networkDisabled,
        );
        expect(flaky.saves, 2);
        final restored = await store.load();
        expect(restored.pendingPromptVersion, '1.2.0');
        expect(restored.lastCheckMs, 111);
        expect(restored.lastAttemptMs, 0);
        expect(transport.calls, 0);
      },
    );

    test('手动清盘后翻转：恢复 pendingPromptVersion 快照且不写 lastCheckMs', () async {
      await store.save(
        const UpdateState(lastCheckMs: 111, pendingPromptVersion: '1.2.0'),
      );
      final flipping = _FlippingSaveStore(tempDir.path);
      final transport = _happy();
      final checker = UpdateChecker(
        transport: transport,
        stateStore: flipping,
        localVersionName: () async => '1.1.0',
      );
      final result = await checker.check(manual: true);
      expect(
        (result! as UpdateUnknown).reason,
        UpdateUnknownReason.networkDisabled,
      );
      final restored = await store.load();
      expect(restored.pendingPromptVersion, '1.2.0');
      expect(restored.lastCheckMs, 111);
      expect(restored.lastAttemptMs, 0);
      expect(transport.calls, 0);
    });
  });

  group('状态文件', () {
    test('成功检查写 last_check_ms', () async {
      final transport = _happy();
      await checkerFor(transport).check();
      final state = await store.load();
      expect(state.lastCheckMs, _baseMs);
      expect(state.lastAttemptMs, 0);
    });

    test('确定失败写 last_attempt_ms，不覆盖 last_check_ms', () async {
      await store.save(const UpdateState(lastCheckMs: 123));
      final transport = _FakeTransport(
        (Uri uri, _, _) async => throw SocketException('offline'),
      );
      await checkerFor(transport).check(manual: true);
      final state = await store.load();
      expect(state.lastCheckMs, 123);
      expect(state.lastAttemptMs, _baseMs);
    });

    test('旧 JSON 没有 pending 字段也能读（回落空串）', () {
      final state = UpdateState.fromJson(<String, Object?>{
        'last_check_ms': 123,
      });
      expect(state.lastCheckMs, 123);
      expect(state.pendingPromptVersion, '');
    });

    test('pending_prompt_version 往返持久化，坏类型回落空串', () async {
      await store.save(const UpdateState(pendingPromptVersion: '1.2.0'));
      expect((await store.load()).pendingPromptVersion, '1.2.0');
      expect(
        UpdateState.fromJson(<String, Object?>{'pending_prompt_version': 3})
            .pendingPromptVersion,
        '',
      );
    });

    test('状态文件损坏回落默认值，不抛异常', () async {
      await File('${tempDir.path}/$kUpdateStateFileName')
          .writeAsString('{oops');
      expect(await store.load(), isA<UpdateState>());
      final transport = _happy();
      expect(await checkerFor(transport).check(), isA<UpdateAvailable>());
    });

    test('skipVersion 持久化并抑制同版本提示', () async {
      final checker = checkerFor(_happy());
      await checker.skipVersion('1.2.0');
      expect((await store.load()).skippedVersion, '1.2.0');
      final transport = _happy();
      final result = await checkerFor(transport).check(manual: true);
      expect(result, isA<UpToDate>());
    });

    test('已知新版本缓存可持久化，坏类型回落默认值', () async {
      await store.save(
        const UpdateState(
          knownAvailableTag: 'v1.2.0',
          knownAvailableSizeBytes: 12345,
          knownAvailableNotes: 'Fixes',
        ),
      );
      final loaded = await store.load();
      expect(loaded.knownAvailableTag, 'v1.2.0');
      expect(loaded.knownAvailableSizeBytes, 12345);
      expect(loaded.knownAvailableNotes, 'Fixes');

      final parsed = UpdateState.fromJson(<String, Object?>{
        'known_available_tag': 3,
        'known_available_size': 'x',
        'known_available_notes': 7,
      });
      expect(parsed.knownAvailableTag, '');
      expect(parsed.knownAvailableSizeBytes, isNull);
      expect(parsed.knownAvailableNotes, isNull);
    });

    test('缓存的 Release 说明按上限截断', () async {
      final longNotes = 'x' * (kMaxKnownAvailableNotesChars + 100);
      await store.save(UpdateState(knownAvailableNotes: longNotes));
      final loaded = await store.load();
      expect(loaded.knownAvailableNotes?.length, kMaxKnownAvailableNotesChars);
    });
  });

  group('HttpUpdateTransport 体积上限', () {
    test('Content-Length 超过 256KB 直接失败', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((HttpRequest request) {
        request.response.contentLength = kMaxUpdateResponseBytes + 1;
        try {
          request.response.add(
            List<int>.filled(kMaxUpdateResponseBytes + 1, 0x20),
          );
        } catch (_) {
          // 客户端可能已按 Content-Length 判定超限并断开
        }
        request.response.close().catchError((_) {});
      });
      const transport = HttpUpdateTransport();
      await expectLater(
        transport.get(
          Uri.parse('http://127.0.0.1:${server.port}/'),
          headers: const <String, String>{},
        ),
        throwsA(isA<UpdateTransportException>()),
      );
    });
  });

  test('sanitizeReleaseNotes 去 Markdown 并截断 800 字', () {
    const raw = '''
# Title
- [link](https://example.com) and `code`
**bold** and ![img](x.png)
''';
    final cleaned = sanitizeReleaseNotes(raw);
    expect(cleaned.contains('#'), isFalse);
    expect(cleaned.contains('](http'), isFalse);
    expect(cleaned.contains('**'), isFalse);
    expect(cleaned.contains('Title'), isTrue);
    expect(cleaned.contains('link'), isTrue);
    expect(
      sanitizeReleaseNotes(List<String>.filled(1200, 'a').join()).length,
      800,
    );
  });
}
