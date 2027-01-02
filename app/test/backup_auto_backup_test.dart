// 自动备份口令门（M5 / ADR-0082 Q4-B）：无已存口令跳过本轮、不写/不覆盖 `.rstar`、
// 不推进成功时间、写提示键；有口令自动生成 v5 `embedded` 加密包。
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/platform/storage_space.dart';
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

class _FakePasswordStore implements BackupPasswordStore {
  _FakePasswordStore({required this.statusValue, this.password});

  BackupPasswordStatus statusValue;
  String? password;

  @override
  Future<BackupPasswordStatus> status() async => statusValue;

  @override
  Future<String?> getPassword() async => password;

  @override
  Future<bool> setPassword(String value) async {
    password = value;
    statusValue = const BackupPasswordStatus(has: true);
    return true;
  }

  @override
  Future<bool> clearPassword() async {
    password = null;
    statusValue = const BackupPasswordStatus(has: false);
    return true;
  }
}

class _FakeAutoApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};
  final List<
    ({
      String? password,
      String dir,
      String appVersion,
      RstarBackupPhotosMode photosMode,
      int nowMs,
      String? deviceName,
      String? installId,
    })
  >
  createRstarCalls =
      <
        ({
          String? password,
          String dir,
          String appVersion,
          RstarBackupPhotosMode photosMode,
          int nowMs,
          String? deviceName,
          String? installId,
        })
      >[];
  final List<RstarBackupPhotosMode> estimateCalls = <RstarBackupPhotosMode>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiEstimateRstarBackup ||
        name == #crateApiEstimateRstarBackupV5) {
      if (name == #crateApiEstimateRstarBackupV5) {
        estimateCalls.add(
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode,
        );
      }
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
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configs[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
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
      createRstarCalls.add((
        password: password,
        dir: dir,
        appVersion: appVersion,
        photosMode: photosMode,
        nowMs: nowMs,
        deviceName: deviceName,
        installId: installId,
      ));
      return Future<RstarBackupV5Dto>.value(
        RstarBackupV5Dto(
          path: '$dir/rstar-test.rstar',
          name: 'rstar-test.rstar',
          sizeBytes: 128,
          createdMs: nowMs,
          photoCount: 0,
          encrypted: password != null,
          formatVersion: 5,
          ruleOverrideIncluded: true,
          ruleSubscriptionCount: 1,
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
    if (name == #crateApiCreateRstarBackup) {
      throw StateError('自动备份应走 v5 embedded 入口');
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory backupDir;
  late Map<String, String> configs;
  late _FakeAutoApi api;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;
  late BackupPasswordStore previousStore;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-auto-backup-');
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
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() async {
    useNetworkGateForTest();
    backupDir = Directory('${root.path}/$kBackupDirName');
    if (await backupDir.exists()) await backupDir.delete(recursive: true);
    await backupDir.create(recursive: true);
    configs = <String, String>{
      kAutoBackupKey: '1',
      kAutoBackupIntervalKey: '24',
      kAutoBackupKeepKey: '5',
      kBackupLastMsKey: '1000',
      kBackupLastErrorKey: '',
    };
    api = _FakeAutoApi()..configs.addAll(configs);
    configs = api.configs;
    RustLib.initMock(api: api);
    RecoveryCoordinator.instance.resetForTest();
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    resetInflightForTest();
    previousStore = BackupPasswords.replaceForTest(
      _FakePasswordStore(statusValue: const BackupPasswordStatus(has: false)),
    );
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '2.5.1',
      versionCode: 20501,
      packageName: 'com.rstar.app',
    );
  });

  tearDown(() {
    BackupService.debugStorageFreeBytes = null;
    BackupService.debugAppVersion = null;
    BackupPasswords.replaceForTest(previousStore);
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    RustLib.dispose();
  });

  String expectedAutoNeedsPassword() =>
      RstarStrings.fromTag(PlatformDispatcher.instance.locale.languageCode)
          .backupAutoNeedsPasswordForRules;

  test('无已存口令：跳过本轮、不写/不覆盖 .rstar、不推进时间、写提示键', () async {
    final existing = File('${backupDir.path}/rstar-old.rstar')
      ..writeAsBytesSync(<int>[1, 2, 3]);
    final before = backupDir.listSync().map((e) => e.path).toList()..sort();

    final ok = await BackupService.runAutoLocalBackup();

    expect(ok, isFalse);
    expect(api.createRstarCalls, isEmpty);
    expect(api.configs[kBackupLastMsKey], '1000');
    expect(api.configs[kBackupLastErrorKey], expectedAutoNeedsPassword());
    expect(existing.readAsBytesSync(), <int>[1, 2, 3]);
    final after = backupDir.listSync().map((e) => e.path).toList()..sort();
    expect(after, before);
    expect(
      after
          .where((p) => p.toLowerCase().endsWith('.rstar'))
          .map((p) => p.split(Platform.pathSeparator).last)
          .toList(),
      <String>[existing.uri.pathSegments.last],
    );
  });

  test('密码存储不可用（has=false + error）：同样跳过并写需设置口令提示', () async {
    BackupPasswords.replaceForTest(
      _FakePasswordStore(
        statusValue: const BackupPasswordStatus(
          has: false,
          error: kBackupPasswordUnavailable,
        ),
      ),
    );

    final ok = await BackupService.runAutoLocalBackup();

    expect(ok, isFalse);
    expect(api.createRstarCalls, isEmpty);
    expect(api.configs[kBackupLastMsKey], '1000');
    expect(api.configs[kBackupLastErrorKey], expectedAutoNeedsPassword());
    expect(backupDir.listSync().whereType<File>(), isEmpty);
  });

  test('有已存口令：自动备份生成 v5 embedded 并清错误、推进成功时间', () async {
    BackupPasswords.replaceForTest(
      _FakePasswordStore(
        statusValue: const BackupPasswordStatus(has: true),
        password: 'password123',
      ),
    );
    // 预设一个旧错误，验证成功后清空。
    api.configs[kBackupLastErrorKey] = 'old error';

    final ok = await BackupService.runAutoLocalBackup();

    expect(ok, isTrue);
    expect(api.createRstarCalls, hasLength(1));
    expect(api.createRstarCalls.single.password, 'password123');
    expect(api.createRstarCalls.single.dir, backupDir.path);
    expect(
      api.createRstarCalls.single.photosMode,
      RstarBackupPhotosMode.embedded,
    );
    expect(api.createRstarCalls.single.appVersion, '2.5.1');
    expect(api.createRstarCalls.single.nowMs, greaterThan(1000));
    expect(api.estimateCalls, <RstarBackupPhotosMode>[
      RstarBackupPhotosMode.embedded,
    ]);
    expect(api.configs[kBackupLastErrorKey], '');
    final lastMs = int.parse(api.configs[kBackupLastMsKey]!);
    expect(lastMs, greaterThan(1000));
  });

  test('密码不可解密：不降级明文，写口令不可用错误且不推进时间', () async {
    BackupPasswords.replaceForTest(
      _FakePasswordStore(
        statusValue: const BackupPasswordStatus(has: true),
        password: null,
      ),
    );

    final ok = await BackupService.runAutoLocalBackup();

    expect(ok, isFalse);
    expect(api.createRstarCalls, isEmpty);
    expect(api.configs[kBackupLastMsKey], '1000');
    final s = RstarStrings.fromTag(
      PlatformDispatcher.instance.locale.languageCode,
    );
    expect(api.configs[kBackupLastErrorKey], s.backupPasswordUnavailable);
    expect(backupDir.listSync().whereType<File>(), isEmpty);
  });

  test('createRstarNow 透传口令（null=明文 / 非空=加密）并带真实版本/embedded', () async {
    await BackupService.createRstarNow();
    await BackupService.createRstarNow(password: 'password123');
    expect(api.createRstarCalls.map((c) => c.password).toList(), <String?>[
      null,
      'password123',
    ]);
    expect(
      api.createRstarCalls.map((c) => c.photosMode).toList(),
      <RstarBackupPhotosMode>[
        RstarBackupPhotosMode.embedded,
        RstarBackupPhotosMode.embedded,
      ],
    );
    expect(api.createRstarCalls.map((c) => c.appVersion).toList(), <String>[
      '2.5.1',
      '2.5.1',
    ]);
    expect(api.createRstarCalls.every((c) => c.nowMs > 0), isTrue);
    final installId = api.createRstarCalls.first.installId;
    expect(api.createRstarCalls.first.deviceName, 'phone');
    expect(isValidInstall4(installId!), isTrue);
    expect(api.createRstarCalls.last.deviceName, 'phone');
    expect(api.createRstarCalls.last.installId, installId);
    expect(api.configs[kBackupInstallIdKey], installId);
    expect(api.configs[kBackupLastErrorKey], '');
  });

  test('旧保留份数 3 迁移前后均被 BackupService 实际采用（不回落 10）', () async {
    // 迁移前：仅旧本地键 auto_backup_keep='3'。
    api.configs
      ..clear()
      ..addAll(<String, String>{
        kAutoBackupKey: '1',
        kAutoBackupIntervalKey: '24',
        kAutoBackupKeepKey: '3',
        kBackupLastMsKey: '1000',
        kBackupLastErrorKey: '',
      });
    void seedAutoPool() {
      for (var i = 1; i <= 12; i++) {
        final day = i.toString().padLeft(2, '0');
        File('${backupDir.path}/rstar-phone-a1b2-202601$day-000000-auto.rstar')
            .writeAsBytesSync(<int>[i]);
      }
      File('${backupDir.path}/rstar-backup-20250101-000000.rstar')
          .writeAsBytesSync(<int>[99]);
    }

    List<String> autoNames() => backupDir
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .where((name) => parseRstarBackupName(name)?.auto ?? false)
        .toList();

    seedAutoPool();
    expect((await BackupSettingsStore.load()).retentionCount, 3);
    await BackupService.createRstarNow();
    final afterLocal = backupDir.listSync().whereType<File>().toList();
    // 自动池只留 3 份（不是回落 10）；存量旧名文件受保护不参与计数。
    expect(autoNames(), hasLength(3));
    expect(
      autoNames(),
      contains('rstar-phone-a1b2-20260112-000000-auto.rstar'),
    );
    expect(
      autoNames(),
      isNot(contains('rstar-phone-a1b2-20260101-000000-auto.rstar')),
    );
    expect(
      afterLocal.map((f) => f.uri.pathSegments.last),
      contains('rstar-backup-20250101-000000.rstar'),
    );

    // 迁移后：仅旧云盘键 alipan_keep='3'，首次迁移后同样按 3 份保留清理。
    for (final file in afterLocal) {
      file.deleteSync();
    }
    api.configs
      ..clear()
      ..addAll(<String, String>{
        kAutoBackupKey: '1',
        kAutoBackupIntervalKey: '24',
        kBackupLastMsKey: '1000',
        kBackupLastErrorKey: '',
        kLegacyAlipanKeepKey: '3',
      });
    BackupSettingsStore.resetForTest();
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isTrue);
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs[kLegacyAlipanKeepKey], '3');
    expect((await BackupSettingsStore.load()).retentionCount, 3);
    seedAutoPool();
    await BackupService.createRstarNow();
    final afterMigration = backupDir.listSync().whereType<File>().toList();
    expect(autoNames(), hasLength(3));
    expect(
      afterMigration.map((f) => f.uri.pathSegments.last),
      contains('rstar-backup-20250101-000000.rstar'),
    );
  });

  test('createRstarNow appVersion 读取失败回退 unknown', () async {
    BackupService.debugAppVersion = () async => throw StateError('no platform');
    await BackupService.createRstarNow();
    expect(api.createRstarCalls.single.appVersion, 'unknown');
  });

  test('createRstarNow 空间不足：写包前失败，不生成包也不写成功状态', () async {
    BackupService.debugStorageFreeBytes = (_) async => 0;

    await expectLater(
      BackupService.createRstarNow(),
      throwsA(isA<InsufficientStorageException>()),
    );

    expect(api.createRstarCalls, isEmpty);
    expect(api.configs[kBackupLastMsKey], '1000');
    expect(api.configs[kBackupLastErrorKey], '');
  });

  testWidgets('备份页展示自动备份无口令提示', (tester) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final message = expectedAutoNeedsPassword();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        locale: const Locale('zh'),
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        home: BackupPage(
          loadSnapshot: () async => BackupSnapshot(
            dir: backupDir.path,
            files: const <BackupFileDto>[],
            auto: true,
            intervalHours: 24,
            keep: 5,
            lastMs: 1000,
            lastError: message,
          ),
          loadCloud: () async => const CloudSummary(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.textContaining(message), findsOneWidget);
  });
}
