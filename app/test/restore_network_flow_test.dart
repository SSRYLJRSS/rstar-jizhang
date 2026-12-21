// 76d Q1-C 恢复流程回归：备份页 `.rstar`/`.db` 与云盘配对恢复的顺序/notice。
//
// 用 mock RustLib 记录 config 读写顺序：捕获在 commit 前、commit 后只刷新一次。

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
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
  bool failFirstNetworkRead = false;
  bool failNetworkReadAfterFirst = false;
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
      values[key] = value;
      events.add('set:$key=$value');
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
      final next = restoredNetworkValue;
      if (next != null) values[kNetworkEnabledKey] = next;
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiRestoreBackup) {
      events.add('commit:db');
      final next = restoredNetworkValue;
      if (next != null) values[kNetworkEnabledKey] = next;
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

class _FlowRestore implements PhotoRestoreController {
  _FlowRestore(this.onCommit);

  final Future<void> Function() onCommit;

  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async {
    return const <CloudRestoreCandidate>[
      CloudRestoreCandidate(
        ledger: CloudFile(fileId: 'db-1', name: 'rstar-2026.db', size: 1024),
        meta: null,
        metaMissing: true,
        detailCount: 3,
        photoCount: 0,
        totalBytes: 1024,
      ),
    ];
  }

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) async {
    return LedgerRestorePreview(
      ledgerName: ledger.name,
      ledgerFile: ledger,
      metaFile: null,
      meta: null,
      metaMissing: true,
      detailCount: 3,
      amountSumCents: 100,
      schemaVersion: 12,
      photoCount: 0,
      missingPhotoKeys: const <String>[],
      warnings: const <String>[],
      stagingDir: '/tmp/staging',
      stagedDbPath: '/tmp/staging/db.sqlite',
      stagedPhotosDir: '/tmp/staging/photos',
      generation: 'gen-pair',
      keySetSha256: 'keys',
      scan: const PhotoScanSnapshot(
        generation: 'gen-pair',
        keySetSha256: 'keys',
        photos: <PhotoScanItem>[],
      ),
    );
  }

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) async {
    await onCommit();
    return LedgerRestoreResult(
      preview: preview,
      commit: LedgerRestoreCommit(
        epoch: 8,
        atMs: 2000,
        generation: 'gen-restored',
        missingPhotoKeys: const <String>[],
        safetyCopy: '',
        replaced: true,
      ),
      index: PhotoSyncIndex(deviceId: 'dev'),
    );
  }

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {}
}

class _FakeSync implements PhotoSyncController {
  final ValueNotifier<PhotoSyncStatus> _status = ValueNotifier<PhotoSyncStatus>(
    const PhotoSyncStatus(),
  );

  @override
  ValueListenable<PhotoSyncStatus> get status => _status;

  @override
  Future<PhotoSyncStatus> refresh() async => _status.value;

  @override
  Future<void> setEnabled(bool enabled) async {}

  @override
  Future<void> markExplained() async {}

  @override
  Future<PhotoSyncResult?> syncNow({
    PhotoDeleteConfirm? confirmDeletes,
  }) async => PhotoSyncResult();

  @override
  void onBookkeepingSaved() {}

  @override
  Future<void> onStartup() async {}

