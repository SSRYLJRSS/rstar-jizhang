// UI-03 回归：首页账名下拉与抽屉。
//
// 依据 docs/ui-migration-v5/02-page-specs.md §2 / 04-work-packages.md UI-03：
// - 账名下拉含现有账本（当前项 check）、管理账本、新增账本；
// - 选择其他账本回调账本 id；切换编排先切库再刷新；
// - 抽屉不再重复账本名/本月结余，顶部无渐变，真实入口保留；
// - 应收应付已放开（B04），帮助仍受 kShowUnfinishedEntries 门控。
//
// 测试直接注入合成账本列表与回调，不触碰真实数据库。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/official_seed_bootstrap.dart';
import 'package:rstar_flutter/src/pages/auto/rules_feed_scheduler.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';

import 'official_seed_bootstrap_test.dart' as seedtest;
import 'rules_feed_scheduler_test.dart' as sched;
import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

BookDto _book(int id, String name, {bool current = false}) => BookDto(
  id: id,
  name: name,
  currencyId: 0,
  currencyCode: 'CNY',
  monthStart: 1,
  icon: '',
  isCurrent: current,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
);

class _MemoryRulesStore extends RulesUpdateStateStore {
  _MemoryRulesStore([RulesUpdateState? initial])
    : state = (initial ?? RulesUpdateState.defaults()).copy();

  RulesUpdateState state;

  @override
  Future<String> stateFilePath() async => 'memory://rules_update_state.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: state.copy());

  @override
  Future<void> save(RulesUpdateState next) async {
    state = next.copy();
  }
}

