// 订阅页官方规则卡、同意说明分层、撤回/重同意与导航 widget 测试（77-A）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_aggregator.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_detail_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/official_seed_bootstrap.dart';
import 'package:rstar_flutter/src/pages/auto/rules_feed_scheduler.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/pages/network_control_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'rules_feed_scheduler_test.dart' as sched;
import 'official_seed_bootstrap_test.dart' as seedtest;
import 'support/network_gate_test_support.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

class _MemoryStore extends RulesUpdateStateStore {
  _MemoryStore({RulesUpdateState? initial, this.corrupt = false})
    : state = (initial ?? RulesUpdateState.defaults()).copy();

  RulesUpdateState state;
  bool corrupt;

  @override
  Future<String> stateFilePath() async => 'memory://rules_update_state.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: state.copy(), corrupt: corrupt);

  @override
  Future<void> save(RulesUpdateState next) async {
    state = next.copy();
  }
}

Widget _app(
  Widget body, {
  double textScale = 1.0,
  Locale locale = const Locale('zh'),
}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  builder: (BuildContext context, Widget? child) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: Scaffold(body: body),
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 驱动真实 dart:io（fake async 区不自动完成）：交替 pump 与 runAsync，
/// 直到 [ready] 为真或达到上限。
Future<void> _pumpRealIoUntil(
  WidgetTester tester,
  bool Function() ready, {
  int maxRounds = 40,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    if (ready()) return;
  }
}

AutoSubscriptionTab _tab(sched.Harness h, {VoidCallback? onChanged}) =>
    AutoSubscriptionTab(
      gateway: h.gateway,
      scheduler: h.scheduler,
      onImported: () async {},
      onChanged: onChanged ?? () {},
    );

AutoSubscriptionTab _tabWithGateway(
  sched.Harness h,
  AutoSubscriptionGateway gateway, {
  Key? key,
}) => AutoSubscriptionTab(
  key: key,
  gateway: gateway,
  scheduler: h.scheduler,
  onImported: () async {},
  onChanged: () {},
);

class _TabAddHost extends StatelessWidget {
  const _TabAddHost({required this.tabKey, required this.child});

  final GlobalKey<AutoSubscriptionTabState> tabKey;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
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
  );
}

Map<String, dynamic> _v2Pack({
  int minEngine = 2,
  int version = 3,
}) => <String, dynamic>{
  'schema': 2,
  'id': 'example.v2.pack',
  'name': 'Example v2 rules',
  'version': version,
  'minEngine': minEngine,
  'apps': <Map<String, dynamic>>[
    <String, dynamic>{
      'packageNames': <String>['com.example.app'],
      'scenes': <Map<String, dynamic>>[
        <String, dynamic>{'id': 'example.pay', 'name': '示例支付'},
      ],
      'rules': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'r1',
          'mode': 'a11y',
          'scene': 'example.pay',
          'when': <String, dynamic>{},
          'emit': <String, dynamic>{'type': 'expense', 'amount': '{amount}'},
        },
      ],
    },
  ],
};

List<int> _v2PackBytes({int minEngine = 2, int version = 3}) =>
    utf8.encode(jsonEncode(_v2Pack(minEngine: minEngine, version: version)));

/// 可注入选文件/链接拉取/导入错误的订阅网关（继承调度测试假实现，仅新增所需覆盖）。
class _ImportFakeGateway extends sched.FakeOfficialGateway {
  PickedFile picked = const PickedFile();
  Object? fetchLinkError;
  Object? importError;

  @override
  Future<PickedFile> pickFile() async => picked;

  @override
  Future<ParsedPack> fetchLinkPack(String url) async {
    if (fetchLinkError != null) throw fetchLinkError!;
    return parseSubscriptionPack(_v2PackBytes());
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
    if (importError != null) throw importError!;
    return const SubscriptionMutationResult(snapshotVersion: 3);
  }
}

AutoSubscriptionTab _archiveTab(
  _ArchiveHarness h, {
  VoidCallback? onChanged,
  Key? key,
}) => AutoSubscriptionTab(
  key: key,
  gateway: h.gateway,
  scheduler: h.scheduler,
  onImported: () async {},
  onChanged: onChanged ?? () {},
);

class _ArchiveHarness {
  _ArchiveHarness({required RulesUpdateState initial})
    : store = _MemoryStore(initial: initial) {
    gateway = _ArchiveFakeGateway(store);
    scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: fetcher,
      nowMsProvider: () async => 1700000000000,
      delay: (Duration d) async {},
      seedBootstrap: OfficialSeedBootstrap(loader: (String _) async => null),
    );
  }

  final _MemoryStore store;
  late final _ArchiveFakeGateway gateway;
  late final RulesFeedScheduler scheduler;
  final sched.FakeFetcher fetcher = sched.FakeFetcher();

  void allMirrors(List<int> bytes) {
    for (final url in kOfficialFeedUrls) {
      fetcher.responses[url] = FetchedBytes(status: 200, bytes: bytes);
    }
  }

  Future<RulesUpdateState> loadState() async => (await store.load()).state;
}

class _ArchiveFakeGateway extends sched.FakeOfficialGateway
    implements OfficialArchiveGateway {
  _ArchiveFakeGateway(this.store);

  final _MemoryStore store;
  List<RuleSubscriptionArchiveDto> archives =
      const <RuleSubscriptionArchiveDto>[];
  Object? restoreError;
  Completer<void>? restoreGate;
  final List<({String packId, int version})> restoreCalls =
      <({String packId, int version})>[];

  @override
  Future<List<RuleSubscriptionArchiveDto>> listOfficialSubscriptionArchives({
    required String packId,
  }) async => List<RuleSubscriptionArchiveDto>.of(archives);

  @override
  Future<SubscriptionMutationResult> restoreOfficialSubscriptionArchive({
    required String packId,
    required int version,
  }) async {
    restoreCalls.add((packId: packId, version: version));
    if (restoreGate != null) await restoreGate!.future;
    if (restoreError != null) throw restoreError!;
    final idx = entries.indexWhere((SubscriptionEntry e) => e.id == packId);
    if (idx >= 0) {
      final old = entries[idx];
      entries[idx] = sched.entryOf(
        fileKey: old.fileKey,
        id: old.id,
        version: version,
        enabled: old.enabled,
        sourceUrl: old.sourceUrl,
        sourceKind: old.sourceKind,
      );
    }
    final next = (await store.load()).state.copy();
    next.official.installed = true;
    next.official.firstImportPending = false;
    next.official.importedVersion = version;
    next.subscriptions[packId] = next
        .subscriptionFor(packId)
        .copyWith(autoUpdate: false);
    next.official.appendHistory(
      OfficialUpdateHistoryEntry(
        atMs: 1700000000000,
        result: 'restored',
        version: version,
      ),
    );
    await store.save(next);
    return const SubscriptionMutationResult(snapshotVersion: 11);
  }
}

RulesUpdateState _agreedInstalled({
  int version = 3,
  bool autoUpdate = true,
  bool officialAutoUpdate = true,
}) {
  final s = RulesUpdateState.defaults()
    ..consentVersion = kRulesFeedConsentVersion
    ..consentDecision = 'agreed'
    ..consentDecidedAtMs = 1000
    ..consentGeneration = 1;
  s.autoUpdate = autoUpdate;
  s.official.installed = true;
  s.official.importedVersion = version;
  s.official.firstImportPending = false;
  s.official.seedBootstrapDone = true;
  s.subscriptions[kOfficialPackId] = SubscriptionUpdateState(
    autoUpdate: officialAutoUpdate,
  );
  return s;
}

