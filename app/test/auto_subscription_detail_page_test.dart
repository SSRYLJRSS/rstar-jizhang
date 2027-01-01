// 事项 110 Batch 3：订阅列表、订阅二级页、共享联网设置与同意矩阵。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_aggregator.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rule_detail_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_detail_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/official_seed_bootstrap.dart';
import 'package:rstar_flutter/src/pages/auto/rules_feed_scheduler.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'rules_feed_scheduler_test.dart' as sched;
import 'support/auto_rules_fakes.dart';
import 'support/network_gate_test_support.dart';

const zh = RstarStringsZh();

class _MemoryStore extends RulesUpdateStateStore {
  _MemoryStore([RulesUpdateState? initial])
    : state = (initial ?? RulesUpdateState.defaults()).copy();

  RulesUpdateState state;
  int saveCalls = 0;

  @override
  Future<String> stateFilePath() async => 'memory://detail-state.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: state.copy());

  @override
  Future<void> save(RulesUpdateState next) async {
    saveCalls++;
    state = next.copy();
  }
}

class _FakeGateway extends sched.FakeOfficialGateway {
  PickedFile picked = const PickedFile();
  final Map<String, List<int>> linkPacks = <String, List<int>>{};
  Object? fetchError;
  int fetchCalls = 0;
  final List<
    ({String kind, String? url, String? name, String? fileName, bool force})
  >
  imports =
      <
        ({String kind, String? url, String? name, String? fileName, bool force})
      >[];
  final List<({String id, bool enabled})> toggles =
      <({String id, bool enabled})>[];
  final List<({String id, String displayName})> renames =
      <({String id, String displayName})>[];
  final List<String> deletes = <String>[];
  final List<String> corruptDeletes = <String>[];

  @override
  Future<PickedFile> pickFile() async => picked;

  @override
  Future<ParsedPack> fetchLinkPack(String url) async {
    fetchCalls++;
    if (fetchError != null) throw fetchError!;
    final bytes = linkPacks[url];
    if (bytes == null) throw const AutoSubException('network_error');
    return parseSubscriptionPack(bytes);
  }

  @override
  Future<SubscriptionMutationResult> importPack({
    required List<int> packBytes,
    String? displayName,
    required String sourceKind,
    String? sourceUrl,
    String? sourceFileName,
    required bool forceUpdate,
  }) async {
    imports.add((
      kind: sourceKind,
      url: sourceUrl,
      name: displayName,
      fileName: sourceFileName,
      force: forceUpdate,
    ));
    return const SubscriptionMutationResult(snapshotVersion: 2);
  }

  @override
  Future<SubscriptionMutationResult> setSubscriptionEnabled({
    required String id,
    required bool enabled,
  }) async {
    toggles.add((id: id, enabled: enabled));
    return const SubscriptionMutationResult(snapshotVersion: 2);
  }

  @override
  Future<SubscriptionMutationResult> renameSubscription({
    required String id,
    required String displayName,
  }) async {
    renames.add((id: id, displayName: displayName));
    return const SubscriptionMutationResult(snapshotVersion: 2);
  }

  @override
  Future<SubscriptionMutationResult> deleteSubscription({
    required String id,
  }) async {
    deletes.add(id);
    return const SubscriptionMutationResult(snapshotVersion: 2);
  }

  @override
  Future<SubscriptionMutationResult> deleteCorruptSubscription({
    required String fileKey,
  }) async {
    corruptDeletes.add(fileKey);
    return const SubscriptionMutationResult(snapshotVersion: 2);
  }
}

class _Ctx {
  _Ctx([RulesUpdateState? initial]) : store = _MemoryStore(initial) {
    scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: fetcher,
      nowMsProvider: () async => now,
      delay: (Duration _) async {},
      seedBootstrap: OfficialSeedBootstrap(loader: (String _) async => null),
    );
  }

  final _MemoryStore store;
  final _FakeGateway gateway = _FakeGateway();
  final sched.FakeFetcher fetcher = sched.FakeFetcher();
  int now = 1700000000000;
  late final RulesFeedScheduler scheduler;

  Future<RulesUpdateState> state() async => (await store.load()).state;
}

RulesUpdateState _agreedState({
  bool officialInstalled = true,
  int officialVersion = 3,
}) {
  final s = RulesUpdateState.defaults()
    ..consentVersion = kRulesFeedConsentVersion
    ..consentDecision = 'agreed'
    ..consentDecidedAtMs = 1000
    ..consentGeneration = 1;
  s.official.installed = officialInstalled;
  s.official.importedVersion = officialVersion;
  s.official.firstImportPending = false;
  s.official.seedBootstrapDone = true;
  s.subscriptions[kOfficialPackId] = const SubscriptionUpdateState();
  return s;
}

RulesUpdateState _baseState() {
  final s = RulesUpdateState.defaults();
  s.official.seedBootstrapDone = true;
  return s;
}

