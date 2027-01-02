// 云盘页 `.rstar` 候选恢复（B1b1）：v5 新包显示分类/大小，点击走现有
// `.rstar` 恢复管线（确认→提交→清理临时副本），绝不交给 `.db` 配对恢复解析。
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_coordinator.dart';
import 'package:rstar_flutter/src/cloud/backup_quick_sync.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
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

RstarRestorePreviewDto _preview() => RstarRestorePreviewDto(
  ticket: 'cloud-rstar-ticket',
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

class _FakeCloudApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};
  int inspectCalls = 0;
  int commitCalls = 0;
  int cancelCalls = 0;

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
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    if (name == #crateApiInspectRstarBackup) {
      inspectCalls++;
      return Future<RstarRestorePreviewDto>.value(_preview());
    }
    if (name == #crateApiCancelRstarRestore) {
      cancelCalls++;
      return Future<void>.value();
    }
    if (name == #crateApiCommitRstarRestore) {
      commitCalls++;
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
    if (name == #crateApiOpenDb) {
      return Future<AppInfo>.value(_appInfo);
    }
    return super.noSuchMethod(invocation);
  }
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

class _FakeRestore implements PhotoRestoreController {
  _FakeRestore(this.candidates);

  final List<CloudRestoreCandidate> candidates;
  int prepareCalls = 0;

  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async => candidates;

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) async {
    prepareCalls++;
    throw StateError('不应把 .rstar 当 .db 配对恢复');
  }

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) => throw UnimplementedError();

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {}
}

CloudRestoreCandidate _rstarCandidate() => const CloudRestoreCandidate(
  ledger: CloudFile(
    fileId: 'v5-rstar-1',
    name: 'rstar-20260102-000000.rstar',
    size: 2048,
  ),
  meta: null,
  metaMissing: false,
  detailCount: 0,
  photoCount: 0,
  totalBytes: 2048,
  kind: CloudRestoreKind.v5Rstar,
);

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 40 && !done(); i++) {
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 15));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;

  setUpAll(() async {
    installGenerousStorageFreeBytes();
    root = await Directory.systemTemp.createTemp('rstar-cloud-rstar-');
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
    useNetworkGateForTest();
    NetworkGate.instance.configureForTest(
      readConfig: (_) async => '1',
      writeConfig: (_, _) async {},
    );
    RecoveryCoordinator.instance.resetForTest();
    PhotoSyncService.instance.resetForTest();
    BackupCoordinator.instance.resetForTest();
    BackupCoordinator.instance.debugAlipanMetaReader = (_) async => null;
    AlipanClient.debugConfigs = <String, String>{
      kAlipanTokenBundle:
          '{"access":"a","refresh":"r","expires_ms":0,"needs_reauth":false}',
    };
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    resetInflightForTest();
  });

  tearDown(() {
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    BackupCoordinator.instance.resetForTest();
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  testWidgets('v5 .rstar 候选显示分类/大小，无 meta 恢复走 .rstar 管线且下次检查 upToDate', (
    tester,
  ) async {
    _tall(tester);
    final api = _FakeCloudApi();
    RustLib.initMock(api: api);
    final restore = _FakeRestore(<CloudRestoreCandidate>[_rstarCandidate()]);
    String? downloadedPath;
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
          afterRestore: () async {},
          downloadCloud: (fileId, destPath, {expectedSize}) async {
            downloadedPath = destPath;
            File(destPath).writeAsBytesSync(<int>[1, 2, 3, 4]);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    const zh = RstarStringsZh();
    expect(find.text('rstar-20260102-000000.rstar'), findsOneWidget);
    expect(find.textContaining(zh.cloudRestoreKindV5Rstar), findsOneWidget);
    expect(find.textContaining(zh.photoRestoreSize('2.0 KB')), findsOneWidget);
    expect(find.textContaining(zh.photoRestoreDetails(0)), findsNothing);

    await tester.tap(find.byKey(const Key('photo-restore-v5-rstar-1')));
    await _drive(
      tester,
      () => find.text(zh.rstarPreviewTitle).evaluate().isNotEmpty,
    );

    expect(api.inspectCalls, 1);
    expect(restore.prepareCalls, 0);
    expect(find.text(zh.rstarPreviewTitle), findsOneWidget);
    expect(find.textContaining('规则与订阅也会一起恢复'), findsOneWidget);
    expect(downloadedPath, isNotNull);
    expect(File(downloadedPath!).existsSync(), isTrue);

    await tester.tap(find.widgetWithText(FilledButton, zh.backupRestore));
    await _drive(
      tester,
      () =>
          api.commitCalls == 1 &&
          find.text(zh.backupRestoreCloudKept).evaluate().isNotEmpty,
    );

    expect(api.commitCalls, 1);
    expect(restore.prepareCalls, 0);
    expect(File(downloadedPath!).existsSync(), isFalse);
    expect(find.text(zh.backupRestoreCloudKept), findsOneWidget);
    expect(
      api.configs[kBackupLastSyncedIdKey],
      contains('rstar-20260102-000000.rstar'),
      reason: '恢复云端 v5 快照成功后回写快速同步游标',
    );
    final synced = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetAlipan,
    );
    expect(synced, isNotNull);
    expect(synced!.name, 'rstar-20260102-000000.rstar');
    expect(synced.sha256, isEmpty, reason: '远端无 meta 时不得写入本地重算的 SHA-256');
    final decision = BackupQuickSync.evaluate(
      remoteFiles: <CloudFile>[
        CloudFile(
          fileId: 'v5-rstar-1',
          name: synced.name,
          size: 2048,
          etag: synced.etag,
        ),
      ],
      lastSynced: synced,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
    );
    expect(decision.action, QuickSyncAction.upToDate);
    expect(decision.needsUserChoice, isFalse);
  });

  testWidgets('v5 .rstar 预览取消：取消票据、不提交、清理临时副本', (tester) async {
    _tall(tester);
    final api = _FakeCloudApi();
    RustLib.initMock(api: api);
    final restore = _FakeRestore(<CloudRestoreCandidate>[_rstarCandidate()]);
    String? downloadedPath;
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
          afterRestore: () async {},
          downloadCloud: (fileId, destPath, {expectedSize}) async {
            downloadedPath = destPath;
            File(destPath).writeAsBytesSync(<int>[1, 2, 3, 4]);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    const zh = RstarStringsZh();
    await tester.tap(find.byKey(const Key('photo-restore-v5-rstar-1')));
    await _drive(
      tester,
      () => find.text(zh.rstarPreviewTitle).evaluate().isNotEmpty,
    );
    expect(downloadedPath, isNotNull);
    expect(File(downloadedPath!).existsSync(), isTrue);

    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await _drive(tester, () => !File(downloadedPath!).existsSync());

    expect(api.cancelCalls, 1);
    expect(api.commitCalls, 0);
    expect(restore.prepareCalls, 0);
    expect(File(downloadedPath!).existsSync(), isFalse);
  });
}