void main() {
  setUp(useNetworkGateForTest);

  testWidgets('空态仅本地文件与链接导入，无联网设置链与同意弹窗', (tester) async {
    _tall(tester);
    final store = _MemoryStore();
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('official_rules_card')),
      findsNothing,
    );
    expect(find.text(zh.autoSubEmpty), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_empty_settings_link')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_consent_open')),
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
    // 主界面不直接展示 host/UA/缓存等技术细节。
    expect(find.textContaining('cdn.jsdelivr.net'), findsNothing);
    expect(find.textContaining(kRulesFeedUserAgent), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsOneWidget,
    );
    expect(h.fetcher.urls, isEmpty);
    expect(h.gateway.importBytes, isEmpty);
    final state = await h.loadState();
    expect(state.consentDecision, 'none');
    expect(state.consentVersion, 0);
  });

  testWidgets('列表检查按钮直接拉取官方镜像并更新订阅；无同意弹窗且不泄露内部 id', (tester) async {
    _tall(tester);
    final store = _MemoryStore();
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 2);
    h.allMirrors(sched.officialPackBytes(3));
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_check_btn_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );

    expect(h.fetcher.urls, kOfficialFeedUrls);
    expect(h.gateway.replaceBytes, hasLength(1));
    final state = await h.loadState();
    expect(state.consentDecision, 'none');
    expect(state.official.installed, isTrue);
    expect(state.official.importedVersion, 3);
    expect(find.text(zh.autoSubRowSummary(3, 1, 1)), findsOneWidget);
    expect(find.textContaining(kOfficialPackId), findsNothing);
  });

  testWidgets('拉取失败显示本地化日常短句并可重试；稳定码/host 只在展开诊断信息', (tester) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled(version: 1));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 1);
    for (final url in kOfficialFeedUrls) {
      h.fetcher.responses[url] = const FetchedBytes(errorCode: 'timeout');
    }
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();

    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_detail_check_btn'),
    );
    await tester.ensureVisible(checkBtn);
    await tester.tap(checkBtn);
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('auto_sub_detail_error')),
          )
          .data,
      zh.rulesErrorNetwork,
    );
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('official_mirrors_unreachable'), findsNothing);
    expect(
      tester.widget<OutlinedButton>(checkBtn).onPressed,
      isNotNull,
      reason: '失败后仍可即时重试',
    );

    final historyToggle = find.byKey(
      const ValueKey<String>('auto_sub_detail_history_toggle'),
    );
    await tester.ensureVisible(historyToggle);
    await tester.tap(historyToggle);
    await tester.pumpAndSettle();
    final history0 = tester.widget<Text>(
      find.byKey(const ValueKey<String>('rules_official_history_0')),
    );
    expect(history0.data, contains('未更新'));
    expect(history0.data, isNot(contains('official_mirrors_unreachable')));

    final detailsToggle = find.byKey(
      const ValueKey<String>('rules_official_details_toggle'),
    );
    await tester.ensureVisible(detailsToggle);
    await tester.tap(detailsToggle);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('rules_official_diag_error_code'),
            ),
          )
          .data,
      contains('official_mirrors_unreachable'),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('rules_official_diag_visited_hosts'),
            ),
          )
          .data,
      contains('cdn.jsdelivr.net'),
    );
  });

  testWidgets('详情 4 卡重排：头部/订阅控制/适用应用/来源与记录；旧 withdrawn 不阻塞', (tester) async {
    _tall(tester);
    final agreed = _agreedInstalled(
      version: 3,
      autoUpdate: false,
      officialAutoUpdate: true,
    );
    final withdrawn = agreed
      ..consentDecision = 'withdrawn'
      ..consentGeneration = 2;
    final store = _MemoryStore(initial: withdrawn);
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.allMirrors(sched.officialPackBytes(3));
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();

    // 4 卡顺序：头部概览 → 订阅控制 → 适用应用 → 来源与记录。
    final header = find.byKey(const ValueKey<String>('auto_sub_detail_header'));
    final controls = find.byKey(
      const ValueKey<String>('auto_sub_detail_update_card'),
    );
    final apps = find.byKey(
      const ValueKey<String>('auto_sub_detail_apps_card'),
    );
    final source = find.byKey(
      const ValueKey<String>('auto_sub_detail_source_card'),
    );
    expect(header, findsOneWidget);
    expect(controls, findsOneWidget);
    expect(apps, findsOneWidget);
    expect(source, findsOneWidget);
    expect(
      tester.getTopLeft(header).dy,
      lessThan(tester.getTopLeft(controls).dy),
    );
    expect(
      tester.getTopLeft(controls).dy,
      lessThan(tester.getTopLeft(apps).dy),
    );
    expect(tester.getTopLeft(apps).dy, lessThan(tester.getTopLeft(source).dy));

    // 头部：官方胶囊 + 重命名 + 次级「立即检查更新」按钮 + 上次时间。
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_official_tag')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_rename_btn')),
      findsOneWidget,
    );
    expect(find.text(zh.autoSubDetailCheckNow), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_last_update')),
      findsOneWidget,
    );
    final detailCheck = find.byKey(
      const ValueKey<String>('auto_sub_detail_check_btn'),
    );
    expect(tester.widget<OutlinedButton>(detailCheck).onPressed, isNotNull);

    // 订阅控制合卡两行：启用 + 自动更新（默认开，副标题含每 24 小时）。
    expect(find.text(zh.autoSubDetailEnable), findsOneWidget);
    expect(find.text(zh.autoSubDetailEnableSubtitle), findsOneWidget);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('auto_sub_detail_enable_switch')),
          )
          .value,
      isTrue,
    );
    expect(find.text(zh.rulesOfficialSubAutoUpdate), findsOneWidget);
    expect(find.text(zh.autoSubDetailAutoUpdateSubtitle), findsOneWidget);
    expect(zh.autoSubDetailAutoUpdateSubtitle, contains('每 24 小时'));
    final autoSwitch = find.byKey(
      const ValueKey<String>('auto_sub_detail_auto_update_switch'),
    );
    expect(tester.widget<Switch>(autoSwitch).value, isTrue);

    // 旧的全局/同意设置块彻底消失。
    expect(
      find.byKey(const ValueKey<String>('rules_global_auto_update')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_network_section')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_consent_action')),
      findsNothing,
    );

    // 旧 withdrawn 不阻塞手动检查：直接执行并刷新成功状态。
    await tester.tap(detailCheck);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(h.gateway.replaceBytes, isEmpty);
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsOneWidget);
    final after = await h.loadState();
    expect(after.consentDecision, 'withdrawn');
    expect(after.subscriptionFor(kOfficialPackId).autoUpdate, isTrue);
  });

  testWidgets('总开关关闭：列表暂停横幅与联网控制导航；详情离线提示；重开恢复', (tester) async {
    _tall(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(find.text(zh.rulesNetworkPaused), findsOneWidget);
    expect(find.text(zh.autoSubNetworkDisabledBanner), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_sub.networkControlGo')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub.networkControlGo')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(NetworkControlPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(NetworkControlPage))).pop();
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_offline_hint')),
      findsOneWidget,
    );
    expect(find.text(zh.autoSubDetailCheckOffline), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_go_network_btn')),
      findsOneWidget,
    );
    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_detail_check_btn'),
    );
    expect(tester.widget<OutlinedButton>(checkBtn).onPressed, isNull);

    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_offline_hint')),
      findsNothing,
    );
    expect(tester.widget<OutlinedButton>(checkBtn).onPressed, isNotNull);
    Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage))).pop();
    await tester.pumpAndSettle();
    expect(find.text(zh.rulesNetworkPaused), findsNothing);
  });

  testWidgets('列表检查按钮离线保留可点并提示联网控制，零请求零写入', (tester) async {
    _tall(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    final checkBtn = find.byKey(
      ValueKey<String>('auto_sub_check_btn_$officialFileKey'),
    );
    expect(tester.widget<OutlinedButton>(checkBtn).onPressed, isNotNull);
    await tester.tap(checkBtn);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorNetworkDisabled), findsOneWidget);
    expect(find.byType(SnackBarAction), findsOneWidget);
    expect(h.fetcher.urls, isEmpty);
    expect(h.gateway.replaceBytes, isEmpty);
    final after = await h.loadState();
    expect(after.lastAttemptMs, 0);
    expect(after.failureCount, 0);
  });

  testWidgets('二级页更新记录与详情展示日常语言/镜像细节/sourceHost/visitedHosts；旧版提示非错误', (
    tester,
  ) async {
    _tall(tester);
    final state = _agreedInstalled(version: 3);
    const base = 1700000000000;
    state.official.updateHistory.addAll(<OfficialUpdateHistoryEntry>[
      const OfficialUpdateHistoryEntry(
        atMs: base - 2000,
        result: 'imported',
        version: 3,
        sourceHost: 'cdn.jsdelivr.net',
        visitedHosts: <String>['cdn.jsdelivr.net'],
      ),
      const OfficialUpdateHistoryEntry(
        atMs: base - 1000,
        result: 'updated',
        version: 3,
        sourceHost: 'cdn.jsdmirror.com',
        visitedHosts: <String>['cdn.jsdelivr.net', 'cdn.jsdmirror.com'],
      ),
      const OfficialUpdateHistoryEntry(
        atMs: base,
        result: 'up_to_date',
        version: 2,
        sourceHost: 'cdn.jsdelivr.net',
        visitedHosts: <String>['cdn.jsdelivr.net', 'cdn.jsdmirror.com'],
      ),
    ]);
    final store = _MemoryStore(initial: state);
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();

    // 二级页主界面只见日常短句，不见 host/镜像细节。
    final staleNotice = find.byKey(
      const ValueKey<String>('rules_official_stale_notice'),
    );
    await tester.ensureVisible(staleNotice);
    expect(
      tester.widget<Text>(staleNotice).data,
      zh.rulesOfficialMirrorStaleNotice,
    );
    expect(find.textContaining('cdn.jsdelivr.net'), findsNothing);
    expect(find.textContaining('cdn.jsdmirror.com'), findsNothing);

    final historyToggle = find.byKey(
      const ValueKey<String>('auto_sub_detail_history_toggle'),
    );
    await tester.ensureVisible(historyToggle);
    await tester.tap(historyToggle);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_history_0')),
          )
          .data,
      contains(zh.rulesOfficialMirrorStaleNotice),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_history_1')),
          )
          .data,
      contains('已更新到版本 3'),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_history_2')),
          )
          .data,
      contains('已导入版本 3'),
    );

    final detailsToggle = find.byKey(
      const ValueKey<String>('rules_official_details_toggle'),
    );
    await tester.ensureVisible(detailsToggle);
    await tester.tap(detailsToggle);
    await tester.pumpAndSettle();
    for (var i = 0; i < 4; i++) {
      expect(
        find.byKey(ValueKey<String>('rules_official_mirror_$i')),
        findsOneWidget,
      );
    }
    expect(find.text(zh.rulesOfficialCacheNote), findsOneWidget);
    expect(find.text(zh.rulesOfficialRequestNoIds), findsOneWidget);
    expect(find.textContaining(kRulesFeedUserAgent), findsOneWidget);
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('rules_official_diag_source_host'),
            ),
          )
          .data,
      contains('cdn.jsdelivr.net'),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('rules_official_diag_visited_hosts'),
            ),
          )
          .data,
      contains('cdn.jsdmirror.com'),
    );
  });

  testWidgets('状态文件损坏回落默认并显示非阻断提示；无假按钮', (tester) async {
    _tall(tester);
    final store = _MemoryStore(
      initial: RulesUpdateState.defaults(),
      corrupt: true,
    );
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(
      _app(
        AutoSubscriptionDetailPage(
          gateway: h.gateway,
          scheduler: h.scheduler,
          entry: h.gateway.entries.single,
          applicableApps: const <AggregatedRuleApp>[],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('rules_official_corrupt_notice')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesStateCorruptNotice), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('rules_official_check_update')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_consent_action')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_global_auto_update')),
      findsNothing,
    );
  });

  testWidgets('二级页每订阅自动更新与启用开关写状态；官方与第三方条目均保留', (tester) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 1,
      ),
    );
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    // 官方与第三方各一行；自动更新开关下沉到二级页。
    expect(find.text(kOfficialPackDisplayName), findsOneWidget);
    expect(find.text('第三方规则'), findsOneWidget);
    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_third_party_tag_third-key')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_auto_update_third-key')),
      findsNothing,
    );

    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final officialAuto = find.byKey(
      const ValueKey<String>('auto_sub_detail_auto_update_switch'),
    );
    expect(tester.widget<Switch>(officialAuto).value, isTrue);
    await tester.tap(officialAuto);
    await tester.pumpAndSettle();
    expect(
      (await h.loadState()).subscriptionFor(kOfficialPackId).autoUpdate,
      isFalse,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_global_auto_update')),
      findsNothing,
    );
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('auto_sub_detail_enable_switch')),
          )
          .value,
      isTrue,
    );

    Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage))).pop();
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_row_third-key')),
    );
    await tester.pumpAndSettle();
    final thirdAuto = find.byKey(
      const ValueKey<String>('auto_sub_detail_auto_update_switch'),
    );
    expect(tester.widget<Switch>(thirdAuto).value, isTrue);
    await tester.tap(thirdAuto);
    await tester.pumpAndSettle();
    expect(
      (await h.loadState()).subscriptionFor('example.pack').autoUpdate,
      isFalse,
    );
  });

  testWidgets('官方 id 被非官方来源占用：仅提示查看详情删除且无迁移入口', (tester) async {
    _tall(tester);
    final h = _ArchiveHarness(initial: _agreedInstalled(version: 3));
    h.gateway.entries.add(
      sched.entryOf(version: 3, sourceUrl: 'https://example.com/old.json'),
    );
    await tester.pumpWidget(
      _app(_archiveTab(h, key: const ValueKey<String>('stale-harness'))),
    );
    await tester.pumpAndSettle();
    final hint = find.byKey(
      ValueKey<String>('auto_sub_conflict_hint_$officialFileKey'),
    );
    expect(hint, findsOneWidget);
    expect(tester.widget<Text>(hint).data, zh.autoSubConflictDeleteHint);
    expect(
      find.byKey(const ValueKey<String>('rules_official_migrate_prompt')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_official_migrate_action')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsNothing,
    );
    // 来源异常的官方订阅留在列表，按提示进详情删除。
    expect(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_conflict_hint')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_archives_toggle')),
      findsNothing,
    );
  });

  testWidgets('二级页官方归档恢复：确认提示/暂挂自动更新/历史记录/可重新开启/损坏拒绝', (tester) async {
    _tall(tester);
    final h = _ArchiveHarness(initial: _agreedInstalled(version: 3));
    h.gateway.entries.add(sched.entryOf(version: 3));
    h.gateway.archives = <RuleSubscriptionArchiveDto>[
      const RuleSubscriptionArchiveDto(
        version: 2,
        packName: 'Official Rules',
        packSha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        appCount: 1,
        ruleCount: 1,
      ),
      const RuleSubscriptionArchiveDto(
        version: 1,
        packName: 'Official Rules',
        packSha256:
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        appCount: 1,
        ruleCount: 1,
      ),
    ];
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final archivesToggle = find.byKey(
      const ValueKey<String>('auto_sub_detail_archives_toggle'),
    );
    expect(archivesToggle, findsOneWidget);
    await tester.ensureVisible(archivesToggle);
    await tester.tap(archivesToggle);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_official_archive_2')),
      findsOneWidget,
    );
    final restore2 = find.byKey(
      const ValueKey<String>('rules_official_restore_2'),
    );
    await tester.ensureVisible(restore2);
    await tester.tap(restore2);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_official_restore_dialog')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesOfficialRestoreConfirm('3', '2')), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_restore_cancel')),
    );
    await tester.pumpAndSettle();
    expect(h.gateway.restoreCalls, isEmpty);

    await tester.tap(restore2);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_restore_confirm')),
    );
    await tester.pumpAndSettle();
    expect(h.gateway.restoreCalls, <({String packId, int version})>[
      (packId: kOfficialPackId, version: 2),
    ]);
    final state = await h.loadState();
    expect(state.official.importedVersion, 2);
    expect(state.subscriptionFor(kOfficialPackId).autoUpdate, isFalse);
    expect(state.official.updateHistory.last.result, 'restored');
    expect(state.official.updateHistory.last.version, 2);
    expect(find.text(zh.rulesOfficialRestoreDone('2')), findsOneWidget);
    final suspendNote = find.byKey(
      const ValueKey<String>('rules_official_restored_suspend_note'),
    );
    expect(suspendNote, findsOneWidget);
    final autoSwitch = find.byKey(
      const ValueKey<String>('auto_sub_detail_auto_update_switch'),
    );
    expect(tester.widget<Switch>(autoSwitch).value, isFalse);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('auto_sub_detail_header')),
        matching: find.text(zh.autoSubRowSummary(2, 1, 1)),
      ),
      findsOneWidget,
    );

    // 重新开启自动更新后恢复为远端最新版的下次到期行为（提示消失，状态开启）。
    await tester.ensureVisible(autoSwitch);
    await tester.tap(autoSwitch);
    await tester.pumpAndSettle();
    expect(
      (await h.loadState()).subscriptionFor(kOfficialPackId).autoUpdate,
      isTrue,
    );
    expect(suspendNote, findsNothing);

    // 损坏归档：本地化错误，状态不变。
    h.gateway.restoreError = const AutoSubException('archive_corrupt');
    final before = await h.loadState();
    final restore1 = find.byKey(
      const ValueKey<String>('rules_official_restore_1'),
    );
    await tester.ensureVisible(restore1);
    await tester.tap(restore1);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_restore_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorArchiveCorrupt), findsOneWidget);
    final after = await h.loadState();
    expect(after.official.importedVersion, before.official.importedVersion);
    expect(
      after.subscriptionFor(kOfficialPackId).autoUpdate,
      before.subscriptionFor(kOfficialPackId).autoUpdate,
    );

    h.gateway.restoreError = const AutoSubException('unsupported_schema');
    await tester.ensureVisible(restore1);
    await tester.tap(restore1);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_restore_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.rulesErrorUnsupportedPack), findsOneWidget);
    final unsupported = await h.loadState();
    expect(
      unsupported.official.importedVersion,
      before.official.importedVersion,
    );
  });

  testWidgets('B5: 总开关关闭时详情离线提示、手动检查禁用、runDue 零请求零写入', (
    WidgetTester tester,
  ) async {
    NetworkGate.instance.overrideForTest(enabled: false);
    final h = _ArchiveHarness(initial: _agreedInstalled(version: 3));
    h.gateway.entries.add(sched.entryOf(version: 3));
    h.gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 1,
      ),
    );
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_row_third-key')),
    );
    await tester.pumpAndSettle();
    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_detail_check_btn'),
    );
    expect(tester.widget<OutlinedButton>(checkBtn).onPressed, isNull);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_offline_hint')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_go_network_btn')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_consent_action')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_global_auto_update')),
      findsNothing,
    );
    expect(await h.scheduler.runDue(), 0);
    expect(h.gateway.updatedEntries, isEmpty);
    expect(h.fetcher.urls, isEmpty);
    final after = await h.loadState();
    expect(after.lastAttemptMs, 0);
    expect(after.subscriptionFor('example.pack').lastAttemptMs, 0);
    expect(after.subscriptionFor('example.pack').failureCount, 0);
  });

  testWidgets('B6: 在途手动检查显示加载态，完成后刷新并落盘真实 store', (WidgetTester tester) async {
    _tall(tester);
    late Directory dir;
    late RulesUpdateStateStore store;
    final initial = _agreedInstalled(version: 1);
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('rstar-b6-widget-');
      store = RulesUpdateStateStore(
        filePathProvider: () async => '${dir.path}/rules_update_state.json',
      );
      await store.save(initial);
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
    });
    final gateway = sched.FakeOfficialGateway();
    gateway.entries.add(sched.entryOf(version: 1));
    final gate = Completer<FetchedBytes>();
    final fetcher = _CompleterFetcher(gate.future);
    final scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: fetcher,
      nowMsProvider: () async => 1760000000000,
      seedBootstrap: OfficialSeedBootstrap(loader: (String _) async => null),
    );
    await tester.runAsync(() => scheduler.ensureLoaded());
    await tester.pumpWidget(
      _app(
        AutoSubscriptionTab(
          gateway: gateway,
          scheduler: scheduler,
          onImported: () async {},
          onChanged: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_detail_check_btn'),
    );
    await tester.tap(checkBtn);
    await tester.pump();
    expect(scheduler.isBusy, isTrue);
    expect(tester.widget<OutlinedButton>(checkBtn).onPressed, isNull);
    expect(find.text(zh.rulesOfficialUpdating), findsOneWidget);

    gate.complete(FetchedBytes(status: 200, bytes: sched.officialPackBytes(2)));
    await tester.pump();
    // 在途检查完成时先推进真实磁盘落盘：交替 runAsync 与 pump 给文件 IO
    // 和状态队列微任务推进机会；不要并发 store.load 读同一目标文件，避免
    // Windows 上读写竞争把保存过程打断。
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    final persisted = await tester.runAsync(
      () async => (await store.load()).state,
    );
    expect(persisted!.official.importedVersion, 2);
    expect(persisted.lastSuccessMs, 1760000000000);
    expect(persisted.consentDecision, 'agreed');
    expect(persisted.consentGeneration, initial.consentGeneration);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_check_btn')),
      findsOneWidget,
    );
  });

  testWidgets('B7: 旧未同意/已撤回状态不阻塞：第三方检查与链接导入直接执行，无同意弹窗', (
    WidgetTester tester,
  ) async {
    _tall(tester);
    final h = _ArchiveHarness(initial: RulesUpdateState.defaults());
    h.gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-key',
        id: 'third.pack',
        sourceUrl: 'https://example.com/third.json',
        version: 1,
      ),
    );
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-key')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(h.gateway.updatedEntries, hasLength(1));
    expect((await h.loadState()).consentDecision, 'none');

    final withdrawn = RulesUpdateState.defaults()
      ..consentDecision = 'withdrawn'
      ..consentVersion = kRulesFeedConsentVersion
      ..consentGeneration = 2;
    final h2 = _ArchiveHarness(initial: withdrawn);
    h2.gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-key',
        id: 'third.pack',
        sourceUrl: 'https://example.com/third.json',
        version: 1,
      ),
    );
    await tester.pumpWidget(
      _app(_archiveTab(h2, key: const ValueKey<String>('withdrawn-b7'))),
    );
    await tester.pumpAndSettle();
    final before = await h2.loadState();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-key')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    final after = await h2.loadState();
    expect(after.consentDecision, 'withdrawn');
    expect(after.consentGeneration, before.consentGeneration);
    expect(h2.gateway.updatedEntries, hasLength(1));
    expect(h2.fetcher.urls, isEmpty);

    // 空态链接导入：直接打开导入 Sheet，不弹同意框且零抓取。
    final h3 = _ArchiveHarness(initial: RulesUpdateState.defaults());
    await tester.pumpWidget(
      _app(_archiveTab(h3, key: const ValueKey<String>('empty-b7'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsOneWidget,
    );
    expect((await h3.loadState()).consentDecision, 'none');
    expect(h3.gateway.importBytes, isEmpty);
  });

  testWidgets('NB-3: 非白名单官方来源不展示归档恢复按钮', (WidgetTester tester) async {
    _tall(tester);
    final h = _ArchiveHarness(initial: _agreedInstalled(version: 3));
    h.gateway.entries.add(
      sched.entryOf(
        fileKey: officialFileKey,
        id: kOfficialPackId,
        sourceUrl: 'https://example.com/old-official.json',
        version: 3,
      ),
    );
    h.gateway.archives = const <RuleSubscriptionArchiveDto>[
      RuleSubscriptionArchiveDto(
        version: 2,
        packName: 'Official',
        packSha256: 'b',
        appCount: 2,
        ruleCount: 12,
      ),
    ];
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();
    expect(
      find.byKey(ValueKey<String>('auto_sub_conflict_hint_$officialFileKey')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_archives_toggle')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_conflict_hint')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
      findsOneWidget,
    );
  });

  testWidgets('P1-2: 磁盘官方订阅为第一事实源（链接导入/备份恢复后不误显未安装）且合法官方不可删', (tester) async {
    _tall(tester);
    // 状态文件未记录 installed/importedVersion，但磁盘上存在合法官方订阅 v5（旧镜像来源）。
    final h = _ArchiveHarness(initial: RulesUpdateState.defaults());
    h.gateway.entries.add(
      sched.entryOf(version: 5, sourceUrl: kOfficialFeedUrls[0]),
    );
    h.gateway.archives = const <RuleSubscriptionArchiveDto>[
      RuleSubscriptionArchiveDto(
        version: 5,
        packName: 'Official Rules',
        packSha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        appCount: 1,
        ruleCount: 2,
      ),
      RuleSubscriptionArchiveDto(
        version: 4,
        packName: 'Official Rules',
        packSha256:
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        appCount: 1,
        ruleCount: 2,
      ),
    ];
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_official_not_installed')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsOneWidget,
    );
    expect(find.text(zh.autoSubRowSummary(5, 1, 1)), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('rules_official_migrate_prompt')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_archives_toggle')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
      findsNothing,
    );
  });

  testWidgets('P2-1: 归档恢复期间退出页面，调度器仍串行重载内存态', (tester) async {
    _tall(tester);
    final h = _ArchiveHarness(initial: _agreedInstalled(version: 3));
    h.gateway.entries.add(sched.entryOf(version: 3));
    h.gateway.archives = const <RuleSubscriptionArchiveDto>[
      RuleSubscriptionArchiveDto(
        version: 2,
        packName: 'Official Rules',
        packSha256:
            'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
        appCount: 1,
        ruleCount: 1,
      ),
    ];
    final restoreGate = Completer<void>();
    h.gateway.restoreGate = restoreGate;
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final archivesToggle = find.byKey(
      const ValueKey<String>('auto_sub_detail_archives_toggle'),
    );
    await tester.ensureVisible(archivesToggle);
    await tester.tap(archivesToggle);
    await tester.pumpAndSettle();
    final restore2 = find.byKey(
      const ValueKey<String>('rules_official_restore_2'),
    );
    await tester.ensureVisible(restore2);
    await tester.tap(restore2);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_restore_confirm')),
    );
    await tester.pump();
    // 恢复异步进行中模拟用户退页销毁页面。
    await tester.pumpWidget(_app(const SizedBox.shrink()));
    await tester.pump();
    restoreGate.complete();
    await tester.pumpAndSettle();
    expect(h.scheduler.state?.official.importedVersion, 2);
    expect(
      h.scheduler.state?.subscriptionFor(kOfficialPackId).autoUpdate,
      isFalse,
    );
  });

  testWidgets('P2-2: 归档列表禁用当前版本并标注「当前版本」', (tester) async {
    _tall(tester);
    final h = _ArchiveHarness(initial: _agreedInstalled(version: 3));
    h.gateway.entries.add(sched.entryOf(version: 3));
    h.gateway.archives = const <RuleSubscriptionArchiveDto>[
      RuleSubscriptionArchiveDto(
        version: 3,
        packName: 'Official Rules',
        packSha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        appCount: 1,
        ruleCount: 1,
      ),
      RuleSubscriptionArchiveDto(
        version: 2,
        packName: 'Official Rules',
        packSha256:
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        appCount: 1,
        ruleCount: 1,
      ),
    ];
    await tester.pumpWidget(_app(_archiveTab(h)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final archivesToggle = find.byKey(
      const ValueKey<String>('auto_sub_detail_archives_toggle'),
    );
    await tester.ensureVisible(archivesToggle);
    await tester.tap(archivesToggle);
    await tester.pumpAndSettle();
    final currentBtn = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('rules_official_restore_3')),
    );
    expect(currentBtn.onPressed, isNull);
    expect(find.text(zh.rulesOfficialArchiveCurrent), findsOneWidget);
    final olderBtn = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('rules_official_restore_2')),
    );
    expect(olderBtn.onPressed, isNotNull);
  });

  testWidgets('P2-4: 二级页诊断区同一错误码去重只渲染一条，不同错误码均渲染', (tester) async {
    _tall(tester);
    final dup = _agreedInstalled(version: 3)
      ..lastErrorCode = 'network_error'
      ..failureCount = 1;
    dup.official.appendHistory(
      const OfficialUpdateHistoryEntry(
        atMs: 1700000000000,
        result: 'failed',
        errorCode: 'network_error',
      ),
    );
    final h1 = _ArchiveHarness(initial: dup);
    h1.gateway.entries.add(sched.entryOf(version: 3));
    await tester.pumpWidget(
      _app(_archiveTab(h1, key: const ValueKey<String>('diag-dup'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final detailsToggle = find.byKey(
      const ValueKey<String>('rules_official_details_toggle'),
    );
    await tester.ensureVisible(detailsToggle);
    await tester.tap(detailsToggle);
    await tester.pumpAndSettle();
    expect(
      find.text(zh.rulesOfficialDiagnosticsErrorCode('network_error')),
      findsOneWidget,
    );
    Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage))).pop();
    await tester.pumpAndSettle();

    final diff = _agreedInstalled(version: 3)
      ..lastErrorCode = 'network_error'
      ..failureCount = 1;
    diff.official.appendHistory(
      const OfficialUpdateHistoryEntry(
        atMs: 1700000000000,
        result: 'failed',
        errorCode: 'timeout',
      ),
    );
    final h2 = _ArchiveHarness(initial: diff);
    h2.gateway.entries.add(sched.entryOf(version: 3));
    await tester.pumpWidget(
      _app(_archiveTab(h2, key: const ValueKey<String>('diag-diff'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey')),
    );
    await tester.pumpAndSettle();
    final detailsToggle2 = find.byKey(
      const ValueKey<String>('rules_official_details_toggle'),
    );
    await tester.ensureVisible(detailsToggle2);
    await tester.tap(detailsToggle2);
    await tester.pumpAndSettle();
    expect(
      find.text(zh.rulesOfficialDiagnosticsErrorCode('network_error')),
      findsOneWidget,
    );
    expect(
      find.text(zh.rulesOfficialDiagnosticsErrorCode('timeout')),
      findsOneWidget,
    );
  });

  test('min_engine_required 归为非重试（与 min_engine_too_new 同类）', () {
    expect(rulesFeedErrorRetryable('min_engine_required'), isFalse);
    expect(rulesFeedErrorRetryable('min_engine_too_new'), isFalse);
    expect(kRulesFeedNonRetryableCodes, contains('min_engine_required'));
  });

  testWidgets('链接导入 v2 包 min_engine_required：sheet 显示本地化文案、原订阅不变', (
    tester,
  ) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled());
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    final gw = _ImportFakeGateway()
      ..fetchLinkError = const AutoSubException('min_engine_required');
    gw.entries.add(
      sched.entryOf(fileKey: 'existing-key', id: 'existing.pack', version: 2),
    );
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabAddHost(
          tabKey: tabKey,
          child: _tabWithGateway(h, gw, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      'https://example.com/rules.json',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoSubErrorMinEngineRequired), findsOneWidget);
    expect(gw.entries.single.id, 'existing.pack');
    expect(gw.entries.single.version, 2);
  });

  testWidgets('链接导入 Rust 拒绝 v2 包（min_engine_required）：本地化文案、不落盘', (
    tester,
  ) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled());
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    final gw = _ImportFakeGateway()
      ..importError = const BridgeError(
        message: 'RULE_ERR:min_engine_required',
      );
    gw.entries.add(
      sched.entryOf(fileKey: 'existing-key', id: 'existing.pack', version: 2),
    );
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabAddHost(
          tabKey: tabKey,
          child: _tabWithGateway(h, gw, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      'https://example.com/rules.json',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoSubErrorMinEngineRequired), findsOneWidget);
    expect(gw.entries.single.id, 'existing.pack');
    expect(gw.entries.single.version, 2);
  });

  testWidgets('文件导入 v2 包 min_engine_required：Dart 封套拒绝并提示升级', (tester) async {
    _tall(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-page-v2-import-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final file = File('${dir.path}${Platform.pathSeparator}v2.json')
      ..writeAsBytesSync(_v2PackBytes(minEngine: 1));
    final store = _MemoryStore(initial: _agreedInstalled());
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    final gw = _ImportFakeGateway()
      ..picked = PickedFile(path: file.path, name: 'v2.json');
    gw.entries.add(
      sched.entryOf(fileKey: 'existing-key', id: 'existing.pack', version: 2),
    );
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabAddHost(
          tabKey: tabKey,
          child: _tabWithGateway(h, gw, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_file')));
    await tester.pump();
    // 文件读取含真实 dart:io；交替 pump 与 runAsync 推进。
    await _pumpRealIoUntil(
      tester,
      () => find.text(zh.autoSubErrorMinEngineRequired).evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoSubErrorMinEngineRequired), findsOneWidget);
    expect(gw.entries.single.id, 'existing.pack');
    expect(gw.entries.single.version, 2);
  });

  testWidgets('文件导入 Rust 拒绝 v2 包（min_engine_required）：确认后提示升级、不落盘', (
    tester,
  ) async {
    _tall(tester);
    final dir = Directory.systemTemp.createTempSync(
      'rstar-page-v2-import-rust-',
    );
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final file = File('${dir.path}${Platform.pathSeparator}v2.json')
      ..writeAsBytesSync(_v2PackBytes());
    final store = _MemoryStore(initial: _agreedInstalled());
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    final gw = _ImportFakeGateway()
      ..picked = PickedFile(path: file.path, name: 'v2.json')
      ..importError = const BridgeError(
        message: 'RULE_ERR:min_engine_required',
      );
    gw.entries.add(
      sched.entryOf(fileKey: 'existing-key', id: 'existing.pack', version: 2),
    );
    final tabKey = GlobalKey<AutoSubscriptionTabState>();
    await tester.pumpWidget(
      _app(
        _TabAddHost(
          tabKey: tabKey,
          child: _tabWithGateway(h, gw, key: tabKey),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_file')));
    await tester.pump();
    // 文件读取含真实 dart:io；交替 pump 与 runAsync 推进。
    await _pumpRealIoUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('auto_sub_file_confirm'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoSubErrorMinEngineRequired), findsOneWidget);
    expect(gw.entries.single.id, 'existing.pack');
    expect(gw.entries.single.version, 2);
  });

  testWidgets('更新失败 min_engine_required：条目显示本地化文案、原订阅不变', (tester) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled());
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    h.gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-party-key',
        id: 'third.pack',
        version: 2,
        sourceUrl: 'https://example.com/rules.json',
      ),
    );
    h.gateway.onUpdate = (
      SubscriptionEntry entry,
      AnchorConfirm confirm,
    ) async => const SubscriptionUpdateResult.failed('min_engine_required');
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-party-key')),
    );
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('auto_sub_last_error_third-party-key'),
            ),
          )
          .data,
      zh.autoSubStatusLastError(zh.autoSubErrorMinEngineRequired),
    );
    expect(h.gateway.entries.single.version, 2);
  });

  testWidgets('V2-6S _load 刷新中再次请求：queued rerun 不丢新订阅', (tester) async {
    _tall(tester);
    final gateway = _GatedListGateway()..firstListGate = Completer<void>();
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: sched.FakeFetcher(),
      nowMsProvider: () async => 1700000000000,
      seedBootstrap: OfficialSeedBootstrap(loader: (String _) async => null),
    );
    await tester.pumpWidget(
      _app(
        AutoSubscriptionTab(
          gateway: gateway,
          scheduler: scheduler,
          onImported: () async {},
          onChanged: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    // 第一轮 list 仍挂起时新增订阅；种子 alreadyDone 触发的 _load 已排队。
    gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 1,
      ),
    );
    expect(gateway.listCount, 1);
    gateway.firstListGate!.complete();
    await tester.pumpAndSettle();
    expect(gateway.listCount, 2);
    expect(find.text('第三方规则'), findsOneWidget);
  });

  testWidgets('V2-6S 入口种子遇 busy：等空闲后自动重试并显示官方 v4', (tester) async {
    _tall(tester);
    final gateway = seedtest.GatedArchiveGateway();
    final store = _MemoryStore(initial: RulesUpdateState.defaults());
    final scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: sched.FakeFetcher(),
      nowMsProvider: () async => 1700000000000,
      seedBootstrap: seedtest.syntheticSeedBootstrap(),
    );
    final restore = scheduler.restoreOfficialArchive(
      archiveGateway: gateway,
      version: 2,
    );
    await gateway.entered.future;
    await tester.pumpWidget(
      _app(
        AutoSubscriptionTab(
          gateway: gateway,
          scheduler: scheduler,
          onImported: () async {},
          onChanged: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(gateway.importBytes, isEmpty);
    expect(scheduler.isBusy, isTrue);
    gateway.release.complete();
    await restore;
    await tester.pumpAndSettle();
    expect(gateway.importBytes, hasLength(1));
    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsOneWidget,
    );
    expect(
      find.text(zh.autoSubRowSummary(kOfficialSeedVersion, 1, 1)),
      findsOneWidget,
    );
    expect((await store.load()).state.official.seedBootstrapDone, isTrue);
  });

  testWidgets('V2-6S 入口 busy listener 在 dispose 时移除，不触发重试', (tester) async {
    _tall(tester);
    final gateway = seedtest.GatedArchiveGateway();
    final store = _MemoryStore(initial: RulesUpdateState.defaults());
    final scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: sched.FakeFetcher(),
      nowMsProvider: () async => 1700000000000,
      seedBootstrap: seedtest.syntheticSeedBootstrap(),
    );
    final restore = scheduler.restoreOfficialArchive(
      archiveGateway: gateway,
      version: 2,
    );
    await gateway.entered.future;
    await tester.pumpWidget(
      _app(
        AutoSubscriptionTab(
          gateway: gateway,
          scheduler: scheduler,
          onImported: () async {},
          onChanged: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(gateway.importBytes, isEmpty);
    await tester.pumpWidget(_app(const SizedBox.shrink()));
    await tester.pump();
    gateway.release.complete();
    await restore;
    await tester.pumpAndSettle();
    expect(gateway.importBytes, isEmpty);
    expect((await store.load()).state.official.seedBootstrapDone, isFalse);
  });

  testWidgets('V2-6S P1 冲突不覆盖；删除占用者后下次入口装种子', (tester) async {
    _tall(tester);
    final gateway = seedtest.GatedArchiveGateway();
    final store = _MemoryStore(initial: RulesUpdateState.defaults());
    final scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: sched.FakeFetcher(),
      nowMsProvider: () async => 1700000000000,
      seedBootstrap: seedtest.syntheticSeedBootstrap(),
    );
    gateway.entries.add(
      sched.entryOf(
        fileKey: officialFileKey,
        id: kOfficialPackId,
        sourceUrl: 'https://example.com/old.json',
        version: 2,
      ),
    );
    gateway.wrappers[officialFileKey] = sched.wrapperBytesFor(
      sched.officialPackBytes(2),
      sourceUrl: 'https://example.com/old.json',
    );
    await tester.pumpWidget(
      _app(
        AutoSubscriptionTab(
          key: const ValueKey<String>('first'),
          gateway: gateway,
          scheduler: scheduler,
          onImported: () async {},
          onChanged: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(gateway.importBytes, isEmpty);
    expect((await store.load()).state.official.seedBootstrapDone, isFalse);
    expect(
      find.byKey(ValueKey<String>('auto_sub_conflict_hint_$officialFileKey')),
      findsOneWidget,
    );

    gateway.entries.clear();
    gateway.wrappers.clear();
    await tester.pumpWidget(
      _app(
        AutoSubscriptionTab(
          key: const ValueKey<String>('second'),
          gateway: gateway,
          scheduler: scheduler,
          onImported: () async {},
          onChanged: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(gateway.importBytes, hasLength(1));
    expect((await store.load()).state.official.seedBootstrapDone, isTrue);
    expect(
      find.byKey(ValueKey<String>('auto_sub_conflict_hint_$officialFileKey')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsOneWidget,
    );
    expect(
      find.text(zh.autoSubRowSummary(kOfficialSeedVersion, 1, 1)),
      findsOneWidget,
    );
  });

  testWidgets('订阅卡无 chevron_right；整卡进入详情，右槽检查不穿透', (tester) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.gateway.entries.add(
      sched.entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 1,
      ),
    );
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.chevron_right), findsNothing);
    expect(find.byIcon(Icons.arrow_forward_ios), findsNothing);

    // 点右槽检查按钮：执行更新，不进入详情。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_third-key')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoSubscriptionDetailPage), findsNothing);
    expect(h.gateway.updatedEntries, hasLength(1));

    // 点左列名称：整卡进入详情。
    await tester.tap(find.text('第三方规则'));
    await tester.pumpAndSettle();
    expect(find.byType(AutoSubscriptionDetailPage), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_header')),
      findsOneWidget,
    );
  });

  testWidgets('多订阅（官方+第三方+停用+损坏+离线）列表对齐且窄屏大字号不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    NetworkGate.instance.overrideForTest(enabled: false);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.gateway.entries.addAll(<SubscriptionEntry>[
      sched.entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 2,
      ),
      sched.entryOf(
        fileKey: 'disabled-key',
        id: 'disabled.pack',
        sourceUrl: 'https://example.com/disabled.json',
        version: 1,
        enabled: false,
      ),
      const SubscriptionEntry(
        fileKey: 'corrupt-key',
        id: null,
        displayName: '',
        packName: '',
        version: 0,
        enabled: false,
        valid: false,
        errorCode: 'invalid_json',
        sourceKind: '',
        sourceUrl: null,
        sourceFileName: null,
        updateBaseUrl: null,
        importedAtMs: 0,
        updatedAtMs: 0,
        appCount: 0,
        ruleCount: 0,
      ),
    ]);
    await tester.pumpWidget(_app(_tab(h), textScale: 2.0));
    await tester.pumpAndSettle();

    // 无布局溢出异常。
    expect(tester.takeException(), isNull);

    // 各状态胶囊与损坏原因。
    expect(
      find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_third_party_tag_third-key')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_disabled_tag_disabled-key')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_corrupt_reason_corrupt-key')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_corrupt-key')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_network_banner')),
      findsOneWidget,
    );
    // 窄屏大字号使用纯图标检查按钮（仍保留 key，不溢出）。
    final thirdBtn = find.byKey(
      const ValueKey<String>('auto_sub_check_btn_third-key'),
    );
    expect(thirdBtn, findsOneWidget);
    expect(tester.widget<IconButton>(thirdBtn), isNotNull);
    // 时间在左列换行完整显示，不省略。
    final compactTimeFinder = find.byKey(
      const ValueKey<String>('auto_sub_time_third-key'),
    );
    expect(
      tester.widget<Text>(compactTimeFinder).data,
      formatSubscriptionTimestamp(1),
    );
    final compactTimePara = tester.renderObject<RenderParagraph>(
      compactTimeFinder,
    );
    expect(compactTimePara.didExceedMaxLines, isFalse);
    expect(
      tester.widget<Text>(compactTimeFinder).overflow,
      isNot(TextOverflow.ellipsis),
    );

    // 滚到底部确认所有卡片可见且不溢出。
    await tester.drag(find.byType(ListView), const Offset(0, -1200));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_row_corrupt-key')),
      findsOneWidget,
    );
  });

  testWidgets('多订阅宽屏：右槽与左列顶部齐平，时间右对齐', (tester) async {
    _tall(tester);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.gateway.entries.addAll(<SubscriptionEntry>[
      sched.entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 2,
      ),
      sched.entryOf(
        fileKey: 'disabled-key',
        id: 'disabled.pack',
        sourceUrl: 'https://example.com/disabled.json',
        version: 1,
        enabled: false,
      ),
    ]);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_check_btn_third-key'),
    );
    expect(tester.widget<OutlinedButton>(checkBtn), isNotNull);
    final btnRect = tester.getRect(checkBtn);
    expect(btnRect.height, inInclusiveRange(30, 32));
    final timeFinder = find.byKey(
      const ValueKey<String>('auto_sub_time_third-key'),
    );
    final timeRect = tester.getRect(timeFinder);
    expect(timeRect.right, closeTo(btnRect.right, 0.5));

    final row = find.byKey(const ValueKey<String>('auto_sub_row_third-key'));
    final rowRect = tester.getRect(row);
    // 右槽与卡片右内边距对齐（16）。
    expect(rowRect.right - btnRect.right, closeTo(16, 0.5));
    // 检查按钮位于卡片上半部（与左列顶部齐平）。
    expect(btnRect.top - rowRect.top, lessThan(30));
  });

  testWidgets('360dp 右槽日期时间两行完整显示不省略，右缘与检查按钮对齐且不挤压左列', (tester) async {
    tester.view.physicalSize = const Size(360, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final crossYear = DateTime(DateTime.now().year - 1, 12, 31, 20, 37);
    final ms = crossYear.millisecondsSinceEpoch;
    final initial = _agreedInstalled(version: 3);
    initial.official.lastSuccessMs = ms;
    initial.subscriptions[kOfficialPackId] = initial
        .subscriptions[kOfficialPackId]!
        .copyWith(lastSuccessMs: ms);
    final store = _MemoryStore(initial: initial);
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final expectedDate = '${crossYear.year}-12-31';
    final dateFinder = find.byKey(
      ValueKey<String>('auto_sub_time_$officialFileKey'),
    );
    final clockFinder = find.byKey(
      ValueKey<String>('auto_sub_time_clock_$officialFileKey'),
    );
    expect(find.text(expectedDate), findsOneWidget);
    expect(find.text('20:37'), findsOneWidget);
    expect(dateFinder, findsOneWidget);
    expect(clockFinder, findsOneWidget);

    for (final finder in <Finder>[dateFinder, clockFinder]) {
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      expect(paragraph.didExceedMaxLines, isFalse);
      expect(
        paragraph.size.width,
        greaterThanOrEqualTo(
          paragraph.getMaxIntrinsicWidth(double.infinity) - 0.5,
        ),
      );
      expect(
        tester.widget<Text>(finder).overflow,
        isNot(TextOverflow.ellipsis),
      );
    }

    final checkBtn = find.byKey(
      ValueKey<String>('auto_sub_check_btn_$officialFileKey'),
    );
    expect(tester.widget<OutlinedButton>(checkBtn), isNotNull);
    final btnRect = tester.getRect(checkBtn);
    expect(btnRect.height, inInclusiveRange(30, 32));
    expect(tester.getRect(dateFinder).right, closeTo(btnRect.right, 0.5));
    expect(tester.getRect(clockFinder).right, closeTo(btnRect.right, 0.5));

    final row = find.byKey(ValueKey<String>('auto_sub_row_$officialFileKey'));
    final rowRect = tester.getRect(row);
    expect(rowRect.right - btnRect.right, closeTo(16, 0.5));
    final slotRect = tester.getRect(
      find.byKey(ValueKey<String>('auto_sub_slot_$officialFileKey')),
    );
    expect(slotRect.width, greaterThanOrEqualTo(84));
    expect(slotRect.right, closeTo(rowRect.right - 16, 0.5));
    // 测试字体比设备字体宽，右槽按内容取宽后左列仍保有可用宽度；
    // 左列、间距与右槽之和等于卡片内容宽。
    final leftWidth = slotRect.left - 8 - (rowRect.left + 16);
    expect(leftWidth, greaterThanOrEqualTo(160));
    expect(leftWidth + 8 + slotRect.width, closeTo(rowRect.width - 32, 0.5));
    expect(find.text(zh.autoSubRowSummary(3, 1, 1)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文 locale 360dp 未更新与日期时间均不截断', (tester) async {
    tester.view.physicalSize = const Size(360, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.gateway.entries.add(
      const SubscriptionEntry(
        fileKey: 'never-key',
        id: 'never.pack',
        displayName: 'Never',
        packName: 'Never',
        version: 1,
        enabled: true,
        valid: true,
        errorCode: null,
        sourceKind: 'link',
        sourceUrl: 'https://e.co/rules.json',
        sourceFileName: null,
        updateBaseUrl: null,
        importedAtMs: 0,
        updatedAtMs: 0,
        appCount: 1,
        ruleCount: 1,
      ),
    );
    await tester.pumpWidget(_app(_tab(h), locale: const Locale('en')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final neverFinder = find.byKey(
      const ValueKey<String>('auto_sub_time_never-key'),
    );
    expect(find.text(en.autoSubNeverUpdated), findsOneWidget);
    final neverPara = tester.renderObject<RenderParagraph>(neverFinder);
    expect(neverPara.didExceedMaxLines, isFalse);
    expect(
      neverPara.size.width,
      greaterThanOrEqualTo(
        neverPara.getMaxIntrinsicWidth(double.infinity) - 0.5,
      ),
    );
    expect(
      tester.widget<Text>(neverFinder).overflow,
      isNot(TextOverflow.ellipsis),
    );

    final dateFinder = find.byKey(
      ValueKey<String>('auto_sub_time_$officialFileKey'),
    );
    expect(find.text(formatSubscriptionDate(1)), findsOneWidget);
    expect(find.text(formatSubscriptionTime(1)), findsOneWidget);
    final datePara = tester.renderObject<RenderParagraph>(dateFinder);
    expect(datePara.didExceedMaxLines, isFalse);
    expect(
      datePara.size.width,
      greaterThanOrEqualTo(
        datePara.getMaxIntrinsicWidth(double.infinity) - 0.5,
      ),
    );
    final checkBtn = find.byKey(
      ValueKey<String>('auto_sub_check_btn_$officialFileKey'),
    );
    final btnRect = tester.getRect(checkBtn);
    expect(tester.getRect(dateFinder).right, closeTo(btnRect.right, 0.5));
    expect(tester.takeException(), isNull);

    // 同一窄屏切到 2.0x 大字号：改用纯图标按钮，左列时间换行完整显示。
    await tester.pumpWidget(
      _app(_tab(h), locale: const Locale('en'), textScale: 2.0),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final compactNeverFinder = find.byKey(
      const ValueKey<String>('auto_sub_time_never-key'),
    );
    expect(find.text(en.autoSubNeverUpdated), findsOneWidget);
    final compactNeverPara = tester.renderObject<RenderParagraph>(
      compactNeverFinder,
    );
    expect(compactNeverPara.didExceedMaxLines, isFalse);
    expect(
      tester.widget<Text>(compactNeverFinder).overflow,
      isNot(TextOverflow.ellipsis),
    );
    expect(
      tester.widget<IconButton>(
        find.byKey(ValueKey<String>('auto_sub_check_btn_$officialFileKey')),
      ),
      isNotNull,
    );
    expect(tester.takeException(), isNull);
  });
}

class _GatedListGateway extends sched.FakeOfficialGateway {
  Completer<void>? firstListGate;
  int listCount = 0;

  @override
  Future<List<SubscriptionEntry>> listSubscriptions() async {
    final n = listCount++;
    if (n == 0 && firstListGate != null) {
      await firstListGate!.future;
    }
    return super.listSubscriptions();
  }
}

class _CompleterFetcher implements SubscriptionFetcher {
  _CompleterFetcher(this.future);

  final Future<FetchedBytes> future;

  @override
  Future<FetchedBytes> fetch(String url) => future;
}
