// 账本页币种管理与联网汇率设置 UI 测试（合成数据、假 bridge、假网络）。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/fx/fx_transport.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/books_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

const s = RstarStringsZh();

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void main() {
  late FakeFxApi api;
  late FakeFxTransport transport;
  late FxService fxService;
  late Future<String> Function() previousDirectory;
  Future<AppInfo> Function(String dir)? previousOpener;

  final fixedNow = DateTime(2026, 12, 15, 12);

  setUp(() {
    useNetworkGateForTest();
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-books-fx-test',
    );
    previousOpener = replaceOpenerForTest((dir) async => makeAppInfo());
    transport = FakeFxTransport((uri, headers) => fxOk('[]'));
    fxService = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    api = FakeFxApi(
      currencies: <CurrencyDto>[
        makeCny(),
        makeCurrency(
          id: 1,
          code: 'USD',
          name: '美元',
          symbol: 'US\$',
          rateE8: 712340000,
          rateSource: 'frankfurter',
          rateDate: '2026-12-15',
        ),
        makeCurrency(id: 2, code: 'JPY', name: '日元', symbol: '¥', decimals: 0),
      ],
    );
    RustLib.initMock(api: api);
  });

  tearDown(() {
    replaceDirectoryProviderForTest(previousDirectory);
    final opener = previousOpener;
    if (opener != null) replaceOpenerForTest(opener);
    resetInflightForTest();
    RustLib.dispose();
  });

  Future<void> pumpBooks(WidgetTester tester, {FxService? service}) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _app(
        BooksPage(
          fxService: service ?? fxService,
          ready: () async => makeAppInfo(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openAddCurrency(WidgetTester tester) async {
    await tester.tap(find.byTooltip(s.addCurrency));
    await tester.pumpAndSettle();
  }

  Future<void> openEditCurrency(WidgetTester tester, int id) async {
    await tester.tap(
      find.descendant(
        of: find.byKey(ValueKey<String>('currency.tile-$id')),
        matching: find.byIcon(Icons.edit_outlined),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('CNY 只读无编辑入口；币种行展示符号/代码/小数位/汇率来源日期', (tester) async {
    api.currencies.add(
      makeCurrency(
        id: 3,
        code: 'EUR',
        name: '欧元',
        symbol: '€',
        rateE8: 823450000,
        rateSource: 'frankfurter',
        rateDate: '2020-01-01',
      ),
    );
    await pumpBooks(tester);
    final cnyTile = find.byKey(const ValueKey<String>('currency.tile-0'));
    expect(cnyTile, findsOneWidget);
    expect(
      find.descendant(of: cnyTile, matching: find.text(s.fxCurrencyReadOnly)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cnyTile, matching: find.byIcon(Icons.edit_outlined)),
      findsNothing,
    );
    await tester.tap(cnyTile, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    expect(
      find.textContaining('1 USD = 7.1234 CNY · Frankfurter · 2026-12-15'),
      findsOneWidget,
    );
    expect(find.textContaining('¥ JPY · 0'), findsOneWidget);
    expect(
      find.textContaining(
        '1 EUR = 8.2345 CNY · Frankfurter · 2020-01-01 · 已过期',
      ),
      findsOneWidget,
    );
  });

  testWidgets('新增币种：仅 0/2 位小数可选、无 3 位；手动汇率十进制走 fxSetManualRate', (
    tester,
  ) async {
    await pumpBooks(tester);
    await openAddCurrency(tester);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('3'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('currency.decimals')),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.codeField')),
      'eur',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.nameField')),
      '欧元',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.symbolField')),
      ' € ',
    );
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey<String>('currency.decimals')),
        matching: find.text('0'),
      ),
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.sortField')),
      '5',
    );
    await tester.tap(find.byKey(const ValueKey<String>('currency.autoSwitch')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.rateField')),
      '7.123456789',
    );
    await tester.tap(find.byKey(const ValueKey<String>('currency.save')));
    await tester.pumpAndSettle();

    final input = api.saveCurrencyInputs.single;
    expect(input.id.toInt(), 0);
    expect(input.code, 'EUR');
    expect(input.name, '欧元');
    expect(input.symbol, '€');
    expect(input.decimals.toInt(), 0);
    expect(input.enabled, isTrue);
    expect(input.auto, isTrue);
    expect(input.sort.toInt(), 5);
    expect(input.rateX1000.toInt(), 0);
    expect(api.manualRateCalls.single.currencyId, 100);
    expect(api.manualRateCalls.single.rateDecimal, '7.123456789');
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('表单校验就地显示：代码/名称/符号/排序/汇率非法不调 bridge', (tester) async {
    await pumpBooks(tester);
    await openAddCurrency(tester);
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.codeField')),
      'US',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.nameField')),
      '',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.symbolField')),
      'ABCDE',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.sortField')),
      '-1',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.rateField')),
      '1e2',
    );
    await tester.tap(find.byKey(const ValueKey<String>('currency.save')));
    await tester.pumpAndSettle();

    expect(find.text(s.fxCurrencyInvalidCode), findsOneWidget);
    expect(find.text(s.fxCurrencyInvalidName), findsOneWidget);
    expect(find.text(s.fxCurrencyInvalidSymbol), findsOneWidget);
    expect(find.text(s.fxCurrencyInvalidSort), findsOneWidget);
    expect(find.text(s.fxCurrencyInvalidRate), findsOneWidget);
    expect(api.saveCurrencyInputs, isEmpty);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('编辑旧币种：decimals_unknown 显示审计提示且小数位不可选；空 symbol 允许保存', (
    tester,
  ) async {
    api.currencies = <CurrencyDto>[
      makeCny(),
      makeCurrency(
        id: 1,
        code: 'XYZ',
        name: '旧币',
        symbol: '',
        decimals: 2,
        decimalsUnknown: true,
        enabled: false,
        auto: false,
      ),
    ];
    await pumpBooks(tester);
    await openEditCurrency(tester, 1);
    expect(
      find.byKey(const ValueKey<String>('currency.decimalsUnknownHint')),
      findsOneWidget,
    );
    expect(find.text(s.fxCurrencyDecimalsUnknownHint), findsOneWidget);
    final segmented = tester.widget<SegmentedButton<int>>(
      find.byKey(const ValueKey<String>('currency.decimals')),
    );
    expect(segmented.onSelectionChanged, isNull);
    expect(segmented.selected, <int>{2});

    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.nameField')),
      '旧币改',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.symbolField')),
      '     ',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('currency.enabledSwitch')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('currency.save')));
    await tester.pumpAndSettle();

    final input = api.saveCurrencyInputs.single;
    expect(input.id.toInt(), 1);
    expect(input.name, '旧币改');
    expect(input.symbol, '');
    expect(input.decimals.toInt(), 2);
    expect(input.enabled, isTrue);
    expect(input.sort.toInt(), 0, reason: '编辑未改排序时传 0 让 Rust 保留现值');
  });

  testWidgets('编辑已有币种小数位锁定；清除手动汇率调用 fxClearManualRate；bridge 错误就地展示', (
    tester,
  ) async {
    api.currencies = <CurrencyDto>[
      makeCny(),
      makeCurrency(
        id: 1,
        code: 'EUR',
        name: '欧元',
        symbol: '€',
        decimals: 2,
        rateE8: 823450000,
        rateSource: 'manual',
      ),
    ];
    await pumpBooks(tester);
    await openEditCurrency(tester, 1);
    final segmented = tester.widget<SegmentedButton<int>>(
      find.byKey(const ValueKey<String>('currency.decimals')),
    );
    expect(segmented.onSelectionChanged, isNull);
    expect(find.text(s.fxCurrencyDecimalsImmutable), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('currency.clearManual')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('currency.clearManual')),
    );
    await tester.pumpAndSettle();
    expect(api.clearManualCalls, <int>[1]);
    expect(find.byType(AlertDialog), findsNothing);

    api.saveCurrencyError = const BridgeError(
      message: 'FX_ERR:currency_exists: duplicate code EUR',
    );
    await openAddCurrency(tester);
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.codeField')),
      'EUR',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.nameField')),
      '重复欧元',
    );
    await tester.tap(find.byKey(const ValueKey<String>('currency.save')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currency.error')),
      findsOneWidget,
    );
    expect(find.text(s.fxErrorCurrencyExists), findsOneWidget);
    expect(find.textContaining('duplicate code'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('联网汇率设置：关闭零请求、源顺序只读、离线引导、先同意再开启', (tester) async {
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 0,
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
      lastSyncOk: true,
      lastSource: 'frankfurter',
      lastRateDate: '2026-12-15',
    );
    await pumpBooks(tester);
    expect(transport.callCount, 0);
    expect(find.text(s.fxOfflineGuide), findsOneWidget);
    expect(find.text('Frankfurter → ECB'), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('fx.refreshNow')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('fx.syncCatalog')),
          )
          .onPressed,
      isNull,
    );

    // 第一次开启：取消隐私同意 → 不调用 accept/set。
    await tester.tap(find.byKey(const ValueKey<String>('fx.enabledSwitch')));
    await tester.pumpAndSettle();
    expect(find.text(s.fxConsentTitle), findsOneWidget);
    expect(find.text(s.fxConsentBody), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
      reason: '系统返回键不可关闭同意弹窗',
    );
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
      reason: '点击遮罩不可关闭同意弹窗',
    );
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentDecline')));
    await tester.pumpAndSettle();
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);
    expect(api.settings.enabled, isFalse);

    // 第二次开启：同意 → fx_accept_consent(1) 后 fx_set_settings(enabled=true)。
    await tester.tap(find.byKey(const ValueKey<String>('fx.enabledSwitch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();
    expect(api.acceptConsentVersions, <int>[1]);
    final input = api.setSettingsInputs.single;
    expect(input.enabled, isTrue);
    expect(input.selfHostUrl, '');
    expect(input.sourceOrder, <String>['frankfurter', 'ecb']);
    expect(api.settings.enabled, isTrue);
    expect(transport.callCount, 0, reason: 'TTL 内不自动请求');
  });

  testWidgets('启动首次同意后进入账本页开关 ON；不写 fx_set_settings', (tester) async {
    api.deriveEnabledFromConsent = true;
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 0,
      selfHostUrl: 'https://fx.example.com/proxy',
      sourceOrder: const <String>['ecb', 'frankfurter'],
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
    );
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
    final flow = showFxConsentIfNeeded(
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
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();
    await flow;

    expect(api.acceptConsentVersions, <int>[1]);
    expect(api.setSettingsInputs, isEmpty);
    expect(api.settings.enabled, isTrue);
    expect(api.settings.selfHostUrl, 'https://fx.example.com/proxy');
    expect(api.settings.sourceOrder, <String>['ecb', 'frankfurter']);

    await pumpBooks(tester);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('fx.enabledSwitch')),
          )
          .value,
      isTrue,
    );
    expect(transport.callCount, 0, reason: 'TTL 内不自动请求');
  });

  testWidgets('启动拒绝后回设置页手动开启成功：写回 fx_enabled=1 并保留 URL/顺序', (tester) async {
    // 模拟启动拒绝后的落盘状态：consent 未写、fx_enabled="0"、自定义 URL/顺序保留。
    api.deriveEnabledFromConsent = true;
    api.explicitFxEnabledOff = true;
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 0,
      selfHostUrl: 'https://fx.example.com/proxy',
      sourceOrder: const <String>['ecb', 'frankfurter'],
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
    );
    api.config['fx_enabled'] = '0';
    api.config['fx_self_host_url'] = 'https://fx.example.com/proxy';
    api.config['fx_source_order'] = 'ecb,frankfurter';

    await pumpBooks(tester);
    expect(transport.callCount, 0);
    await tester.tap(find.byKey(const ValueKey<String>('fx.enabledSwitch')));
    await tester.pumpAndSettle();
    expect(find.text(s.fxConsentTitle), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();

    expect(api.acceptConsentVersions, <int>[1]);
    final input = api.setSettingsInputs.single;
    expect(input.enabled, isTrue);
    expect(input.selfHostUrl, 'https://fx.example.com/proxy');
    expect(input.sourceOrder, <String>['ecb', 'frankfurter']);
    expect(api.config['fx_enabled'], '1');
    expect(api.settings.enabled, isTrue);
    expect(api.settings.selfHostUrl, 'https://fx.example.com/proxy');
    expect(api.settings.sourceOrder, <String>['ecb', 'frankfurter']);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('fx.enabledSwitch')),
          )
          .value,
      isTrue,
    );
    expect(transport.callCount, 0, reason: 'TTL 内不自动请求');
  });

  testWidgets('自托管地址校验就地显示 invalid_url，合法 HTTPS 保存；最近同步过期与错误映射', (
    tester,
  ) async {
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 1,
      selfHostUrl: '',
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
      lastSyncOk: false,
      lastSource: 'frankfurter',
      lastRateDate: '2020-01-01',
      lastError: 'FX_ERR:rate_invalid: secret detail',
    );
    await pumpBooks(tester);
    expect(find.text(s.fxRateExpired), findsOneWidget);
    expect(find.text(s.fxErrorRateInvalid), findsOneWidget);
    expect(find.textContaining('secret detail'), findsNothing);

    final field = find.byKey(const ValueKey<String>('fx.selfHostField'));
    await tester.enterText(field, 'http://insecure.example.com');
    await tester.tap(find.byKey(const ValueKey<String>('fx.saveUrl')));
    await tester.pumpAndSettle();
    expect(find.text(s.fxErrorInvalidUrl), findsOneWidget);
    expect(api.setSettingsInputs, isEmpty);

    await tester.enterText(field, 'https://fx.example.com/proxy');
    await tester.tap(find.byKey(const ValueKey<String>('fx.saveUrl')));
    await tester.pumpAndSettle();
    final input = api.setSettingsInputs.single;
    expect(input.enabled, isFalse);
    expect(input.selfHostUrl, 'https://fx.example.com/proxy');
    expect(input.sourceOrder, <String>['frankfurter', 'ecb']);
    expect(find.text(s.fxErrorInvalidUrl), findsNothing);
  });

  testWidgets('手动刷新失败用 fxErrorText 就地展示；同步目录走固定路径并提示合并结果', (tester) async {
    api.settings = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
      lastSyncOk: true,
      lastSource: 'frankfurter',
      lastRateDate: '2026-12-15',
    );
    transport.handler = (uri, headers) {
      if (uri.path == '/v2/currencies') {
        return fxOk(
          '[{"iso_code":"USD","name":"US Dollar","symbol":"\$",'
          '"type":"currency","start_date":null,"end_date":null}]',
        );
      }
      return const FxHttpResponse(statusCode: 503, body: '');
    };
    await pumpBooks(tester);
    expect(transport.callCount, 0, reason: 'TTL 内自动同步跳过');

    await tester.tap(find.byKey(const ValueKey<String>('fx.refreshNow')));
    await tester.pumpAndSettle();
    expect(transport.callCount, 2, reason: 'Frankfurter 与 ECB 依次失败');
    expect(api.recordSyncCalls.single.ok, isFalse);
    expect(api.storeQuotesInputs, isEmpty);
    final errorText = tester.widget<Text>(
      find.byKey(const ValueKey<String>('fx.error')),
    );
    expect(errorText.data, s.fxErrorNetwork);
    expect(errorText.data, isNot(contains('FX_ERR')));

    api.catalogResult = const FxCatalogMergeDto(
      inserted: 2,
      updated: 1,
      skipped: 1,
    );
    await tester.tap(find.byKey(const ValueKey<String>('fx.syncCatalog')));
    await tester.pumpAndSettle();
    expect(
      transport.uris.last.toString(),
      'https://api.frankfurter.dev/v2/currencies',
    );
    expect(api.catalogInputs.single.entries.single.code, 'USD');
    expect(find.text(s.fxCatalogMerged(2, 1, 1)), findsOneWidget);
  });

  testWidgets('切换联网开关只提交已保存地址，未保存的非法 URL 草稿不拦住开关', (tester) async {
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 0,
      selfHostUrl: 'https://saved.example.com',
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
      lastRateDate: '2026-12-15',
    );
    await pumpBooks(tester);
    final field = find.byKey(const ValueKey<String>('fx.selfHostField'));
    await tester.enterText(field, 'http://insecure.example.com');
    await tester.tap(find.byKey(const ValueKey<String>('fx.enabledSwitch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();

    expect(api.acceptConsentVersions, <int>[1]);
    final input = api.setSettingsInputs.single;
    expect(input.enabled, isTrue);
    expect(input.selfHostUrl, 'https://saved.example.com');
    expect(input.sourceOrder, <String>['frankfurter', 'ecb']);
    expect(find.text(s.fxErrorInvalidUrl), findsNothing);
    expect(
      tester.widget<TextField>(field).controller?.text,
      'http://insecure.example.com',
      reason: '保存按钮之外不改写用户输入草稿',
    );
  });

  testWidgets('同意成功但保存设置失败：本地保持 consent，下次开启不重复弹同意框', (tester) async {
    api.settings = makeFxSettings(
      enabled: false,
      consentVersion: 0,
      selfHostUrl: 'https://saved.example.com',
      lastSyncMs: fixedNow.millisecondsSinceEpoch - 3600 * 1000,
      lastRateDate: '2026-12-15',
    );
    var failOnce = true;
    api.onSetSettings = (input) async {
      if (failOnce) {
        failOnce = false;
        throw const BridgeError(message: 'FX_ERR:internal: boom detail');
      }
      api.settings = makeFxSettings(
        enabled: input.enabled,
        consentVersion: api.settings.consentVersion.toInt(),
        sourceOrder: input.sourceOrder,
        selfHostUrl: input.selfHostUrl,
        lastSyncMs: api.settings.lastSyncMs.toInt(),
        lastRateDate: api.settings.lastRateDate,
      );
      return api.settings;
    };
    await pumpBooks(tester);
    await tester.tap(find.byKey(const ValueKey<String>('fx.enabledSwitch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();

    expect(find.text(s.fxErrorGeneric), findsOneWidget);
    expect(find.textContaining('boom detail'), findsNothing);
    expect(api.acceptConsentVersions, <int>[1]);
    expect(api.setSettingsInputs.length, 1);
    expect(api.settings.enabled, isFalse);

    await tester.tap(find.byKey(const ValueKey<String>('fx.enabledSwitch')));
    await tester.pumpAndSettle();
    expect(find.text(s.fxConsentTitle), findsNothing);
    expect(api.acceptConsentVersions, <int>[1]);
    expect(api.setSettingsInputs.length, 2);
    expect(api.setSettingsInputs.last.enabled, isTrue);
    expect(api.setSettingsInputs.last.selfHostUrl, 'https://saved.example.com');
    expect(api.settings.enabled, isTrue);
  });

  testWidgets('保存币种成功但手动汇率失败后取消：小数位锁定并说明，关闭后重载可见新币种', (tester) async {
    api.setManualRateError = const BridgeError(
      message: 'FX_ERR:rate_invalid: secret detail',
    );
    await pumpBooks(tester);
    await openAddCurrency(tester);
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.codeField')),
      'EUR',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.nameField')),
      '欧元',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.symbolField')),
      '€',
    );
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey<String>('currency.decimals')),
        matching: find.text('0'),
      ),
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.rateField')),
      '7.5',
    );
    await tester.tap(find.byKey(const ValueKey<String>('currency.save')));
    await tester.pumpAndSettle();

    expect(api.saveCurrencyInputs.single.code, 'EUR');
    expect(api.saveCurrencyInputs.single.symbol, '€');
    expect(api.saveCurrencyInputs.single.decimals.toInt(), 0);
    expect(api.manualRateCalls.single.currencyId, 100);
    expect(
      find.byKey(const ValueKey<String>('currency.error')),
      findsOneWidget,
    );
    expect(find.text(s.fxErrorRateInvalid), findsOneWidget);
    expect(find.textContaining('secret detail'), findsNothing);
    final segmented = tester.widget<SegmentedButton<int>>(
      find.byKey(const ValueKey<String>('currency.decimals')),
    );
    expect(segmented.onSelectionChanged, isNull);
    expect(segmented.selected, <int>{0});
    expect(find.text(s.fxCurrencySavedDecimalsLocked), findsOneWidget);
    expect(find.text(s.fxCurrencyEditTitle), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('currency.tile-100')),
      findsNothing,
    );

    // Rust 侧保存币种已落库；模拟该行存在，取消关闭后列表应重载显示。
    api.currencies = <CurrencyDto>[
      ...api.currencies,
      makeCurrency(
        id: 100,
        code: 'EUR',
        name: '欧元',
        symbol: '€',
        decimals: 0,
        auto: false,
        enabled: false,
      ),
    ];
    final listCalls = api.listCurrenciesCalls;
    await tester.tap(find.text(s.cancel));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.listCurrenciesCalls, greaterThan(listCalls));
    expect(
      find.byKey(const ValueKey<String>('currency.tile-100')),
      findsOneWidget,
    );
  });

  testWidgets('部分保存后点遮罩关闭同样触发重载', (tester) async {
    api.setManualRateError = const BridgeError(
      message: 'FX_ERR:rate_invalid: bad',
    );
    await pumpBooks(tester);
    await openAddCurrency(tester);
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.codeField')),
      'EUR',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.nameField')),
      '欧元',
    );
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey<String>('currency.decimals')),
        matching: find.text('0'),
      ),
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('currency.rateField')),
      '7.5',
    );
    await tester.tap(find.byKey(const ValueKey<String>('currency.save')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    api.currencies = <CurrencyDto>[
      ...api.currencies,
      makeCurrency(
        id: 100,
        code: 'EUR',
        name: '欧元',
        symbol: '',
        decimals: 0,
        auto: false,
        enabled: false,
      ),
    ];
    final listCalls = api.listCurrenciesCalls;
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.listCurrenciesCalls, greaterThan(listCalls));
    expect(
      find.byKey(const ValueKey<String>('currency.tile-100')),
      findsOneWidget,
    );
  });

  testWidgets('总开关关闭：汇率卡显示关闭说明、子开关保留原值仅禁用、刷新/目录禁用；重开不自动补跑', (tester) async {
    api.settings = makeFxSettings(enabled: true, consentVersion: 1);
    NetworkGate.instance.overrideForTest(enabled: false);
    await pumpBooks(tester);

    expect(transport.callCount, 0, reason: '总开关关闭时进入页面不自动同步');
    expect(api.recordSyncCalls, isEmpty);
    expect(
      find.byKey(const ValueKey<String>('fx.networkDisabledBanner')),
      findsOneWidget,
    );
    expect(find.text(s.fxNetworkDisabledBanner), findsOneWidget);
    expect(find.text(s.fxMasterDisabled), findsOneWidget);
    expect(find.text(s.fxOfflineGuide), findsNothing);

    final fxSwitch = tester.widget<Switch>(
      find.byKey(const ValueKey<String>('fx.enabledSwitch')),
    );
    expect(fxSwitch.value, isTrue, reason: '子开关保留原值，不被总开关改写');
    expect(fxSwitch.onChanged, isNull);
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('fx.refreshNow')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('fx.syncCatalog')),
          )
          .onPressed,
      isNull,
    );

    // 点禁用的子开关：不弹同意、不写设置。
    await tester.tap(
      find.byKey(const ValueKey<String>('fx.enabledSwitch')),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.acceptConsentVersions, isEmpty);
    expect(api.setSettingsInputs, isEmpty);

    // 外部重开：即时恢复可用；不会立即补跑（Q3），仍零请求。
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('fx.networkDisabledBanner')),
      findsNothing,
    );
    expect(find.text(s.fxOfflineGuide), findsOneWidget);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('fx.enabledSwitch')),
          )
          .onChanged,
      isNotNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('fx.refreshNow')),
          )
          .onPressed,
      isNotNull,
    );
    expect(transport.callCount, 0);
    expect(api.recordSyncCalls, isEmpty);
  });

  testWidgets('手动刷新时总开关翻转：显示 master_disabled 专用文案，不写同步记录', (tester) async {
    api.settings = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      lastSyncMs: fixedNow.millisecondsSinceEpoch,
      lastSyncOk: true,
      lastRateDate: '2026-12-15',
    );
    transport = FakeFxTransport((uri, headers) {
      NetworkGate.instance.overrideForTest(enabled: false);
      return fxOk(
        "[{\"date\":\"2026-12-15\",\"base\":\"CNY\",\"quote\":\"USD\",\"rate\":7.1}]",
      );
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    await pumpBooks(tester, service: service);

    await tester.tap(find.byKey(const ValueKey<String>('fx.refreshNow')));
    await tester.pumpAndSettle();

    expect(transport.callCount, 1);
    expect(api.storeQuotesInputs, isEmpty);
    expect(api.recordSyncCalls, isEmpty);
    expect(find.text(s.fxErrorNetworkDisabled), findsWidgets);
    expect(find.text(s.fxDisabled), findsNothing);
  });
}
