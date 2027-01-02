// 76d Q1-C 恢复流程回归：备份页 `.rstar`/`.db` 与云端 `.db` 恢复的顺序/notice。
//
// 用 mock RustLib 记录 config 读写顺序：捕获在 commit 前、commit 后只刷新一次。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';
import 'support/storage_space_test_support.dart';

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

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

RstarRestorePreviewDto _rstarPreview() => RstarRestorePreviewDto(
  ticket: 'ticket-1',
  sourceDigest: 'a' * 64,
  createdMs: 0,
  schemaVersion: 12,
  detailCount: 1,
  amountSumCents: 100,
  photoCount: 0,
  bookCount: 1,
  currentBookId: 1,
  targetExists: false,
  targetDetailCount: 0,
  targetBookCount: 0,
  warnings: const <String>[],
  encrypted: false,
  migrationRequired: false,
  targetDigest: 'b' * 64,
  formatVersion: 4,
  rulesInBackup: true,
  ruleOverridePresent: true,
  ruleSubscriptionCount: 0,
  rulesRestoreMode: RstarRulesRestoreMode.replace,
  domains: const <RstarBackupDomain>[RstarBackupDomain.ledger],
  photosMode: RstarBackupPhotosMode.embedded,
  photoScope: RstarPhotoScope.detailsAndAvatars,
  photoManifestVersion: 0,
  photoKeySetSha256: '',
  deviceName: null,
  installId: null,
  externalStagingDir: null,
  domainSelectionSupported: false,
  externalPhotoManifestRequired: false,
);

BackupRestorePreviewDto _dbPreview() => const BackupRestorePreviewDto(
  migrationRequired: false,
  schemaVersion: 12,
  sourceDigest: 'a',
  targetDigest: 'b',
  previewDigest: 'c',
  detailCount: 1,
  amountSumCents: 100,
  bookCount: 1,
  currentBookId: 1,
  targetDetailCount: 0,
  targetBookCount: 0,
);

class _FlowApi implements RustLibApi {
  _FlowApi(this.values);

