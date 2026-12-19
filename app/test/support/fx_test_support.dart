// FX/币种管理测试共用的合成数据与假传输/假 bridge（不联网、不打开真实库）。

import 'dart:async';

import 'package:rstar_flutter/src/fx/fx_transport.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

/// 合成汇率设置。
FxSettingsDto makeFxSettings({
  bool enabled = false,
  int consentVersion = 0,
  List<String> sourceOrder = const <String>['frankfurter', 'ecb'],
  String selfHostUrl = '',
  int ttlHours = 12,
  int lastSyncMs = 0,
  bool lastSyncOk = false,
  String lastSource = '',
  String lastRateDate = '',
  String lastError = '',
}) => FxSettingsDto(
  enabled: enabled,
  consentVersion: consentVersion,
  sourceOrder: List<String>.from(sourceOrder),
  selfHostUrl: selfHostUrl,
  ttlHours: ttlHours,
  lastSyncMs: lastSyncMs,
  lastSyncOk: lastSyncOk,
  lastSource: lastSource,
  lastRateDate: lastRateDate,
  lastError: lastError,
);

/// 合成币种。
CurrencyDto makeCurrency({
  int id = 1,
  String code = 'USD',
  String name = '美元',
  int rateX1000 = 0,
  bool isBase = false,
  String symbol = 'US\$',
  int decimals = 2,
  bool decimalsUnknown = false,
  bool enabled = true,
  bool auto = true,
  bool custom = false,
  int rateE8 = 0,
  String rateSource = '',
  String rateDate = '',
  int rateUpdatedMs = 0,
}) => CurrencyDto(
  id: id,
  code: code,
  name: name,
  rateX1000: rateX1000,
  isBase: isBase,
  symbol: symbol,
  decimals: decimals,
  decimalsUnknown: decimalsUnknown,
  enabled: enabled,
  auto: auto,
  custom: custom,
  rateE8: rateE8,
  rateSource: rateSource,
  rateDate: rateDate,
  rateUpdatedMs: rateUpdatedMs,
);

/// 合成 CNY 基准币。
CurrencyDto makeCny() => makeCurrency(
  id: 0,
  code: 'CNY',
  name: '人民币',
  rateX1000: 1000,
  isBase: true,
  symbol: '¥',
  decimals: 2,
  auto: false,
  rateE8: 100000000,
  rateSource: 'base',
);

/// 合成账本信息。
AppInfo makeAppInfo() => const AppInfo(
  bookId: 1,
  bookName: '合成账本',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

/// 合成账本行。
BookDto makeBookDto({
  int id = 1,
  String name = '合成账本',
  bool isCurrent = true,
}) => BookDto(
  id: id,
  name: name,
  currencyId: 0,
  currencyCode: 'CNY',
  monthStart: 1,
  icon: '',
  isCurrent: isCurrent,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
);

/// 记录 URL/重定向参数的假 FX 传输层。
class FakeFxTransport implements FxTransport {
  FakeFxTransport(this.handler);

  FutureOr<FxHttpResponse> Function(Uri uri, Map<String, String> headers)
  handler;

  final List<Uri> uris = <Uri>[];
  final List<bool> followRedirectsFlags = <bool>[];
  final List<Map<String, String>> headerList = <Map<String, String>>[];

  int get callCount => uris.length;

  @override
  Future<FxHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = false,
  }) async {
    uris.add(uri);
    followRedirectsFlags.add(followRedirects);
    headerList.add(Map<String, String>.from(headers));
    return handler(uri, headers);
  }
}

/// 合成 200 JSON/XML 响应。
FxHttpResponse fxOk(String body) => FxHttpResponse(statusCode: 200, body: body);

/// 可配置的假 bridge：记录调用参数并按脚本返回 DTO/错误。
class FakeFxApi implements RustLibApi {
  FakeFxApi({
    FxSettingsDto? settings,
    List<CurrencyDto>? currencies,
    List<BookDto>? books,
    this.detailCount = 3,
  }) : settings = settings ?? makeFxSettings(),
       currencies = currencies ?? <CurrencyDto>[makeCny()],
       books = books ?? <BookDto>[makeBookDto()];