Widget _app(Widget home, {Key? key}) => MaterialApp(
  key: key,
  locale: const Locale('zh'),
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: buildLightTheme(),
  home: home,
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

AutoSubscriptionTab _tab(
  _Ctx ctx, {
  Key? key,
  AutoSubscriptionGateway? gateway,
  RulesFeedScheduler? scheduler,
  AutoRulesSnapshot? rulesSnapshot,
  Future<void> Function()? onImported,
  VoidCallback? onChanged,
  Future<void> Function(AggregatedRuleApp group, {required bool fromSubDetail})?
  onOpenAppDetail,
}) => AutoSubscriptionTab(
  key: key,
  gateway: gateway ?? ctx.gateway,
  scheduler: scheduler ?? ctx.scheduler,
  rulesSnapshot: rulesSnapshot,
  onImported: onImported ?? () async {},
  onChanged: onChanged ?? () {},
  onOpenAppDetail: onOpenAppDetail,
);

class _TabHost extends StatelessWidget {
  const _TabHost({required this.tabKey, required this.child});

  final GlobalKey<AutoSubscriptionTabState> tabKey;
  final Widget child;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Column(
      children: <Widget>[
        Align(
          alignment: Alignment.centerRight,
          child: IconButton(
            key: const ValueKey<String>('auto_sub_add_button'),
            onPressed: () => tabKey.currentState?.openAddSheet(),
            icon: const Icon(Icons.add),
          ),
        ),
        Expanded(child: child),
      ],
    ),
  );
}

/// 驱动页面内的真实文件 IO（fake async 区不会自动完成）。
Future<void> _pumpFileIo(WidgetTester tester) async {
  // 全量并发跑时真实文件 IO 可能变慢；留足墙钟窗口避免误判弹层未打开。
  for (var i = 0; i < 40; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    if (find
        .byKey(const ValueKey<String>('auto_sub_file_confirm'))
        .evaluate()
        .isNotEmpty) {
      break;
    }
  }
}

