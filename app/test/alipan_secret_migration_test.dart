// 阿里云盘 token 多槽与两阶段迁移回归（B1b2）：
// 槽优先、健康空槽+旧键一次性迁移（写槽→读回比对→才清旧键）、
// 失效/不可用不迁移且不覆盖旧键、写槽失败回退旧键、读回不一致清槽报错、
// 断开只清 alipan_token 槽。全部用内存配置 + 脚本化槽位存储，不联网。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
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
  int epochMs = 0,
}) => jsonEncode(<String, dynamic>{
  'access': access,
  'refresh': refresh,
  'expires_ms': expiresMs,
  'needs_reauth': needsReauth,
  if (epochMs > 0) 'epoch_ms': epochMs,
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
  bool skipWriteOnSet = false;
  bool clearResult = true;
  bool throwOnStatus = false;
  bool throwOnGet = false;
  bool throwOnSet = false;
  bool throwOnClear = false;
  Future<void> Function(String op, String slot, String? value)? beforeOp;
  final List<String> ops = <String>[];

  Future<void> _before(String op, String slot, String? value) async {
    final hook = beforeOp;
    if (hook != null) await hook(op, slot, value);
  }

  @override
  Future<SecureSecretStatus> status(String slot) async {
    ops.add('status:$slot');
    await _before('status', slot, null);
    if (throwOnStatus) throw StateError('status failed');
    return statusValue;
  }

  @override
  Future<String?> get(String slot) async {
    ops.add('get:$slot');
    await _before('get', slot, null);
    if (throwOnGet) throw StateError('get failed');
    final hook = getHook;
    if (hook != null) return hook(slot, values[slot]);
    return values[slot];
  }

  @override
  Future<bool> set(String slot, String value) async {
    ops.add('set:$slot');
    await _before('set', slot, value);
    if (throwOnSet) throw StateError('set failed');
    if (!setResult) return false;
    if (!skipWriteOnSet) values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    ops.add('clear:$slot');
    await _before('clear', slot, null);
    if (throwOnClear) throw StateError('clear failed');
    if (!clearResult) return false;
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

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) => onPost(path, body);

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  void clearLegacyConfigs() {
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
      kAlipanLastTokenLegacyMarkerKey,
    ]) {
      configs[key] = '';
    }
  }

  void restoreLegacyConfigs() {
    configs[kAlipanTokenBundle] = jsonEncode(legacyBundle);
    configs[kAlipanAccessToken] = 'legacy-a';
    configs[kAlipanRefreshToken] = 'legacy-r';
    configs[kAlipanExpiresMs] = '9000000000000';
    configs[kAlipanNeedsReauth] = '0';
    configs[kAlipanLastTokenLegacyMarkerKey] = '';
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

  test('槽位有效时优先读槽，残留旧 SQLite 键幂等清理且绝不覆盖槽', () async {
    final slotToken = _encoded(access: 'slot-a', refresh: 'slot-r');
    AlipanClient.debugSecrets = <String, String>{_slot: slotToken};

    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'slot-a');
    expect(AlipanClient.debugSecrets![_slot], slotToken);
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
  });

  test('槽位有效但包损坏：存在待迁移旧键时回退读取并修复槽', () async {
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: 'not-json'},
    );
    useStore(store);

    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'legacy-a');
    final healed = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(healed['access'], 'legacy-a');
    expect(healed['refresh'], 'legacy-r');
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
      kAlipanLastTokenLegacyMarkerKey,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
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
      'status:$_slot',
      'set:$_slot',
      'get:$_slot',
      'status:$_slot',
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

  test('写槽读回不一致：先回退写入新 token 到旧单键包再清槽并抛出校验失败', () async {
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
    // 新 token 已回退落旧单键包，不能只剩被清掉的槽这一份。
    final bundle = jsonDecode(configs[kAlipanTokenBundle]!) as Map;
    expect(bundle['access'], 'new-a');
    expect(bundle['refresh'], 'new-r');
    expect(bundle['needs_reauth'], isFalse);

    // 故障恢复后可继续读到新 token（不会被迫重新登录）。
    store.getHook = null;
    expect(await AlipanClient.connected(), isTrue);
    store.statusValue = const SecureSecretStatus(has: true);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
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
      kAlipanLastTokenLegacyMarkerKey,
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

  test('槽瞬时不可用且旧键为空：抛可重试错误、不写 needs_reauth、保留槽密文', () async {
    clearLegacyConfigs();
    final slotRaw = _encoded(access: 'slot-a', refresh: 'slot-r');
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(
        has: false,
        error: kSecureSecretUnavailable,
      ),
      values: <String, String>{_slot: slotRaw},
    );
    useStore(store);

    await expectLater(
      AlipanClient.accessTokenForTest(),
      throwsA(
        isA<AlipanException>()
            .having((e) => e.code, 'code', kAlipanKeystoreUnavailable)
            .having((e) => e.message, 'message', contains('暂时不可用')),
      ),
    );
    expect(store.values[_slot], slotRaw);
    expect(store.ops, <String>['status:$_slot']);
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }

    await expectLater(
      AlipanClient.connected(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          kAlipanKeystoreUnavailable,
        ),
      ),
    );
    await expectLater(
      AlipanClient.needsReauth(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          kAlipanKeystoreUnavailable,
        ),
      ),
    );
    expect(store.ops.every((op) => op == 'status:$_slot'), isTrue);
    expect(store.values[_slot], slotRaw);
  });

  test('槽有值但 get 瞬时失败（null/抛错）：抛可重试错误且不清槽不置 reauth', () async {
    final slotRaw = _encoded(access: 'slot-a', refresh: 'slot-r');
    for (final mode in <String>['null', 'throw']) {
      clearLegacyConfigs();
      final store = _ScriptedSecretStore(
        statusValue: const SecureSecretStatus(has: true),
        values: <String, String>{_slot: slotRaw},
      );
      if (mode == 'null') {
        store.getHook = (slot, current) => null;
      } else {
        store.throwOnGet = true;
      }
      useStore(store);

      await expectLater(
        AlipanClient.accessTokenForTest(),
        throwsA(
          isA<AlipanException>().having(
            (e) => e.code,
            'code',
            kAlipanKeystoreUnavailable,
          ),
        ),
        reason: mode,
      );
      expect(store.values[_slot], slotRaw, reason: mode);
      expect(
        store.ops.where(
          (op) => op.startsWith('set:') || op.startsWith('clear:'),
        ),
        isEmpty,
        reason: mode,
      );
      expect(configs[kAlipanNeedsReauth], isEmpty, reason: mode);
      expect(configs[kAlipanTokenBundle], isEmpty, reason: mode);
    }
  });

  test('槽有值且读取包损坏：回退旧键读取并修复槽', () async {
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: 'not-json'},
    );
    useStore(store);
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'legacy-a');
    final healed = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(healed['access'], 'legacy-a');
    expect(healed['refresh'], 'legacy-r');
    expect(configs[kAlipanTokenBundle], isEmpty);
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isEmpty);
  });

  test('迁移后旧键为空 + 写槽读回不一致：新 token 先回退旧键包不丢唯一副本', () async {
    clearLegacyConfigs();
    final oldSlot = _encoded(access: 'old-a', refresh: 'old-r');
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: oldSlot},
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
    final bundle = jsonDecode(configs[kAlipanTokenBundle]!) as Map;
    expect(bundle['access'], 'new-a');
    expect(bundle['refresh'], 'new-r');
    expect(bundle['needs_reauth'], isFalse);
    expect(store.values[_slot], isNull);
    expect(store.ops, contains('clear:$_slot'));

    store.getHook = null;
    store.statusValue = const SecureSecretStatus(has: false);
    expect(await AlipanClient.connected(), isTrue);
    store.statusValue = const SecureSecretStatus(has: true);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
  });

  test('写槽失败且旧键回退写中断：保留旧槽密文并原样抛出失败', () async {
    clearLegacyConfigs();
    final oldSlot = _encoded(access: 'old-a', refresh: 'old-r');
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: oldSlot},
    )..setResult = false;
    useStore(store);
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanTokenBundle) throw StateError('disk full');
      configs[key] = value;
    };

    await expectLater(
      AlipanClient.storeTokenForTest(<String, dynamic>{
        'access_token': 'new-a',
        'refresh_token': 'new-r',
        'expires_in': 7200,
      }),
      throwsA(isA<StateError>()),
    );
    expect(store.values[_slot], oldSlot);
    expect(store.ops, isNot(contains('clear:$_slot')));
    expect(configs[kAlipanTokenBundle], isEmpty);
  });

  test('写槽失败：先写旧单键包成功，再清旧槽', () async {
    clearLegacyConfigs();
    final oldSlot = _encoded(access: 'old-a', refresh: 'old-r');
    final events = <String>[];
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: oldSlot},
    )..setResult = false;
    store.beforeOp = (op, slot, value) async {
      if (op == 'clear') events.add('clear');
    };
    useStore(store);
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanTokenBundle) events.add('legacy');
      configs[key] = value;
    };

    await AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });
    expect(events, <String>['legacy', 'clear']);
    final bundle = jsonDecode(configs[kAlipanTokenBundle]!) as Map;
    expect(bundle['access'], 'new-a');
    expect(bundle['refresh'], 'new-r');
    expect(store.values[_slot], isNull);
  });

  test('写槽失败且槽瞬时不可用：旧键回退成功也不清旧槽密文', () async {
    clearLegacyConfigs();
    final oldSlot = _encoded(access: 'old-a', refresh: 'old-r');
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: oldSlot},
    )..setResult = false;
    store.beforeOp = (op, slot, value) async {
      if (op == 'set') {
        store.statusValue = const SecureSecretStatus(
          has: false,
          error: kSecureSecretUnavailable,
        );
      }
    };
    useStore(store);

    await AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });
    expect(store.values[_slot], oldSlot);
    expect(store.ops, isNot(contains('clear:$_slot')));
    final bundle = jsonDecode(configs[kAlipanTokenBundle]!) as Map;
    expect(bundle['access'], 'new-a');
    expect(bundle['refresh'], 'new-r');
    expect(bundle['legacy_generation'], isNotEmpty);
    expect(
      configs[kAlipanLastTokenLegacyMarkerKey],
      bundle['legacy_generation'],
    );

    // 槽恢复后必须优先读标记为较新的旧包 T_new（含 refresh），不能返回旧槽 T_old。
    store.beforeOp = null;
    store.setResult = true;
    store.statusValue = const SecureSecretStatus(has: true);
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
    final healed = jsonDecode(store.values[_slot]!) as Map;
    expect(healed['access'], 'new-a');
    expect(healed['refresh'], 'new-r');
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
      kAlipanLastTokenLegacyMarkerKey,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }

    // 过期刷新也应使用恢复出的 T_new refresh_token，而不是旧槽的 old-r。
    String? sentRefresh;
    AlipanClient.debugTransport = _FakeTransport((path, body) async {
      sentRefresh = body['refresh_token'] as String?;
      return <String, dynamic>{
        'access_token': 'renewed-a',
        'refresh_token': 'renewed-r',
        'expires_in': 7200,
      };
    });
    AlipanClient.debugNowMs = () => now + 16 * 3600 * 1000;
    expect(await AlipanClient.accessTokenForTest(), 'renewed-a');
    expect(sentRefresh, 'new-r');
  });

  test('读回不一致且清槽失败：保留标记与旧键，恢复后重读并回写 T_new', () async {
    clearLegacyConfigs();
    final oldSlot = _encoded(access: 'old-a', refresh: 'old-r');
    final store =
        _ScriptedSecretStore(
            statusValue: const SecureSecretStatus(has: true),
            values: <String, String>{_slot: oldSlot},
          )
          ..skipWriteOnSet = true
          ..clearResult = false;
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
    expect(store.values[_slot], oldSlot);
    expect(store.ops, contains('clear:$_slot'));
    final bundle = jsonDecode(configs[kAlipanTokenBundle]!) as Map;
    expect(bundle['access'], 'new-a');
    expect(bundle['refresh'], 'new-r');
    expect(bundle['legacy_generation'], isNotEmpty);
    expect(
      configs[kAlipanLastTokenLegacyMarkerKey],
      bundle['legacy_generation'],
    );

    // 清槽返回 false 后旧槽仍是 T_old；恢复可写时优先旧包 T_new 并覆写槽位。
    store.skipWriteOnSet = false;
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
    final healed = jsonDecode(store.values[_slot]!) as Map;
    expect(healed['access'], 'new-a');
    expect(healed['refresh'], 'new-r');
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
      kAlipanLastTokenLegacyMarkerKey,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
  });

  test('槽写 T2 成功后清旧键失败：旧标记不回滚，恢复后读取 T2 不回退 T1', () async {
    clearLegacyConfigs();
    const epoch1 = now - 1000;
    const generation1 = 'gen-t1';
    final t1Bundle = jsonEncode(<String, dynamic>{
      'access': 'old-a',
      'refresh': 'old-r',
      'expires_ms': 9000000000000,
      'needs_reauth': false,
      'legacy_generation': generation1,
      'epoch_ms': epoch1,
    });
    final t1Slot = _encoded(access: 'old-a', refresh: 'old-r', epochMs: epoch1);
    configs[kAlipanTokenBundle] = t1Bundle;
    configs[kAlipanLastTokenLegacyMarkerKey] = generation1;
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: t1Slot},
    );
    useStore(store);

    // T2 写入槽前保留既有 marker+bundle；槽写 T2 后标记可清、bundle 写失败。
    var phase = 0;
    store.beforeOp = (op, slot, value) async {
      if (op == 'set' && value != null && value.contains('"new-a"')) {
        phase = 1;
      }
    };
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanTokenBundle) throw StateError('disk full');
      if (phase == 0 &&
          key == kAlipanLastTokenLegacyMarkerKey &&
          value.isEmpty) {
        throw StateError('disk full');
      }
      configs[key] = value;
    };

    await AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });

    final stored = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(stored['access'], 'new-a');
    expect(stored['refresh'], 'new-r');
    expect(stored['epoch_ms'], greaterThan(epoch1));
    // 标记已清而 bundle 清理失败时不得恢复旧代次 marker。
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isEmpty);
    expect(configs[kAlipanTokenBundle], t1Bundle);

    AlipanClient.debugWriteOverride = null;
    store.beforeOp = null;
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
    final after = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(after['access'], 'new-a');
    expect(after['refresh'], 'new-r');
    expect(configs[kAlipanTokenBundle], isEmpty);
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isEmpty);
  });

  test('槽 set 已写 T2 但读回抛错且 bundle 写失败：再读保留 T2', () async {
    clearLegacyConfigs();
    const epoch1 = now - 1000;
    const generation1 = 'gen-t1';
    final t1Bundle = jsonEncode(<String, dynamic>{
      'access': 'old-a',
      'refresh': 'old-r',
      'expires_ms': 9000000000000,
      'needs_reauth': false,
      'legacy_generation': generation1,
      'epoch_ms': epoch1,
    });
    final t1Slot = _encoded(access: 'old-a', refresh: 'old-r', epochMs: epoch1);
    configs[kAlipanTokenBundle] = t1Bundle;
    configs[kAlipanLastTokenLegacyMarkerKey] = generation1;
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: t1Slot},
    );
    useStore(store);

    var failReadback = false;
    store.beforeOp = (op, slot, value) async {
      if (op == 'set' && value != null && value.contains('"new-a"')) {
        failReadback = true;
        store.getHook = (slot, current) {
          if (failReadback) throw StateError('readback failed');
          return current;
        };
      }
    };
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanTokenBundle) throw StateError('disk full');
      if (key == kAlipanLastTokenLegacyMarkerKey && value.isEmpty) {
        throw StateError('disk full');
      }
      configs[key] = value;
    };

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

    final stored = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(stored['access'], 'new-a');
    expect(stored['refresh'], 'new-r');
    expect(stored['epoch_ms'], greaterThan(epoch1));
    // 新代次 marker 写成功而 bundle 写失败：best-effort 恢复 markerBefore，
    // 纪元比较仍让槽内 T2 优先于旧包 T1。
    expect(configs[kAlipanLastTokenLegacyMarkerKey], generation1);
    expect(configs[kAlipanTokenBundle], t1Bundle);

    AlipanClient.debugWriteOverride = null;
    store.beforeOp = null;
    store.getHook = null;
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
    final after = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(after['access'], 'new-a');
    expect(after['refresh'], 'new-r');
    expect(configs[kAlipanTokenBundle], isEmpty);
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isEmpty);
  });

  test('墓碑存在时新登录回退写失败：恢复 markerBefore，旧槽不复活', () async {
    final oldSlot = _encoded(access: 'slot-old-a', refresh: 'slot-old-r');
    for (final throwOnSet in <bool>[false, true]) {
      clearLegacyConfigs();
      configs[kAlipanLastTokenLegacyMarkerKey] = 'logging_out';
      final store = _ScriptedSecretStore(
        statusValue: const SecureSecretStatus(has: true),
        values: <String, String>{_slot: oldSlot},
      );
      if (throwOnSet) {
        store.throwOnSet = true;
      } else {
        store.setResult = false;
      }
      useStore(store);
      AlipanClient.debugWriteOverride = (key, value) async {
        if (key == kAlipanTokenBundle) throw StateError('disk full');
        configs[key] = value;
      };

      await expectLater(
        AlipanClient.storeTokenForTest(<String, dynamic>{
          'access_token': 'new-a',
          'refresh_token': 'new-r',
          'expires_in': 7200,
        }),
        throwsA(isA<StateError>()),
        reason: 'throwOnSet=$throwOnSet',
      );
      expect(
        configs[kAlipanLastTokenLegacyMarkerKey],
        'logging_out',
        reason: 'throwOnSet=$throwOnSet',
      );
      expect(store.values[_slot], oldSlot, reason: 'throwOnSet=$throwOnSet');

      AlipanClient.debugWriteOverride = null;
      expect(await AlipanClient.connected(), isFalse, reason: '$throwOnSet');
      expect(await AlipanClient.needsReauth(), isFalse, reason: '$throwOnSet');
      // 墓碑先于槽读取：清注入后也不再触碰旧槽密文。
      expect(store.ops, <String>['set:$_slot'], reason: '$throwOnSet');
      expect(store.values[_slot], oldSlot, reason: '$throwOnSet');
    }
  });

  test('无纪元旧回退包在新写槽与 bundle 都失败时仍保留 T1', () async {
    clearLegacyConfigs();
    const generationOld = 'gen-old';
    final t0Slot = _encoded(access: 't0-a', refresh: 't0-r');
    final t1Bundle = jsonEncode(<String, dynamic>{
      'access': 't1-a',
      'refresh': 't1-r',
      'expires_ms': 9000000000000,
      'needs_reauth': false,
      'legacy_generation': generationOld,
    });
    configs[kAlipanTokenBundle] = t1Bundle;
    configs[kAlipanLastTokenLegacyMarkerKey] = generationOld;
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: t0Slot},
    )..setResult = false;
    useStore(store);
    final configWrites = <String>[];
    AlipanClient.debugWriteOverride = (key, value) async {
      configWrites.add('$key=$value');
      if (key == kAlipanTokenBundle) throw StateError('disk full');
      configs[key] = value;
    };

    await expectLater(
      AlipanClient.storeTokenForTest(<String, dynamic>{
        'access_token': 'new-a',
        'refresh_token': 'new-r',
        'expires_in': 7200,
      }),
      throwsA(isA<StateError>()),
    );
    // marker 新代次写成功、bundle 写失败后 best-effort 恢复 markerBefore。
    expect(configWrites, hasLength(3));
    expect(configWrites[0], startsWith('$kAlipanLastTokenLegacyMarkerKey='));
    expect(configWrites[1], startsWith('$kAlipanTokenBundle='));
    expect(configWrites[2], '$kAlipanLastTokenLegacyMarkerKey=$generationOld');
    expect(configs[kAlipanLastTokenLegacyMarkerKey], generationOld);
    expect(configs[kAlipanTokenBundle], t1Bundle);
    expect(store.values[_slot], t0Slot);

    AlipanClient.debugWriteOverride = null;
    store.setResult = true;
    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 't1-a');
    final healed = jsonDecode(store.values[_slot]!) as Map<String, dynamic>;
    expect(healed['access'], 't1-a');
    expect(healed['refresh'], 't1-r');
    expect(configs[kAlipanTokenBundle], isEmpty);
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isEmpty);
  });

  test('迁移与写入串行：迁移在途时新 token 写入不会被旧 token 覆盖', () async {
    final store = _ScriptedSecretStore();
    final entered = Completer<void>();
    final release = Completer<void>();
    var setCount = 0;
    store.beforeOp = (op, slot, value) async {
      if (op == 'set' && slot == _slot && setCount++ == 0) {
        entered.complete();
        await release.future;
      }
    };
    useStore(store);

    final migration = AlipanClient.accessTokenForTest();
    await entered.future;
    final write = AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });
    await Future<void>.delayed(Duration.zero);
    release.complete();
    expect(await migration, 'legacy-a');
    await write;
    final stored = jsonDecode(store.values[_slot]!) as Map;
    expect(stored['access'], 'new-a');
    expect(stored['refresh'], 'new-r');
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
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
  });

  test('迁移写槽前复查：槽已有新 token 时不被旧键覆盖', () async {
    final otherToken = _encoded(access: 'other-a', refresh: 'other-r');
    final store = _ScriptedSecretStore();
    var statusCalls = 0;
    store.beforeOp = (op, slot, value) async {
      if (op == 'status' && slot == _slot && ++statusCalls == 2) {
        store.statusValue = const SecureSecretStatus(has: true);
        store.values[_slot] = otherToken;
      }
    };
    useStore(store);

    expect(await AlipanClient.accessTokenForTest(), 'other-a');
    expect(store.values[_slot], otherToken);
    expect(store.ops, isNot(contains('set:$_slot')));
    expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
  });

  test('仅 debugConfigs 未注入槽位：默认内存槽，不触碰平台通道', () async {
    final calls = <String>[];
    const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          throw StateError('should not touch native');
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    expect(await AlipanClient.connected(), isTrue);
    expect(await AlipanClient.accessTokenForTest(), 'legacy-a');
    expect(calls.where((m) => m.startsWith('secret')), isEmpty);
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
    await AlipanClient.storeTokenForTest(<String, dynamic>{
      'access_token': 'new-a',
      'refresh_token': 'new-r',
      'expires_in': 7200,
    });
    expect(await AlipanClient.accessTokenForTest(), 'new-a');
    expect(calls.where((m) => m.startsWith('secret')), isEmpty);
  });

  test('断开清槽失败：抛出可重试错误且保留槽与旧键，不假装已退出', () async {
    final slotToken = _encoded(access: 'slot-a', refresh: 'slot-r');
    for (final throwClear in <bool>[false, true]) {
      restoreLegacyConfigs();
      final store = _ScriptedSecretStore(
        statusValue: const SecureSecretStatus(has: true),
        values: <String, String>{_slot: slotToken},
      );
      if (throwClear) {
        store.throwOnClear = true;
      } else {
        store.clearResult = false;
      }
      useStore(store);

      await expectLater(
        AlipanClient.disconnect(),
        throwsA(
          isA<AlipanException>()
              .having((e) => e.code, 'code', kAlipanKeystoreUnavailable)
              .having((e) => e.message, 'message', contains('退出登录失败')),
        ),
        reason: 'throw=$throwClear',
      );
      expect(store.values[_slot], slotToken);
      expect(store.ops, <String>['clear:$_slot']);
      expect(configs[kAlipanTokenBundle], jsonEncode(legacyBundle));
      expect(configs[kAlipanAccessToken], 'legacy-a');
      expect(configs[kAlipanLastTokenLegacyMarkerKey], isEmpty);
      // 下一次操作仍正常（串行尾链不被前一次异常打断）。
      store.statusValue = const SecureSecretStatus(has: true);
      expect(await AlipanClient.connected(), isTrue);
    }
  });

  test('退出清旧 token 键中途失败：墓碑阻止迁移，再次读取为未连接', () async {
    final slotToken = _encoded(access: 'slot-a', refresh: 'slot-r');
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: slotToken},
    );
    useStore(store);
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanRefreshToken) throw StateError('write failed');
      configs[key] = value;
    };

    await expectLater(AlipanClient.disconnect(), throwsA(isA<StateError>()));
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isNotEmpty);

    AlipanClient.debugWriteOverride = null;
    expect(await AlipanClient.connected(), isFalse);
    expect(await AlipanClient.needsReauth(), isFalse);
    expect(store.values[_slot], slotToken);
  });

  test('退出清云状态中途失败：槽已空且墓碑阻止旧键回迁，再次读取为未连接', () async {
    final slotToken = _encoded(access: 'slot-a', refresh: 'slot-r');
    final store = _ScriptedSecretStore(
      statusValue: const SecureSecretStatus(has: true),
      values: <String, String>{_slot: slotToken},
    );
    useStore(store);
    AlipanClient.debugWriteOverride = (key, value) async {
      if (key == kAlipanDriveId) throw StateError('write failed');
      configs[key] = value;
    };

    await expectLater(AlipanClient.disconnect(), throwsA(isA<StateError>()));
    expect(store.values[_slot], isNull);
    expect(configs[kAlipanLastTokenLegacyMarkerKey], isNotEmpty);

    AlipanClient.debugWriteOverride = null;
    store.statusValue = const SecureSecretStatus(has: false);
    expect(await AlipanClient.connected(), isFalse);
    expect(await AlipanClient.needsReauth(), isFalse);
    for (final key in <String>[
      kAlipanTokenBundle,
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanNeedsReauth,
    ]) {
      expect(configs[key], isEmpty, reason: key);
    }
    expect(store.values[_slot], isNull);
  });
}