  final Map<String, String> values;
  final List<String> events = <String>[];
  String? restoredNetworkValue;
  bool clearNetworkOnRestore = false;
  bool failFirstNetworkRead = false;
  bool failNetworkReadAfterFirst = false;
  bool failNetworkWrite = false;
  int _networkReads = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      if (key == kNetworkEnabledKey) {
        _networkReads++;
        events.add('get:network_enabled');
        if (failFirstNetworkRead && _networkReads == 1) {
          throw StateError('old db unreadable');
        }
        if (failNetworkReadAfterFirst && _networkReads > 1) {
          throw StateError('new db unreadable');
        }
      }
      return Future<String>.value(values[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      final value = invocation.namedArguments[#value] as String;
      events.add('set:$key=$value');
      if (key == kNetworkEnabledKey && failNetworkWrite) {
        throw StateError('network write failed');
      }
      values[key] = value;
      return Future<void>.value();
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    if (name == #crateApiInspectRstarBackup) {
      return Future<RstarRestorePreviewDto>.value(_rstarPreview());
    }
    if (name == #crateApiCancelRstarRestore) {
      return Future<void>.value();
    }
    if (name == #crateApiInspectRestoreBackup) {
      return Future<BackupRestorePreviewDto>.value(_dbPreview());
    }
    if (name == #crateApiCommitRstarRestore) {
      events.add('commit:rstar');
      if (clearNetworkOnRestore) {
        values.remove(kNetworkEnabledKey);
      } else {
        final next = restoredNetworkValue;
        if (next != null) values[kNetworkEnabledKey] = next;
      }
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiRestoreBackup) {
      events.add('commit:db');
      if (clearNetworkOnRestore) {
        values.remove(kNetworkEnabledKey);
      } else {
        final next = restoredNetworkValue;
        if (next != null) values[kNetworkEnabledKey] = next;
      }
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiReloadSubscriptions) {
      return Future<SubscriptionsReloadDto>.value(
        SubscriptionsReloadDto(
          snapshotVersion: BigInt.one,
          packCount: 0,
          watch: const <String>[],
          notice: const <String>[],
          ocr: const <String>[],
          warnings: const <String>[],
        ),
      );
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

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  // 真实备份/恢复 IO 在全量并发时可能明显变慢；留足墙钟窗口。
  for (var i = 0; i < 400 && !done(); i++) {
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late _FlowApi api;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;

  setUpAll(() async {
    installGenerousStorageFreeBytes();
    root = await Directory.systemTemp.createTemp('rstar-restore-network-');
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
    removeStorageFreeBytesMock();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() {
    AlipanClient.resetAuthDebugForTest();
    NetworkGate.instance.resetForTest();
    RecoveryCoordinator.instance.resetForTest();
    PhotoSyncService.instance.resetForTest();
    resetInflightForTest();
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    NetworkGate.instance.resetForTest();
    RustLib.dispose();
  });

  Future<void> pumpBackup(WidgetTester tester) async {
    _tall(tester);
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => BackupSnapshot(
            dir: '/tmp/backups',
            files: <BackupFileDto>[
              BackupFileDto(
                path: '/tmp/backups/rstar-20260101-000000.db',
                name: 'rstar-20260101-000000.db',
                sizeBytes: 4,
                createdMs: 0,
                detailCount: 1,
                amountSumCents: 100,
                schemaVersion: 12,
                valid: true,
                legacy: false,
              ),
            ],
            auto: false,
            intervalHours: 24,
            keep: 5,
            lastMs: 0,
            bundles: const <RstarFileInfo>[
              RstarFileInfo(
                path: '/tmp/backups/rstar-backup-20260102-000000.rstar',
                name: 'rstar-backup-20260102-000000.rstar',
                sizeBytes: 4,
                createdMs: 0,
                encrypted: false,
              ),
            ],
          ),
          loadCloud: () async => const CloudSummary(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  const zhStrings = RstarStringsZh();

  Future<void> startLocalRstarRestore(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find.text(zhStrings.rstarPreviewTitle).evaluate().isNotEmpty,
    );
    await tester.tap(
      find.widgetWithText(FilledButton, zhStrings.backupRestore),
    );
  }

  Future<void> startLocalDbRestore(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const Key('backup-record-menu-rstar-20260101-000000.db')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('backup-action-restore-rstar-20260101-000000.db')),
    );
    await _drive(
      tester,
      () => find.text(zhStrings.backupRestore).evaluate().isNotEmpty,
    );
    await tester.tap(
      find.widgetWithText(FilledButton, zhStrings.backupRestore).last,
    );
  }

  Future<void> pumpBackupCloudDb(WidgetTester tester, _FlowApi flowApi) async {
    RustLib.initMock(api: flowApi);
    _tall(tester);
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => const BackupSnapshot(
            dir: '/tmp/backups',
            files: <BackupFileDto>[],
            auto: false,
            intervalHours: 24,
            keep: 5,
            lastMs: 0,
          ),
          loadCloud: () async => CloudSummary(
            connected: true,
            files: <AlipanFile>[
              AlipanFile(
                fileId: 'cloud-db',
                name: 'rstar-cloud-20260103-000000.db',
                size: 4,
                createdAt: '',
              ),
            ],
          ),
          downloadCloud: (fileId, destPath, {expectedSize}) async {
            File(destPath).writeAsBytesSync(<int>[1, 2, 3, 4]);
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> startCloudDbRestore(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find.text(zhStrings.backupCloudRestore).evaluate().isNotEmpty,
    );
    await tester.tap(
      find.widgetWithText(FilledButton, zhStrings.backupRestore).last,
    );
    // 第一层是云端下载确认（标题 backupCloudRestore），第二层是 .db 缺图预检
    // 确认（标题 backupRestore）；等第一层关闭且第二层出现后再确认。
    // 真实下载/预检 IO 在全量并发时可能较慢；留足墙钟窗口。
    for (
      var i = 0;
      i < 400 &&
          !(find.byType(AlertDialog).evaluate().isNotEmpty &&
              find.text(zhStrings.backupCloudRestore).evaluate().isEmpty);
      i++
    ) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(zhStrings.backupCloudRestore), findsNothing);
    await tester.tap(
      find.widgetWithText(FilledButton, zhStrings.backupRestore).last,
    );
  }

  testWidgets(
    '备份页 .rstar：本机关+备份开 → commit 前捕获、commit 后单次刷新并回写 0 + keptOff 提示',
    (tester) async {
      api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
        ..restoredNetworkValue = '1';
      RustLib.initMock(api: api);
      await pumpBackup(tester);

      const zh = RstarStringsZh();
      // 最新记录是 20260102 的 .rstar。
      await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
      await _drive(
        tester,
        () => find.text(zh.rstarPreviewTitle).evaluate().isNotEmpty,
      );
      await tester.tap(find.widgetWithText(FilledButton, zh.backupRestore));
      await _drive(
        tester,
        () => find.text(zh.restoreKeptNetworkOffNotice).evaluate().isNotEmpty,
      );

      expect(find.text(zh.restoreKeptNetworkOffNotice), findsOneWidget);
      expect(api.values[kNetworkEnabledKey], '0');
      final commitIdx = api.events.indexOf('commit:rstar');
      final reads = <int>[
        for (var i = 0; i < api.events.length; i++)
          if (api.events[i] == 'get:network_enabled') i,
      ];
      final writeIdx = api.events.indexOf('set:network_enabled=0');
      expect(commitIdx, greaterThan(reads.first), reason: '① 捕获必须早于 commit');
      expect(reads, hasLength(2), reason: '捕获 1 次 + commit 后单次刷新 1 次');
      expect(reads.last, greaterThan(commitIdx));
      expect(writeIdx, greaterThan(reads.last));
    },
  );

  testWidgets('备份页 .db：本机关+备份开 → 单次刷新回写 0 + keptOff 提示', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
      ..restoredNetworkValue = '1';
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    const zh = RstarStringsZh();
    await tester.tap(
      find.byKey(const Key('backup-record-menu-rstar-20260101-000000.db')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('backup-action-restore-rstar-20260101-000000.db')),
    );
    await _drive(
      tester,
      () => find.text(zh.backupRestore).evaluate().isNotEmpty,
    );
    // 确认 .db 通用弹窗（标题 s.backupRestore）。
    await tester.tap(find.widgetWithText(FilledButton, zh.backupRestore).last);
    await _drive(
      tester,
      () => find.text(zh.restoreKeptNetworkOffNotice).evaluate().isNotEmpty,
    );

    expect(find.text(zh.restoreKeptNetworkOffNotice), findsOneWidget);
    expect(api.values[kNetworkEnabledKey], '0');
    final commitIdx = api.events.indexOf('commit:db');
    final reads = <int>[
      for (var i = 0; i < api.events.length; i++)
        if (api.events[i] == 'get:network_enabled') i,
    ];
    expect(commitIdx, greaterThan(reads.first));
    expect(reads, hasLength(2));
    expect(reads.last, greaterThan(commitIdx));
    expect(
      api.events.indexOf('set:network_enabled=0'),
      greaterThan(reads.last),
    );
  });

  testWidgets('.db：恢复前读不到 + 恢复后读取成功 → adopted 提示、不写回', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
      ..restoredNetworkValue = '1'
      ..failFirstNetworkRead = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalDbRestore(tester);
    await _drive(
      tester,
      () => find
          .text(zhStrings.restoreAdoptedNetworkSettingNotice)
          .evaluate()
          .isNotEmpty,
    );

    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsOneWidget,
    );
    expect(api.values[kNetworkEnabledKey], '1');
    expect(api.events.where((e) => e == 'set:network_enabled=0'), isEmpty);
  });

  testWidgets('.db：恢复后读取失败 → readFailed 提示、保持关、不写 network_enabled', (
    tester,
  ) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
      ..restoredNetworkValue = '1'
      ..failNetworkReadAfterFirst = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalDbRestore(tester);
    await _drive(
      tester,
      () => find
          .text(zhStrings.restoreNetworkReadFailedNotice)
          .evaluate()
          .isNotEmpty,
    );

    expect(find.text(zhStrings.restoreNetworkReadFailedNotice), findsOneWidget);
    expect(NetworkGate.instance.enabled, isFalse);
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
  });

  testWidgets('.db：本机开+备份关 → 跟随关闭、无写回、无提示', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..restoredNetworkValue = '0';
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalDbRestore(tester);
    await _drive(
      tester,
      () =>
          api.events.contains('commit:db') &&
          find.byType(AlertDialog).evaluate().isEmpty,
    );

    expect(NetworkGate.instance.enabled, isFalse);
    expect(api.values[kNetworkEnabledKey], '0');
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(find.text(zhStrings.restoreKeptNetworkOffNotice), findsNothing);
  });

