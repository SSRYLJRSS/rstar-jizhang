// 阿里云盘 token 多槽与两阶段迁移回归（B1b2）：
// 槽优先、健康空槽+旧键一次性迁移（写槽→读回比对→才清旧键）、
// 失效/不可用不迁移且不覆盖旧键、写槽失败回退旧键、读回不一致清槽报错、
// 断开只清 alipan_token 槽。全部用内存配置 + 脚本化槽位存储，不联网。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';

import 'support/network_gate_test_support.dart';

const String _slot = SecureSecretSlots.alipanToken;

String _encoded({
  required String access,
  required String refresh,
  int expiresMs = 9000000000000,
  bool needsReauth = false,
}) => jsonEncode(<String, dynamic>{
  'access': access,
  'refresh': refresh,
  'expires_ms': expiresMs,
  'needs_reauth': needsReauth,
});

class _ScriptedSecretStore implements SecureSecretStore {
  _ScriptedSecretStore({
    this.statusValue = const SecureSecretStatus(has: false),
    Map<String, String>? values,
    this.getHook,
  }) : values = values ?? <String, String>{};

  SecureSecretStatus statusValue;

  final Map<String, String> values;
  String? Function(String slot, String? current)? getHook;
  bool setResult = true;
  bool throwOnStatus = false;
  final List<String> ops = <String>[];

  @override
  Future<SecureSecretStatus> status(String slot) async {
    ops.add('status:$slot');
    if (throwOnStatus) throw StateError('status failed');
    return statusValue;
  }

  @override
  Future<String?> get(String slot) async {
    ops.add('get:$slot');
    return getHook?.call(slot, values[slot]) ?? values[slot];
  }

  @override
  Future<bool> set(String slot, String value) async {
    ops.add('set:$slot');
    if (!setResult) return false;
    values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    ops.add('clear:$slot');
    values.remove(slot);
    return true;
  }
}

