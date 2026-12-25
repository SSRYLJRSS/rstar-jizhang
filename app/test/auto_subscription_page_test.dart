// 订阅页官方规则卡、同意说明分层、撤回/重同意与导航 widget 测试（77-A）。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_page.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/pages/network_control_page.dart';

import 'rules_feed_scheduler_test.dart' as sched;
import 'support/network_gate_test_support.dart';

const zh = RstarStringsZh();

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

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: Scaffold(body: child),
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

AutoSubscriptionTab _tab(sched.Harness h, {VoidCallback? onChanged}) =>
    AutoSubscriptionTab(
      gateway: h.gateway,
      scheduler: h.scheduler,
      onImported: () async {},
      onChanged: onChanged ?? () {},
    );

RulesUpdateState _agreedInstalled({
  int version = 3,
  bool autoUpdate = true,
  bool officialAutoUpdate = true,
}) {
  final s = RulesUpdateState.defaults().withConsentAgreed(
    1000,
    kRulesFeedConsentVersion,
  );
  s.autoUpdate = autoUpdate;
  s.official.installed = true;
  s.official.importedVersion = version;
  s.official.firstImportPending = false;
  s.subscriptions[kOfficialPackId] = SubscriptionUpdateState(
    autoUpdate: officialAutoUpdate,
  );
  return s;
}

