// 仅 Wi-Fi 门控（B3b）：自动云备份/快速同步/照片增量同步在移动网络跳过，
// 手动点击需显式确认（allowCellular=true）后允许；本地离线备不受限。
// 全部使用合成配置、fake RustLib 与 fake transport，不联网。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_network_policy.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

const AppInfo _appInfo = AppInfo(
  bookId: 1,
  bookName: 'Test',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

class _FakeApi implements RustLibApi {
  _FakeApi(this.configs);

  final Map<String, String> configs;
  final List<(String, String)> writes = <(String, String)>[];
  int rstarCalls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      final value = invocation.namedArguments[#value] as String;
      writes.add((key, value));
      configs[key] = value;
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
      rstarCalls++;
      final dir = invocation.namedArguments[#dir] as String;
      final password = invocation.namedArguments[#password] as String?;
      final nowMs = invocation.namedArguments[#nowMs] as int;
      final photosMode =
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode;
      final path = '$dir/rstar-test.rstar';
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
          photoScope: RstarPhotoScope.detailsOnly,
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
    if (name == #crateApiPhotoSnapshotScan) {
      return Future<PhotoScanDto>.value(
        const PhotoScanDto(
          photos: <PhotoRefDto>[],
          legacyAbsolute: <String>[],
          keySetSha256: '',
          generation: '',
        ),
      );
    }
    if (name == #crateApiOpenDb) {
      return Future<AppInfo>.value(_appInfo);
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeTransport implements AlipanTransport {
  final List<String> posts = <String>[];
  final List<String> created = <String>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    posts.add(path);
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
        return <String, dynamic>{
          'file_id': 'folder',
          'name': kAlipanFolderName,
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
        'upload_id': 'up-$name',
        'name': name,
        'size': body['size'],
        'rapid_upload': true,
      };
    }
    if (path.endsWith('/openFile/complete')) {
      return <String, dynamic>{
        'file_id': 'id-complete',
        'name': 'complete',
        'size': 1,
        'created_at': '',
      };
    }
    throw StateError('未处理：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late _FakeApi api;
  late _FakeTransport transport;
  late Future<AppInfo> Function(String) previousOpener;
  late BackupPasswordStore previousPasswords;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-wifi-gate-');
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

  setUp(() {
    useNetworkGateForTest();
    for (final entry in root.listSync()) {
      try {
        entry.deleteSync(recursive: true);
      } catch (_) {}
    }
    api = _FakeApi(<String, String>{
      kAutoBackupKey: '1',
      kAutoBackupIntervalKey: '24',
      kBackupLastMsKey: '0',
      kBackupDeviceNameKey: 'Test Phone',
      kBackupInstallIdKey: 'a1b2',
      kPhotoSyncEnabledKey: '1',
      kPhotoSyncExplainedKey: '1',
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
    });
    RustLib.initMock(api: api);
    AlipanClient.debugConfigs = <String, String>{
      kAlipanClientId: 'synthetic-client',
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
      kAlipanTokenBundle: '{"access":"a","refresh":"r","expires_ms":9999999999999,"needs_reauth":false}',
    };
    transport = _FakeTransport();
    AlipanClient.debugTransport = transport;
    RecoveryCoordinator.instance.resetForTest();
    PhotoSyncService.instance.resetForTest();
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousPasswords = BackupPasswords.replaceForTest(_FakePasswordStore());
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '9.9.9',
      versionCode: 1,
      packageName: 'com.rstar.app',
    );
  });

  tearDown(() {
    BackupService.debugStorageFreeBytes = null;
    BackupService.debugAppVersion = null;
    BackupPasswords.replaceForTest(previousPasswords);
    replaceOpenerForTest(previousOpener);
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('uploadLatest 移动网络未确认：抛稳定码且零副作用', () async {
    useWifiForTest(false);
    await expectLater(
      BackupService.uploadLatest(),
      throwsA(
        isA<WifiConfirmationRequiredException>().having(
          (e) => e.toString(),
          'code',
          startsWith(kWifiConfirmationRequiredCode),
        ),
      ),
    );
    expect(api.rstarCalls, 0);
    expect(transport.created, isEmpty);
    expect(transport.posts, isEmpty);
    expect(api.writes, isEmpty);
    expect(
      root.listSync().whereType<Directory>().where(
        (d) => d.uri.pathSegments.last.startsWith('rstar-upload-'),
      ),
      isEmpty,
    );
  });

  test('uploadLatest 显式 allowCellular=true 确认后允许上传', () async {
    useWifiForTest(false);
    final outcome = await BackupService.uploadLatest(allowCellular: true);
    expect(outcome.rstarName, contains('-manual.rstar'));
    expect(api.rstarCalls, 1);
    expect(transport.created, contains(outcome.rstarName));
    expect(api.configs[kAlipanLastUploadNameKey], outcome.rstarName);
  });

  test('backup_wifi_only=0 时移动网络不阻断上传', () async {
    useWifiForTest(false);
    api.configs[kBackupWifiOnlyKey] = '0';
    final outcome = await BackupService.uploadLatest();
    expect(outcome.rstarName, contains('-manual.rstar'));
    expect(api.rstarCalls, 1);
  });

  test('自动云上传移动网络静默跳过零状态写入；Wi-Fi 下成功', () async {
    useWifiForTest(false);
    const settings = BackupSettings(
      autoBackup: true,
      wifiOnly: true,
      quickSync: true,
    );
    final skipped = await BackupService.tryAutoCloudUpload(
      settings: settings,
      instant: true,
    );
    expect(skipped.attempted, isFalse);
    expect(skipped.succeeded, isFalse);
    expect(api.rstarCalls, 0);
    expect(api.writes, isEmpty);
    expect(transport.posts, isEmpty);

    useWifiForTest(true);
    final ok = await BackupService.tryAutoCloudUpload(
      settings: settings,
      instant: true,
    );
    expect(ok.attempted, isTrue);
    expect(ok.succeeded, isTrue);
    expect(api.rstarCalls, 1);
    expect(api.configs[kAlipanLastUploadNameKey], contains('-auto.rstar'));
  });

  test('uploadLatestWebDav 移动网络未确认：抛稳定码且零副作用', () async {
    useWifiForTest(false);
    await expectLater(
      BackupService.uploadLatestWebDav(),
      throwsA(isA<WifiConfirmationRequiredException>()),
    );
    expect(api.rstarCalls, 0);
    expect(api.writes, isEmpty);
  });

  test('照片同步：自动移动网络跳过零状态写入；手动需确认；确认后允许', () async {
    useWifiForTest(false);
    final svc = PhotoSyncService.instance;
    await svc.refresh();
    expect(svc.status.value.enabled, isTrue);
    api.writes.clear();
    transport.posts.clear();

    // 自动触发（启动/回前台）：移动网络跳过，不写 pending/last_error。
    await svc.onStartup();
    expect(api.writes, isEmpty);
    expect(svc.status.value.running, isFalse);
    expect(svc.status.value.lastError, isEmpty);
    expect(transport.posts, isEmpty);

    // 手动未确认：抛稳定码且零写入。
    await expectLater(
      svc.syncNow(),
      throwsA(isA<WifiConfirmationRequiredException>()),
    );
    expect(api.writes, isEmpty);
    expect(transport.posts, isEmpty);

    // 显式结果版：移动网络返回 needsWifiConfirmation，不执行。
    final pending = await svc.syncNowWithNetwork();
    expect(pending.needsWifiConfirmation, isTrue);
    expect(pending.result, isNull);
    expect(api.writes, isEmpty);

    // 确认后（allowCellular=true）执行同步。
    final allowed = await svc.syncNowWithNetwork(allowCellular: true);
    expect(allowed.needsWifiConfirmation, isFalse);
    expect(allowed.result, isNotNull);
    expect(svc.status.value.running, isFalse);
    expect(svc.status.value.lastError, isEmpty);
    expect(api.configs[kPhotoSyncLastMsKey], isNotEmpty);
  });

  testWidgets('移动网络下 Wi-Fi 总开关关闭不阻断开本地/手动本地逻辑', (tester) async {
    // 本地备份完全不经 BackupNetworkPolicy：策略判定只为云/照片服务。
    useWifiForTest(false);
    expect(
      await BackupNetworkPolicy.decide(wifiOnly: true, manual: false),
      BackupNetworkDecision.skippedWifiOnly,
    );
    expect(
      await BackupNetworkPolicy.decide(wifiOnly: true, manual: true),
      BackupNetworkDecision.needsWifiConfirmation,
    );
    expect(
      await BackupNetworkPolicy.decide(
        wifiOnly: true,
        manual: true,
        allowCellular: true,
      ),
      BackupNetworkDecision.allowed,
    );
    expect(
      await BackupNetworkPolicy.decide(wifiOnly: false, manual: false),
      BackupNetworkDecision.allowed,
    );
  });
}
