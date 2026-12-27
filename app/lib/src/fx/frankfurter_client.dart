// Frankfurter v2 汇率与币种目录客户端（只用 dart:io 传输层，可注入假传输）。
//
// 报价响应是数组，每条自带 date/base/quote/rate；rate 保持十进制原文交 Rust
// 整数解析，绝不经过 double。目录只输出 code/name/symbol，小数位白名单在 Rust。
library;

import '../rust/api.dart' show FxCatalogEntryInput, FxQuoteInput;
import 'fx_json_scanner.dart';
import 'fx_transport.dart';

/// Frankfurter 官方基础地址。
const String kFrankfurterBaseUrl = 'https://api.frankfurter.dev';

/// 最新 / 历史报价固定路径。
const String kFrankfurterRatesPath = '/v2/rates';

/// 币种目录固定路径。
const String kFrankfurterCurrenciesPath = '/v2/currencies';

const Map<String, String> _jsonHeaders = <String, String>{
  'Accept': 'application/json',
  'User-Agent': 'Rstar-Android',
};

/// Frankfurter v2 客户端。
class FrankfurterClient {
  /// 创建客户端；[transport] 为空时使用真实 HttpClient 实现。
  FrankfurterClient({FxTransport? transport, DateTime Function()? now})
    : _transport = transport ?? const HttpFxTransport(),
      _now = now ?? DateTime.now;

  final FxTransport _transport;
  final DateTime Function() _now;

  /// 抓取 `base=CNY` 的报价（[quoteCodes] 由调用方过滤为启用且有效非 CNY）。
  ///
  /// [date] 非空时附 `&date=YYYY-MM-DD` 取历史报价；响应逐项转成自带日期的
  /// [FxQuoteInput]，并只接受本次请求过的币种，避免代理响应夹带额外报价。
  Future<FxSourceQuotes> fetchQuotes({
    required List<String> quoteCodes,
    String selfHostUrl = '',
    String? date,
  }) async {
    final codes = <String>[];
    for (final raw in quoteCodes) {
      final code = raw.trim().toUpperCase();
      if (!RegExp(r'^[A-Z]{3}$').hasMatch(code)) {
        throw const FxException('invalid_url', 'invalid quote code');
      }
      if (!codes.contains(code)) codes.add(code);
    }
    if (codes.isEmpty) {
      throw const FxException('invalid_url', 'quotes required');
    }
    if (date != null && !isValidIsoDate(date)) {
      throw const FxException('invalid_url', 'date must be YYYY-MM-DD');
    }
    final uri = buildFxSourceUri(
      officialBase: kFrankfurterBaseUrl,
      fixedPath: kFrankfurterRatesPath,
      query: <String, String>{
        'base': 'CNY',
        'quotes': codes.join(','),
        'date': ?date,
      },
      selfHostUrl: selfHostUrl,
    );
    final response = await fxHttpGet(_transport, uri, headers: _jsonHeaders);
    final List<FxQuoteInput> parsed;
    try {
      parsed = scanFrankfurterRatesJson(response.body);
    } on FormatException {
      throw const FxException('fx_network', 'malformed frankfurter response');
    }
    final requested = codes.toSet();
    final filtered = parsed
        .where((q) => requested.contains(q.quoteCode.trim().toUpperCase()))
        .toList(growable: false);
    return FxSourceQuotes(
      baseCode: 'CNY',
      source: 'frankfurter',
      quotes: filtered,
    );
  }

  /// 抓取 `/v2/currencies` 目录，过滤后返回可交给 `fx_merge_catalog` 的条目。
  Future<List<FxCatalogEntryInput>> fetchCatalog({
    String selfHostUrl = '',
    String? todayIso,
  }) async {
    final today = todayIso ?? formatIsoDate(_now());
    if (!isValidIsoDate(today)) {
      throw ArgumentError.value(today, 'todayIso', 'must be YYYY-MM-DD');
    }
    final uri = buildFxSourceUri(
      officialBase: kFrankfurterBaseUrl,
      fixedPath: kFrankfurterCurrenciesPath,
      selfHostUrl: selfHostUrl,
    );
    final response = await fxHttpGet(_transport, uri, headers: _jsonHeaders);
    try {
      return scanFrankfurterCatalogJson(response.body, todayIso: today);
    } on FormatException {
      throw const FxException('fx_network', 'malformed frankfurter catalog');
    }
  }
}
