// 统一备份调度（B3b）：单飞、恢复互斥、间隔/5 分钟防抖与时钟回拨、仅 Wi-Fi
// 门控、多目标编排与快速同步决策；全部合成配置/临时目录，不联网。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_coordinator.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/backup_quick_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart' show CloudFile;
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.configs);

  final Map<String, String> configs;
  final List<(String, String)> writes = <(String, String)>[];
  final List<String> rstarDirs = <String>[];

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
      final dir = invocation.namedArguments[#dir] as String;
      final password = invocation.namedArguments[#password] as String?;
      final nowMs = invocation.namedArguments[#nowMs] as int;
      final photosMode =
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode;
      rstarDirs.add(dir);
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
  _FakePasswordStore(this.password);

  String? password;

  @override
  Future<BackupPasswordStatus> status() async =>
      BackupPasswordStatus(has: password != null);

  @override
  Future<String?> getPassword() async => password;

  @override
  Future<bool> setPassword(String value) async {
    password = value;
    return true;
  }

  @override
  Future<bool> clearPassword() async {
    password = null;
    return true;
  }
}

class _FakeSecrets implements SecureSecretStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<SecureSecretStatus> status(String slot) async =>
      SecureSecretStatus(has: values.containsKey(slot));

  @override
  Future<String?> get(String slot) async => values[slot];

  @override
  Future<bool> set(String slot, String value) async {
    values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    values.remove(slot);
    return true;
  }
}

const String _baseName = 'rstar-phone-a1b2-20260101-000000-auto.rstar';
const String _newName = 'rstar-phone-a1b2-20260102-000000-auto.rstar';
const String _thirdName = 'rstar-phone-a1b2-20260103-000000-auto.rstar';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory backupDir;
  late _FakeConfigApi api;
  late _FakeSecrets secrets;
  late SecureSecretStore previousSecrets;
  late BackupPasswordStore previousPasswords;
  late Future<String> Function() previousDirProvider;
  final coordinator = BackupCoordinator.instance;
  final baseNow = DateTime.utc(2026, 1, 10, 12).millisecondsSinceEpoch;
  late int now;

  BackupSettings settings({
    bool auto = true,
    int interval = 24,
    bool wifiOnly = true,
    bool quickSync = false,
  }) => BackupSettings(
    autoBackup: auto,
    autoBackupIntervalHours: interval,
    wifiOnly: wifiOnly,
    quickSync: quickSync,
  );

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-coordinator-');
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
    now = baseNow;
    api = _FakeConfigApi(<String, String>{
      kAutoBackupKey: '1',
      kAutoBackupIntervalKey: '24',
      kBackupDeviceNameKey: 'Pixel 8',
      kBackupInstallIdKey: 'a1b2',
      kBackupLastMsKey: '0',
    });
    RustLib.initMock(api: api);
    BackupSettingsStore.resetForTest();
    RecoveryCoordinator.instance.resetForTest();
    coordinator.resetForTest();
    coordinator.debugEnsureReady = () async {};
    coordinator.debugNowMs = () => now;
    coordinator.debugLoadSettings = () async => settings();
    BackupService.debugNowMs = baseNow;
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '9.9.9',
      versionCode: 1,
      packageName: 'com.rstar.app',
    );
    secrets = _FakeSecrets();
    previousSecrets = SecureSecrets.replaceForTest(secrets);
    previousPasswords = BackupPasswords.replaceForTest(
      _FakePasswordStore('password123'),
    );
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    AlipanClient.resetAuthDebugForTest();
  });

  tearDown(() {
    coordinator.resetForTest();
    RecoveryCoordinator.instance.resetForTest();
    SecureSecrets.replaceForTest(previousSecrets);
    BackupPasswords.replaceForTest(previousPasswords);
    replaceDirectoryProviderForTest(previousDirProvider);
    BackupService.debugNowMs = null;
    BackupService.debugStorageFreeBytes = null;
    BackupService.debugAppVersion = null;
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('单飞：并发 runAuto 返回同一 Future，只执行一次', () async {
    final gate = Completer<void>();
    var localCalls = 0;
    coordinator.debugLocalAuto = () async {
      localCalls++;
      await gate.future;
      api.configs[kBackupLastMsKey] = '$now';
      return true;
    };

    final first = coordinator.runAuto();
    final second = coordinator.runAuto();
    expect(identical(first, second), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(localCalls, 1);
    gate.complete();
    final results = await Future.wait(<Future<BackupRunResult>>[first, second]);
    expect(results, hasLength(2));
    expect(results.first.attemptedAtMs, now);
    expect(results.first.anySucceeded, isTrue);
    expect(localCalls, 1);
    expect(api.configs[kBackupLastAttemptMsKey], '$now');

    // 完成后再次调用可开始新一轮（不是永久单飞）。
    now += kBackupMinAutoDebounceMs;
    api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
    final again = await coordinator.runAuto();
    expect(again.didAttempt, isTrue);
    expect(localCalls, 2);
  });

  test('与 RecoveryCoordinator 互斥：恢复进行中自动与手动都跳过', () async {
    final gate = Completer<void>();
    final held = RecoveryCoordinator.instance.runExclusive(() => gate.future);
    expect(RecoveryCoordinator.instance.inProgress, isTrue);
    var localCalls = 0;
    coordinator.debugLocalAuto = () async {
      localCalls++;
      return true;
    };

    final auto = await coordinator.runAuto();
    expect(auto.skippedRecovery, isTrue);
    expect(localCalls, 0);

    final manual = await coordinator.runManual(target: BackupTargetKind.local);
    expect(manual.skipped, isTrue);
    expect(manual.succeeded, isFalse);

    gate.complete();
    await held;
    final after = await coordinator.runAuto();
    expect(after.skippedRecovery, isFalse);
    expect(localCalls, 1);
  });

  test('统一间隔（6/12/24/72/168h）与 5 分钟防抖：持久化尝试时间、时钟回拨保守跳过', () async {
    var localCalls = 0;
    coordinator.debugLocalAuto = () async {
      localCalls++;
      api.configs[kBackupLastMsKey] = '$now';
      return true;
    };
    // 距上次成功 25h：24h 间隔到期，执行并持久化尝试时间。
    api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
    final first = await coordinator.runAuto();
    expect(first.didAttempt, isTrue);
    expect(localCalls, 1);
    expect(api.configs[kBackupLastAttemptMsKey], '$now');

    // 1 分钟后：5 分钟防抖窗口内跳过。
    now += 60 * 1000;
    final debounced = await coordinator.runAuto();
    expect(debounced.skippedDebounce, isTrue);
    expect(localCalls, 1);

    // 满 5 分钟但距上次成功不足 24h：按间隔跳过。
    now += 4 * 60 * 1000;
    final interval = await coordinator.runAuto();
    expect(interval.skippedInterval, isTrue);
    expect(localCalls, 1);

    // 6h 间隔：距上次成功 7h → 执行；72h 间隔：同一状态跳过。
    now += 7 * 3600 * 1000;
    api.configs[kBackupLastMsKey] = '${now - 7 * 3600 * 1000}';
    api.configs[kBackupLastAttemptMsKey] = '0';
    coordinator.debugLoadSettings = () async => settings(interval: 6);
    final six = await coordinator.runAuto();
    expect(six.didAttempt, isTrue);
    expect(localCalls, 2);

    // 12h 间隔：距上次成功 11h 跳过，13h 触发。
    now += 7 * 3600 * 1000;
    api.configs[kBackupLastMsKey] = '${now - 11 * 3600 * 1000}';
    api.configs[kBackupLastAttemptMsKey] = '0';
    coordinator.debugLoadSettings = () async => settings(interval: 12);
    final twelveEarly = await coordinator.runAuto();
    expect(twelveEarly.skippedInterval, isTrue);
    expect(localCalls, 2);
    api.configs[kBackupLastMsKey] = '${now - 13 * 3600 * 1000}';
    final twelve = await coordinator.runAuto();
    expect(twelve.didAttempt, isTrue);
    expect(localCalls, 3);

    now += 7 * 3600 * 1000;
    api.configs[kBackupLastMsKey] = '${now - 7 * 3600 * 1000}';
    api.configs[kBackupLastAttemptMsKey] = '0';
    coordinator.debugLoadSettings = () async => settings(interval: 72);
    final seventyTwo = await coordinator.runAuto();
    expect(seventyTwo.skippedInterval, isTrue);
    expect(localCalls, 3);

    // 168h 间隔：距上次成功 100h 仍不足；169h 触发。
    now += 100 * 3600 * 1000;
    api.configs[kBackupLastMsKey] = '${now - 100 * 3600 * 1000}';
    api.configs[kBackupLastAttemptMsKey] = '0';
    coordinator.debugLoadSettings = () async => settings(interval: 168);
    expect((await coordinator.runAuto()).skippedInterval, isTrue);
    api.configs[kBackupLastMsKey] = '${now - 169 * 3600 * 1000}';
    expect((await coordinator.runAuto()).didAttempt, isTrue);
    expect(localCalls, 4);

    // 时钟回拨：上次尝试时间在未来 → 保守跳过并标记 clockRollback。
    coordinator.debugLoadSettings = () async => settings(interval: 24);
    api.configs[kBackupLastMsKey] = '0';
    api.configs[kBackupLastAttemptMsKey] = '${now + 10 * 60 * 1000}';
    final rollback = await coordinator.runAuto();
    expect(rollback.skippedDebounce, isTrue);
    expect(rollback.clockRollback, isTrue);
    expect(localCalls, 4);
  });

  test('仅 Wi-Fi 门控：非 Wi-Fi 自动本地照跑、云跳过；Wi-Fi 时多目标齐跑', () async {
    useWifiForTest(false);
    var localCalls = 0;
    var alipanCalls = 0;
    var webdavCalls = 0;
    coordinator.debugLocalAuto = () async {
      localCalls++;
      api.configs[kBackupLastMsKey] = '$now';
      return true;
    };
    coordinator.debugAlipanAuto = (s, instant) async {
      alipanCalls++;
      return const CloudAutoOutcome(attempted: true, succeeded: true);
    };
    coordinator.debugWebDavUpload = ({required bool auto}) async {
      webdavCalls++;
      return const CloudUploadOutcome(rstarName: _newName);
    };
    secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
      const WebDavCredentials(
        serverUrl: 'https://dav.example.test/dav/',
        username: 'synthetic',
        appPassword: 'synthetic-app-password',
      ).toJson(),
    );

    final offline = await coordinator.runAuto();
    expect(localCalls, 1);
    expect(alipanCalls, 0, reason: '移动网络下自动云备份不执行');
    expect(webdavCalls, 0);
    final local = offline.outcomes.firstWhere(
      (o) => o.target == BackupTargetKind.local,
    );
    expect(local.succeeded, isTrue);
    final alipan = offline.outcomes.firstWhere(
      (o) => o.target == BackupTargetKind.alipan,
    );
    expect(alipan.skipped, isTrue);
    final webdav = offline.outcomes.firstWhere(
      (o) => o.target == BackupTargetKind.webdav,
    );
    expect(webdav.skipped, isTrue);
    expect(api.configs.containsKey(kAlipanLastErrorKey), isFalse);

    // 切到非计费 Wi-Fi：本地 + 阿里云盘 + WebDAV 同时执行。
    useWifiForTest(true);
    now += kBackupMinAutoDebounceMs;
    api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
    final online = await coordinator.runAuto();
    expect(localCalls, 2);
    expect(alipanCalls, 1);
    expect(webdavCalls, 1);
    expect(online.outcomes, hasLength(3));
    expect(online.outcomes.every((o) => o.succeeded), isTrue);
  });

  test('wifiOnly 关闭时非 Wi-Fi 自动云目标也执行', () async {
    useWifiForTest(false);
    coordinator.debugLoadSettings = () async => settings(wifiOnly: false);
    var alipanCalls = 0;
    coordinator.debugLocalAuto = () async => true;
    coordinator.debugAlipanAuto = (s, instant) async {
      alipanCalls++;
      return const CloudAutoOutcome(attempted: true, succeeded: true);
    };
    final result = await coordinator.runAuto();
    expect(alipanCalls, 1);
    expect(
      result.outcomes
          .firstWhere((o) => o.target == BackupTargetKind.alipan)
          .succeeded,
      isTrue,
    );
  });

  test('WebDAV 自动失败后退避 15 分钟：窗口内跳过、到期后重试并清失败时间', () async {
    useWifiForTest(true);
    var webdavCalls = 0;
    var fail = true;
    coordinator.debugLocalAuto = () async {
      api.configs[kBackupLastMsKey] = '$now';
      return true;
    };
    coordinator.debugWebDavUpload = ({required bool auto}) async {
      webdavCalls++;
      if (fail) {
        throw const WebDavException(kWebDavErrNetwork, message: 'offline');
      }
      return const CloudUploadOutcome(rstarName: _newName);
    };
    secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
      const WebDavCredentials(
        serverUrl: 'https://dav.example.test/dav/',
        username: 'synthetic',
        appPassword: 'synthetic-app-password',
      ).toJson(),
    );

    // 首次自动上传失败：记录失败时间。
    final failAt = now;
    final first = await coordinator.runAuto();
    final firstDav = first.outcomes.firstWhere(
      (o) => o.target == BackupTargetKind.webdav,
    );
    expect(firstDav.attempted, isTrue);
    expect(firstDav.error, isNotEmpty);
    expect(webdavCalls, 1);
    expect(api.configs[kBackupLastWebDavFailMsKey], '$failAt');

    // 5 分钟防抖过后但仍在 15 分钟退避窗口内：不再探测 WebDAV，本地照跑。
    now = failAt + kBackupMinAutoDebounceMs;
    api.configs[kBackupLastAttemptMsKey] = '0';
    api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
    final second = await coordinator.runAuto();
    final secondDav = second.outcomes.firstWhere(
      (o) => o.target == BackupTargetKind.webdav,
    );
    expect(secondDav.attempted, isFalse);
    expect(secondDav.skipped, isTrue);
    expect(webdavCalls, 1, reason: '退避窗口内不应重复请求 WebDAV');
    expect(api.configs[kBackupLastWebDavFailMsKey], '$failAt');

    // 到达 15 分钟边界：允许重试；成功后清空失败时间键。
    now = failAt + kBackupWebDavRetryBackoffMs;
    api.configs[kBackupLastAttemptMsKey] = '0';
    api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
    fail = false;
    final third = await coordinator.runAuto();
    final thirdDav = third.outcomes.firstWhere(
      (o) => o.target == BackupTargetKind.webdav,
    );
    expect(thirdDav.attempted, isTrue);
    expect(thirdDav.succeeded, isTrue);
    expect(thirdDav.uploadedName, _newName);
    expect(webdavCalls, 2);
    expect(api.configs[kBackupLastWebDavFailMsKey] ?? '', isEmpty);
  });

  test('手动：不受间隔/防抖限制；本地随时可用，云移动网络需显式确认', () async {
    useWifiForTest(false);
    // 刚成功且处于防抖窗口内：自动会跳过，手动本地仍真实落盘。
    api.configs[kBackupLastMsKey] = '$now';
    api.configs[kBackupLastAttemptMsKey] = '$now';
    coordinator.debugLoadSettings = () async => settings(auto: false);
    expect((await coordinator.runAuto()).skippedDisabled, isTrue);

    final local = await coordinator.runManual(target: BackupTargetKind.local);
    expect(local.succeeded, isTrue);
    expect(local.uploadedName, contains('-manual.rstar'));
    expect(
      File('${backupDir.path}/${local.uploadedName}').existsSync(),
      isTrue,
    );
    expect(api.rstarDirs, isNotEmpty);
    expect(api.configs[kBackupLastMsKey], '$now');

    // 云目标在移动网络下返回 needsWifiConfirmation，且不调用上传。
    var uploadCalls = 0;
    coordinator.debugAlipanAuto = (s, instant) async {
      uploadCalls++;
      return const CloudAutoOutcome(attempted: true, succeeded: true);
    };
    final alipan = await coordinator.runManual(target: BackupTargetKind.alipan);
    expect(alipan.needsWifiConfirmation, isTrue);
    expect(alipan.succeeded, isFalse);
    expect(uploadCalls, 0);
    final webdav = await coordinator.runManual(target: BackupTargetKind.webdav);
    expect(webdav.needsWifiConfirmation, isTrue);
  });

  group('快速同步', () {
    void enableAlipanQuickSync({bool wifi = true, bool quickSync = true}) {
      useWifiForTest(wifi);
      api.configs[kAlipanClientId] = 'synthetic-client';
      api.configs[kAlipanDriveId] = 'drive';
      api.configs[kAlipanFolderId] = 'folder';
      AlipanClient.debugConfigs = <String, String>{
        kAlipanClientId: 'synthetic-client',
        kAlipanDriveId: 'drive',
        kAlipanFolderId: 'folder',
        kAlipanTokenBundle: '{"access":"a","refresh":"r","expires_ms":9999999999999,"needs_reauth":false}',
      };
      coordinator.debugLoadSettings = () async =>
          settings(quickSync: quickSync);
    }

    test('云端 ID 变化需二选一；acknowledge 清除待选状态', () async {
      enableAlipanQuickSync();
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();
      api.configs[kBackupDbDirtySeqKey] = '5';
      var uploads = 0;
      coordinator.debugQuickSyncUploadAlipan = () async => uploads++;
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f2', name: _newName, size: 1, etag: '"e2"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s2"}';

      final result = await coordinator.runQuickSyncIfEnabled();
      expect(result, isNotNull);
      expect(result!.needsUserChoice, isTrue);
      expect(result.firstChoice!.targetId, 'alipan');
      expect(
        result.firstChoice!.result.action,
        QuickSyncAction.needsUserChoice,
      );
      expect(uploads, 0, reason: '二选一前不得自动覆盖云端');
      expect(coordinator.quickSyncState.value, isNotNull);

      coordinator.acknowledgeRemoteRestoreChoice(result.firstChoice!);
      expect(coordinator.quickSyncState.value, isNull);

      // 移动网络下「保留本机覆盖」需要流量确认，不直接上传。
      useWifiForTest(false);
      final override = await coordinator.keepLocalQuickSyncOverride(
        choice: result.firstChoice!,
      );
      expect(override.needsWifiConfirmation, isTrue);
      expect(uploads, 0);
    });

    test('云端未变且 dirty 递增：自动上传；无变化：up-to-date', () async {
      enableAlipanQuickSync();
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f1', name: _baseName, size: 1, etag: '"e1"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s1"}';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();

      var uploads = 0;
      coordinator.debugQuickSyncUploadAlipan = () async {
        uploads++;
        await BackupQuickSync.recordUploaded(name: _newName, dirtySeq: 6);
      };

      // 无变化：不自动上传。
      api.configs[kBackupDbDirtySeqKey] = '5';
      final same = await coordinator.runQuickSyncIfEnabled();
      expect(same!.needsUserChoice, isFalse);
      expect(same.results.single.result.action, QuickSyncAction.upToDate);
      expect(uploads, 0);
      expect(coordinator.quickSyncState.value, isNull);

      // dirty 递增（6 > 5）：自动上传。
      api.configs[kBackupDbDirtySeqKey] = '6';
      final dirty = await coordinator.runQuickSyncIfEnabled();
      expect(dirty!.results.single.result.action, QuickSyncAction.uploadLocal);
      expect(uploads, 1);
    });

    test('±24h 时钟漂移：快速同步决策与上传动作不变', () async {
      enableAlipanQuickSync();
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f1', name: _baseName, size: 1, etag: '"e1"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s1"}';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();
      api.configs[kBackupDbDirtySeqKey] = '6';
      var uploads = 0;
      coordinator.debugQuickSyncUploadAlipan = () async => uploads++;

      for (final offset in <int>[-24, 0, 24]) {
        now = baseNow + offset * 3600 * 1000;
        final result = await coordinator.runQuickSyncIfEnabled();
        expect(
          result!.results.single.result.action,
          QuickSyncAction.uploadLocal,
        );
      }
      expect(uploads, 3);
    });

    test('快速同步关闭或非 Wi-Fi 时不检查不上传', () async {
      enableAlipanQuickSync(quickSync: false);
      var listed = 0;
      coordinator.debugQuickSyncAlipanList = () async {
        listed++;
        return const <CloudFile>[];
      };
      expect(await coordinator.runQuickSyncIfEnabled(), isNull);
      expect(listed, 0);

      enableAlipanQuickSync(wifi: false);
      final skipped = await coordinator.runQuickSyncIfEnabled();
      expect(skipped, isNotNull);
      expect(skipped!.skipped, isTrue);
      expect(listed, 0);
    });

    test('快速同步开启：远端变化+间隔到期先二选一，云上传 0；记账保存钩子不覆盖', () async {
      enableAlipanQuickSync();
      api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
      api.configs[kBackupLastAttemptMsKey] = '0';
      api.configs[kBackupDbDirtySeqKey] = '7';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 6,
      ).encode();
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f2', name: _newName, size: 1, etag: '"e2"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s2"}';
      var quickUploads = 0;
      var autoCalls = 0;
      var localCalls = 0;
      coordinator.debugQuickSyncUploadAlipan = () async => quickUploads++;
      coordinator.debugAlipanAuto = (s, instant) async {
        autoCalls++;
        return const CloudAutoOutcome(attempted: true, succeeded: true);
      };
      coordinator.debugLocalAuto = () async {
        localCalls++;
        return true;
      };

      final run = await coordinator.onStartupOrResume();
      expect(run.needsUserChoice, isTrue);
      expect(run.quickSync?.needsUserChoice, isTrue);
      expect(coordinator.quickSyncState.value?.needsUserChoice, isTrue);
      expect(quickUploads, 0);
      expect(autoCalls, 0);
      expect(localCalls, 0, reason: '二选一前不跑间隔自动备份');

      // 同状态下一次记账保存钩子：先比较云端 ID，仍不得自动上传。
      coordinator.quickSyncDebounceWindow = const Duration(milliseconds: 40);
      api.configs[kBackupDbDirtySeqKey] = '8';
      await coordinator.onBookkeepingSaved();
      expect(quickUploads, 0);
      expect(autoCalls, 0);
      expect(coordinator.quickSyncState.value?.needsUserChoice, isTrue);
    });

    test('快速同步开启：远端未变+dirty 递增，onStartupOrResume 自动上传且不走直接云自动', () async {
      enableAlipanQuickSync();
      api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
      api.configs[kBackupLastAttemptMsKey] = '0';
      api.configs[kBackupDbDirtySeqKey] = '6';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f1', name: _baseName, size: 1, etag: '"e1"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s1"}';
      var quickUploads = 0;
      var autoCalls = 0;
      var localCalls = 0;
      coordinator.debugQuickSyncUploadAlipan = () async => quickUploads++;
      coordinator.debugAlipanAuto = (s, instant) async {
        autoCalls++;
        return const CloudAutoOutcome(attempted: true, succeeded: true);
      };
      coordinator.debugLocalAuto = () async {
        localCalls++;
        api.configs[kBackupLastMsKey] = '$now';
        return true;
      };

      final run = await coordinator.onStartupOrResume();
      expect(run.needsUserChoice, isFalse);
      expect(quickUploads, 1);
      expect(autoCalls, 0);
      expect(localCalls, 1);
    });

    test('快速同步开启：runAuto 仅本地照常，阿里云盘/WebDAV 自动云上传跳过', () async {
      enableAlipanQuickSync();
      secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
        const WebDavCredentials(
          serverUrl: 'https://dav.example.test/dav/',
          username: 'synthetic',
          appPassword: 'synthetic-app-password',
        ).toJson(),
      );
      api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
      var localCalls = 0;
      var alipanCalls = 0;
      var webdavCalls = 0;
      coordinator.debugLocalAuto = () async {
        localCalls++;
        return true;
      };
      coordinator.debugAlipanAuto = (s, instant) async {
        alipanCalls++;
        return const CloudAutoOutcome(attempted: true, succeeded: true);
      };
      coordinator.debugWebDavUpload = ({required bool auto}) async {
        webdavCalls++;
        return const CloudUploadOutcome(rstarName: _newName);
      };

      final run = await coordinator.runAuto();
      expect(localCalls, 1);
      expect(alipanCalls, 0);
      expect(webdavCalls, 0);
      expect(run.outcomes, hasLength(3));
      expect(
        run.outcomes
            .firstWhere((o) => o.target == BackupTargetKind.alipan)
            .skipped,
        isTrue,
      );
      expect(
        run.outcomes
            .firstWhere((o) => o.target == BackupTargetKind.webdav)
            .skipped,
        isTrue,
      );
    });

    test('WebDAV 快速同步：云端 ID 变化需二选一，未变+dirty 走 WebDAV 上传', () async {
      useWifiForTest(true);
      api.configs.remove(kAlipanClientId);
      coordinator.debugLoadSettings = () async => settings(quickSync: true);
      secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
        const WebDavCredentials(
          serverUrl: 'https://dav.example.test/dav/',
          username: 'synthetic',
          appPassword: 'synthetic-app-password',
        ).toJson(),
      );
      coordinator.debugWebDavList = () async => <CloudFile>[
        const CloudFile(
          fileId: 'v5/x.rstar',
          name: _newName,
          size: 1,
          etag: '"e2"',
        ),
      ];
      coordinator.debugWebDavMetaReader = (name) async => '{"sha256":"s2"}';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();
      api.configs[kBackupDbDirtySeqKey] = '5';

      final choice = await coordinator.runQuickSyncIfEnabled();
      expect(choice!.needsUserChoice, isTrue);
      expect(choice.firstChoice!.targetId, 'webdav');

      // 云端未变 + dirty 递增 → 自动走 WebDAV 上传。
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _newName,
        etag: '"e2"',
        sha256: 's2',
        dirtySeq: 5,
      ).encode();
      api.configs[kBackupDbDirtySeqKey] = '6';
      var webdavUploads = 0;
      coordinator.debugQuickSyncUploadWebDav = () async => webdavUploads++;
      final upload = await coordinator.runQuickSyncIfEnabled();
      expect(upload!.results.single.targetId, 'webdav');
      expect(upload.results.single.result.action, QuickSyncAction.uploadLocal);
      expect(webdavUploads, 1);
    });

    test('双目标游标隔离：两远端未变各自 upToDate；仅一端变化只该目标 needsUserChoice', () async {
      enableAlipanQuickSync();
      secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
        const WebDavCredentials(
          serverUrl: 'https://dav.example.test/dav/',
          username: 'synthetic',
          appPassword: 'synthetic-app-password',
        ).toJson(),
      );
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f1', name: _baseName, size: 1, etag: '"e1"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s1"}';
      coordinator.debugWebDavList = () async => <CloudFile>[
        const CloudFile(fileId: 'v1', name: _newName, size: 1, etag: '"e2"'),
      ];
      coordinator.debugWebDavMetaReader = (name) async => '{"sha256":"s2"}';
      await BackupQuickSync.recordUploaded(
        target: kBackupSyncTargetAlipan,
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      );
      await BackupQuickSync.recordUploaded(
        target: kBackupSyncTargetWebDav,
        name: _newName,
        etag: '"e2"',
        sha256: 's2',
        dirtySeq: 5,
      );
      api.configs[kBackupDbDirtySeqKey] = '5';
      var uploads = 0;
      coordinator.debugQuickSyncUploadAlipan = () async => uploads++;
      coordinator.debugQuickSyncUploadWebDav = () async => uploads++;

      final both = await coordinator.runQuickSyncIfEnabled();
      expect(both, isNotNull);
      expect(both!.results, hasLength(2));
      expect(
        both.results.every((r) => r.result.action == QuickSyncAction.upToDate),
        isTrue,
      );
      expect(uploads, 0);
      expect(coordinator.quickSyncState.value, isNull);

      // 仅阿里云盘远端变化：只有该目标需二选一，WebDAV 仍 upToDate。
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f3', name: _thirdName, size: 1, etag: '"e3"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s3"}';
      final changed = await coordinator.runQuickSyncIfEnabled();
      expect(changed, isNotNull);
      final alipan = changed!.results.firstWhere((r) => r.targetId == 'alipan');
      final webdav = changed.results.firstWhere((r) => r.targetId == 'webdav');
      expect(alipan.result.action, QuickSyncAction.needsUserChoice);
      expect(webdav.result.action, QuickSyncAction.upToDate);
      expect(changed.needsUserChoice, isTrue);
      expect(changed.firstChoice!.targetId, 'alipan');
      expect(uploads, 0);
    });

    test('双目标二选一覆盖：只移除选中目标待选，另一端不误报', () async {
      enableAlipanQuickSync();
      secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
        const WebDavCredentials(
          serverUrl: 'https://dav.example.test/dav/',
          username: 'synthetic',
          appPassword: 'synthetic-app-password',
        ).toJson(),
      );
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f2', name: _newName, size: 1, etag: '"e2"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s2"}';
      coordinator.debugWebDavList = () async => <CloudFile>[
        const CloudFile(fileId: 'v2', name: _newName, size: 1, etag: '"e2"'),
      ];
      coordinator.debugWebDavMetaReader = (name) async => '{"sha256":"s2"}';
      await BackupQuickSync.recordUploaded(
        target: kBackupSyncTargetAlipan,
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      );
      await BackupQuickSync.recordUploaded(
        target: kBackupSyncTargetWebDav,
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      );
      api.configs[kBackupDbDirtySeqKey] = '5';

      final initial = await coordinator.runQuickSyncIfEnabled();
      expect(initial!.results, hasLength(2));
      expect(initial.needsUserChoice, isTrue);
      expect(
        initial.results.every(
          (r) => r.result.action == QuickSyncAction.needsUserChoice,
        ),
        isTrue,
      );
      final alipanChoice = initial.results.firstWhere(
        (r) => r.targetId == 'alipan',
      );
      final webdavChoice = initial.results.firstWhere(
        (r) => r.targetId == 'webdav',
      );

      var manualCalls = 0;
      coordinator.debugManualCloudUpload = (target) async {
        manualCalls++;
        await BackupQuickSync.recordUploaded(
          target: target == BackupTargetKind.alipan
              ? kBackupSyncTargetAlipan
              : kBackupSyncTargetWebDav,
          name: _newName,
          etag: '"e2"',
          sha256: 's2',
          dirtySeq: 5,
        );
        return const CloudUploadOutcome(rstarName: _newName);
      };

      final alipanOverride = await coordinator.keepLocalQuickSyncOverride(
        choice: alipanChoice,
        allowCellular: true,
      );
      expect(alipanOverride.succeeded, isTrue);
      expect(manualCalls, 1);
      final remaining = coordinator.quickSyncState.value;
      expect(remaining, isNotNull);
      expect(remaining!.results.any((r) => r.targetId == 'alipan'), isFalse);
      expect(
        remaining.results
            .singleWhere((r) => r.targetId == 'webdav')
            .result
            .action,
        QuickSyncAction.needsUserChoice,
      );

      final afterOne = await coordinator.runQuickSyncIfEnabled();
      expect(
        afterOne!.results
            .firstWhere((r) => r.targetId == 'alipan')
            .result
            .action,
        QuickSyncAction.upToDate,
      );
      expect(
        afterOne.results
            .firstWhere((r) => r.targetId == 'webdav')
            .result
            .action,
        QuickSyncAction.needsUserChoice,
      );
      expect(afterOne.firstChoice!.targetId, 'webdav');

      final webdavOverride = await coordinator.keepLocalQuickSyncOverride(
        choice: webdavChoice,
        allowCellular: true,
      );
      expect(webdavOverride.succeeded, isTrue);
      expect(manualCalls, 2);
      expect(coordinator.quickSyncState.value, isNull);
      final settled = await coordinator.runQuickSyncIfEnabled();
      expect(
        settled!.results.every(
          (r) => r.result.action == QuickSyncAction.upToDate,
        ),
        isTrue,
      );
    });

    test('空云盘快速同步：dirty 递增时 onStartupOrResume 自动上传首包', () async {
      enableAlipanQuickSync();
      api.configs[kBackupLastMsKey] = '${now - 25 * 3600 * 1000}';
      api.configs[kBackupLastAttemptMsKey] = '0';
      api.configs[kBackupDbDirtySeqKey] = '1';
      api.configs.remove(kBackupLastSyncedIdKey);
      var listed = 0;
      var uploads = 0;
      var localCalls = 0;
      coordinator.debugQuickSyncAlipanList = () async {
        listed++;
        return const <CloudFile>[];
      };
      coordinator.debugQuickSyncUploadAlipan = () async {
        uploads++;
        await BackupQuickSync.recordUploaded(
          target: kBackupSyncTargetAlipan,
          name: _baseName,
          sha256: 's1',
          dirtySeq: 1,
        );
      };
      coordinator.debugLocalAuto = () async {
        localCalls++;
        return true;
      };

      final run = await coordinator.onStartupOrResume();
      expect(listed, 1);
      expect(run.quickSync, isNotNull);
      expect(
        run.quickSync!.results.single.result.action,
        QuickSyncAction.uploadLocal,
      );
      expect(run.needsUserChoice, isFalse);
      expect(uploads, 1, reason: '空云盘有 dirty 必须自动上传首包');
      expect(localCalls, 1);
      expect((await BackupQuickSync.loadLastSyncedId())!.name, _baseName);
    });

    test('空云盘快速同步：WebDAV 空列表且有 dirty 自动上传首包', () async {
      useWifiForTest(true);
      api.configs.remove(kAlipanClientId);
      coordinator.debugLoadSettings = () async => settings(quickSync: true);
      secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
        const WebDavCredentials(
          serverUrl: 'https://dav.example.test/dav/',
          username: 'synthetic',
          appPassword: 'synthetic-app-password',
        ).toJson(),
      );
      api.configs[kBackupDbDirtySeqKey] = '2';
      var listed = 0;
      var uploads = 0;
      coordinator.debugWebDavList = () async {
        listed++;
        return const <CloudFile>[];
      };
      coordinator.debugQuickSyncUploadWebDav = () async {
        uploads++;
        await BackupQuickSync.recordUploaded(
          target: kBackupSyncTargetWebDav,
          name: _newName,
          etag: '"e2"',
          sha256: 's2',
          dirtySeq: 2,
        );
      };

      final result = await coordinator.runQuickSyncIfEnabled();
      expect(result, isNotNull);
      expect(result!.results.single.targetId, 'webdav');
      expect(result.results.single.result.action, QuickSyncAction.uploadLocal);
      expect(listed, 1);
      expect(uploads, 1);
    });

    test('快速同步单飞：并发调用共享在途 Future，只检查一次', () async {
      enableAlipanQuickSync();
      final entered = Completer<void>();
      final gate = Completer<void>();
      var listed = 0;
      coordinator.debugQuickSyncAlipanList = () async {
        listed++;
        entered.complete();
        await gate.future;
        return const <CloudFile>[];
      };
      api.configs[kBackupDbDirtySeqKey] = '0';

      final first = coordinator.runQuickSyncIfEnabled();
      final second = coordinator.runQuickSyncIfEnabled();
      expect(identical(first, second), isTrue);
      await entered.future;
      expect(listed, 1);
      gate.complete();
      final results = await Future.wait(<Future<QuickSyncCheckResult?>>[
        first,
        second,
      ]);
      expect(results, everyElement(isNotNull));
      expect(listed, 1);
      // 完成后可再次发起新一轮检查。
      await coordinator.runQuickSyncIfEnabled();
      expect(listed, 2);
    });

    test('恢复进行中快速同步跳过；恢复结束后可执行', () async {
      enableAlipanQuickSync();
      var listed = 0;
      coordinator.debugQuickSyncAlipanList = () async {
        listed++;
        return const <CloudFile>[];
      };
      final gate = Completer<void>();
      final held = RecoveryCoordinator.instance.runExclusive(() => gate.future);
      expect(RecoveryCoordinator.instance.inProgress, isTrue);

      final skipped = await coordinator.runQuickSyncIfEnabled();
      expect(skipped, isNull);
      expect(listed, 0);

      gate.complete();
      await held;
      final after = await coordinator.runQuickSyncIfEnabled();
      expect(after, isNotNull);
      expect(listed, 1);
    });

    test('连续记账 3 笔合并防抖为一次快速同步检查', () async {
      enableAlipanQuickSync();
      coordinator.quickSyncDebounceWindow = const Duration(milliseconds: 40);
      api.configs[kBackupDbDirtySeqKey] = '5';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();
      var listed = 0;
      coordinator.debugQuickSyncAlipanList = () async {
        listed++;
        return <CloudFile>[
          const CloudFile(fileId: 'f1', name: _baseName, size: 1, etag: '"e1"'),
        ];
      };
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s1"}';

      final futures = <Future<void>>[
        coordinator.onBookkeepingSaved(),
        coordinator.onBookkeepingSaved(),
        coordinator.onBookkeepingSaved(),
      ];
      expect(listed, 0, reason: '防抖窗口内不立即检查');
      await Future.wait(futures);
      expect(listed, 1, reason: '三笔连续记账合并为一次检查');

      // 下一次记账保存重新计时并触发新一次检查。
      await coordinator.onBookkeepingSaved();
      expect(listed, 2);
    });

    test('恢复云端后回写游标：recordRestoredRemote 让下次检查不再二选一', () async {
      enableAlipanQuickSync();
      api.configs[kBackupDbDirtySeqKey] = '9';
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: _baseName,
        etag: '"e1"',
        sha256: 's1',
        dirtySeq: 5,
      ).encode();
      var uploads = 0;
      coordinator.debugQuickSyncAlipanList = () async => <CloudFile>[
        const CloudFile(fileId: 'f2', name: _newName, size: 1, etag: '"e2"'),
      ];
      coordinator.debugAlipanMetaReader = (name) async => '{"sha256":"s2"}';
      coordinator.debugQuickSyncUploadAlipan = () async => uploads++;

      final before = await coordinator.runQuickSyncIfEnabled();
      expect(before!.needsUserChoice, isTrue);
      expect(coordinator.quickSyncState.value?.needsUserChoice, isTrue);

      await coordinator.recordRestoredRemote(
        targetId: kBackupSyncTargetAlipan,
        remote: const BackupSyncedId(
          name: _newName,
          etag: '"e2"',
          sha256: 's2',
        ),
        dirtySeq: await BackupQuickSync.readDirtySeq(),
      );
      expect(coordinator.quickSyncState.value, isNull);
      final stored = await BackupQuickSync.loadLastSyncedId(
        target: kBackupSyncTargetAlipan,
      );
      expect(stored!.name, _newName);
      expect(stored.etag, '"e2"');
      expect(stored.sha256, 's2');
      expect(stored.dirtySeq, 9);

      final after = await coordinator.runQuickSyncIfEnabled();
      expect(after!.needsUserChoice, isFalse);
      expect(after.results.single.result.action, QuickSyncAction.upToDate);
      expect(uploads, 0);
    });
  });
}