class _GatedArchiveGateway extends sched.FakeOfficialGateway
    implements OfficialArchiveGateway {
  final Completer<void> entered = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<List<RuleSubscriptionArchiveDto>> listOfficialSubscriptionArchives({
    required String packId,
  }) async => const <RuleSubscriptionArchiveDto>[];

  @override
  Future<SubscriptionMutationResult> restoreOfficialSubscriptionArchive({
    required String packId,
    required int version,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return const SubscriptionMutationResult(snapshotVersion: 1);
  }
}

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: Scaffold(body: child),
);

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  group('首页账名下拉', () {
    testWidgets('显示当前账本 check、管理账本与新增账本，触控高度 ≥ 48dp', (tester) async {
      await tester.pumpWidget(
        _host(
          HomeBookMenu(
            bookName: '日常账本',
            books: <BookDto>[_book(1, '日常账本', current: true), _book(2, '旅行账本')],
            currentBookId: 1,
            onSelectBook: (_) {},
            onManageBooks: () {},
            onAddBook: () {},
          ),
        ),
      );

      final size = tester.getSize(find.byKey(homeBookMenuKey));
      expect(size.height, greaterThanOrEqualTo(48));

      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<CheckedPopupMenuItem<int>>(find.byKey(bookMenuItemKey(1)))
            .checked,
        isTrue,
      );
      expect(
        tester
            .widget<CheckedPopupMenuItem<int>>(find.byKey(bookMenuItemKey(2)))
            .checked,
        isFalse,
      );
      expect(find.text('管理账本'), findsOneWidget);
      expect(find.text('新增账本'), findsOneWidget);
    });

    testWidgets('选择其他账本回调 id；点当前账本不重复切换', (tester) async {
      final selected = <int>[];
      await tester.pumpWidget(
        _host(
          HomeBookMenu(
            bookName: '日常账本',
            books: <BookDto>[_book(1, '日常账本', current: true), _book(2, '旅行账本')],
            currentBookId: 1,
            onSelectBook: selected.add,
            onManageBooks: () {},
            onAddBook: () {},
          ),
        ),
      );

      // 点当前账本：菜单关闭但不触发切换。
      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuItemKey(1)));
      await tester.pumpAndSettle();
      expect(selected, isEmpty);

      // 点其他账本：回调其 id。
      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuItemKey(2)));
      await tester.pumpAndSettle();
      expect(selected, <int>[2]);
    });

    testWidgets('管理账本与新增账本分别进入真实入口回调', (tester) async {
      var managed = 0;
      var added = 0;
      await tester.pumpWidget(
        _host(
          HomeBookMenu(
            bookName: '日常账本',
            books: <BookDto>[_book(1, '日常账本', current: true)],
            currentBookId: 1,
            onSelectBook: (_) {},
            onManageBooks: () => managed++,
            onAddBook: () => added++,
          ),
        ),
      );

      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuManageKey));
      await tester.pumpAndSettle();
      expect(managed, 1);

      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuAddKey));
      await tester.pumpAndSettle();
      expect(added, 1);
    });
  });

  group('账本切换编排', () {
    test('先调用切换账本，再刷新首页', () async {
      final calls = <String>[];
      await switchBookAndRefresh(
        bookId: 7,
        doSwitch: (int id) async => calls.add('switch:$id'),
        refresh: () async => calls.add('refresh'),
      );
      expect(calls, <String>['switch:7', 'refresh']);
    });

    test('切换失败时不刷新首页', () async {
      final calls = <String>[];
      await expectLater(
        switchBookAndRefresh(
          bookId: 7,
          doSwitch: (int id) async => throw Exception('切换失败'),
          refresh: () async => calls.add('refresh'),
        ),
        throwsException,
      );
      expect(calls, isEmpty);
    });
  });

  group('启动提示链与联网总开关', () {
    testWidgets('总开关开启：先升级提示再 FX 同意；关闭：只保留本地升级提示', (tester) async {
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final calls = <String>[];
      Future<void> run() => showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async => calls.add('upgrade'),
        showFxConsent: () async => calls.add('fx-consent'),
      );

      await run();
      expect(calls, <String>['upgrade', 'fx-consent']);

      calls.clear();
      NetworkGate.instance.overrideForTest(enabled: false);
      await run();
      expect(calls, <String>['upgrade']);
    });

    testWidgets('gate 加载中跳过 FX 同意；attach 完成并开启后才进入，不被 _loading 误跳过', (
      tester,
    ) async {
      NetworkGate.instance.resetForTest();
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final calls = <String>[];
      final blocker = Completer<String>();
      NetworkGate.instance.configureForTest(
        readConfig: (String key) => blocker.future,
      );
      final attaching = NetworkGate.instance.attachStoreAndReload();
      expect(NetworkGate.instance.loading, isTrue);
      await showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async => calls.add('upgrade-loading'),
        showFxConsent: () async => calls.add('fx-consent-loading'),
      );
      expect(calls, <String>['upgrade-loading']);

      blocker.complete('1');
      await attaching;
      expect(NetworkGate.instance.enabled, isTrue);
      await showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async => calls.add('upgrade-ready'),
        showFxConsent: () async => calls.add('fx-consent-ready'),
      );
      expect(calls, <String>[
        'upgrade-loading',
        'upgrade-ready',
        'fx-consent-ready',
      ]);
    });

    testWidgets('启动 FX 同意：总开关关闭时不弹窗、不写 fx_consent_version/fx_enabled', (
      tester,
    ) async {
      final api = FakeFxApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      NetworkGate.instance.overrideForTest(enabled: false);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async {},
        showFxConsent: () => showFxConsentIfNeeded(
          context: ctx,
          acceptOnly: true,
          readConfig: (String key) => getConfig(key: key),
          loadSettings: fxGetSettings,
          acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
          updateSettings:
              ({
                required bool enabled,
                required String selfHostUrl,
                required List<String> sourceOrder,
              }) => fxSetSettings(
                input: FxSettingsInput(
                  enabled: enabled,
                  selfHostUrl: selfHostUrl,
                  sourceOrder: sourceOrder,
                ),
              ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('fx.consentDialog')),
        findsNothing,
      );
      expect(api.acceptConsentVersions, isEmpty);
      expect(api.setSettingsInputs, isEmpty);
      expect(api.config.containsKey(kFxConsentVersionKey), isFalse);
      expect(api.config.containsKey(kFxEnabledKey), isFalse);
    });
  });

  group('外壳悬浮球', () {
    test('「记一笔」只在首页显示', () {
      expect(shellFabVisible(0), isTrue);
      expect(shellFabVisible(1), isFalse);
      expect(shellFabVisible(2), isFalse);
    });
  });

  group('抽屉', () {
    testWidgets('无账本名/本月结余/渐变头部，已实装入口仍在', (tester) async {
      final routes = <String>[];
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: AppDrawer(onSelected: routes.add, showUnfinished: true),
          ),
        ),
      );

      // 不再重复账本上下文与装饰页头。
      expect(find.text('日常账本'), findsNothing);
      expect(find.text('本月结余'), findsNothing);
      expect(find.textContaining('已陪伴'), findsNothing);
      final gradientContainers = tester
          .widgetList<Container>(find.byType(Container))
          .where((Container c) {
            final decoration = c.decoration;
            return decoration is BoxDecoration && decoration.gradient != null;
          });
      expect(gradientContainers, isEmpty);

      // 真实入口全部保留。
      const labels = <String>[
        '自动记账',
        '周期记账',
        '报销管理',
        '设置',
        '数据备份与恢复',
        '账单导入与导出',
        '回收站',
        '应收应付',
      ];
      for (final label in labels) {
        expect(find.text(label), findsOneWidget, reason: '缺少抽屉入口: $label');
      }

      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(routes, contains('/settings'));

      await tester.tap(find.text('回收站'));
      await tester.pumpAndSettle();
      expect(routes, contains('/recycle'));
    });

    testWidgets('release 门控放开应收应付（B04）并继续隐藏帮助', (tester) async {
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: AppDrawer(onSelected: (_) {}, showUnfinished: false),
          ),
        ),
      );
      expect(find.text('应收应付'), findsOneWidget);
      expect(find.text('帮助与反馈'), findsNothing);
      expect(find.text('设置'), findsOneWidget);
    });
  });

  group('规则联网启动/恢复生命周期', () {
    testWidgets('启动同意后自动拉取导入官方订阅；只问一次', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      h.allMirrors(sched.officialPackBytes(2));
      var consentCalls = 0;
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async {
          consentCalls++;
          return true;
        },
      );
      expect(consentCalls, 1);
      expect(h.fetcher.urls, kOfficialFeedUrls);
      expect(h.gateway.importBytes, hasLength(1));
      expect(h.gateway.importSourceUrls.single, officialUrl);
      expect(store.state.consentDecision, 'agreed');
      expect(store.state.consentGeneration, 1);
      expect(store.state.official.installed, isTrue);
      expect(store.state.official.importedVersion, 2);

      // 再次启动不重复弹窗、不重复导入（官方已完成且未到期）。
      final urlsBefore = h.fetcher.urls.length;
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async {
          consentCalls++;
          return false;
        },
      );
      expect(consentCalls, 1);
      expect(h.fetcher.urls.length, urlsBefore);
      expect(h.gateway.importBytes, hasLength(1));
    });

    testWidgets('拒绝记录当前版本；重启不重复弹窗且零网络', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      var consentCalls = 0;
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async {
          consentCalls++;
          return false;
        },
      );
      expect(consentCalls, 1);
      expect(h.fetcher.urls, isEmpty);
      expect(store.state.consentDecision, 'declined');
      expect(store.state.consentVersion, kRulesFeedConsentVersion);
      expect(store.state.consentGeneration, 0);

      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async {
          consentCalls++;
          return true;
        },
      );
      expect(consentCalls, 1);
      expect(h.fetcher.urls, isEmpty);
      expect(h.gateway.importBytes, isEmpty);
    });

    testWidgets('总开关关闭：不弹窗、不请求、不写状态/不推进退避', (tester) async {
      final store = _MemoryRulesStore();
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        isNetworkEnabled: () => false,
        showConsent: (BuildContext _) async => throw StateError('总开关关闭不应弹同意'),
      );
      expect(h.fetcher.urls, isEmpty);
      expect(store.state.consentDecision, 'none');
      expect(store.state.consentVersion, 0);
      expect(store.state.lastAttemptMs, 0);

      // 已同意且到期但总开关关闭：不跑调度、不写失败/重试。
      final agreed = RulesUpdateState.defaults().withConsentAgreed(
        1000,
        kRulesFeedConsentVersion,
      );
      agreed.official.installed = true;
      agreed.official.importedVersion = 1;
      agreed.official.firstImportPending = false;
      await store.save(agreed);
      h.gateway.entries.add(
        sched.entryOf(
          fileKey: 'third-key',
          id: 'example.pack',
          sourceUrl: 'https://example.com/rules.json',
          version: 1,
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        isResume: true,
        isNetworkEnabled: () => false,
        showConsent: (BuildContext _) async => throw StateError('总开关关闭不应弹同意'),
      );
      expect(h.gateway.updatedEntries, isEmpty);
      expect(store.state.subscriptionFor('example.pack').lastAttemptMs, 0);
      expect(store.state.subscriptionFor('example.pack').failureCount, 0);
    });

    testWidgets('已撤回不自动弹窗/不联网；版本升级已同意旧版需重新确认', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final agreed = RulesUpdateState.defaults().withConsentAgreed(
        1000,
        kRulesFeedConsentVersion,
      );
      agreed.official.installed = true;
      agreed.official.importedVersion = 3;
      agreed.official.firstImportPending = false;
      final withdrawn = agreed.withConsentWithdrawn(2000);
      final store = _MemoryRulesStore(withdrawn);
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async => throw StateError('已撤回不应自动弹窗'),
      );
      expect(h.fetcher.urls, isEmpty);
      expect(store.state.consentDecision, 'withdrawn');
      expect(store.state.consentGeneration, 2);

      // 旧版本同意（consentVersion=0 < 当前 1）需重新确认一次。
      final old = RulesUpdateState.defaults().withConsentAgreed(500, 0);
      old.official.installed = true;
      old.official.importedVersion = 3;
      final store2 = _MemoryRulesStore(old);
      final h2 = sched.Harness(storeOverride: store2);
      addTearDown(h2.dispose);
      var calls = 0;
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h2.scheduler,
        showConsent: (BuildContext _) async {
          calls++;
          return false;
        },
      );
      expect(calls, 1);
      expect(h2.fetcher.urls, isEmpty);
      expect(store2.state.consentDecision, 'declined');
      expect(store2.state.consentVersion, kRulesFeedConsentVersion);
    });

    testWidgets('恢复时 runDue 处理到期第三方自动更新；不弹同意', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      final state = RulesUpdateState.defaults().withConsentAgreed(
        h.now,
        kRulesFeedConsentVersion,
      );
      state.official.installed = true;
      state.official.importedVersion = 3;
      state.official.firstImportPending = false;
      state.official.lastSuccessMs = h.now;
      state.lastAttemptMs = h.now;
      state.lastSuccessMs = h.now;
      state.subscriptions[kOfficialPackId] = const SubscriptionUpdateState(
        autoUpdate: false,
      );
      await h.saveState(state);
      h.gateway.entries.add(
        sched.entryOf(
          fileKey: 'third-key',
          id: 'example.pack',
          sourceUrl: 'https://example.com/rules.json',
          version: 1,
        ),
      );
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        isResume: true,
        showConsent: (BuildContext _) async => throw StateError('已同意不应自动弹窗'),
      );
      expect(h.gateway.updatedEntries, hasLength(1));
      expect(h.fetcher.urls, isEmpty);
      final after = await h.loadState();
      expect(after.subscriptionFor('example.pack').lastSuccessMs, h.now);
    });

    testWidgets('P1-1: resumed 并发调用单飞防重，不会叠弹同意框', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      h.allMirrors(sched.officialPackBytes(2));
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final dialogGate = Completer<bool>();
      var consentCalls = 0;
      final first = runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        isResume: false,
        showConsent: (BuildContext _) {
          consentCalls++;
          return dialogGate.future;
        },
      );
      await tester.pump();
      // 弹窗等待期间回前台触发 resumed：必须复用在途流，不再弹第二个框。
      final second = runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        isResume: true,
        showConsent: (BuildContext _) async {
          consentCalls++;
          return false;
        },
      );
      await tester.pump();
      expect(consentCalls, 1);
      dialogGate.complete(true);
      await Future.wait(<Future<void>>[first, second]);
      expect(consentCalls, 1);
      expect(store.state.consentDecision, 'agreed');
      expect(store.state.consentVersion, kRulesFeedConsentVersion);
    });

    testWidgets('P1-1: 弹窗等待期间已同意，返回 false 不得覆写为 declined', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(storeOverride: store);
      addTearDown(h.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final dialogGate = Completer<bool>();
      final flow = runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) => dialogGate.future,
      );
      await tester.pump();
      // 模拟用户已从其他入口同意。
      await h.scheduler.acceptConsent(triggerImport: false);
      expect(store.state.consentDecision, 'agreed');
      // 旧弹窗返回「暂不同意」，不得覆写已同意状态。
      dialogGate.complete(false);
      await flow;
      expect(store.state.consentDecision, 'agreed');
      expect(store.state.consentVersion, kRulesFeedConsentVersion);
    });

    testWidgets('总开关关闭仍先安装本地种子（零网络/不写 consent）', (tester) async {
      final store = _MemoryRulesStore();
      final h = sched.Harness(
        storeOverride: store,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        isNetworkEnabled: () => false,
        showConsent: (BuildContext _) async => throw StateError('总开关关闭不应弹同意'),
      );
      expect(store.state.official.seedBootstrapDone, isTrue);
      expect(store.state.official.installed, isTrue);
      expect(store.state.official.importedVersion, kOfficialSeedVersion);
      expect(store.state.consentDecision, 'none');
      expect(store.state.consentVersion, 0);
      expect(h.fetcher.urls, isEmpty);
    });

    testWidgets('启动提示之后才弹 consent：本地种子已先装好', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(
        storeOverride: store,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      var consentCalls = 0;
      var seedReadyAtConsent = false;
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async {
          consentCalls++;
          seedReadyAtConsent =
              store.state.official.seedBootstrapDone &&
              store.state.official.installed;
          return false;
        },
      );
      expect(consentCalls, 1);
      expect(seedReadyAtConsent, isTrue);
      expect(store.state.consentDecision, 'declined');
      expect(store.state.official.seedBootstrapDone, isTrue);
      expect(store.state.official.importedVersion, kOfficialSeedVersion);
      expect(h.fetcher.urls, isEmpty);
    });

    testWidgets('种子异常不中断同意流程；标记保持 false', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final store = _MemoryRulesStore();
      final h = sched.Harness(
        storeOverride: store,
        seedBootstrap: seedtest.throwingSeedBootstrap(),
      );
      addTearDown(h.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async => true,
      );
      expect(store.state.consentDecision, 'agreed');
      expect(store.state.consentGeneration, 1);
      expect(store.state.official.seedBootstrapDone, isFalse);
      expect(store.state.official.installed, isFalse);
      expect(h.fetcher.urls, isEmpty);
    });

    testWidgets('种子 busy 不中断启动流程：runDue 0 请求且不写状态', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: true);
      final gateway = _GatedArchiveGateway();
      final store = _MemoryRulesStore(
        RulesUpdateState.defaults().withConsentDeclined(
          1000,
          kRulesFeedConsentVersion,
        ),
      );
      final fetcher = sched.FakeFetcher();
      final scheduler = RulesFeedScheduler(
        gateway: gateway,
        store: store,
        fetcher: fetcher,
        nowMsProvider: () async => 1700000000000,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final restore = scheduler.restoreOfficialArchive(
        archiveGateway: gateway,
        version: 2,
      );
      await gateway.entered.future;
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: scheduler,
        showConsent: (BuildContext _) async => throw StateError('已拒绝不应自动弹窗'),
      );
      expect(store.state.consentDecision, 'declined');
      expect(store.state.consentGeneration, 0);
      expect(store.state.official.seedBootstrapDone, isFalse);
      expect(gateway.importBytes, isEmpty);
      expect(fetcher.urls, isEmpty);
      gateway.release.complete();
      await restore;
    });

    testWidgets('撤回后仍本地装种子且不联网/不重新同意', (tester) async {
      final agreed = RulesUpdateState.defaults().withConsentAgreed(
        1000,
        kRulesFeedConsentVersion,
      );
      final withdrawn = agreed.withConsentWithdrawn(2000);
      final store = _MemoryRulesStore(withdrawn);
      final h = sched.Harness(
        storeOverride: store,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      NetworkGate.instance.overrideForTest(enabled: true);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await runRulesFeedLifecycleFlow(
        context: ctx,
        scheduler: h.scheduler,
        showConsent: (BuildContext _) async => throw StateError('已撤回不应自动弹窗'),
      );
      expect(store.state.official.seedBootstrapDone, isTrue);
      expect(store.state.official.installed, isTrue);
      expect(store.state.official.importedVersion, kOfficialSeedVersion);
      expect(store.state.consentDecision, 'withdrawn');
      expect(store.state.consentGeneration, 2);
      expect(h.fetcher.urls, isEmpty);
    });
  });
}