  testWidgets('.db：本机开+备份无 key → 默认开、无写回、无提示', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..clearNetworkOnRestore = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalDbRestore(tester);
    await _drive(
      tester,
      () =>
          api.events.contains('commit:db') &&
          find.byType(AlertDialog).evaluate().isEmpty,
    );

    expect(NetworkGate.instance.enabled, isTrue);
    expect(api.values.containsKey(kNetworkEnabledKey), isFalse);
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsNothing,
    );
  });

  testWidgets('.rstar：本机开+备份关 → 跟随关闭、无写回、无提示', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..restoredNetworkValue = '0';
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalRstarRestore(tester);
    await _drive(
      tester,
      () =>
          api.events.contains('commit:rstar') &&
          find.byType(AlertDialog).evaluate().isEmpty,
    );

    expect(NetworkGate.instance.enabled, isFalse);
    expect(api.values[kNetworkEnabledKey], '0');
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(find.text(zhStrings.restoreKeptNetworkOffNotice), findsNothing);
    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsNothing,
    );
  });

  testWidgets('.rstar：本机开+备份无 key → 默认开、无写回、无提示', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..clearNetworkOnRestore = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalRstarRestore(tester);
    await _drive(
      tester,
      () =>
          api.events.contains('commit:rstar') &&
          find.byType(AlertDialog).evaluate().isEmpty,
    );

    expect(NetworkGate.instance.enabled, isTrue);
    expect(api.values.containsKey(kNetworkEnabledKey), isFalse);
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsNothing,
    );
  });

  testWidgets('.rstar：恢复成功但关闭回写失败 → 不误报恢复失败、保持 fail-closed', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
      ..restoredNetworkValue = '1'
      ..failNetworkWrite = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    await startLocalRstarRestore(tester);
    await _drive(
      tester,
      () => find
          .text(zhStrings.restoreNetworkSaveFailedNotice)
          .evaluate()
          .isNotEmpty,
    );

    expect(find.text(zhStrings.restoreNetworkSaveFailedNotice), findsOneWidget);
    expect(find.textContaining(zhStrings.rstarRestoreFailed), findsNothing);
    expect(api.values[kNetworkEnabledKey], '1');
    expect(NetworkGate.instance.enabled, isFalse);
    await NetworkGate.instance.reload();
    expect(NetworkGate.instance.enabled, isFalse);
  });

  testWidgets('备份页恢复前读不到 + 恢复后读取成功 → adopted 提示、不写回', (tester) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
      ..restoredNetworkValue = '1'
      ..failFirstNetworkRead = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    const zh = RstarStringsZh();
    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find.text(zh.rstarPreviewTitle).evaluate().isNotEmpty,
    );
    await tester.tap(find.widgetWithText(FilledButton, zh.backupRestore));
    await _drive(
      tester,
      () => find
          .text(zh.restoreAdoptedNetworkSettingNotice)
          .evaluate()
          .isNotEmpty,
    );

    expect(find.text(zh.restoreAdoptedNetworkSettingNotice), findsOneWidget);
    expect(api.values[kNetworkEnabledKey], '1');
    expect(api.events.where((e) => e == 'set:network_enabled=0'), isEmpty);
  });

  testWidgets('备份页恢复后读取失败 → readFailed 提示、保持关、不写 network_enabled', (
    tester,
  ) async {
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '0'})
      ..restoredNetworkValue = '1'
      ..failNetworkReadAfterFirst = true;
    RustLib.initMock(api: api);
    await pumpBackup(tester);

    const zh = RstarStringsZh();
    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find.text(zh.rstarPreviewTitle).evaluate().isNotEmpty,
    );
    await tester.tap(find.widgetWithText(FilledButton, zh.backupRestore));
    await _drive(
      tester,
      () => find.text(zh.restoreNetworkReadFailedNotice).evaluate().isNotEmpty,
    );

    expect(find.text(zh.restoreNetworkReadFailedNotice), findsOneWidget);
    expect(NetworkGate.instance.enabled, isFalse);
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
  });

  testWidgets('备份页云端 .db：本机开+备份开 → commit 后单次刷新、无写回、无提示', (tester) async {
    useNetworkGateForTest();
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..restoredNetworkValue = '1';
    await pumpBackupCloudDb(tester, api);

    await startCloudDbRestore(tester);
    await _drive(tester, () {
      final commit = api.events.indexOf('commit:db');
      if (commit < 0 || find.byType(AlertDialog).evaluate().isNotEmpty) {
        return false;
      }
      return api.events.skip(commit + 1).contains('get:$kNetworkEnabledKey');
    });

    final commitIdx = api.events.indexOf('commit:db');
    final reads = <int>[
      for (var i = 0; i < api.events.length; i++)
        if (api.events[i] == 'get:network_enabled') i,
    ];
    expect(reads, hasLength(2), reason: '捕获 1 次 + commit 后单次刷新 1 次');
    expect(reads.first, lessThan(commitIdx));
    expect(reads.last, greaterThan(commitIdx));
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(NetworkGate.instance.state, NetworkGateState.enabled);
    expect(find.text(zhStrings.restoreKeptNetworkOffNotice), findsNothing);
    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsNothing,
    );
    expect(find.text(zhStrings.restoreNetworkReadFailedNotice), findsNothing);
  });

  testWidgets('备份页云端 .db：恢复前读不到 + 恢复后读取成功 → adopted 提示、不写回', (tester) async {
    useNetworkGateForTest();
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..restoredNetworkValue = '1'
      ..failFirstNetworkRead = true;
    await pumpBackupCloudDb(tester, api);

    await startCloudDbRestore(tester);
    await _drive(
      tester,
      () => find
          .text(zhStrings.restoreAdoptedNetworkSettingNotice)
          .evaluate()
          .isNotEmpty,
    );

    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsOneWidget,
    );
    expect(api.values[kNetworkEnabledKey], '1');
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
  });

  testWidgets('备份页云端 .db：恢复后读取失败 → readFailed 提示、保持关、不写回', (tester) async {
    useNetworkGateForTest();
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..restoredNetworkValue = '1'
      ..failNetworkReadAfterFirst = true;
    await pumpBackupCloudDb(tester, api);

    await startCloudDbRestore(tester);
    await _drive(
      tester,
      () => find
          .text(zhStrings.restoreNetworkReadFailedNotice)
          .evaluate()
          .isNotEmpty,
    );

    expect(find.text(zhStrings.restoreNetworkReadFailedNotice), findsOneWidget);
    expect(NetworkGate.instance.state, NetworkGateState.disabled);
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
  });

  testWidgets('备份页云端 .db：本机开+备份关 → 跟随关闭、无写回、无提示', (tester) async {
    useNetworkGateForTest();
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..restoredNetworkValue = '0';
    await pumpBackupCloudDb(tester, api);

    await startCloudDbRestore(tester);
    await _drive(
      tester,
      () =>
          api.events.contains('commit:db') &&
          find.byType(AlertDialog).evaluate().isEmpty,
    );

    expect(NetworkGate.instance.state, NetworkGateState.disabled);
    expect(api.values[kNetworkEnabledKey], '0');
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(find.text(zhStrings.restoreKeptNetworkOffNotice), findsNothing);
  });

  testWidgets('备份页云端 .db：本机开+备份无 key → 默认开、无写回、无提示', (tester) async {
    useNetworkGateForTest();
    api = _FlowApi(<String, String>{kNetworkEnabledKey: '1'})
      ..clearNetworkOnRestore = true;
    await pumpBackupCloudDb(tester, api);

    await startCloudDbRestore(tester);
    await _drive(
      tester,
      () =>
          api.events.contains('commit:db') &&
          find.byType(AlertDialog).evaluate().isEmpty,
    );

    expect(NetworkGate.instance.state, NetworkGateState.enabled);
    expect(api.values.containsKey(kNetworkEnabledKey), isFalse);
    expect(
      api.events.where((e) => e.startsWith('set:network_enabled=')),
      isEmpty,
    );
    expect(
      find.text(zhStrings.restoreAdoptedNetworkSettingNotice),
      findsNothing,
    );
  });
}