void main() {
  const now = 1700000000000;
  late Map<String, String> configs;
  const legacyBundle = <String, dynamic>{
    'access': 'legacy-a',
    'refresh': 'legacy-r',
    'expires_ms': 9000000000000,
    'needs_reauth': false,
  };

  setUp(() {
    useNetworkGateForTest();
    AlipanClient.resetAuthDebugForTest();
    SecureSecrets.resetForTest();
    configs = <String, String>{
      kAlipanClientId: 'cid',
      kAlipanClientSecret: 'sec',
      kAlipanTokenBundle: jsonEncode(legacyBundle),
      kAlipanAccessToken: 'legacy-a',
      kAlipanRefreshToken: 'legacy-r',
      kAlipanExpiresMs: '9000000000000',
      kAlipanNeedsReauth: '0',
    };
    AlipanClient.debugConfigs = configs;
    AlipanClient.debugNowMs = () => now;
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    SecureSecrets.resetForTest();
  });

  void useStore(SecureSecretStore store) {
    SecureSecrets.replaceForTest(store);
    expect(SecureSecrets.store, same(store));
  }

  test('健康空槽 + 旧 SQLite 键：一次性两阶段迁移到槽并清旧键', () async {
    AlipanClient.debugSecrets = <String, String>{};
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'legacy-a');

    final slotRaw = AlipanClient.debugSecrets![_slot];
    expect(slotRaw, isNotNull);
    final stored = jsonDecode(slotRaw!) as Map<String, dynamic>;
    expect(stored['access'], 'legacy-a');
    expect(stored['refresh'], 'legacy-r');
    expect(stored['expires_ms'], 9000000000000);
    expect(stored['needs_reauth'], isFalse);

    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
    expect(configs[kAlipanClientId], 'cid');

    // 旧键被清后再读仍来自槽。
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'legacy-a');
  });

  test('槽位有效时优先读槽，绝不被旧 SQLite 键覆盖或迁移', () async {
    final slotToken = _encoded(access: 'slot-a', refresh: 'slot-r');
    AlipanClient.debugSecrets = <String, String>{_slot: slotToken};

    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'slot-a');
    expect(AlipanClient.debugSecrets![_slot], slotToken);
    expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
    expect(configs[kAlipanAccessToken], 'legacy-a');
    expect(configs[kAlipanRefreshToken], 'legacy-r');
  });

  test('槽位有效但包损坏：按空 token，不回退旧键', () async {
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: 'not-json'},
    );
    useStore(store);

    expect(await AlipanClient.connected(), isFalse);
    expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
    expect(configs[kAlipanAccessToken], 'legacy-a');
    expect(store.ops, <String>['status:$_slot', 'get:$_slot']);
  });

  test('迁移读回不一致：清掉新槽、保留旧键、本次仍可读取旧登录态', () async {
    final store = _ScriptedSecretStore(
      getHook: (slot, current) => current == null
          ? null
          : _encoded(access: 'other', refresh: 'other-r'),
    );
    useStore(store);

    expect(await AlipanClient.accessTokenForTest(), 'legacy-a');
    expect(store.values[_slot], isNull);
    expect(store.ops, <String>[
      'status:$_slot',
      'set:$_slot',
      'get:$_slot',
      'clear:$_slot',
    ]);
    expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
    expect(configs[kAlipanAccessToken], 'legacy-a');
    expect(configs[kAlipanRefreshToken], 'legacy-r');
  });

  test('槽位失效/不可用/状态异常：跳过迁移，继续读旧键', () async {
    for (final error in <String>[
      kSecureSecretInvalid,
      kSecureSecretUnavailable,
    ]) {
      final store = _ScriptedSecretStore(
        statusValue: SecureSecretStatus(has: false, error: error),
      );
      useStore(store);
      expect(
        await AlipanClient.accessTokenForTest(),
        'legacy-a',
        reason: error,
      );
      expect(store.ops, <String>['status:$_slot'], reason: error);
      expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
      expect(configs[kAlipanAccessToken], 'legacy-a');
    }

    final throwing = _ScriptedSecretStore()..throwOnStatus = true;
    useStore(throwing);
    expect(await AlipanClient.connected(), isTrue);
    expect(throwing.ops, <String>['status:$_slot']);
    expect(configs[kAlipanAccessToken], 'legacy-a');
  });

  test('写槽失败：回退旧单键包，并清掉可能残留的旧槽值', () async {
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: 'stale-slot'},
    )..setResult = false;
    useStore(store);

    await AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });

    expect(store.values[_slot], isNull);
    expect(store.ops, contains('clear:$_slot'));
    final bundle = jsonDecode(configs[kAlipanTokenBundle]!) as Map;
    expect(bundle['access'], 'new-a');
    expect(bundle['refresh'], 'new-r');
  });

  test('写槽读回不一致：清槽、保留旧键并抛出校验失败', () async {
    final store = _ScriptedSecretStore(
      getHook: (slot, current) =>
          current == null ? null : _encoded(access: 'corrupt', refresh: 'bad'),
    );
    useStore(store);

    await expectLater(
      AlipanClient.storeTokenForTest(<String, dynamic>{
        'access_token': 'new-a',
        'refresh_token': 'new-r',
        'expires_in': 7200,
      }),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.message,
          'message',
          '登录凭据写入校验失败，请重试',
        ),
      ),
    );
    expect(store.values[_slot], isNull);
    expect(store.ops, contains('clear:$_slot'));
    // 既有旧键保持原样，不被半套新 token 覆盖。
    expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
    expect(configs[kAlipanAccessToken], 'legacy-a');
    expect(configs[kAlipanRefreshToken], 'legacy-r');
  });

  test('写槽成功：读回校验后清旧键，新 token 只驻留槽位', () async {
    final store = _ScriptedSecretStore();
    useStore(store);

    await AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });

    final stored = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(stored['access'], 'new-a');
    expect(stored['refresh'], 'new-r');
    expect(stored['needs_reauth'], isFalse);
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
    store.statusValue = const SecureSecretStatus(has: true);
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
  });

  test('断开只清 alipan_token 槽，保留备份密码/WebDAV 槽与偏好', () async {
    AlipanClient.debugSecrets = <String, String>{
      SecureSecretSlots.backupPassword: 'pwd-secret',
      SecureSecretSlots.webdavCred: 'webdav-secret',
      _slot: _encoded(access: 'slot-a', refresh: 'slot-r'),
    };
    configs[kAlipanAuto] = '1';
    configs[kAlipanDriveId] = 'drive';
    configs[kAlipanFolderId] = 'folder';
    configs[kAlipanAuthState] = 'state';
    configs[kAlipanLastUploadMsKey] = '123';
    configs[kAlipanLastErrorKey] = 'err';

    await AlipanClient.disconnect();

    expect(AlipanClient.debugSecrets!.containsKey(_slot), isFalse);
    expect(
      AlipanClient.debugSecrets![SecureSecretSlots.backupPassword],
      'pwd-secret',
    );
    expect(
      AlipanClient.debugSecrets![SecureSecretSlots.webdavCred],
      'webdav-secret',
    );
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
      kAlipanDriveId,
      kAlipanFolderId,
      kAlipanAuthState,
      kAlipanLastUploadMsKey,
      kAlipanLastErrorKey,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
    expect(configs[kAlipanAuto], '1');
    expect(configs[kAlipanClientId], 'cid');
  });
}
