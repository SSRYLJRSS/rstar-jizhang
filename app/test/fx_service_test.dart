// FX 服务测试：失败源回退、前台 12h TTL、关闭零请求、同意引导、48h 过期与目录送参。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/fx/fx_transport.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

const String _frankfurterRatesJson =
    '[{"date":"2026-12-15","base":"CNY","quote":"USD","rate":7.1234},'
    '{"date":"2026-12-14","base":"CNY","quote":"JPY","rate":24.199}]';

const String _ecbXml =
    "<Envelope><Cube time='2026-12-15'>"
    "<Cube currency='USD' rate='1.0754'/>"
    "<Cube currency='CNY' rate='7.8'/>"
    '</Cube></Envelope>';

void main() {
  late FakeFxApi api;

  setUp(() {
    useNetworkGateForTest();
    api = FakeFxApi(
      currencies: <CurrencyDto>[
        makeCny(),
        makeCurrency(id: 1, code: 'USD', name: '美元'),
        makeCurrency(id: 2, code: 'JPY', name: '日元', decimals: 0),
      ],
    );
    RustLib.initMock(api: api);
  });

  tearDown(RustLib.dispose);

  final fixedNow = DateTime(2026, 12, 15, 12);
  final nowMs = fixedNow.millisecondsSinceEpoch;

  test('Frankfurter 失败回退 ECB：提交 base=EUR/source=ecb 含 CNY 并记录成功来源', () async {
    api.settings = makeFxSettings(enabled: true, consentVersion: 1);
    final transport = FakeFxTransport((uri, headers) {
      if (uri.host == 'api.frankfurter.dev') {
        return const FxHttpResponse(statusCode: 500, body: 'oops');
      }
      return fxOk(_ecbXml);
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final outcome = await service.syncNow(
      settings: api.settings,
      currencies: api.currencies,
    );
    expect(outcome.status, FxSyncStatus.success);
    expect(outcome.source, 'ecb');
    expect(outcome.rateDate, '2026-12-15');
    expect(outcome.stored, 1);
    expect(transport.callCount, 2);
    expect(
      transport.uris[0].toString(),
      'https://api.frankfurter.dev/v2/rates?base=CNY&quotes=USD,JPY',
    );
    expect(
      transport.uris[1].toString(),
      'https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml',
    );
    final stored = api.storeQuotesInputs.single;
    expect(stored.baseCode, 'EUR');
    expect(stored.source, 'ecb');
    expect(stored.fetchedMs.toInt(), nowMs);
    expect(stored.quotes.map((q) => q.quoteCode), contains('CNY'));
    expect(
      stored.quotes.firstWhere((q) => q.quoteCode == 'CNY').rateDecimal,
      '7.8',
    );
    final record = api.recordSyncCalls.single;
    expect(record.ok, isTrue);
    expect(record.source, 'ecb');
    expect(record.error, '');
    expect(record.atMs, nowMs);
    expect(record.rateDate, '2026-12-15');
  });

  test('源顺序来自设置（只读展示由 Rust 过滤）：反序时先走 ECB 且不请求 Frankfurter', () async {
    final settings = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      sourceOrder: const <String>['ecb', 'bogus'],
    );
    final transport = FakeFxTransport((uri, headers) => fxOk(_ecbXml));
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final outcome = await service.syncNow(
      settings: settings,
      currencies: api.currencies,
    );
    expect(outcome.status, FxSyncStatus.success);
    expect(transport.callCount, 1);
    expect(transport.uris.single.host, 'www.ecb.europa.eu');
  });

  test('所有来源失败：记录失败结果（保留上次成功字段由 Rust 负责），错误可映射', () async {
    final settings = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      lastSyncMs: nowMs - 13 * 3600 * 1000,
      lastSource: 'frankfurter',
      lastRateDate: '2026-12-14',
    );
    final transport = FakeFxTransport(
      (uri, headers) => const FxHttpResponse(statusCode: 503, body: ''),
    );
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final outcome = await service.syncNow(
      settings: settings,
      currencies: api.currencies,
    );
    expect(outcome.status, FxSyncStatus.failed);
    expect(outcome.error.toString(), contains('FX_ERR:fx_network'));
    expect(api.storeQuotesInputs, isEmpty);
    final record = api.recordSyncCalls.single;
    expect(record.ok, isFalse);
    expect(record.source, 'ecb');
    expect(record.error, contains('FX_ERR:fx_network'));
    expect(record.atMs, nowMs);
    expect(record.rateDate, '');
    expect(
      isFxSyncDue(settings: settings, nowMs: nowMs),
      isTrue,
      reason: '超过 12h 应触发自动同步',
    );
  });

  test('失败源回退成功时不记录错误；首个来源成功时不访问兜底源', () async {
    api.settings = makeFxSettings(enabled: true, consentVersion: 1);
    final transport = FakeFxTransport((uri, headers) {
      if (uri.query.contains('base=CNY')) {
        return fxOk(_frankfurterRatesJson);
      }
      return const FxHttpResponse(statusCode: 500, body: '');
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final outcome = await service.syncNow(
      settings: api.settings,
      currencies: api.currencies,
    );
    expect(outcome.status, FxSyncStatus.success);
    expect(outcome.source, 'frankfurter');
    expect(outcome.rateDate, '2026-12-15');
    expect(transport.callCount, 1);
    final stored = api.storeQuotesInputs.single;
    expect(stored.baseCode, 'CNY');
    expect(stored.source, 'frankfurter');
    expect(stored.quotes.map((q) => q.rateDecimal), <String>[
      '7.1234',
      '24.199',
    ]);
    expect(api.recordSyncCalls.single.ok, isTrue);
    expect(api.recordSyncCalls.single.source, 'frankfurter');
  });

  test('关闭联网时零请求：自动/手动/目录同步都不发 HTTP 也不调写入接口', () async {
    final settings = makeFxSettings(enabled: false);
    final transport = FakeFxTransport((uri, headers) => fxOk(_ecbXml));
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final auto = await service.autoSync(
      settings: settings,
      currencies: api.currencies,
    );
    final manual = await service.syncNow(
      settings: settings,
      currencies: api.currencies,
    );
    final catalog = await service.syncCatalog(settings: settings);
    expect(auto.status, FxSyncStatus.skippedDisabled);
    expect(manual.status, FxSyncStatus.skippedDisabled);
    expect(catalog, isNull);
    expect(transport.callCount, 0);
    expect(api.storeQuotesInputs, isEmpty);
    expect(api.recordSyncCalls, isEmpty);
    expect(api.catalogInputs, isEmpty);
  });

  test('联网总开关关闭：自动/手动返回 masterDisabled，目录同步抛 master_disabled，零请求零写入', () async {
    NetworkGate.instance.overrideForTest(enabled: false);
    final settings = makeFxSettings(enabled: true, consentVersion: 1);
    final transport = FakeFxTransport((uri, headers) => fxOk(_ecbXml));
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final auto = await service.autoSync(
      settings: settings,
      currencies: api.currencies,
    );
    final manual = await service.syncNow(
      settings: settings,
      currencies: api.currencies,
    );
    expect(auto.status, FxSyncStatus.masterDisabled);
    expect(manual.status, FxSyncStatus.masterDisabled);
    expect(auto.status, isNot(FxSyncStatus.skippedDisabled));
    expect(
      fxErrorText(auto.error!, const RstarStringsZh()),
      const RstarStringsZh().fxErrorNetworkDisabled,
    );
    await expectLater(
      service.syncCatalog(settings: settings),
      throwsA(
        isA<FxException>().having((e) => e.code, 'code', 'master_disabled'),
      ),
    );
    expect(transport.callCount, 0);
    expect(api.storeQuotesInputs, isEmpty);
    expect(api.recordSyncCalls, isEmpty);
    expect(api.catalogInputs, isEmpty);
  });

  test('总开关与汇率子开关都关闭：目录同步优先报 master_disabled', () async {
    NetworkGate.instance.overrideForTest(enabled: false);
    final settings = makeFxSettings(enabled: false);
    final transport = FakeFxTransport((uri, headers) => fxOk(_ecbXml));
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    await expectLater(
      service.syncCatalog(settings: settings),
      throwsA(
        isA<FxException>().having((e) => e.code, 'code', 'master_disabled'),
      ),
    );
    expect(transport.callCount, 0);
    expect(api.catalogInputs, isEmpty);
  });

  test('执行中翻转：fetch 返回后总开关关闭则不落库、不写同步记录', () async {
    final settings = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      sourceOrder: const <String>['ecb'],
    );
    final transport = FakeFxTransport((uri, headers) {
      NetworkGate.instance.overrideForTest(enabled: false);
      return fxOk(_ecbXml);
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final outcome = await service.syncNow(
      settings: settings,
      currencies: api.currencies,
    );
    expect(outcome.status, FxSyncStatus.masterDisabled);
    expect(transport.callCount, 1);
    expect(api.storeQuotesInputs, isEmpty);
    expect(api.recordSyncCalls, isEmpty);
  });

  test('执行中翻转：目录 fetch 返回后总开关关闭则抛 master_disabled 且不合并', () async {
    final settings = makeFxSettings(enabled: true, consentVersion: 1);
    final transport = FakeFxTransport((uri, headers) {
      NetworkGate.instance.overrideForTest(enabled: false);
      return fxOk('[]');
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    await expectLater(
      service.syncCatalog(settings: settings),
      throwsA(
        isA<FxException>().having((e) => e.code, 'code', 'master_disabled'),
      ),
    );
    expect(transport.callCount, 1);
    expect(api.catalogInputs, isEmpty);
  });

  test('已同意且缺 fx_enabled 键时设置派生 enabled=true，自动同步会请求', () async {
    // C1 复合语义：consent=1 且无显式关闭 → enabled=true（默认开启）。
    api.config['fx_consent_version'] = '1';
    api.settings = api.deriveSettingsFromConfig();
    expect(api.settings.enabled, isTrue);
    expect(api.config.containsKey('fx_enabled'), isFalse);
    final transport = FakeFxTransport((uri, headers) {
      if (uri.query.contains('base=CNY')) return fxOk(_frankfurterRatesJson);
      return fxOk(_ecbXml);
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final auto = await service.autoSync(
      settings: api.settings,
      currencies: api.currencies,
    );
    expect(auto.status, FxSyncStatus.success);
    expect(transport.callCount, 1);
  });

  test('自动同步仅前台且超过 TTL 才请求；手动刷新忽略 TTL', () async {
    final transport = FakeFxTransport((uri, headers) {
      if (uri.query.contains('base=CNY')) return fxOk(_frankfurterRatesJson);
      return fxOk(_ecbXml);
    });
    final settingsRecent = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      lastSyncMs: nowMs - 12 * 3600 * 1000 + 1,
    );
    var foreground = true;
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => foreground,
    );
    expect(
      (await service.autoSync(
        settings: settingsRecent,
        currencies: api.currencies,
      )).status,
      FxSyncStatus.skippedNotDue,
    );
    expect(transport.callCount, 0);

    foreground = false;
    final settingsStale = makeFxSettings(
      enabled: true,
      consentVersion: 1,
      lastSyncMs: nowMs - 12 * 3600 * 1000 - 1,
    );
    expect(
      (await service.autoSync(
        settings: settingsStale,
        currencies: api.currencies,
      )).status,
      FxSyncStatus.skippedBackground,
    );
    expect(transport.callCount, 0);

    foreground = true;
    final auto = await service.autoSync(
      settings: settingsStale,
      currencies: api.currencies,
    );
    expect(auto.status, FxSyncStatus.success);
    expect(transport.callCount, 1);

    final manual = await service.syncNow(
      settings: settingsRecent,
      currencies: api.currencies,
    );
    expect(manual.status, FxSyncStatus.success);
    expect(transport.callCount, 2);
  });

  test('开启前 consent 由 Rust 强制，Dart 先调用 fx_accept_consent(version:1)', () async {
    api.settings = makeFxSettings(enabled: false, consentVersion: 0);
    final transport = FakeFxTransport((uri, headers) => fxOk(_ecbXml));
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    await expectLater(
      service.updateSettings(
        enabled: true,
        selfHostUrl: '',
        sourceOrder: const <String>['frankfurter', 'ecb'],
      ),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.message,
          'message',
          contains('FX_ERR:consent_required'),
        ),
      ),
    );
    expect(api.settings.enabled, isFalse);
    expect(api.acceptConsentVersions, isEmpty);

    final accepted = await service.acceptConsent();
    expect(api.acceptConsentVersions, <int>[1]);
    expect(accepted.consentVersion.toInt(), 1);
    final updated = await service.updateSettings(
      enabled: true,
      selfHostUrl: '  ',
      sourceOrder: const <String>['frankfurter', 'ecb'],
    );
    expect(updated.enabled, isTrue);
    final lastInput = api.setSettingsInputs.last;
    expect(lastInput.enabled, isTrue);
    expect(lastInput.selfHostUrl, '');
    expect(lastInput.sourceOrder, <String>['frankfurter', 'ecb']);
  });

  test('自托管 URL 在 Dart 侧先校验，非法地址不调用 bridge', () async {
    final service = FxService(
      transport: FakeFxTransport((uri, headers) => fxOk(_ecbXml)),
      now: () => fixedNow,
      isForeground: () => true,
    );
    await expectLater(
      service.updateSettings(
        enabled: false,
        selfHostUrl: 'http://insecure.example.com',
        sourceOrder: const <String>['frankfurter', 'ecb'],
      ),
      throwsA(isA<FxException>().having((e) => e.code, 'code', 'invalid_url')),
    );
    expect(api.setSettingsInputs, isEmpty);
  });

  test('目录同步：固定 /v2/currencies 请求，只送 code/name/symbol 给 fx_merge_catalog', () async {
    api.settings = makeFxSettings(enabled: true, consentVersion: 1);
    api.catalogResult = const FxCatalogMergeDto(
      inserted: 1,
      updated: 2,
      skipped: 3,
    );
    final transport = FakeFxTransport((uri, headers) {
      return fxOk(
        '[{"iso_code":"USD","name":"US Dollar","symbol":"\$",'
        '"type":"currency","start_date":"1999-01-01","end_date":null},'
        '{"iso_code":"EUR","name":"Euro","symbol":"€",'
        '"type":"currency","start_date":"1999-01-01","end_date":"2020-01-01"},'
        '{"iso_code":"BTC","name":"Bitcoin","symbol":"B",'
        '"type":"cryptocurrency","start_date":null,"end_date":null}]',
      );
    });
    final service = FxService(
      transport: transport,
      now: () => fixedNow,
      isForeground: () => true,
    );
    final merged = await service.syncCatalog(settings: api.settings);
    expect(
      transport.uris.single.toString(),
      'https://api.frankfurter.dev/v2/currencies',
    );
    expect(merged!.inserted.toInt(), 1);
    expect(merged.updated.toInt(), 2);
    expect(merged.skipped.toInt(), 3);
    final input = api.catalogInputs.single;
    expect(input.entries.length, 1);
    expect(input.entries.single.code, 'USD');
    expect(input.entries.single.name, 'US Dollar');
    expect(input.entries.single.symbol, '\$');
  });

  test('手动汇率/清除手动保留十进制原文，不经 double', () async {
    final service = FxService(
      transport: FakeFxTransport((uri, headers) => fxOk(_ecbXml)),
      now: () => fixedNow,
      isForeground: () => true,
    );
    await service.setManualRate(currencyId: 7, rateDecimal: '0.141234567');
    await service.clearManualRate(3);
    expect(api.manualRateCalls.single.currencyId, 7);
    expect(api.manualRateCalls.single.rateDecimal, '0.141234567');
    expect(api.clearManualCalls, <int>[3]);
  });

  test('报价币种过滤：仅启用、有效小数位、非 CNY 的未删币种', () {
    final codes = fxQuoteCodesForCurrencies(<CurrencyDto>[
      makeCny(),
      makeCurrency(id: 1, code: 'USD', enabled: false),
      makeCurrency(id: 2, code: 'JPY', decimals: 0),
      makeCurrency(id: 3, code: 'EUR', decimalsUnknown: true),
      makeCurrency(id: 4, code: 'KWD', decimals: 3),
      makeCurrency(id: 5, code: 'GBP', symbol: ''),
      makeCurrency(id: 6, code: 'jpy', decimals: 0),
    ]);
    expect(codes, <String>['JPY', 'GBP']);
  });

  test('48h 过期判断跳过周末小时，非法日期视为过期', () {
    // 2026-12-11 是周五；周一 23:00 仅累计 47 小时，不误标。
    expect(
      isFxRateStale('2026-12-11', now: DateTime(2026, 12, 14, 23)),
      isFalse,
    );
    expect(isFxRateStale('2026-12-11', now: DateTime(2026, 12, 15, 1)), isTrue);
    // 工作日跨满 48 小时边界：周三 00:00 → 周五 00:00 恰好 48h，01:00 超界。
    expect(isFxRateStale('2026-12-09', now: DateTime(2026, 12, 11)), isFalse);
    expect(isFxRateStale('2026-12-09', now: DateTime(2026, 12, 11, 1)), isTrue);
    expect(isFxRateStale('', now: DateTime(2026, 12, 15)), isTrue);
    expect(isFxRateStale('2026-12-20', now: DateTime(2026, 12, 15)), isFalse);
  });

  test('stored == 0 时不得调用 fxRecordSyncResult(ok: true)', () async {
    api.storeQuotesResult = const FxStoreQuotesDto(
      stored: 0,
      skipped: 1,
      currenciesUpdated: 0,
    );
    final service = FxService(
      transport: FakeFxTransport((uri, headers) => fxOk(_ecbXml)),
      now: () => fixedNow,
      isForeground: () => true,
    );
    final outcome = await service.syncNow(
      settings: makeFxSettings(
        enabled: true,
        consentVersion: 1,
        sourceOrder: const <String>['ecb'],
      ),
      currencies: api.currencies,
    );
    expect(outcome.status, isNot(FxSyncStatus.success));
    expect(
      api.recordSyncCalls.where((r) => r.ok),
      isEmpty,
      reason: 'stored == 0 不得记为同步成功',
    );
  });
}
