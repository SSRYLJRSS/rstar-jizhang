// 76f：联网总开关通知只驱动界面刷新，不触发服务层自动动作或立即补跑。
//
// 全部使用合成页面数据与 fake transport/controller，不联网、不碰真实数据。

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/about_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_page.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/books_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';

import 'support/auto_rules_fakes.dart';
import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _CountingSync implements PhotoSyncController {
  final ValueNotifier<PhotoSyncStatus> _status = ValueNotifier(
    const PhotoSyncStatus(),
  );
  int syncNowCalls = 0;

  @override
  ValueListenable<PhotoSyncStatus> get status => _status;

  @override
  Future<PhotoSyncStatus> refresh() async => _status.value;

  @override
  Future<void> setEnabled(bool enabled) async {}

  @override
  Future<void> markExplained() async {}

  @override
  Future<PhotoSyncResult?> syncNow({PhotoDeleteConfirm? confirmDeletes}) async {
    syncNowCalls++;
    return PhotoSyncResult();
  }

  @override
  void onBookkeepingSaved() {}

  @override
  Future<void> onStartup() async {}

  @override
  Future<void> onAppResume() async {}
}

class _EmptyRestore implements PhotoRestoreController {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(useNetworkGateForTest);

  testWidgets('总开关开→关→开不触发 FX 自动/手动同步，也不补发请求', (tester) async {
    _tallSurface(tester);
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    final previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-gate-integration',
    );
    final previousOpener = replaceOpenerForTest((dir) async => makeAppInfo());
    addTearDown(() {
      replaceDirectoryProviderForTest(previousDirectory);
      replaceOpenerForTest(previousOpener);
      resetInflightForTest();
      RustLib.dispose();
    });

    final api = FakeFxApi(
      settings: makeFxSettings(enabled: true, consentVersion: 1, lastSyncMs: 0),
      currencies: <CurrencyDto>[
        makeCny(),
        makeCurrency(id: 1, code: 'USD', name: '美元'),
      ],
    );
    RustLib.initMock(api: api);
    final transport = FakeFxTransport((uri, headers) => fxOk('[]'));
    final fxService = FxService(
      transport: transport,
      now: () => DateTime(2026, 12, 21, 12),
      isForeground: () => true,
    );

    await tester.pumpWidget(
      _app(BooksPage(fxService: fxService, ready: () async => makeAppInfo())),
    );
    await tester.pumpAndSettle();
    final requestsBefore = transport.callCount;
    final recordsBefore = api.recordSyncCalls.length;

    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pumpAndSettle();
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();

    expect(transport.callCount, requestsBefore);
    expect(api.recordSyncCalls.length, recordsBefore);
  });

  testWidgets('总开关翻转只刷新关于页，不触发更新检查', (tester) async {
    _tallSurface(tester);
    var checks = 0;
    await tester.pumpWidget(
      _app(
        AboutPage(
          loadVersion: () async => null,
          checkUpdate: ({required bool manual}) async {
            checks++;
            return const UpToDate();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pumpAndSettle();
    expect(
      find.text(const RstarStringsZh().updateReasonNetworkDisabled),
      findsWidgets,
    );
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();

    expect(checks, 0);
  });

  testWidgets('总开关翻转只刷新备份页 banner，不重载云端摘要', (tester) async {
    _tallSurface(tester);
    var snapshotLoads = 0;
    var cloudLoads = 0;
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async {
            snapshotLoads++;
            return const BackupSnapshot(
              dir: '/tmp/backups',
              legacyDir: '',
              files: <BackupFileDto>[],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 0,
            );
          },
          loadCloud: () async {
            cloudLoads++;
            return const CloudSummary(connected: true);
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final snapshotBefore = snapshotLoads;
    final cloudBefore = cloudLoads;

    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.text(const RstarStringsZh().cloudNetworkDisabledBanner),
      findsOneWidget,
    );
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(snapshotLoads, snapshotBefore);
    expect(cloudLoads, cloudBefore);
  });

  testWidgets('总开关翻转只刷新云盘页与订阅页，不触发照片同步或订阅抓取', (tester) async {
    _tallSurface(tester);
    var snapshotLoads = 0;
    final sync = _CountingSync();
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async {
            snapshotLoads++;
            return const CloudSnapshot(
              connected: false,
              files: <AlipanFile>[],
              auto: false,
              keep: 5,
              localFiles: <BackupFileDto>[],
              localLastMs: 0,
            );
          },
          photoSync: sync,
          photoRestore: _EmptyRestore(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final loadsBefore = snapshotLoads;

    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pumpAndSettle();
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(snapshotLoads, loadsBefore);
    expect(sync.syncNowCalls, 0);

    final subs = FakeAutoSubscriptionGateway();
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(const <RuleAppDto>[]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final listBefore = subs.listCalls;

    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pumpAndSettle();
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(subs.listCalls, listBefore);
    expect(subs.fetchCalls, 0);
    expect(subs.imports, isEmpty);
  });
}
