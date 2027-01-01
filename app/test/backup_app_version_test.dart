// 真实 appVersion 透传（B1b1）：`BackupService.createNow` 读取平台真实版本名，
// 不再硬编码 `1.0.0`；原生不可用时回退 `unknown`，显式入参优先。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

const MethodChannel _platformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

class _FakeVersionApi implements RustLibApi {
  final List<String> appVersions = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiCreateBackup) {
      final dir = invocation.namedArguments[#dir] as String;
      final appVersion = invocation.namedArguments[#appVersion] as String;
      appVersions.add(appVersion);
      final path = '$dir/rstar-20260101-000000.db';
      return File(path)
          .writeAsBytes(<int>[1], flush: true)
          .then(
            (_) => BackupFileDto(
              path: path,
              name: 'rstar-20260101-000000.db',
              sizeBytes: 1,
              createdMs: 0,
              detailCount: 0,
              amountSumCents: 0,
              schemaVersion: 12,
              valid: true,
              legacy: false,
            ),
          );
    }
    if (invocation.memberName == #crateApiEstimateRstarBackup) {
      return Future<RstarBackupEstimateDto>.value(
        const RstarBackupEstimateDto(
          dbBytes: 1,
          photoBytes: 0,
          rulesBytes: 0,
          photoCount: 0,
          estimatedPackageBytes: 1,
          scratchBytes: 0,
          requiredFreeBytes: 1,
        ),
      );
    }
    if (invocation.memberName == #crateApiGetConfig) {
      return Future<String>.value('');
    }
    if (invocation.memberName == #crateApiSetConfig) {
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late _FakeVersionApi api;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rstar-app-version-');
    api = _FakeVersionApi();
    RustLib.initMock(api: api);
    BackupService.debugAppVersion = null;
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
  });

  tearDown(() async {
    BackupService.debugAppVersion = null;
    BackupService.debugStorageFreeBytes = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, null);
    RustLib.dispose();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('默认读取 PlatformChannel.appVersion 并传给 createBackup', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, (call) async {
          if (call.method == 'appVersion') {
            return <String, Object?>{
              'versionName': '2.3.4',
              'versionCode': 234,
              'packageName': 'com.cxincx.rstar_flutter',
            };
          }
          return null;
        });

    await BackupService.createNow(dir: temp.path);

    expect(api.appVersions, <String>['2.3.4']);
  });

  test('平台不可用/无版本名时回退 unknown，不再硬编码 1.0.0', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, (call) async => null);

    await BackupService.createNow(dir: temp.path);

    expect(api.appVersions, <String>['unknown']);
    expect(api.appVersions.single, isNot('1.0.0'));
  });

  test('debugAppVersion 可注入测试版本；显式 appVersion 入参优先', () async {
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '9.9.9',
      versionCode: 999,
      packageName: 'com.example.test',
    );

    await BackupService.createNow(dir: temp.path);
    await BackupService.createNow(appVersion: '1.2.3', dir: temp.path);

    expect(api.appVersions, <String>['9.9.9', '1.2.3']);
  });
}
