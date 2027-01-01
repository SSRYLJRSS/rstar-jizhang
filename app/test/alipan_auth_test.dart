// 阿里云盘登录持久性单测：单飞刷新、401 重试、invalid_grant、原子落库、重启。
//
// 全部用内存配置 + 假传输层；不联网、不读真实凭据。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';

import 'support/network_gate_test_support.dart';

class _FailingSetSecretStore implements SecureSecretStore {
  _FailingSetSecretStore(this.values);

  final Map<String, String> values;
  final List<String> ops = <String>[];

  @override
  Future<SecureSecretStatus> status(String slot) async {
    ops.add('status:$slot');
    return SecureSecretStatus(has: values.containsKey(slot));
  }

  @override
  Future<String?> get(String slot) async {
    ops.add('get:$slot');
    return values[slot];
  }

  @override
  Future<bool> set(String slot, String value) async {
    ops.add('set:$slot');
    return false;
  }

  @override
  Future<bool> clear(String slot) async {
    ops.add('clear:$slot');
    values.remove(slot);
    return true;
  }
}

class _FakeTransport implements AlipanTransport {
  _FakeTransport(this.onPost);

  final Future<Map<String, dynamic>> Function(
    String path,
    Map<String, dynamic> body,
  )
  onPost;
  int tokenCalls = 0;
  int apiCalls = 0;

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) {
    if (path.endsWith('/oauth/access_token')) {
      tokenCalls++;
    } else {
      apiCalls++;
    }
    return onPost(path, body);
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

void main() {
  const now = 1700000000000;
  late Map<String, String> configs;

  Map<String, dynamic> tokenResponse({
    String access = 'a2',
    String refresh = 'r2',
  }) => <String, dynamic>{
    'access_token': access,
    'refresh_token': refresh,
    'expires_in': 7200,
  };

  Map<String, dynamic> storedTokens() {
    final raw = AlipanClient.debugSecrets![SecureSecretSlots.alipanToken];
    expect(raw, isNotNull);
    return jsonDecode(raw!) as Map<String, dynamic>;
  }

  setUp(() {
    useNetworkGateForTest();
    AlipanClient.resetAuthDebugForTest();
    SecureSecrets.resetForTest();
    AlipanClient.debugSecrets = <String, String>{};
    configs = <String, String>{
      kAlipanClientId: 'cid',
      kAlipanClientSecret: 'sec',
      kAlipanAccessToken: '',
      kAlipanRefreshToken: 'r1',
      kAlipanExpiresMs: '0',
    };
    AlipanClient.debugConfigs = configs;
    AlipanClient.debugNowMs = () => now;
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    SecureSecrets.resetForTest();
  });

  test('并发刷新只发一次 refresh_token 请求', () async {
    final transport = _FakeTransport((path, body) async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      return tokenResponse();
    });
    AlipanClient.debugTransport = transport;

    final tokens = await Future.wait(<Future<String>>[
      for (var i = 0; i < 6; i++) AlipanClient.accessTokenForTest(),
    ]);

    expect(transport.tokenCalls, 1);
    expect(tokens.toSet(), <String>{'a2'});
    final bundle = storedTokens();
    expect(bundle['access'], 'a2');
    expect(bundle['refresh'], 'r2');
    expect(bundle['needs_reauth'], isFalse);
    expect(configs[kAlipanAccessToken], isEmpty);
    expect(configs[kAlipanRefreshToken], isEmpty);
  });

  test('clearAuthSession 两项独立 best-effort：第一项写失败仍清 verifier 并抛出', () async {
    configs[kAlipanAuthState] = 'st';
    configs[kAlipanCodeVerifier] = 'ver';
    final attempts = <String>[];
    AlipanClient.debugWriteOverride = (key, value) async {
      attempts.add('$key=$value');
      if (key == kAlipanAuthState) throw StateError('state write failed');
      configs[key] = value;
    };

    await expectLater(
      AlipanClient.clearAuthSession(),
      throwsA(isA<StateError>()),
    );

    expect(attempts, <String>['$kAlipanAuthState=', '$kAlipanCodeVerifier=']);
    expect(configs[kAlipanAuthState], 'st');
    expect(configs[kAlipanCodeVerifier], isEmpty);
  });

  test('401 → 刷新一次 → 重试原请求成功', () async {
    configs[kAlipanAccessToken] = 'old';
    configs[kAlipanExpiresMs] = '${now + 3600 * 1000}';
    var api = 0;
    final transport = _FakeTransport((path, body) async {
      if (path.endsWith('/oauth/access_token')) {
        return tokenResponse(access: 'new', refresh: 'r2');
      }
      api++;
      if (api == 1) {
        throw AlipanException(
          'expired',
          statusCode: 401,
          code: 'AccessTokenExpired',
        );
      }
      return <String, dynamic>{'ok': true};
    });
    AlipanClient.debugTransport = transport;

    final result = await AlipanClient.postForTest(
      '/adrive/v1.0/user/getDriveInfo',
      const <String, dynamic>{},
    );

    expect(result['ok'], isTrue);
    expect(transport.apiCalls, 2);
    expect(transport.tokenCalls, 1);
    final bundle = storedTokens();
    expect(bundle['access'], 'new');
    expect(bundle['refresh'], 'r2');
  });

  test('刷新后仍 401：只刷新一次并报错', () async {
    configs[kAlipanAccessToken] = 'old';
    configs[kAlipanExpiresMs] = '${now + 3600 * 1000}';
    final transport = _FakeTransport((path, body) async {
      if (path.endsWith('/oauth/access_token')) return tokenResponse();
      throw AlipanException(
        'expired',
        statusCode: 401,
        code: 'AccessTokenExpired',
      );
    });
    AlipanClient.debugTransport = transport;

    await expectLater(
      AlipanClient.postForTest('/x', const <String, dynamic>{}),
      throwsA(isA<AlipanException>()),
    );
    expect(transport.apiCalls, 2);
    expect(transport.tokenCalls, 1);
  });

  test('刷新被拒 invalid_grant：清 access、标记 needs_reauth、connected=false', () async {
    final transport = _FakeTransport((path, body) async {
      throw AlipanException(
        'bad refresh',
        statusCode: 400,
        code: 'invalid_grant',
      );
    });
    AlipanClient.debugTransport = transport;

    await expectLater(
      AlipanClient.accessTokenForTest(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.message,
          'message',
          contains('需要重新登录'),
        ),
      ),
    );

    expect(await AlipanClient.connected(), isFalse);
    expect(await AlipanClient.needsReauth(), isTrue);
    final bundle = storedTokens();
    expect(bundle['access'], '');
    expect(bundle['refresh'], 'r1');
    expect(bundle['needs_reauth'], isTrue);
  });

  test('轮换落库写失败：槽写失败且旧键回退也失败时保留旧槽 token，不落半套', () async {
    final oldBundle = jsonEncode(<String, dynamic>{
      'access': 'old',
      'refresh': 'r1',
      'expires_ms': now,
      'needs_reauth': false,
    });
    final store = _FailingSetSecretStore(<String, String>{
      SecureSecretSlots.alipanToken: oldBundle,
    });
    SecureSecrets.replaceForTest(store);
    AlipanClient.debugSecrets = null;
    configs[kAlipanTokenBundle] = oldBundle;
    final transport = _FakeTransport(
      (path, body) async => tokenResponse(access: 'new', refresh: 'r2'),
    );
    AlipanClient.debugTransport = transport;
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanTokenBundle) throw StateError('disk full');
      configs[key] = value;
    };

    await expectLater(
      AlipanClient.accessTokenForTest(),
      throwsA(isA<StateError>()),
    );
    expect(store.values[SecureSecretSlots.alipanToken], oldBundle);
    expect(
      store.ops,
      isNot(contains('clear:${SecureSecretSlots.alipanToken}')),
    );
    expect(configs[kAlipanTokenBundle], oldBundle);
  });

  test('进程重启后仍保持连接（token 在凭据槽/配置里）', () async {
    await AlipanClient.storeTokenForTest(
      tokenResponse(access: 'a', refresh: 'r'),
    );

    expect(await AlipanClient.connected(), isTrue);
    // 模拟进程重启：只清内存单飞状态，配置保留。
    AlipanClient.resetAuthRuntimeForTest();
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'a');
  });

  test('重新登录成功后清除 needs_reauth', () async {
    configs[kAlipanTokenBundle] = jsonEncode(<String, dynamic>{
      'access': '',
      'refresh': 'r1',
      'expires_ms': 0,
      'needs_reauth': true,
    });
    await AlipanClient.storeTokenForTest(
      tokenResponse(access: 'a', refresh: 'r'),
    );
    expect(await AlipanClient.needsReauth(), isFalse);
    expect(await AlipanClient.connected(), isTrue);
  });
}