  FxSettingsDto settings;
  List<CurrencyDto> currencies;
  List<BookDto> books;
  int detailCount;
  int _nextCurrencyId = 100;

  BridgeError? saveCurrencyError;
  BridgeError? setManualRateError;
  int listCurrenciesCalls = 0;
  Future<FxSettingsDto> Function(FxSettingsInput input)? onSetSettings;

  /// 模拟 configs 表（`getConfig` 缺键返回空串）。
  final Map<String, String> config = <String, String>{};

  /// 开启后 `fxAcceptConsent` 按 C1 复合语义派生 enabled（默认关闭以兼容既有用例）。
  bool deriveEnabledFromConsent = false;

  /// 模拟 `fx_enabled` 是否被显式写为关闭（`"0"`）；null = 缺键。
  bool? explicitFxEnabledOff;
  FxStoreQuotesDto storeQuotesResult = const FxStoreQuotesDto(
    stored: 1,
    skipped: 0,
    currenciesUpdated: 1,
  );
  FxCatalogMergeDto catalogResult = const FxCatalogMergeDto(
    inserted: 1,
    updated: 0,
    skipped: 0,
  );

  final List<FxSettingsInput> setSettingsInputs = <FxSettingsInput>[];
  final List<int> acceptConsentVersions = <int>[];
  final List<FxStoreQuotesInput> storeQuotesInputs = <FxStoreQuotesInput>[];
  final List<
    ({bool ok, String source, String error, int atMs, String rateDate})
  >
  recordSyncCalls =
      <({bool ok, String source, String error, int atMs, String rateDate})>[];
  final List<FxCatalogMergeInput> catalogInputs = <FxCatalogMergeInput>[];
  final List<({int currencyId, String rateDecimal})> manualRateCalls =
      <({int currencyId, String rateDecimal})>[];
  final List<int> clearManualCalls = <int>[];
  final List<CurrencySaveInput> saveCurrencyInputs = <CurrencySaveInput>[];
  final List<int> deleteCurrencyIds = <int>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiFxGetSettings:
        return Future<FxSettingsDto>.value(settings);
      case #crateApiFxSetSettings:
        final input = invocation.namedArguments[#input] as FxSettingsInput;
        setSettingsInputs.add(input);
        final custom = onSetSettings;
        if (custom != null) return custom(input);
        if (input.enabled && settings.consentVersion.toInt() != 1) {
          return Future<FxSettingsDto>.error(
            const BridgeError(
              message: 'FX_ERR:consent_required: consent version 1 required',
            ),
          );
        }
        explicitFxEnabledOff = !input.enabled;
        config['fx_enabled'] = input.enabled ? '1' : '0';
        config['fx_self_host_url'] = input.selfHostUrl;
        config['fx_source_order'] = input.sourceOrder.join(',');
        settings = makeFxSettings(
          enabled: input.enabled,
          consentVersion: settings.consentVersion.toInt(),
          sourceOrder: input.sourceOrder,
          selfHostUrl: input.selfHostUrl,
          ttlHours: settings.ttlHours.toInt(),
          lastSyncMs: settings.lastSyncMs.toInt(),
          lastSyncOk: settings.lastSyncOk,
          lastSource: settings.lastSource,
          lastRateDate: settings.lastRateDate,
          lastError: settings.lastError,
        );
        return Future<FxSettingsDto>.value(settings);
      case #crateApiFxAcceptConsent:
        final version = invocation.namedArguments[#version] as int;
        acceptConsentVersions.add(version);
        if (version != 1) {
          return Future<FxSettingsDto>.error(
            const BridgeError(
              message: 'FX_ERR:consent_version: unsupported version',
            ),
          );
        }
        config['fx_consent_version'] = '1';
        final enabled = deriveEnabledFromConsent
            ? explicitFxEnabledOff != true
            : settings.enabled;
        settings = makeFxSettings(
          enabled: enabled,
          consentVersion: 1,
          sourceOrder: settings.sourceOrder,
          selfHostUrl: settings.selfHostUrl,
          ttlHours: settings.ttlHours.toInt(),
          lastSyncMs: settings.lastSyncMs.toInt(),
          lastSyncOk: settings.lastSyncOk,
          lastSource: settings.lastSource,
          lastRateDate: settings.lastRateDate,
          lastError: settings.lastError,
        );
        return Future<FxSettingsDto>.value(settings);
      case #crateApiFxStoreQuotes:
        final input = invocation.namedArguments[#input] as FxStoreQuotesInput;
        storeQuotesInputs.add(input);
        return Future<FxStoreQuotesDto>.value(storeQuotesResult);
      case #crateApiFxRecordSyncResult:
        recordSyncCalls.add((
          ok: invocation.namedArguments[#ok] as bool,
          source: invocation.namedArguments[#source] as String,
          error: invocation.namedArguments[#error] as String,
          atMs: (invocation.namedArguments[#atMs] as int).toInt(),
          rateDate: invocation.namedArguments[#rateDate] as String,
        ));
        return Future<void>.value();
      case #crateApiFxMergeCatalog:
        final input = invocation.namedArguments[#input] as FxCatalogMergeInput;
        catalogInputs.add(input);
        return Future<FxCatalogMergeDto>.value(catalogResult);
      case #crateApiFxSetManualRate:
        manualRateCalls.add((
          currencyId: (invocation.namedArguments[#currencyId] as int).toInt(),
          rateDecimal: invocation.namedArguments[#rateDecimal] as String,
        ));
        final manualError = setManualRateError;
        if (manualError != null) return Future<void>.error(manualError);
        return Future<void>.value();
      case #crateApiFxClearManualRate:
        clearManualCalls.add(
          (invocation.namedArguments[#currencyId] as int).toInt(),
        );
        return Future<void>.value();
      case #crateApiListCurrencies:
        listCurrenciesCalls++;
        return Future<List<CurrencyDto>>.value(currencies);
      case #crateApiListBooks:
        return Future<List<BookDto>>.value(books);
      case #crateApiGetConfig:
        final key = invocation.namedArguments[#key] as String;
        return Future<String>.value(config[key] ?? '');
      case #crateApiSetConfig:
        final key = invocation.namedArguments[#key] as String;
        final value = invocation.namedArguments[#value] as String;
        config[key] = value;
        return Future<void>.value();
      case #crateApiSearchDetailsPage:
        return Future<SearchPageDto>.value(
          SearchPageDto(
            rows: const <DetailDto>[],
            hasMore: false,
            totalCount: detailCount,
            expenseCents: 0,
            incomeCents: 0,
            matchedNetCents: 0,
          ),
        );
      case #crateApiSaveCurrency:
        final input = invocation.namedArguments[#input] as CurrencySaveInput;
        saveCurrencyInputs.add(input);
        final error = saveCurrencyError;
        if (error != null) return Future<int>.error(error);
        final id = input.id.toInt() > 0 ? input.id.toInt() : _nextCurrencyId++;
        return Future<int>.value(id);
      case #crateApiDeleteCurrency:
        deleteCurrencyIds.add((invocation.namedArguments[#id] as int).toInt());
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }

  /// 按 C1 复合规则从 [config] 推导设置（模拟重启后 Rust 读取）。
  FxSettingsDto deriveSettingsFromConfig() {
    final consent =
        int.tryParse((config['fx_consent_version'] ?? '').trim()) ?? 0;
    final rawEnabled = (config['fx_enabled'] ?? '').trim();
    final turnedOff = rawEnabled == '0' || rawEnabled.toLowerCase() == 'false';
    final rawOrder = config['fx_source_order'] ?? '';
    final order = rawOrder
        .split(',')
        .where((String s) => s.trim().isNotEmpty)
        .toList();
    return makeFxSettings(
      enabled: consent == 1 && !turnedOff,
      consentVersion: consent,
      sourceOrder: order.isEmpty ? const <String>['frankfurter', 'ecb'] : order,
      selfHostUrl: config['fx_self_host_url'] ?? '',
      ttlHours: settings.ttlHours.toInt(),
      lastSyncMs: settings.lastSyncMs.toInt(),
      lastSyncOk: settings.lastSyncOk,
      lastSource: settings.lastSource,
      lastRateDate: settings.lastRateDate,
      lastError: settings.lastError,
    );
  }
}
