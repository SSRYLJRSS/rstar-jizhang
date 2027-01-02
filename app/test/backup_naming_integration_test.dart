// B3b 本地真实落盘命名：createRstarNow 命名 / 同秒 -1 冲突 / 返回 DTO 路径，
// 以及自动云上传最终 `-auto.rstar` 名称；全部合成数据与临时目录。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

class _FakeApi implements RustLibApi {
  _FakeApi(this.configs);

  final Map<String, String> configs;
  final List<
    ({
      String dir,
      String? password,
      String appVersion,
      RstarBackupPhotosMode photosMode,
      int nowMs,
      String? deviceName,
      String? installId,
    })
  >
  calls =
      <
        ({
          String dir,
          String? password,
          String appVersion,
          RstarBackupPhotosMode photosMode,
          int nowMs,
          String? deviceName,
          String? installId,
        })
      >[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configs[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    if (name == #crateApiEstimateRstarBackupV5 ||
        name == #crateApiEstimateRstarBackup) {
      return Future<RstarBackupEstimateDto>.value(
        const RstarBackupEstimateDto(
          dbBytes: 1,
          photoBytes: 0,
          rulesBytes: 0,
          photoCount: 0,
          estimatedPackageBytes: 3,
          scratchBytes: 0,
          requiredFreeBytes: 1,
        ),
      );
    }
    if (name == #crateApiCreateRstarBackupV5) {
      final dir = invocation.namedArguments[#dir] as String;
      final password = invocation.namedArguments[#password] as String?;
      final appVersion = invocation.namedArguments[#appVersion] as String;
      final photosMode =
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode;
      final nowMs = invocation.namedArguments[#nowMs] as int;
      final deviceName = invocation.namedArguments[#deviceName] as String?;
      final installId = invocation.namedArguments[#installId] as String?;
      calls.add((
        dir: dir,
        password: password,
        appVersion: appVersion,
        photosMode: photosMode,
        nowMs: nowMs,
        deviceName: deviceName,
        installId: installId,
      ));
      final path = '$dir${Platform.pathSeparator}rstar-test.rstar';
      final file = File(path)..writeAsBytesSync(<int>[1, 2, 3]);
      return Future<RstarBackupV5Dto>.value(
        RstarBackupV5Dto(
          path: path,
          name: 'rstar-test.rstar',
          sizeBytes: file.lengthSync(),
          createdMs: nowMs,
          photoCount: 0,
          encrypted: password != null,
          formatVersion: 5,
          ruleOverrideIncluded: true,
          ruleSubscriptionCount: 0,
          photosMode: photosMode,
          photoScope: RstarPhotoScope.detailsAndAvatars,
          domains: const <RstarBackupDomain>[
            RstarBackupDomain.ledger,
            RstarBackupDomain.settings,
            RstarBackupDomain.rules,
            RstarBackupDomain.photos,
          ],
          settingsIncluded: true,
        ),
      );
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakePasswordStore implements BackupPasswordStore {
  @override
  Future<BackupPasswordStatus> status() async =>
      const BackupPasswordStatus(has: true);

  @override
  Future<String?> getPassword() async => 'password123';

  @override
  Future<bool> setPassword(String value) async => true;

  @override
  Future<bool> clearPassword() async => true;
}

class _FakeTransport implements AlipanTransport {
  final List<String> created = <String>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    if (path.endsWith('/user/getDriveInfo')) {
      return <String, dynamic>{'default_drive_id': 'drive'};
    }
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName' ||
          filePath == kAlipanV5FolderPath ||
          filePath == kAlipanV5MetaFolderPath) {
        final name = filePath.split('/').last;
        return <String, dynamic>{
          'file_id': 'folder-$name',
          'name': name,
          'type': 'folder',
          'size': 0,
          'created_at': '',
        };
      }
      throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
    }
    if (path.endsWith('/openFile/list')) {
      return <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_marker': '',
      };
    }
    if (path.endsWith('/openFile/create')) {
      final name = '${body['name']}';
      if ('${body['type']}' == 'folder') {
        return <String, dynamic>{
          'file_id': 'folder-$name',
          'name': name,
          'type': 'folder',
          'size': 0,
          'created_at': '',
        };
      }
      created.add(name);
      return <String, dynamic>{
        'file_id': 'id-$name',
        'name': name,
        'size': body['size'],
        'rapid_upload': true,
      };
    }
    if (path.endsWith('/openFile/delete')) {
      return <String, dynamic>{};
    }
    throw StateError('未处理：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory backupDir;
  late _FakeApi api;
  late _FakeTransport transport;
  late BackupPasswordStore previousPasswords;
  late Future<String> Function() previousDirProvider;
  final now = DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-naming-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, (call) async {
          switch (call.method) {
            case 'getTemporaryDirectory':
            case 'getExternalStorageDirectory':
            case 'getApplicationSupportDirectory':
              return root.path;
          }
          return null;
        });
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    useNetworkGateForTest();
    for (final entry in root.listSync()) {
      try {
        entry.deleteSync(recursive: true);
      } catch (_) {}
    }
    backupDir = Directory('${root.path}/$kBackupDirName');
    await backupDir.create(recursive: true);
    api = _FakeApi(<String, String>{
      kAutoBackupKey: '1',
      kAutoBackupIntervalKey: '24',
      kBackupDeviceNameKey: 'Pixel 8 Pro',
      kBackupInstallIdKey: 'a1b2',
      kBackupQuickSyncKey: '0',
      kBackupWifiOnlyKey: '1',
      kBackupLastMsKey: '0',
    });
    RustLib.initMock(api: api);
    RecoveryCoordinator.instance.resetForTest();
    BackupService.debugNowMs = now;
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '9.9.9',
      versionCode: 1,
      packageName: 'com.rstar.app',
    );
    previousPasswords = BackupPasswords.replaceForTest(_FakePasswordStore());
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    AlipanClient.resetAuthDebugForTest();
    AlipanClient.debugConfigs = <String, String>{
      kAlipanClientId: 'synthetic-client',
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
      kAlipanTokenBundle: '{"access":"a","refresh":"r","expires_ms":9999999999999,"needs_reauth":false}',
    };
    transport = _FakeTransport();
    AlipanClient.debugTransport = transport;
  });

  tearDown(() {
    BackupService.debugNowMs = null;
    BackupService.debugStorageFreeBytes = null;
    BackupService.debugAppVersion = null;
    BackupPasswords.replaceForTest(previousPasswords);
    replaceDirectoryProviderForTest(previousDirProvider);
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('createRstarNow 真实写文件：规范命名、DTO 路径、同秒冲突追 -1/-2', () async {
    final first = await BackupService.createRstarNow();
    const expectedBase = 'rstar-Pixel-8-Pro-a1b2-20260102-030405-manual';
    expect(first.name, '$expectedBase.rstar');
    expect(
      first.path,
      '${backupDir.path}${Platform.pathSeparator}$expectedBase.rstar',
    );
    expect(File(first.path).existsSync(), isTrue);
    expect(File('${backupDir.path}/rstar-test.rstar').existsSync(), isFalse);
    expect(api.calls.single.deviceName, 'Pixel-8-Pro');
    expect(api.calls.single.installId, 'a1b2');
    expect(api.calls.single.appVersion, '9.9.9');
    expect(api.calls.single.photosMode, RstarBackupPhotosMode.embedded);
    expect(api.calls.single.nowMs, now);
    expect(api.calls.single.password, isNull);

    // 同一秒再次生成：追 -1、-2，不覆盖。
    final second = await BackupService.createRstarNow();
    expect(second.name, '$expectedBase-1.rstar');
    expect(
      second.path,
      '${backupDir.path}${Platform.pathSeparator}$expectedBase-1.rstar',
    );
    expect(File(second.path).existsSync(), isTrue);
    final third = await BackupService.createRstarNow();
    expect(third.name, '$expectedBase-2.rstar');
    expect(File(third.path).existsSync(), isTrue);
    expect(File(first.path).existsSync(), isTrue);
  });

  test('tryAutoCloudUpload(auto) 最终上传名 -auto.rstar，临时目录清理', () async {
    await BackupService.tryAutoCloudUpload(
      settings: await BackupSettingsStore.load(),
      instant: false,
    );
    expect(api.configs[kAlipanLastErrorKey], anyOf(isNull, isEmpty));
    const expected = 'rstar-Pixel-8-Pro-a1b2-20260102-030405-auto.rstar';
    expect(transport.created.where((n) => n.endsWith('.rstar')), <String>[
      expected,
    ]);
    expect(transport.created.where((n) => n.contains('-manual')), isEmpty);
    expect(api.configs[kAlipanLastUploadNameKey], expected);
    expect(api.configs[kAlipanLastUploadMsKey], '$now');
    expect(api.configs[kBackupLastSyncedIdKey], isNotEmpty);
    expect(
      root.listSync().whereType<Directory>().where(
        (d) => d.uri.pathSegments.last.startsWith('rstar-upload-'),
      ),
      isEmpty,
    );
  });
}