  @override
  Future<void> onAppResume() async {}
}

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 60 && !done(); i++) {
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() {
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
            legacyDir: '',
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
    // 让最新记录为 .db：把 .rstar 时间设为更早，新建快照页里点第二条（popup 太绕）；
    // 直接用本地 .db 记录作为最新通过时间戳控制：把 .rstar 置为旧时间不好改注入数据，
    // 因此这里改为点菜单恢复的第二条记录。
    // 更直接：两个记录按时间排序，.rstar 是 20260102（最新），.db 是 20260101。
    final popup = find.byType(PopupMenuButton<String>);
    await tester.tap(popup.first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.backupRestore).last);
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

  Future<_FlowApi> pumpCloud(
    WidgetTester tester, {
    required void Function(_FlowApi api) onCommit,
    Future<void> Function()? afterRestore,
  }) async {
    final flowApi = _FlowApi(<String, String>{kNetworkEnabledKey: '0'});
    RustLib.initMock(api: flowApi);
    final restore = _FlowRestore(() async {
      flowApi.events.add('commit:cloud');
      onCommit(flowApi);
    });
    _tall(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => CloudSnapshot(
            connected: true,
            configured: true,
            files: const <AlipanFile>[],
            auto: false,
            keep: 5,
            localFiles: const <BackupFileDto>[],
            localLastMs: 0,
          ),
          photoSync: _FakeSync(),
          photoRestore: restore,
          afterRestore: afterRestore,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return flowApi;
  }

  testWidgets(
    '云盘配对恢复（默认 afterRestore）：commit 前捕获、commit 后单次刷新、回写 0 + keptOff 提示',
    (tester) async {
      useNetworkGateForTest();
      var netValue = '0';
      final log = <String>[];
      NetworkGate.instance.configureForTest(
        readConfig: (key) async {
          if (key == kNetworkEnabledKey) {
            log.add('get:network_enabled');
            return netValue;
          }
          return '';
        },
        writeConfig: (key, value) async {
          log.add('set:$key=$value');
          if (key == kNetworkEnabledKey) netValue = value;
        },
      );
      await pumpCloud(
        tester,
        onCommit: (api) {
          netValue = '1';
          log.add('commit:cloud');
        },
      );

      const zh = RstarStringsZh();
      await tester.tap(find.byKey(const Key('photo-restore-db-1')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(FilledButton, zh.photoRestoreButton),
      );
      await _drive(
        tester,
        () => find.text(zh.restoreKeptNetworkOffNotice).evaluate().isNotEmpty,
      );

      expect(find.text(zh.restoreKeptNetworkOffNotice), findsOneWidget);
      expect(netValue, '0');
      final commitIdx = log.indexOf('commit:cloud');
      final reads = <int>[
        for (var i = 0; i < log.length; i++)
          if (log[i] == 'get:network_enabled') i,
      ];
      expect(reads.first, lessThan(commitIdx), reason: '① 捕获在 commit 前');
      expect(reads, hasLength(2));
      expect(reads.last, greaterThan(commitIdx));
      expect(log.indexOf('set:network_enabled=0'), greaterThan(reads.last));
    },
  );

  testWidgets('云盘配对恢复（自定义 afterRestore）：自定义回调后仍只刷新一次并展示 notice', (
    tester,
  ) async {
    useNetworkGateForTest();
    var netValue = '0';
    final log = <String>[];
    var customCalled = false;
    NetworkGate.instance.configureForTest(
      readConfig: (key) async {
        if (key == kNetworkEnabledKey) {
          log.add('get:network_enabled');
          return netValue;
        }
        return '';
      },
      writeConfig: (key, value) async {
        log.add('set:$key=$value');
        if (key == kNetworkEnabledKey) netValue = value;
      },
    );
    await pumpCloud(
      tester,
      onCommit: (_) {
        netValue = '1';
        log.add('commit:cloud');
      },
      afterRestore: () async {
        customCalled = true;
        log.add('custom:afterRestore');
      },
    );

    const zh = RstarStringsZh();
    await tester.tap(find.byKey(const Key('photo-restore-db-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, zh.photoRestoreButton));
    await _drive(
      tester,
      () => find.text(zh.restoreKeptNetworkOffNotice).evaluate().isNotEmpty,
    );

    expect(customCalled, isTrue);
    expect(find.text(zh.restoreKeptNetworkOffNotice), findsOneWidget);
    final customIdx = log.indexOf('custom:afterRestore');
    final reads = <int>[
      for (var i = 0; i < log.length; i++)
        if (log[i] == 'get:network_enabled') i,
    ];
    expect(reads, hasLength(2));
    expect(reads.last, greaterThan(customIdx));
  });

  testWidgets('云盘配对恢复：恢复后读取失败 → readFailed 提示且不写 network_enabled', (
    tester,
  ) async {
    useNetworkGateForTest();
    var reads = 0;
    final writes = <String>[];
    NetworkGate.instance.configureForTest(
      readConfig: (key) async {
        if (key == kNetworkEnabledKey) {
          reads++;
          if (reads > 1) throw StateError('new db unreadable');
          return '0';
        }
        return '';
      },
      writeConfig: (key, value) async {
        writes.add('$key=$value');
      },
    );
    await pumpCloud(tester, onCommit: (_) {});

    const zh = RstarStringsZh();
    await tester.tap(find.byKey(const Key('photo-restore-db-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, zh.photoRestoreButton));
    await _drive(
      tester,
      () => find.text(zh.restoreNetworkReadFailedNotice).evaluate().isNotEmpty,
    );

    expect(find.text(zh.restoreNetworkReadFailedNotice), findsOneWidget);
    expect(writes, isEmpty);
  });
}
