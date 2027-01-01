// 多槽位 Keystore 门面（B1b2）：平台通道映射、异常收敛、未知槽错误码透传、
// 可替换 fake 与生产实现还原。原生 Keystore 真机行为不在单测范围。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/platform/channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
  final calls = <MethodCall>[];
  var statusResult = <String, Object?>{'has': true, 'error': ''};
  Object? getResult = 'secret-token';
  Object? setResult = true;
  Object? clearResult = true;
  Object? failure;

  TestDefaultBinaryMessenger messenger() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    calls.clear();
    statusResult = <String, Object?>{'has': true, 'error': ''};
    getResult = 'secret-token';
    setResult = true;
    clearResult = true;
    failure = null;
    PlatformChannel.debugForceNative = true;
    messenger().setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (failure != null) throw failure!;
      switch (call.method) {
        case 'secretStatus':
          return statusResult;
        case 'secretGet':
          return getResult;
        case 'secretSet':
          return setResult;
        case 'secretClear':
          return clearResult;
      }
      return null;
    });
  });

  tearDown(() {
    messenger().setMockMethodCallHandler(channel, null);
    PlatformChannel.debugForceNative = null;
    SecureSecrets.resetForTest();
  });

  test('平台门面：槽位/值参数透传与状态映射', () async {
    const store = PlatformSecureSecretStore();
    final status = await store.status(SecureSecretSlots.alipanToken);
    expect(status.has, isTrue);
    expect(status.usable, isTrue);
    expect(await store.get(SecureSecretSlots.alipanToken), 'secret-token');
    expect(
      await store.set(SecureSecretSlots.backupPassword, 'abcdefgh'),
      isTrue,
    );
    expect(await store.clear(SecureSecretSlots.webdavCred), isTrue);

    expect(calls.map((c) => c.method).toList(), <String>[
      'secretStatus',
      'secretGet',
      'secretSet',
      'secretClear',
    ]);
    expect(calls[0].arguments, <String, Object?>{
      'slot': SecureSecretSlots.alipanToken,
    });
    expect(calls[1].arguments, <String, Object?>{
      'slot': SecureSecretSlots.alipanToken,
    });
    expect(calls[2].arguments, <String, Object?>{
      'slot': SecureSecretSlots.backupPassword,
      'value': 'abcdefgh',
    });
    expect(calls[3].arguments, <String, Object?>{
      'slot': SecureSecretSlots.webdavCred,
    });
  });

  test('未知槽/失效/不可用错误码原样收敛为状态', () async {
    const store = PlatformSecureSecretStore();
    for (final code in <String>[
      kSecureSecretUnknownSlot,
      kSecureSecretInvalid,
      kSecureSecretUnavailable,
    ]) {
      statusResult = <String, Object?>{'has': false, 'error': code};
      final status = await store.status('future_slot');
      expect(status.has, isFalse);
      expect(status.usable, isFalse);
      expect(status.error, code);
    }
    statusResult = <String, Object?>{'has': false, 'error': ''};
    final empty = await store.status(SecureSecretSlots.alipanToken);
    expect(empty.has, isFalse);
    expect(empty.usable, isTrue);
  });

  test('原生异常/通道未注册/非原生目标均安全默认且不泄漏异常', () async {
    const store = PlatformSecureSecretStore();
    failure = PlatformException(code: kSecureSecretUnavailable);
    final failed = await store.status(SecureSecretSlots.alipanToken);
    expect(failed.has, isFalse);
    expect(failed.error, kSecureSecretUnavailable);
    expect(await store.get(SecureSecretSlots.alipanToken), isNull);
    expect(await store.set(SecureSecretSlots.alipanToken, 'v'), isFalse);
    expect(await store.clear(SecureSecretSlots.alipanToken), isFalse);

    calls.clear();
    failure = null;
    messenger().setMockMethodCallHandler(channel, null);
    statusResult = <String, Object?>{'has': true, 'error': ''};
    final missing = await store.status(SecureSecretSlots.alipanToken);
    expect(missing.has, isFalse);
    expect(missing.error, kSecureSecretUnavailable);
    expect(await store.get(SecureSecretSlots.alipanToken), isNull);
    expect(await store.set(SecureSecretSlots.alipanToken, 'v'), isFalse);
    expect(await store.clear(SecureSecretSlots.alipanToken), isFalse);

    PlatformChannel.debugForceNative = false;
    expect(calls, isEmpty);
    expect(
      (await store.status(SecureSecretSlots.alipanToken)).error,
      kSecureSecretUnavailable,
    );
    expect(await store.get(SecureSecretSlots.alipanToken), isNull);
    expect(await store.set(SecureSecretSlots.alipanToken, 'v'), isFalse);
    expect(await store.clear(SecureSecretSlots.alipanToken), isFalse);
    expect(calls, isEmpty);
  });

  test('空错误码回退 unavailable；布尔结果缺失按 false', () async {
    const store = PlatformSecureSecretStore();
    failure = PlatformException(code: '');
    final status = await store.status(SecureSecretSlots.alipanToken);
    expect(status.error, kSecureSecretUnavailable);
    failure = null;
    setResult = null;
    clearResult = null;
    getResult = null;
    statusResult = <String, Object?>{'has': true};
    expect(await store.set(SecureSecretSlots.alipanToken, 'v'), isFalse);
    expect(await store.clear(SecureSecretSlots.alipanToken), isFalse);
    expect(await store.get(SecureSecretSlots.alipanToken), isNull);
    expect((await store.status(SecureSecretSlots.alipanToken)).error, '');
  });

  test('门面可注入 fake，并可还原为生产实现', () async {
    final fake = _MemorySecretStore();
    final previous = SecureSecrets.replaceForTest(fake);
    expect(SecureSecrets.store, same(fake));
    expect(await fake.set(SecureSecretSlots.alipanToken, 'tok'), isTrue);
    expect(await SecureSecrets.store.get(SecureSecretSlots.alipanToken), 'tok');
    expect(
      await SecureSecrets.store.status(SecureSecretSlots.backupPassword),
      isA<SecureSecretStatus>(),
    );

    SecureSecrets.replaceForTest(previous);
    expect(SecureSecrets.store, isA<PlatformSecureSecretStore>());
    SecureSecrets.resetForTest();
    expect(SecureSecrets.store, isA<PlatformSecureSecretStore>());
  });
}

class _MemorySecretStore implements SecureSecretStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<SecureSecretStatus> status(String slot) async => SecureSecretStatus(
    has: (values[slot] ?? '').isNotEmpty,
    error: SecureSecretSlots.all.contains(slot) ? '' : kSecureSecretUnknownSlot,
  );

  @override
  Future<String?> get(String slot) async => values[slot];

  @override
  Future<bool> set(String slot, String value) async {
    if (!SecureSecretSlots.all.contains(slot) || value.isEmpty) return false;
    values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    if (!SecureSecretSlots.all.contains(slot)) return false;
    values.remove(slot);
    return true;
  }
}
