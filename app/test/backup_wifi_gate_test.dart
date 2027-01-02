// 仅 Wi-Fi 门控（B3b）：自动云备份/快速同步/照片增量同步在移动网络跳过，
// 手动点击需显式确认（allowCellular=true）后允许；本地离线备不受限。
// 全部使用合成配置、fake RustLib 与 fake transport，不联网。
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_network_policy.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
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
  bool failPhotoScan = false;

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
      if (failPhotoScan) throw StateError('scan failed');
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

class _FakeRestore implements PhotoRestoreController {
  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async =>
      const <CloudRestoreCandidate>[];

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) => throw UnimplementedError();

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) => throw UnimplementedError();

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {}
}

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

CloudSnapshot _connectedSnap() => CloudSnapshot(
  connected: true,
  configured: true,
  files: const <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
  hasPassword: true,
);

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    // 推进虚拟时间，让照片同步引擎的请求限速（350ms）等定时器在测试区内完成。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1300, 3600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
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
    BackupService.debugNowMs = null;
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
      quickSync: false,
    );
    final skipped = await BackupService.tryAutoCloudUpload(
      settings: settings,
      instant: false,
    );
    expect(skipped.attempted, isFalse);
    expect(skipped.succeeded, isFalse);
    expect(api.rstarCalls, 0);
    expect(api.writes, isEmpty);
    expect(transport.posts, isEmpty);

    useWifiForTest(true);
    final ok = await BackupService.tryAutoCloudUpload(
      settings: settings,
      instant: false,
    );
    expect(ok.attempted, isTrue);
    expect(ok.succeeded, isTrue);
    expect(api.rstarCalls, 1);
    expect(api.configs[kAlipanLastUploadNameKey], contains('-auto.rstar'));

    // 快速同步开启：自动云上传必须由协调器比较快照 ID 后驱动。
    const quickSync = BackupSettings(
      autoBackup: true,
      wifiOnly: true,
      quickSync: true,
    );
    final guarded = await BackupService.tryAutoCloudUpload(
      settings: quickSync,
      instant: false,
    );
    expect(guarded.attempted, isFalse);
    expect(api.rstarCalls, 1);
  });

  test('tryAutoCloudUpload(instant:false) 按 6/12h 设置间隔，不再固定 24h', () async {
    useWifiForTest(true);
    final now = DateTime.utc(2027, 1, 2, 12).millisecondsSinceEpoch;
    BackupService.debugNowMs = now;
    BackupSettings settingsFor(int hours) => BackupSettings(
      autoBackup: true,
      autoBackupIntervalHours: hours,
      wifiOnly: true,
      quickSync: false,
    );
    void seedLastSuccessHoursAgo(int hours) {
      api.configs[kAlipanLastUploadMsKey] = '${now - hours * 3600 * 1000}';
      api.configs[kAlipanLastAttemptMsKey] = '0';
    }

    // 6h 间隔：5h 跳过，7h 上传。
    seedLastSuccessHoursAgo(5);
    var outcome = await BackupService.tryAutoCloudUpload(
      settings: settingsFor(6),
      instant: false,
    );
    expect(outcome.attempted, isFalse);
    expect(api.rstarCalls, 0);

    seedLastSuccessHoursAgo(7);
    outcome = await BackupService.tryAutoCloudUpload(
      settings: settingsFor(6),
      instant: false,
    );
    expect(outcome.attempted, isTrue);
    expect(outcome.succeeded, isTrue);
    expect(api.rstarCalls, 1);

    // 12h 间隔：11h 跳过，13h 上传。
    seedLastSuccessHoursAgo(11);
    outcome = await BackupService.tryAutoCloudUpload(
      settings: settingsFor(12),
      instant: false,
    );
    expect(outcome.attempted, isFalse);
    expect(api.rstarCalls, 1);

    seedLastSuccessHoursAgo(13);
    outcome = await BackupService.tryAutoCloudUpload(
      settings: settingsFor(12),
      instant: false,
    );
    expect(outcome.attempted, isTrue);
    expect(outcome.succeeded, isTrue);
    expect(api.rstarCalls, 2);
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
    expect(
      api.configs[kPhotoSyncLastMsKey] ?? '',
      isNotEmpty,
      reason:
          'enabled=${api.configs[kPhotoSyncEnabledKey]} '
          'pending=${api.configs[kPhotoSyncPendingKey]} '
          'status=${PhotoSyncService.instance.status.value.enabled}/'
          '${PhotoSyncService.instance.status.value.running}/'
          '${PhotoSyncService.instance.status.value.lastError}',
    );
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

  testWidgets('云盘页照片开关：移动网络弹确认；取消不发请求', (tester) async {
    _tall(tester);
    const zh = RstarStringsZh();
    useWifiForTest(false);
    api.configs
      ..[kPhotoSyncEnabledKey] = '0'
      ..[kPhotoSyncExplainedKey] = '1';
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connectedSnap(),
          photoSync: PhotoSyncService.instance,
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await _drive(tester, () {
      final status = PhotoSyncService.instance.status.value;
      return find.byKey(const Key('photo-sync-switch')).evaluate().isNotEmpty &&
          status.explained &&
          !status.enabled;
    });
    expect(
      tester.widget<Switch>(find.byKey(const Key('photo-sync-switch'))).value,
      isFalse,
    );

    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await _drive(
      tester,
      () => find.text(zh.backupWifiConfirmTitle).evaluate().isNotEmpty,
    );
    expect(find.text(zh.backupWifiConfirmTitle), findsOneWidget);

    await tester.tap(find.text(zh.cancel));
    await _drive(tester, () => find.byType(AlertDialog).evaluate().isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.configs[kPhotoSyncLastMsKey] ?? '', isEmpty);
    expect(transport.posts, isEmpty);
    expect(PhotoSyncService.instance.status.value.running, isFalse);
  });

  testWidgets('云盘页照片开关：确认后 allowCellular=true 执行同步', (tester) async {
    _tall(tester);
    const zh = RstarStringsZh();
    useWifiForTest(false);
    api.configs
      ..[kPhotoSyncEnabledKey] = '0'
      ..[kPhotoSyncExplainedKey] = '1';
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connectedSnap(),
          photoSync: PhotoSyncService.instance,
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await _drive(tester, () {
      final status = PhotoSyncService.instance.status.value;
      return find.byKey(const Key('photo-sync-switch')).evaluate().isNotEmpty &&
          status.explained &&
          !status.enabled;
    });
    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await _drive(
      tester,
      () => find.text(zh.backupWifiConfirmTitle).evaluate().isNotEmpty,
    );
    await tester.tap(find.text(zh.backupWifiConfirmContinue));
    await _drive(
      tester,
      () =>
          (api.configs[kPhotoSyncLastMsKey] ?? '').isNotEmpty &&
          PhotoSyncService.instance.status.value.lastMs > 0,
    );

    expect(api.configs[kPhotoSyncLastMsKey] ?? '', isNotEmpty);
    expect(api.configs[kPhotoSyncPendingKey] ?? '', isEmpty);
    expect(PhotoSyncService.instance.status.value.lastError, isEmpty);
    expect(PhotoSyncService.instance.status.value.lastMs, greaterThan(0));
    expect(api.configs[kPhotoSyncEnabledKey], '1');
  });

  testWidgets('云盘页照片开关：非确认类错误用 userError 提示，不再吞掉', (tester) async {
    _tall(tester);
    const zh = RstarStringsZh();
    useWifiForTest(false);
    api.configs
      ..[kPhotoSyncEnabledKey] = '0'
      ..[kPhotoSyncExplainedKey] = '1';
    api.failPhotoScan = true;
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connectedSnap(),
          photoSync: PhotoSyncService.instance,
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await _drive(tester, () {
      final status = PhotoSyncService.instance.status.value;
      return find.byKey(const Key('photo-sync-switch')).evaluate().isNotEmpty &&
          status.explained &&
          !status.enabled;
    });
    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await _drive(
      tester,
      () => find.text(zh.backupWifiConfirmTitle).evaluate().isNotEmpty,
    );
    await tester.tap(find.text(zh.backupWifiConfirmContinue));
    await _drive(
      tester,
      () => PhotoSyncService.instance.status.value.lastError.isNotEmpty,
    );

    expect(find.byType(SnackBar), findsOneWidget);
    final toastText = PhotoSyncService.instance.status.value.lastError;
    expect(toastText, isNotEmpty);
    final expectedText = RstarStrings.fromTag(
      PlatformDispatcher.instance.locale.languageCode,
    ).photoSyncFailed;
    expect(toastText, expectedText);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(toastText),
      ),
      findsOneWidget,
    );
  });
}
