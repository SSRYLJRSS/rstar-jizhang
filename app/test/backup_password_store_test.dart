// ADR-0070 备份密码门面：平台通道映射、可替换 fake、失效状态。
//
// 原生 Keystore 的真实加解密只能在 Android 上验证；这里用 mock MethodChannel
// 覆盖 Dart 侧契约，以及自动备份依赖的「密码不可用」状态语义。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/platform/channel.dart';

class _FakeStore implements BackupPasswordStore {
  _FakeStore(this.value);

  String? value;
  bool cleared = false;

  @override
  Future<BackupPasswordStatus> status() async =>
      BackupPasswordStatus(has: value != null);

  @override
  Future<bool> setPassword(String password) async {
    value = password;
    return true;
  }

  @override
  Future<String?> getPassword() async => value;

  @override
  Future<bool> clearPassword() async {
    value = null;
    cleared = true;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
  final calls = <MethodCall>[];
  var statusHas = true;
  var statusError = '';

  setUp(() {
    calls.clear();
    statusHas = true;
    statusError = '';
    PlatformChannel.debugForceNative = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'backupPasswordStatus':
              return <String, Object?>{'has': statusHas, 'error': statusError};
            case 'setBackupPassword':
              return true;
            case 'getBackupPassword':
              return 'secret123';
            case 'clearBackupPassword':
              return true;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    PlatformChannel.debugForceNative = null;
    BackupPasswords.resetForTest();
  });

  test('平台门面：状态 / 设置 / 查看 / 清除', () async {
    const store = PlatformBackupPasswordStore();
    final status = await store.status();
    expect(status.has, isTrue);
    expect(status.usable, isTrue);

    expect(await store.setPassword('abcdefgh'), isTrue);
    expect(await store.getPassword(), 'secret123');
    expect(await store.clearPassword(), isTrue);

    expect(calls.map((call) => call.method), <String>[
      'backupPasswordStatus',
      'setBackupPassword',
      'getBackupPassword',
      'clearBackupPassword',
    ]);
    final setArgs = calls[1].arguments as Map<Object?, Object?>;
    expect(setArgs['password'], 'abcdefgh');
  });

  test('Keystore 失效时状态不可用，自动备份按不可用处理', () async {
    statusHas = false;
    statusError = kBackupPasswordInvalid;
    const store = PlatformBackupPasswordStore();
    final status = await store.status();
    expect(status.has, isFalse);
    expect(status.usable, isFalse);
    expect(status.error, kBackupPasswordInvalid);
  });

  test('门面可注入 fake，并可还原为生产实现', () async {
    final fake = _FakeStore('pwd12345');
    final previous = BackupPasswords.replaceForTest(fake);
    expect(BackupPasswords.store, same(fake));
    expect(await BackupPasswords.store.getPassword(), 'pwd12345');
    expect((await BackupPasswords.store.status()).has, isTrue);

    BackupPasswords.replaceForTest(previous);
    expect(BackupPasswords.store, isA<PlatformBackupPasswordStore>());
    BackupPasswords.resetForTest();
    expect(BackupPasswords.store, isA<PlatformBackupPasswordStore>());
  });

  test('密码最短长度与 Rust 侧一致（8）', () {
    expect(kBackupPasswordMinLength, 8);
  });
}