void main() {
  setUp(useNetworkGateForTest);

  testWidgets('官方卡与同意弹窗分层说明；拒绝记录版本且零网络请求', (tester) async {
    _tall(tester);
    final store = _MemoryStore();
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('official_rules_card')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesOfficialCardTitle), findsOneWidget);
    expect(find.text(zh.rulesOfficialNotInstalled), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('rules_consent_open')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_official_check_update')),
      findsNothing,
    );
    // 主界面不直接展示 host/UA/缓存等技术细节。
    expect(find.textContaining('cdn.jsdelivr.net'), findsNothing);
    expect(find.textContaining(kRulesFeedUserAgent), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('rules_consent_open')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesConsentSummary), findsOneWidget);
    expect(find.text(zh.rulesStopSemantics), findsOneWidget);
    expect(find.text(zh.rulesConsentThirdPartyNotice), findsOneWidget);
    expect(find.textContaining('cdn.jsdelivr.net'), findsNothing);
    expect(find.textContaining(kRulesFeedUserAgent), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_consent_details_toggle')),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 4; i++) {
      expect(
        find.byKey(ValueKey<String>('rules_official_mirror_$i')),
        findsOneWidget,
      );
    }
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_mirror_0')),
          )
          .data,
      contains(kOfficialFeedUrls[0]),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_mirror_2')),
          )
          .data,
      contains(kOfficialFeedUrls[2]),
    );
    expect(find.text(zh.rulesOfficialCacheNote), findsOneWidget);
    expect(find.text(zh.rulesOfficialRequestNote), findsOneWidget);
    expect(find.text(zh.rulesOfficialRequestNoIds), findsOneWidget);
    expect(find.text(zh.rulesOfficialStorageNote), findsOneWidget);
    expect(find.textContaining(kRulesFeedUserAgent), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_consent_decline')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsNothing,
    );
    expect(h.fetcher.urls, isEmpty);
    expect(h.gateway.importBytes, isEmpty);
    final state = await h.loadState();
    expect(state.consentDecision, 'declined');
    expect(state.consentVersion, kRulesFeedConsentVersion);
    expect(state.consentGeneration, 0);
    expect(
      find.byKey(const ValueKey<String>('rules_consent_open')),
      findsOneWidget,
    );
  });

  testWidgets('同意后自动拉取官方链并导入官方订阅；卡片显示已装版本', (tester) async {
    _tall(tester);
    final store = _MemoryStore();
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    h.allMirrors(sched.officialPackBytes(3));
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('rules_consent_open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('rules_consent_agree')));
    await tester.pumpAndSettle();

    expect(h.fetcher.urls, kOfficialFeedUrls);
    expect(h.gateway.importBytes, hasLength(1));
    expect(h.gateway.importSourceUrls.single, officialUrl);
    final state = await h.loadState();
    expect(state.consentDecision, 'agreed');
    expect(state.consentGeneration, 1);
    expect(state.official.installed, isTrue);
    expect(state.official.importedVersion, 3);
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey<String>('rules_official_installed_version'),
            ),
          )
          .data,
      contains('3'),
    );
    expect(find.text(zh.rulesOfficialNotInstalled), findsNothing);
    // 官方订阅由官方卡独立呈现，不在列表重复显示 host/内部字段。
    expect(find.textContaining('raw.githubusercontent.com'), findsNothing);
    expect(find.textContaining(kOfficialPackId), findsNothing);
  });

  testWidgets('拉取失败显示本地化日常短句与重试；稳定码/host 只在展开诊断信息', (tester) async {
    _tall(tester);
    final store = _MemoryStore();
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    for (final url in kOfficialFeedUrls) {
      h.fetcher.responses[url] = const FetchedBytes(errorCode: 'timeout');
    }
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('rules_consent_open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('rules_consent_agree')));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_error_text')),
          )
          .data,
      zh.rulesErrorNetwork,
    );
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('official_mirrors_unreachable'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('rules_official_check_update')),
        matching: find.text(zh.rulesOfficialRetry),
      ),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_history_toggle')),
    );
    await tester.pumpAndSettle();
    final history0 = tester.widget<Text>(
      find.byKey(const ValueKey<String>('rules_official_history_0')),
    );
    expect(history0.data, contains('未更新'));
    expect(history0.data, isNot(contains('official_mirrors_unreachable')));

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_details_toggle')),
    );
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

  testWidgets('已撤回：显示撤回文案/重新同意旁注；重新同意不打开总开关或自动更新开关', (tester) async {
    _tall(tester);
    final agreed = _agreedInstalled(
      version: 3,
      autoUpdate: false,
      officialAutoUpdate: false,
    );
    final withdrawn = agreed.withConsentWithdrawn(2000);
    final store = _MemoryStore(initial: withdrawn);
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    h.allMirrors(sched.officialPackBytes(3));
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('rules_official_withdrawn_status')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesWithdrawInFlight), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('rules_official_reagree')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesReagreeKeepSwitches), findsOneWidget);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('rules_global_auto_update')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('auto_sub_auto_update_official')),
          )
          .value,
      isFalse,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_official_check_update')),
      findsNothing,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_reagree')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('rules_consent_dialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('rules_consent_agree')));
    await tester.pumpAndSettle();

    final after = await h.loadState();
    expect(after.consentDecision, 'agreed');
    expect(after.consentGeneration, 3);
    expect(after.autoUpdate, isFalse);
    expect(after.subscriptionFor(kOfficialPackId).autoUpdate, isFalse);
    expect(h.fetcher.urls, kOfficialFeedUrls);
    expect(h.gateway.replaceBytes, isEmpty);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('rules_global_auto_update')),
          )
          .value,
      isFalse,
    );
  });

  testWidgets('总开关关闭优先显示暂停横幅 + 真实联网控制导航，撤回说明不覆盖主文案', (tester) async {
    _tall(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final withdrawn = _agreedInstalled(version: 3).withConsentWithdrawn(2000);
    final store = _MemoryStore(initial: withdrawn);
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(find.text(zh.rulesNetworkPaused), findsOneWidget);
    expect(find.text(zh.autoSubNetworkDisabledBanner), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('rules_official_withdrawn_status')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_official_reagree')),
      findsOneWidget,
    );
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

    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(find.text(zh.rulesNetworkPaused), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('rules_official_withdrawn_status')),
      findsOneWidget,
    );
  });

  testWidgets('已同意但总开关关闭：检查更新按钮禁用并就地说明原因；重开恢复', (tester) async {
    _tall(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final store = _MemoryStore(initial: _agreedInstalled(version: 3));
    final h = sched.Harness(storeOverride: store);
    addTearDown(h.dispose);
    await sched.seedOfficial(h, version: 3);
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(find.text(zh.rulesNetworkPaused), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('rules_official_check_update')),
          )
          .onPressed,
      isNull,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_official_manual_disabled')),
      findsOneWidget,
    );

    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(find.text(zh.rulesNetworkPaused), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('rules_official_check_update')),
          )
          .onPressed,
      isNotNull,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_official_manual_disabled')),
      findsNothing,
    );
  });

  testWidgets('更新记录与详情展示日常语言/镜像细节/sourceHost/visitedHosts；旧版提示非错误', (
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

    // 主界面只见日常短句，不见 host/镜像细节。
    expect(
      find.byKey(const ValueKey<String>('rules_official_stale_notice')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('rules_official_stale_notice')),
          )
          .data,
      zh.rulesOfficialMirrorStaleNotice,
    );
    expect(find.textContaining('cdn.jsdelivr.net'), findsNothing);
    expect(find.textContaining('cdn.jsdmirror.com'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_history_toggle')),
    );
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

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_official_details_toggle')),
    );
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
    await tester.pumpWidget(_app(_tab(h)));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('rules_official_corrupt_notice')),
      findsOneWidget,
    );
    expect(find.text(zh.rulesStateCorruptNotice), findsOneWidget);
    expect(find.text(zh.rulesOfficialNotInstalled), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('rules_official_check_update')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('rules_consent_open')),
      findsOneWidget,
    );
  });

  testWidgets('全局与每订阅自动更新开关写状态；第三方条目不因官方卡隐藏', (tester) async {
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

    // 官方订阅不重复渲染为普通条目；第三方条目保留。
    expect(find.text(kOfficialPackDisplayName), findsOneWidget);
    expect(find.text('第三方规则'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_auto_update_third-key')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_auto_update_third-key')),
    );
    await tester.pumpAndSettle();
    expect(
      (await h.loadState()).subscriptionFor('example.pack').autoUpdate,
      isFalse,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_auto_update_official')),
    );
    await tester.pumpAndSettle();
    expect(
      (await h.loadState()).subscriptionFor(kOfficialPackId).autoUpdate,
      isFalse,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('rules_global_auto_update')),
    );
    await tester.pumpAndSettle();
    expect((await h.loadState()).autoUpdate, isFalse);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('rules_global_auto_update')),
          )
          .value,
      isFalse,
    );
  });
}
