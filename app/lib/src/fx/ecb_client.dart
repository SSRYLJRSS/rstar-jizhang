// ECB eurofxref daily XML 兜底源客户端（只用 dart:io 传输层，可注入假传输）。
//
// ECB 以 EUR 为基准且 XML 不含 EUR 自身行；提交时必须带上 CNY 供 Rust 归一化，
// 缺 CNY 无法归一化、整次报错。汇率保持 XML 属性原文，交 Rust 整数解析。
library;

import '../rust/api.dart' show FxQuoteInput;
import 'fx_json_scanner.dart';
import 'fx_transport.dart';

/// ECB 官方基础地址。
const String kEcbOfficialBaseUrl = 'https://www.ecb.europa.eu';

/// ECB eurofxref daily XML 固定路径。
const String kEcbDailyXmlPath = '/stats/eurofxref/eurofxref-daily.xml';

const Map<String, String> _xmlHeaders = <String, String>{
  'Accept': 'application/xml, text/xml, */*',
  'User-Agent': 'Rstar-Android',
};

/// ECB 汇率客户端。
class EcbClient {
  /// 创建客户端；[transport] 为空时使用真实 HttpClient 实现。
  EcbClient({FxTransport? transport})
    : _transport = transport ?? const HttpFxTransport();

  final FxTransport _transport;

  /// 抓取 daily XML 并转成 `base_code:"EUR", source:"ecb"` 的报价输入。
  ///
  /// 结果包含 CNY 行（Rust 归一化用且不入表），不含 EUR 行；缺失日期或 CNY
  /// 报价视为来源结构错误（`rate_invalid`），XML 损坏视为网络响应错误。
  Future<FxSourceQuotes> fetchQuotes({String selfHostUrl = ''}) async {
    final uri = buildFxSourceUri(
      officialBase: kEcbOfficialBaseUrl,
      fixedPath: kEcbDailyXmlPath,
      selfHostUrl: selfHostUrl,
    );
    final response = await fxHttpGet(_transport, uri, headers: _xmlHeaders);
    final EcbXmlDaily daily;
    try {
      daily = parseEcbDailyXml(response.body);
    } on FormatException {
      throw const FxException('fx_network', 'malformed ecb response');
    }
    if (!isValidIsoDate(daily.date)) {
      throw const FxException('rate_invalid', 'ecb missing valid date');
    }
    if (daily.quotes.isEmpty) {
      throw const FxException('rate_invalid', 'ecb has no quotes');
    }
    var hasCny = false;
    final quotes = <FxQuoteInput>[];
    for (final entry in daily.quotes) {
      final code = entry.currency.trim().toUpperCase();
      if (code.isEmpty) continue;
      if (code == 'CNY') hasCny = true;
      quotes.add(
        FxQuoteInput(
          quoteCode: code,
          rateDecimal: entry.rateDecimal,
          rateDate: daily.date,
        ),
      );
    }
    if (!hasCny) {
      throw const FxException('rate_invalid', 'ecb missing CNY quote');
    }
    return FxSourceQuotes(baseCode: 'EUR', source: 'ecb', quotes: quotes);
  }
}