void main() {
  setUp(useNetworkGateForTest);

  test('cross_year_timestamp_format', () {
    final now = DateTime(2026, 6, 15, 12, 0);
    String fmt(DateTime t) =>
        formatSubscriptionTimestamp(t.millisecondsSinceEpoch, now: now);
    expect(fmt(DateTime(2026, 1, 2, 3, 4)), '01-02 03:04');
    expect(fmt(DateTime(2026, 12, 31, 23, 59)), '12-31 23:59');
    expect(fmt(DateTime(2025, 12, 31, 23, 59)), '2025-12-31 23:59');
    expect(fmt(DateTime(2027, 1, 1, 0, 0)), '2027-01-01 00:00');
  });

  testWidgets('subscription_list_renders_clean_rows', (tester) async {
    _tall(tester);
    final ctx = _Ctx(_baseState());
    ctx.gateway.entries.addAll(<SubscriptionEntry>[
      subscriptionEntry(
        fileKey: 'z-corrupt',
        id: null,
        displayName: '',
        valid: false,
        enabled: false,
        errorCode: 'invalid_json',
        sourceKind: '',
        sourceUrl: null,
        importedAtMs: 0,
      ),
      subscriptionEntry(
        fileKey: 'third-b',
        id: 'third.b',
        displayName: '规则 B',
        version: 3,
        appCount: 2,
        ruleCount: 5,
        sourceKind: 'link',
        sourceUrl: 'https://third.example/path/rules.json?token=SECRET',
        importedAtMs: 2000,
      ),
      subscriptionEntry(
        fileKey: 'official',
        id: kOfficialPackId,
        displayName: kOfficialPackDisplayName,
        version: 7,
        appCount: 10,
        ruleCount: 38,
        sourceKind: 'link',
        sourceUrl: officialUrl,
        importedAtMs: 3000,
      ),
      subscriptionEntry(
        fileKey: 'third-a',
        id: 'third.a',
        displayName: '规则 A',
        version: 1,
        appCount: 1,
        ruleCount: 2,
        sourceKind: 'file',
        sourceUrl: null,
        sourceFileName: 'local-a.json',
        importedAtMs: 1500,
        meta: const SubscriptionPackMeta(
          updateUrl: 'https://update.example/u.json',
        ),
      ),
      subscriptionEntry(
        fileKey: 'conflict-official',
        id: kOfficialPackId,
        displayName: '冲突官方',
        version: 4,
        appCount: 1,
        ruleCount: 1,
        sourceKind: 'link',
        sourceUrl: 'https://evil.example/official.json',
        importedAtMs: 500,
      ),
    ]);
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabHost(
          tabKey: tabKey,
          child: _tab(ctx, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();

    const expectedOrder = <String>[
      'auto_sub_row_official',
      'auto_sub_row_conflict-official',
      'auto_sub_row_third-a',
      'auto_sub_row_third-b',
      'auto_sub_row_z-corrupt',
    ];
    double previousY = -1;
    for (final key in expectedOrder) {
      final finder = find.byKey(ValueKey<String>(key));
      expect(finder, findsOneWidget, reason: key);
      final y = tester.getTopLeft(finder).dy;
      expect(y, greaterThan(previousY), reason: key);
      previousY = y;
    }

    expect(
      find.byKey(const ValueKey<String>('auto_sub_official_tag_official')),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_sub_official_tag_conflict-official'),
      ),
      findsNothing,
    );
    expect(find.text(zh.autoSubRowSummary(7, 10, 38)), findsOneWidget);
    expect(find.text(zh.autoSubRowSummary(4, 1, 1)), findsOneWidget);
    expect(find.text(zh.autoSubRowSummary(1, 1, 2)), findsOneWidget);
    expect(find.text(zh.autoSubRowSummary(3, 2, 5)), findsOneWidget);
    expect(find.text('third.example'), findsOneWidget);
    expect(find.text(zh.autoSubSourceFile('local-a.json')), findsOneWidget);
    expect(find.textContaining('SECRET'), findsNothing);
    expect(find.textContaining('/path/rules'), findsNothing);
    expect(find.textContaining('third.b'), findsNothing);
    expect(
      find.byKey(
        const ValueKey<String>('auto_sub_conflict_hint_conflict-official'),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_corrupt_reason_z-corrupt')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_z-corrupt')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_official')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-a')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-b')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('official_rules_card')),
      findsNothing,
    );
    expect(find.textContaining('订阅是严格 JSON'), findsNothing);
  });

  testWidgets('import_link_with_custom_name_stays_on_tab', (tester) async {
    _tall(tester);
    const url = 'https://example.com/new.json';
    final ctx = _Ctx(_agreedState());
    ctx.gateway.linkPacks[url] = syntheticPackBytes(name: '链接包', version: 3);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(const <RuleAppDto>[]),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: ctx.gateway,
          scheduler: ctx.scheduler,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final loadsBefore = rules.loadCalls;
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_name_field')),
      '自定义链接名',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      url,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();

    expect(ctx.gateway.imports, hasLength(1));
    expect(ctx.gateway.imports.single.kind, 'link');
    expect(ctx.gateway.imports.single.url, url);
    expect(ctx.gateway.imports.single.name, '自定义链接名');
    expect(ctx.gateway.imports.single.fileName, isNull);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(rules.loadCalls, loadsBefore + 1);
    expect(rules.forceRefreshCalls.last, isTrue);
  });

  testWidgets('import_file_offline_without_consent', (tester) async {
    _tall(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final dir = Directory.systemTemp.createTempSync('rstar-detail-offline-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final cacheFile = File('${dir.path}${Platform.pathSeparator}offline.json')
      ..writeAsBytesSync(syntheticPackBytes(name: '离线包', version: 2));
    final ctx = _Ctx(_baseState());
    ctx.gateway.picked = PickedFile(
      path: cacheFile.path,
      name: 'offline.json',
      cacheCopy: true,
    );
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(const <RuleAppDto>[]),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: ctx.gateway,
          scheduler: ctx.scheduler,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final loadsBefore = rules.loadCalls;

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();

    expect(ctx.gateway.imports, hasLength(1));
    expect(ctx.gateway.imports.single.kind, 'file');
    expect(ctx.gateway.imports.single.url, isNull);
    expect(ctx.gateway.imports.single.fileName, 'offline.json');
    expect(ctx.gateway.imports.single.force, isFalse);
    expect(cacheFile.existsSync(), isFalse);
    final state = await ctx.state();
    expect(state.consentDecision, 'none');
    expect(state.consentGeneration, 0);
    expect(state.lastAttemptMs, 0);
    expect(ctx.fetcher.urls, isEmpty);
    expect(ctx.gateway.updatedEntries, isEmpty);
    expect(ctx.gateway.fetchCalls, 0);
    expect(rules.loadCalls, loadsBefore + 1);
    expect(rules.forceRefreshCalls.last, isTrue);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
  });

  testWidgets('duplicate_and_anchor_confirm_flows', (tester) async {
    _tall(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-detail-dup-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final ctx = _Ctx(_agreedState());
    ctx.gateway.entries.addAll(<SubscriptionEntry>[
      subscriptionEntry(
        fileKey: 'existing-file',
        id: 'dup.pack',
        displayName: '已有文件',
        version: 2,
        sourceKind: 'file',
        sourceUrl: null,
        sourceFileName: 'old.json',
      ),
      subscriptionEntry(
        fileKey: 'anchor-link',
        id: 'third.pack',
        displayName: '第三方',
        version: 1,
        sourceKind: 'link',
        sourceUrl: 'https://example.com/rules.json',
      ),
    ]);
    final importFile = File('${dir.path}${Platform.pathSeparator}dup.json')
      ..writeAsBytesSync(syntheticPackBytes(id: 'dup.pack', version: 3));
    ctx.gateway.picked = PickedFile(
      path: importFile.path,
      name: 'dup.json',
      cacheCopy: true,
    );
    var confirmAnswer = false;
    var promptCalls = 0;
    ctx.gateway.onUpdate =
        (SubscriptionEntry entry, AnchorConfirm confirm) async {
          final ok = await confirm(
            const UpdateAnchorPrompt(
              initial: true,
              oldHost: '',
              newHost: 'example.com',
            ),
          );
          promptCalls++;
          confirmAnswer = ok;
          return ok
              ? const SubscriptionUpdateResult.upToDate()
              : const SubscriptionUpdateResult.cancelled();
        };
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(const <RuleAppDto>[]),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: ctx.gateway,
          scheduler: ctx.scheduler,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_file')));
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(zh.autoSubDuplicateTitle), findsOneWidget);
    expect(find.text(zh.autoSubDuplicateConfirm(2)), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_duplicate_cancel')),
    );
    await tester.pumpAndSettle();
    expect(ctx.gateway.imports, isEmpty);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_duplicate_confirm')),
    );
    await tester.pumpAndSettle();
    expect(ctx.gateway.imports, hasLength(1));
    expect(ctx.gateway.imports.single.kind, 'file');
    expect(ctx.gateway.imports.single.force, isTrue);

    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_check_btn_anchor-link'),
    );
    await tester.tap(checkBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(zh.autoSubFileUpdateConfirmTitle), findsOneWidget);
    expect(
      find.text(zh.autoSubFileUpdateConfirmBody('example.com')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_anchor_cancel')),
    );
    await tester.pumpAndSettle();
    expect(promptCalls, 1);
    expect(confirmAnswer, isFalse);
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsNothing);

    await tester.tap(checkBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_anchor_confirm')),
    );
    await tester.pumpAndSettle();
    expect(promptCalls, 2);
    expect(confirmAnswer, isTrue);
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsOneWidget);
    expect(ctx.gateway.updatedEntries, hasLength(2));
  });

  testWidgets('subscription_row_right_check_update_and_timestamp', (
    tester,
  ) async {
    _tall(tester);
    final now = DateTime.now();
    final officialMs = DateTime(now.year, 1, 2, 3, 4).millisecondsSinceEpoch;
    final wrongOfficialSubMs = DateTime(
      now.year,
      1,
      3,
      3,
      4,
    ).millisecondsSinceEpoch;
    final thirdStateMs = DateTime(now.year, 2, 3, 4, 5).millisecondsSinceEpoch;
    final fallbackMs = DateTime(now.year, 3, 4, 5, 6).millisecondsSinceEpoch;
    final state = _agreedState();
    state.official.lastSuccessMs = officialMs;
    state.subscriptions[kOfficialPackId] = SubscriptionUpdateState(
      lastSuccessMs: wrongOfficialSubMs,
    );
    state.subscriptions['third.state'] = SubscriptionUpdateState(
      lastSuccessMs: thirdStateMs,
    );
    final ctx = _Ctx(state);
    ctx.gateway.entries.addAll(<SubscriptionEntry>[
      subscriptionEntry(
        fileKey: 'off',
        id: kOfficialPackId,
        displayName: kOfficialPackDisplayName,
        sourceKind: 'link',
        sourceUrl: officialUrl,
        updatedAtMs: fallbackMs,
      ),
      subscriptionEntry(
        fileKey: 'third-state',
        id: 'third.state',
        displayName: '状态时间',
        sourceUrl: 'https://example.com/state.json',
        updatedAtMs: fallbackMs,
      ),
      subscriptionEntry(
        fileKey: 'third-fallback',
        id: 'third.fallback',
        displayName: '条目回落',
        sourceUrl: 'https://example.com/fallback.json',
        updatedAtMs: fallbackMs,
      ),
      subscriptionEntry(
        fileKey: 'third-never',
        id: 'third.never',
        displayName: '从未更新',
        sourceUrl: 'https://example.com/never.json',
        updatedAtMs: 0,
      ),
    ]);
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabHost(
          tabKey: tabKey,
          child: _tab(ctx, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();

    String dateOf(String fileKey) => tester
        .widget<Text>(find.byKey(ValueKey<String>('auto_sub_time_$fileKey')))
        .data!;
    String clockOf(String fileKey) => tester
        .widget<Text>(
          find.byKey(ValueKey<String>('auto_sub_time_clock_$fileKey')),
        )
        .data!;
    expect(dateOf('off'), formatSubscriptionDate(officialMs));
    expect(clockOf('off'), formatSubscriptionTime(officialMs));
    expect(dateOf('third-state'), formatSubscriptionDate(thirdStateMs));
    expect(clockOf('third-state'), formatSubscriptionTime(thirdStateMs));
    expect(dateOf('third-fallback'), formatSubscriptionDate(fallbackMs));
    expect(clockOf('third-fallback'), formatSubscriptionTime(fallbackMs));
    expect(dateOf('third-never'), zh.autoSubNeverUpdated);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_time_clock_third-never')),
      findsNothing,
    );
    expect(find.text(formatSubscriptionDate(wrongOfficialSubMs)), findsNothing);
    for (final key in <String>[
      'off',
      'third-state',
      'third-fallback',
      'third-never',
    ]) {
      final finder = find.byKey(ValueKey<String>('auto_sub_check_btn_$key'));
      expect(finder, findsOneWidget);
      final size = tester.getSize(finder);
      expect(size.height, inInclusiveRange(30, 32));
    }
    final semantics = tester.getSemantics(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_off')),
    );
    expect(semantics.label, contains(zh.rulesOfficialCheckUpdate));
  });

  testWidgets('check_update_failure_preserves_last_success_time', (
    tester,
  ) async {
    _tall(tester);
    final now = DateTime.now();
    final prevSuccessMs = DateTime(now.year, 4, 5, 6, 7).millisecondsSinceEpoch;
    final state = _agreedState();
    state.subscriptions['third.fail'] = SubscriptionUpdateState(
      lastSuccessMs: prevSuccessMs,
    );
    final ctx = _Ctx(state);
    ctx.gateway.entries.add(
      subscriptionEntry(
        fileKey: 'third-fail',
        id: 'third.fail',
        displayName: '会失败',
        sourceUrl: 'https://example.com/fail.json',
        updatedAtMs: 1,
      ),
    );
    ctx.gateway.onUpdate = (
      SubscriptionEntry entry,
      AnchorConfirm confirm,
    ) async => const SubscriptionUpdateResult.failed('network_error');
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabHost(
          tabKey: tabKey,
          child: _tab(ctx, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-fail')),
    );
    await tester.pumpAndSettle();
    final persisted = await ctx.state();
    final sub = persisted.subscriptionFor('third.fail');
    expect(sub.lastSuccessMs, prevSuccessMs);
    expect(sub.lastAttemptMs, ctx.now);
    expect(sub.failureCount, 1);
    expect(sub.lastErrorCode, 'network_error');
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('auto_sub_time_third-fail')),
          )
          .data,
      formatSubscriptionDate(prevSuccessMs),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('auto_sub_time_clock_third-fail'),
            ),
          )
          .data,
      formatSubscriptionTime(prevSuccessMs),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('auto_sub_time_failed_third-fail'),
            ),
          )
          .data,
      zh.autoSubCheckFailedShort,
    );
    expect(
      find.text(
        zh.autoSubStatusLastError(subscriptionErrorText('network_error', zh)),
      ),
      findsOneWidget,
    );
  });

  testWidgets('offline_and_legacy_consent_state_matrix', (tester) async {
    _tall(tester);
    final entry = subscriptionEntry(
      fileKey: 'third',
      id: 'third.pack',
      displayName: '第三方规则',
      sourceUrl: 'https://example.com/rules.json',
    );

    Future<_Ctx> pumpMatrix({
      required RulesUpdateState initial,
      List<SubscriptionEntry> entries = const <SubscriptionEntry>[],
      bool online = true,
    }) async {
      final ctx = _Ctx(initial);
      ctx.gateway.entries.addAll(entries);
      NetworkGate.instance.overrideForTest(enabled: online);
      final tabKey = GlobalKey<AutoSubscriptionTabState>();
      await tester.pumpWidget(
        _app(
          _TabHost(
            tabKey: tabKey,
            child: _tab(ctx, key: tabKey),
          ),
          key: UniqueKey(),
        ),
      );
      await tester.pumpAndSettle();
      return ctx;
    }

    // 全局联网关闭：列表行视觉禁用但保留点击提示；详情按钮禁用 + 离线说明；
    // 链接导入拦截；本地文件导入可用；自动更新零请求零写。
    final offCtx = await pumpMatrix(
      initial: _agreedState(),
      entries: <SubscriptionEntry>[entry],
      online: false,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_network_banner')),
      findsOneWidget,
    );
    final offCheck = find.byKey(
      const ValueKey<String>('auto_sub_check_btn_third'),
    );
    expect(tester.widget<OutlinedButton>(offCheck).onPressed, isNotNull);
    await tester.tap(offCheck);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorNetworkDisabled), findsOneWidget);
    expect(offCtx.gateway.updatedEntries, isEmpty);
    expect(offCtx.fetcher.urls, isEmpty);
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsNothing,
    );
    expect(offCtx.gateway.fetchCalls, 0);
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_file')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(offCtx.gateway.imports, isEmpty);
    expect(await offCtx.scheduler.runDue(), 0);
    expect(offCtx.gateway.updatedEntries, isEmpty);
    expect(offCtx.fetcher.urls, isEmpty);
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_third')));
    await tester.pumpAndSettle();
    final offDetailCheck = find.byKey(
      const ValueKey<String>('auto_sub_detail_check_btn'),
    );
    expect(tester.widget<OutlinedButton>(offDetailCheck).onPressed, isNull);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_offline_hint')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_go_network_btn')),
      findsOneWidget,
    );

    // 旧「未同意（none）」状态：链接导入与列表/详情检查直接执行，不弹同意框，
    // 不改写 consent 字段，也不触发官方检查。
    final noneCtx = await pumpMatrix(
      initial: _baseState(),
      entries: <SubscriptionEntry>[entry],
    );
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsOneWidget,
    );
    expect((await noneCtx.state()).consentDecision, 'none');
    expect(noneCtx.gateway.fetchCalls, 0);
    Navigator.of(
      tester.element(
        find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      ),
    ).pop();
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    var noneState = await noneCtx.state();
    expect(noneState.consentDecision, 'none');
    expect(noneState.consentVersion, 0);
    expect(noneCtx.gateway.updatedEntries, hasLength(1));
    expect(noneState.subscriptionFor('third.pack').lastSuccessMs, noneCtx.now);
    expect(noneCtx.fetcher.urls, isEmpty);
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_third')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_consent_action')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_detail_check_btn')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    noneState = await noneCtx.state();
    expect(noneState.consentDecision, 'none');
    expect(noneCtx.gateway.updatedEntries, hasLength(2));
    expect(noneCtx.fetcher.urls, isEmpty);

    // 旧「已拒绝（declined）」状态：检查直接执行，保留 declined 记录。
    final declinedState = _baseState()
      ..consentDecision = 'declined'
      ..consentVersion = kRulesFeedConsentVersion
      ..consentDecidedAtMs = 500;
    final declinedCtx = await pumpMatrix(
      initial: declinedState,
      entries: <SubscriptionEntry>[entry],
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    final declinedAfter = await declinedCtx.state();
    expect(declinedAfter.consentDecision, 'declined');
    expect(declinedAfter.consentDecidedAtMs, 500);
    expect(declinedCtx.gateway.updatedEntries, hasLength(1));
    expect(declinedCtx.fetcher.urls, isEmpty);

    // 旧「已撤回（withdrawn）」+ 全局 autoUpdate:false：runDue 仍按每订阅
    // 自动更新（默认开）拉取；检查/链接导入/文件导入/详情检查均直接执行，
    // 不弹同意框且不改写 withdrawn 代次。
    final withdrawnState = _agreedState()
      ..consentDecision = 'withdrawn'
      ..consentVersion = kRulesFeedConsentVersion
      ..consentGeneration = 3
      ..consentDecidedAtMs = 111
      ..consentWithdrawnAtMs = 111
      ..autoUpdate = false;
    withdrawnState.subscriptions[kOfficialPackId] =
        const SubscriptionUpdateState(autoUpdate: false);
    final withdrawnCtx = await pumpMatrix(
      initial: withdrawnState,
      entries: <SubscriptionEntry>[entry],
    );
    expect(await withdrawnCtx.scheduler.runDue(), 1);
    expect(withdrawnCtx.gateway.updatedEntries, hasLength(1));
    expect(withdrawnCtx.fetcher.urls, isEmpty);
    var wState = await withdrawnCtx.state();
    expect(wState.consentDecision, 'withdrawn');
    expect(wState.consentGeneration, 3);
    expect(
      wState.subscriptionFor('third.pack').lastSuccessMs,
      withdrawnCtx.now,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    wState = await withdrawnCtx.state();
    expect(wState.consentDecision, 'withdrawn');
    expect(wState.consentGeneration, 3);
    expect(wState.consentDecidedAtMs, 111);
    expect(wState.consentWithdrawnAtMs, 111);
    expect(withdrawnCtx.gateway.updatedEntries, hasLength(2));

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsOneWidget,
    );
    Navigator.of(
      tester.element(
        find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      ),
    ).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_file')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_file_name_field')),
      findsNothing,
    );

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_third')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_consent_action')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_consent_status')),
      findsNothing,
    );
    expect(find.text(zh.autoSubDetailAutoUpdateSubtitle), findsOneWidget);
    expect(zh.autoSubDetailAutoUpdateSubtitle, contains('每 24 小时'));
    expect(
      tester
          .widget<Switch>(
            find.byKey(
              const ValueKey<String>('auto_sub_detail_auto_update_switch'),
            ),
          )
          .value,
      isTrue,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_detail_check_btn')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    wState = await withdrawnCtx.state();
    expect(wState.consentDecision, 'withdrawn');
    expect(wState.consentGeneration, 3);
    expect(withdrawnCtx.gateway.updatedEntries, hasLength(3));
    expect(withdrawnCtx.fetcher.urls, isEmpty);

    // 已同意且在线：立即检查/直接开链接导入 Sheet，无同意弹窗。
    final agreedCtx = await pumpMatrix(
      initial: _agreedState(),
      entries: <SubscriptionEntry>[entry],
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      (await agreedCtx.state()).subscriptionFor('third.pack').lastSuccessMs,
      agreedCtx.now,
    );
    expect(agreedCtx.gateway.updatedEntries, hasLength(1));
    expect(agreedCtx.fetcher.urls, isEmpty);
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsOneWidget,
    );
  });

  testWidgets(
    'third_party_manual_check_updates_only_current_row_without_official_fetch',
    (tester) async {
      _tall(tester);
      final ctx = _Ctx(_baseState());
      ctx.gateway.entries.add(
        subscriptionEntry(
          fileKey: 'third',
          id: 'third.pack',
          displayName: '第三方',
          sourceUrl: 'https://example.com/rules.json',
        ),
      );
      final tabKey = GlobalKey<AutoSubscriptionTabState>();
      await tester.pumpWidget(
        _app(
          _TabHost(
            tabKey: tabKey,
            child: _tab(ctx, key: tabKey),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('auto_sub_check_btn_third')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('rules_consent_dialog')),
        findsNothing,
      );
      final state = await ctx.state();
      expect(state.consentDecision, 'none');
      expect(ctx.fetcher.urls, isEmpty);
      expect(ctx.gateway.fetchCalls, 0);
      expect(state.official.updateHistory, isEmpty);
      expect(ctx.gateway.updatedEntries, hasLength(1));
      expect(ctx.gateway.updatedEntries.single.id, 'third.pack');
      expect(state.subscriptionFor('third.pack').lastSuccessMs, ctx.now);
    },
  );

  testWidgets('official_not_deletable_and_empty_no_reinstall', (tester) async {
    _tall(tester);
    final ctx = _Ctx(_agreedState());
    final official = subscriptionEntry(
      fileKey: officialFileKey,
      id: kOfficialPackId,
      displayName: kOfficialPackDisplayName,
      sourceKind: 'link',
      sourceUrl: officialUrl,
    );
    await tester.pumpWidget(
      _app(
        AutoSubscriptionDetailPage(
          gateway: ctx.gateway,
          scheduler: ctx.scheduler,
          entry: official,
          applicableApps: const <AggregatedRuleApp>[],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_official_tag')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_conflict_hint')),
      findsNothing,
    );

    final emptyCtx = _Ctx(_baseState());
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabHost(
          tabKey: tabKey,
          child: _tab(emptyCtx, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining(zh.rulesOfficialCardTitle), findsNothing);
    expect(find.textContaining('重新安装'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('official_rules_card')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_empty_settings_link')),
      findsNothing,
    );
  });

  testWidgets('empty_state_only_link_and_file_import', (tester) async {
    _tall(tester);
    final ctx = _Ctx(_baseState());
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabHost(
          tabKey: tabKey,
          child: _tab(ctx, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_empty_settings_link')),
      findsNothing,
    );
    expect(find.textContaining(zh.autoSubImportFileLocal), findsOneWidget);
    expect(find.textContaining(zh.autoSubImportLink), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_')),
      findsNothing,
    );
    expect(find.textContaining('重新安装'), findsNothing);
    expect(find.textContaining(zh.rulesOfficialCardTitle), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('rules_global_auto_update')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_network_section')),
      findsNothing,
    );
  });

  testWidgets(
    'conflict_official_shows_delete_while_valid_official_hides_delete',
    (tester) async {
      _tall(tester);
      final ctx = _Ctx(_baseState());
      final validOfficial = subscriptionEntry(
        fileKey: officialFileKey,
        id: kOfficialPackId,
        displayName: kOfficialPackDisplayName,
        sourceKind: 'link',
        sourceUrl: officialUrl,
      );
      await tester.pumpWidget(
        _app(
          AutoSubscriptionDetailPage(
            gateway: ctx.gateway,
            scheduler: ctx.scheduler,
            entry: validOfficial,
            applicableApps: const <AggregatedRuleApp>[],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
        findsNothing,
      );

      final conflict = subscriptionEntry(
        fileKey: officialFileKey,
        id: kOfficialPackId,
        displayName: '冲突官方',
        sourceKind: 'link',
        sourceUrl: 'https://evil.example/official.json',
      );
      await tester.pumpWidget(
        _app(
          AutoSubscriptionDetailPage(
            gateway: ctx.gateway,
            scheduler: ctx.scheduler,
            entry: conflict,
            applicableApps: const <AggregatedRuleApp>[],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_conflict_hint')),
        findsOneWidget,
      );
      expect(find.text(zh.autoSubConflictDeleteHint), findsWidgets);
    },
  );

  testWidgets(
    'subscription_detail_control_card_and_no_legacy_network_section',
    (tester) async {
      _tall(tester);
      final ctx = _Ctx(_baseState());
      final entry = subscriptionEntry(
        fileKey: 'third',
        id: 'third.pack',
        displayName: '第三方',
        sourceUrl: 'https://example.com/rules.json',
      );
      await tester.pumpWidget(
        _app(
          AutoSubscriptionDetailPage(
            gateway: ctx.gateway,
            scheduler: ctx.scheduler,
            entry: entry,
            applicableApps: const <AggregatedRuleApp>[],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_update_card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_enable_switch')),
        findsOneWidget,
      );
      expect(find.text(zh.autoSubDetailEnable), findsOneWidget);
      expect(find.text(zh.autoSubDetailEnableSubtitle), findsOneWidget);
      expect(find.text(zh.rulesOfficialSubAutoUpdate), findsOneWidget);
      expect(find.text(zh.autoSubDetailAutoUpdateSubtitle), findsOneWidget);
      expect(zh.autoSubDetailAutoUpdateSubtitle, contains('每 24 小时'));
      expect(
        tester
            .widget<Switch>(
              find.byKey(
                const ValueKey<String>('auto_sub_detail_auto_update_switch'),
              ),
            )
            .value,
        isTrue,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_network_section')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('rules_global_auto_update')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_consent_action')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_consent_status')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_source_card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_detail_copy_btn')),
        findsOneWidget,
      );
    },
  );

  testWidgets('subscription_detail_applicable_apps_filters_by_entry_id', (
    tester,
  ) async {
    _tall(tester);
    final entryA = subscriptionEntry(
      fileKey: 'file-a',
      id: 'packA',
      displayName: '规则 A',
      importedAtMs: 1000,
    );
    final entryB = subscriptionEntry(
      fileKey: 'file-b',
      id: 'packB',
      displayName: '规则 B',
      importedAtMs: 2000,
    );
    AggregatedRuleSource sourceFor(SubscriptionEntry entry, int index) =>
        AggregatedRuleSource(
          entry: entry,
          packId: entry.id!,
          appIndex: index,
          ruleApp: ruleAppDto(
            key: 'sub:${entry.id}:$index',
            packages: <String>['com.example.${entry.id}'],
            probePackages: <String>['com.example.${entry.id}'],
            overrideKeys: <String>['com.example.${entry.id}'],
            builtin: false,
            subscriptionId: entry.id!,
            scenes: <RuleSceneDto>[
              sceneDto(id: '${entry.id}.s$index', name: '场景'),
            ],
          ),
          packages: <String>['com.example.${entry.id}'],
          enabled: true,
          valid: true,
          importedAtMs: entry.importedAtMs,
        );
    AggregatedRuleApp groupFor(
      String appKey,
      String label,
      List<AggregatedRuleSource> sources,
    ) => AggregatedRuleApp(
      appKey: appKey,
      primaryPkg: 'com.example.$appKey',
      builtinApp: false,
      customDisplayName: label,
      packages: const <String>[],
      probePackages: const <String>[],
      switchKeys: const <String>[],
      disabledState: AppDisabledState.enabled,
      packageSlots: const <PackageSlot>[],
      allSources: sources,
    );
    final groupA = groupFor('app-a', '应用 A', <AggregatedRuleSource>[
      sourceFor(entryA, 0),
    ]);
    final groupB = groupFor('app-b', '应用 B', <AggregatedRuleSource>[
      sourceFor(entryB, 1),
    ]);
    final groupShared = groupFor('app-shared', '共享应用', <AggregatedRuleSource>[
      sourceFor(entryA, 2),
      sourceFor(entryB, 3),
    ]);
    final snapshot = AutoRulesSnapshot(
      catalog: catalogDto(const <RuleAppDto>[]),
      groups: <AggregatedRuleApp>[groupA, groupB, groupShared],
      match: const InstalledMatchResult(),
      sourcePreferences: const RuleSourcePreferenceDto(
        preferred: <RuleSourcePreferenceItemDto>[],
        warnings: <String>[],
      ),
      disabledKeys: const <String>{},
    );
    final ctx = _Ctx(_baseState());
    ctx.gateway.entries.addAll(<SubscriptionEntry>[entryA, entryB]);
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabHost(
          tabKey: tabKey,
          child: _tab(ctx, key: tabKey, rulesSnapshot: snapshot),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_file-a')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_app_app-a')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_app_app-shared')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_app_app-b')),
      findsNothing,
    );
    expect(find.text(zh.autoSubDetailSceneCount(1)), findsNWidgets(2));
    Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_file-b')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_app_app-b')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_app_app-shared')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_app_app-a')),
      findsNothing,
    );
    expect(find.text(zh.autoSubDetailSceneCount(1)), findsNWidgets(2));
  });

  testWidgets('app_sub_detail_no_loop_and_return_sync', (tester) async {
    _tall(tester);
    final ctx = _Ctx(_agreedState());
    final entry = subscriptionEntry(
      fileKey: 'file-packA',
      id: 'packA',
      displayName: '订阅规则',
      version: 2,
      sourceUrl: 'https://example.com/a.json',
      meta: const SubscriptionPackMeta(appNamesByIndex: <String?>['应用 A']),
    );
    ctx.gateway.entries.add(entry);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[
        ruleAppDto(
          key: 'sub:packA:0',
          packages: const <String>['com.example.pack'],
          probePackages: const <String>['com.example.pack'],
          overrideKeys: const <String>['com.example.pack'],
          builtin: false,
          subscriptionId: 'packA',
          displayName: '应用 A',
          scenes: <RuleSceneDto>[
            sceneDto(id: 'packA.pay', name: '支付', source: 'subscription'),
          ],
        ),
      ]),
      match: InstalledMatchResult(
        apps: <String, InstalledAppStatus>{
          'custom:com.example.pack': _installed('custom:com.example.pack'),
        },
      ),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: ctx.gateway,
          scheduler: ctx.scheduler,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final loadsBefore = rules.loadCalls;

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_row_file-packA')),
    );
    await tester.pumpAndSettle();
    final appRow = find.byKey(
      const ValueKey<String>('auto_sub_detail_app_custom:com.example.pack'),
    );
    expect(appRow, findsOneWidget);
    await tester.tap(appRow);
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packA')),
      findsNothing,
    );
    Navigator.of(tester.element(find.byType(AutoRuleDetailPage))).pop();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_header')),
      findsOneWidget,
    );

    ctx.gateway.entries[0] = subscriptionEntry(
      fileKey: 'file-packA',
      id: 'packA',
      displayName: '返回后同步',
      version: 2,
      sourceUrl: 'https://example.com/a.json',
      meta: const SubscriptionPackMeta(appNamesByIndex: <String?>['应用 A']),
    );
    Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage))).pop();
    await tester.pumpAndSettle();
    expect(find.text('返回后同步'), findsOneWidget);
    expect(rules.loadCalls, greaterThan(loadsBefore));
    expect(rules.forceRefreshCalls.last, isTrue);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );

    // 反向：从 App 详情进入订阅二级页时适用应用只读防循环。
    await tester.tap(find.byKey(const ValueKey<String>('auto_rules_tab_apps')));
    await tester.pumpAndSettle();
    final appListRow = find.byKey(
      const ValueKey<String>('auto_rule_app_custom:com.example.pack'),
    );
    expect(appListRow, findsOneWidget);
    await tester.tap(appListRow);
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packA')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoSubscriptionDetailPage), findsOneWidget);
    final readonlyAppRow = find.byKey(
      const ValueKey<String>('auto_sub_detail_app_custom:com.example.pack'),
    );
    expect(readonlyAppRow, findsOneWidget);
    final inkWell = tester.widget<InkWell>(readonlyAppRow);
    expect(inkWell.onTap, isNull);
    await tester.tap(readonlyAppRow);
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsNothing);
  });

  testWidgets('detail_360dp_text_scale_2_no_overflow', (tester) async {
    tester.view.physicalSize = const Size(360, 3200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final ctx = _Ctx(_agreedState());
    ctx.gateway.entries.add(sched.entryOf(version: 3));
    final entry = ctx.gateway.entries.single;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: buildLightTheme(),
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!,
        ),
        home: AutoSubscriptionDetailPage(
          gateway: ctx.gateway,
          scheduler: ctx.scheduler,
          entry: entry,
          applicableApps: const <AggregatedRuleApp>[],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_header')),
      findsOneWidget,
    );

    final historyToggle = find.byKey(
      const ValueKey<String>('auto_sub_detail_history_toggle'),
    );
    await tester.ensureVisible(historyToggle);
    await tester.tap(historyToggle);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final detailsToggle = find.byKey(
      const ValueKey<String>('rules_official_details_toggle'),
    );
    await tester.ensureVisible(detailsToggle);
    await tester.tap(detailsToggle);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('rules_official_scope_note')),
      findsOneWidget,
    );
  });
}

InstalledAppStatus _installed(String key) => InstalledAppStatus(
  key: key,
  installed: true,
  versionName: '1.0',
  versionCode: 1,
);
