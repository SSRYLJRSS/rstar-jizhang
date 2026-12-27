// 联网汇率首次隐私同意（ADR-0085）：判定真值表、启动/手动路径与弹窗不可绕过。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

Future<FxSettingsDto> _updateSettings({
  required bool enabled,
  required String selfHostUrl,
  required List<String> sourceOrder,
}) => fxSetSettings(
  input: FxSettingsInput(
    enabled: enabled,
    selfHostUrl: selfHostUrl,
    sourceOrder: sourceOrder,
  ),
);

void main() {
  late FakeFxApi api;
  late FakeFxTransport transport;
  final fixedNow = DateTime(2026, 12, 15, 12);

  setUp(() {
    useNetworkGateForTest();
    api = FakeFxApi(
      currencies: <CurrencyDto>[
        makeCny(),
        makeCurrency(id: 1, code: 'USD', name: '美元'),
      ],
    );
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 0,
      selfHostUrl: 'https://fx.example.com/proxy',
      sourceOrder: const <String>['ecb', 'frankfurter'],
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
    );
    transport = FakeFxTransport((uri, headers) => fxOk('[]'));
    RustLib.initMock(api: api);
  });

  tearDown(RustLib.dispose);

  Future<BuildContext> pumpHost(WidgetTester tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    return ctx;
  }

  test('shouldShowFxConsent 真值表：缺键/显式关/已同意/损坏值', () {
    final rows = <({String consent, String enabled, bool show})>[
      (consent: '', enabled: '', show: true),
      (consent: '', enabled: '0', show: false),
      (consent: '1', enabled: '', show: false),
      (consent: '1', enabled: '1', show: false),
      (consent: '1', enabled: '0', show: false),
      (consent: '0', enabled: '', show: true),
      (consent: 'x', enabled: '', show: true),
      (consent: '1', enabled: 'maybe', show: false),
      (consent: '1', enabled: 'off', show: false),
      (consent: '', enabled: 'false', show: false),
      (consent: '', enabled: 'FALSE', show: false),
      (consent: ' 1 ', enabled: ' 0 ', show: false),
    ];
    for (final row in rows) {
      expect(
        shouldShowFxConsent(
          consentVersion: row.consent,
          fxEnabled: row.enabled,
        ),
        row.show,
        reason: 'consent=${row.consent} enabled=${row.enabled}',
      );
    }
  });

  testWidgets('启动首次同意：只写 consent，不覆盖已保存 URL/顺序，无网络请求', (tester) async {
    api.deriveEnabledFromConsent = true;
    final ctx = await pumpHost(tester);
    final flow = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
    );
    expect(find.text(RstarStringsZh().fxConsentTitle), findsOneWidget);
    expect(find.text(RstarStringsZh().fxConsentBody), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();
    final result = await flow;

    expect(result, isNotNull);
    expect(result!.enabled, isTrue);
    expect(result.consentVersion.toInt(), 1);
    expect(api.acceptConsentVersions, <int>[1]);
    expect(api.setSettingsInputs, isEmpty, reason: '启动同意不得调用 fxSetSettings');
    expect(api.config['fx_consent_version'], '1');
    expect(api.config.containsKey('fx_enabled'), isFalse, reason: '缺键默认派生开启');
    expect(api.settings.enabled, isTrue);
    expect(api.settings.selfHostUrl, 'https://fx.example.com/proxy');
    expect(api.settings.sourceOrder, <String>['ecb', 'frankfurter']);
    expect(transport.callCount, 0, reason: '同意动作本身不发请求');
  });

  testWidgets('启动拒绝：写 fx_enabled=0 并保留 URL/顺序，重启不再弹窗', (tester) async {
    final ctx = await pumpHost(tester);
    final flow = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentDecline')));
    await tester.pumpAndSettle();
    expect(await flow, isNull);

    expect(api.acceptConsentVersions, isEmpty);
    final input = api.setSettingsInputs.single;
    expect(input.enabled, isFalse);
    expect(input.selfHostUrl, 'https://fx.example.com/proxy');
    expect(input.sourceOrder, <String>['ecb', 'frankfurter']);
    expect(api.config['fx_enabled'], '0');
    expect(api.settings.enabled, isFalse);
    expect(transport.callCount, 0);

    // 模拟重启：从 configs 派生设置后不再弹同意。
    api.settings = api.deriveSettingsFromConfig();
    expect(api.settings.enabled, isFalse);
    expect(api.settings.consentVersion.toInt(), 0);
    expect(api.settings.selfHostUrl, 'https://fx.example.com/proxy');
    expect(api.settings.sourceOrder, <String>['ecb', 'frankfurter']);

    final restart = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );
    expect(await restart, isNull);
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs.length, 1);
  });

  testWidgets('手动开启路径：同意后 acceptConsent 并写回 enabled=true，保留 URL/顺序', (
    tester,
  ) async {
    api.deriveEnabledFromConsent = true;
    api.explicitFxEnabledOff = true;
    final ctx = await pumpHost(tester);
    final flow = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: false,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
      currentSettings: api.settings,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();
    final result = await flow;

    expect(api.acceptConsentVersions, <int>[1]);
    final input = api.setSettingsInputs.single;
    expect(input.enabled, isTrue);
    expect(input.selfHostUrl, 'https://fx.example.com/proxy');
    expect(input.sourceOrder, <String>['ecb', 'frankfurter']);
    expect(result?.enabled, isTrue);
    expect(api.settings.enabled, isTrue);
    expect(transport.callCount, 0);
  });

  testWidgets('手动开启路径拒绝：不调 accept/set，不落状态', (tester) async {
    final ctx = await pumpHost(tester);
    final flow = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: false,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
      currentSettings: api.settings,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentDecline')));
    await tester.pumpAndSettle();
    expect(await flow, isNull);
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);
    expect(api.settings.enabled, isFalse);
  });

  testWidgets('读取配置失败：不弹窗、零写入、零请求', (tester) async {
    final ctx = await pumpHost(tester);
    final flow = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) async => throw Exception('read failed'),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );
    await tester.pumpAndSettle();
    expect(await flow, isNull);
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);
    expect(transport.callCount, 0);
  });

  testWidgets('同意弹窗不被系统返回键或点击遮罩关闭', (tester) async {
    final ctx = await pumpHost(tester);
    final flow = showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
    );

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
      reason: 'PopScope(canPop:false) 必须拦住系统返回键',
    );
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);

    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
      reason: 'barrierDismissible:false 必须拦住遮罩点击',
    );
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);

    await tester.tap(find.byKey(const ValueKey<String>('fx.consentDecline')));
    await tester.pumpAndSettle();
    await flow;
  });

  testWidgets('总开关关闭：启动/手动路径都跳过同意，不弹窗、不写 consent/fx_enabled', (tester) async {
    NetworkGate.instance.overrideForTest(enabled: false);
    final ctx = await pumpHost(tester);

    final startup = await showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );
    final manual = await showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: false,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
      currentSettings: api.settings,
    );
    await tester.pumpAndSettle();

    expect(startup, isNull);
    expect(manual, isNull);
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);
    expect(api.config.containsKey('fx_consent_version'), isFalse);
    expect(api.config.containsKey('fx_enabled'), isFalse);
    expect(api.config.containsKey('network_enabled'), isFalse);
  });

  testWidgets('真实 gate：未 attach 跳过同意；加载中等待读取完成后再按真实值决定', (tester) async {
    NetworkGate.instance.resetForTest();
    final ctx = await pumpHost(tester);

    Future<FxSettingsDto?> startupFlow() => showFxConsentIfNeeded(
      context: ctx,
      acceptOnly: true,
      readConfig: (String key) => getConfig(key: key),
      loadSettings: fxGetSettings,
      acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
      updateSettings: _updateSettings,
    );

    // 未 attach（DB 未就绪/迁移 pending）：guard 立即抛，跳过同意且零写入。
    expect(await startupFlow(), isNull);
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);

    // attach 后加载中：guard 等待在途读取；完成前不弹窗也不写配置。
    final completer = Completer<String>();
    NetworkGate.instance.configureForTest(
      readConfig: (String key) => completer.future,
    );
    final attaching = NetworkGate.instance.attachStoreAndReload();
    expect(NetworkGate.instance.loading, isTrue);
    final pending = startupFlow();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);

    // 加载完成且配置开：等待中的流程继续并弹首次同意（未被 _loading 跳过）。
    completer.complete('');
    await attaching;
    await tester.idle();
    await tester.pumpAndSettle();
    expect(NetworkGate.instance.enabled, isTrue);
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentDecline')));
    await tester.pumpAndSettle();
    await pending;
    expect(api.acceptConsentVersions, isEmpty);
  });
}
