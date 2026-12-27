// FX 客户端测试：Frankfurter/ECB URL、重定向关闭、解析与自托管 URL 校验。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/fx/ecb_client.dart';
import 'package:rstar_flutter/src/fx/frankfurter_client.dart';
import 'package:rstar_flutter/src/fx/fx_transport.dart';
import 'package:rstar_flutter/src/network_gate.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  test('请求超时常量为 5 秒且传输层不跟随重定向', () async {
    expect(kFxRequestTimeout, const Duration(seconds: 5));
    final transport = FakeFxTransport((uri, headers) => fxOk('[]'));
    final client = FrankfurterClient(transport: transport);
    await client.fetchCatalog(todayIso: '2026-12-15');
    expect(transport.followRedirectsFlags, <bool>[false]);
  });

  test(
    '总开关关闭时传输层兜底：HttpFxTransport 与 fxHttpGet 抛 NetworkDisabledException',
    () async {
      NetworkGate.instance.overrideForTest(enabled: false);
      addTearDown(NetworkGate.instance.resetForTest);
      const httpTransport = HttpFxTransport();
      final uri = Uri.parse('https://api.frankfurter.dev/v2/rates');
      await expectLater(
        httpTransport.get(uri, headers: const <String, String>{}),
        throwsA(isA<NetworkDisabledException>()),
      );
      // fxHttpGet 不得把总开关关闭吞成普通 fx_network。
      final blocked = FakeFxTransport(
        (uri, headers) => throw const NetworkDisabledException(),
      );
      await expectLater(
        fxHttpGet(blocked, uri),
        throwsA(isA<NetworkDisabledException>()),
      );
    },
  );

  group('Frankfurter 客户端', () {
    test('报价 URL 精确：base=CNY&quotes=启用非CNY；历史方法附 &date=YYYY-MM-DD', () async {
      final transport = FakeFxTransport((uri, headers) {
        return fxOk(
          '[{"date":"2026-12-10","base":"CNY","quote":"USD","rate":7.1234},'
          '{"date":"2026-12-10","base":"CNY","quote":"JPY","rate":24.199},'
          '{"date":"2026-12-10","base":"CNY","quote":"EUR","rate":8.2}]',
        );
      });
      final client = FrankfurterClient(transport: transport);
      final result = await client.fetchQuotes(
        quoteCodes: <String>['usd', 'jpy', 'USD'],
        date: '2026-12-10',
      );
      expect(transport.callCount, 1);
      expect(
        transport.uris.single.toString(),
        'https://api.frankfurter.dev/v2/rates'
        '?base=CNY&quotes=USD,JPY&date=2026-12-10',
      );
      expect(transport.followRedirectsFlags.single, isFalse);
      expect(result.baseCode, 'CNY');
      expect(result.source, 'frankfurter');
      // 响应里夹带的未请求币种 EUR 被过滤掉。
      expect(result.quotes.map((q) => q.quoteCode), <String>['USD', 'JPY']);
      expect(result.quotes.map((q) => q.rateDecimal), <String>[
        '7.1234',
        '24.199',
      ]);
      expect(result.quotes.map((q) => q.rateDate), <String>[
        '2026-12-10',
        '2026-12-10',
      ]);
    });

    test('非法币种代码/日期在发请求前拒绝（invalid_url）；非 200/坏响应归并为 fx_network', () async {
      final transport = FakeFxTransport((uri, headers) => fxOk('[]'));
      final client = FrankfurterClient(transport: transport);
      await expectLater(
        client.fetchQuotes(quoteCodes: <String>['US D']),
        throwsA(
          isA<FxException>().having((e) => e.code, 'code', 'invalid_url'),
        ),
      );
      await expectLater(
        client.fetchQuotes(quoteCodes: <String>['USD'], date: '2026-02-30'),
        throwsA(
          isA<FxException>().having((e) => e.code, 'code', 'invalid_url'),
        ),
      );
      expect(transport.callCount, 0);

      final badStatus = FrankfurterClient(
        transport: FakeFxTransport(
          (uri, headers) => const FxHttpResponse(statusCode: 503, body: ''),
        ),
      );
      await expectLater(
        badStatus.fetchQuotes(quoteCodes: <String>['USD']),
        throwsA(isA<FxException>().having((e) => e.code, 'code', 'fx_network')),
      );

      final badJson = FrankfurterClient(
        transport: FakeFxTransport((uri, headers) => fxOk('<html>bad</html>')),
      );
      await expectLater(
        badJson.fetchQuotes(quoteCodes: <String>['USD']),
        throwsA(isA<FxException>().having((e) => e.code, 'code', 'fx_network')),
      );
    });

    test('目录请求走固定 /v2/currencies 路径并按注入日期过滤', () async {
      final transport = FakeFxTransport((uri, headers) {
        return fxOk(
          '[{"iso_code":"USD","name":"US Dollar","symbol":"\$",'
          '"type":"currency","start_date":"1999-01-01","end_date":null},'
          '{"iso_code":"BTC","name":"Bitcoin","symbol":"B",'
          '"type":"cryptocurrency","start_date":null,"end_date":null}]',
        );
      });
      final client = FrankfurterClient(
        transport: transport,
        now: () => DateTime(2026, 12, 15),
      );
      final entries = await client.fetchCatalog();
      expect(
        transport.uris.single.toString(),
        'https://api.frankfurter.dev/v2/currencies',
      );
      expect(entries.map((e) => e.code), <String>['USD']);
      expect(entries.single.name, 'US Dollar');
      expect(entries.single.symbol, '\$');
    });
  });

  group('ECB 客户端', () {
    test('拉取 ECB daily XML：提交 base=EUR/source=ecb 且报价含 CNY 与日期', () async {
      final transport = FakeFxTransport((uri, headers) {
        return fxOk(
          "<?xml version='1.0'?><Envelope><Cube time='2026-12-15'>"
          "<Cube currency='USD' rate='1.0754'/>"
          "<Cube currency='JPY' rate='164.2'/>"
          "<Cube currency='CNY' rate='7.8'/>"
          '</Cube></Envelope>',
        );
      });
      final client = EcbClient(transport: transport);
      final result = await client.fetchQuotes();
      expect(
        transport.uris.single.toString(),
        'https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml',
      );
      expect(transport.followRedirectsFlags.single, isFalse);
      expect(result.baseCode, 'EUR');
      expect(result.source, 'ecb');
      expect(result.quotes.map((q) => q.quoteCode), <String>[
        'USD',
        'JPY',
        'CNY',
      ]);
      expect(result.quotes.map((q) => q.rateDecimal), <String>[
        '1.0754',
        '164.2',
        '7.8',
      ]);
      expect(result.quotes.every((q) => q.rateDate == '2026-12-15'), isTrue);
    });

    test('缺失 CNY 整次报 rate_invalid；XML 损坏/缺日期也拒绝', () async {
      final noCny = EcbClient(
        transport: FakeFxTransport(
          (uri, headers) => fxOk(
            "<Cube time='2026-12-15'><Cube currency='USD' rate='1.07'/></Cube>",
          ),
        ),
      );
      await expectLater(
        noCny.fetchQuotes(),
        throwsA(
          isA<FxException>().having((e) => e.code, 'code', 'rate_invalid'),
        ),
      );

      final noDate = EcbClient(
        transport: FakeFxTransport(
          (uri, headers) =>
              fxOk("<Cube><Cube currency='CNY' rate='7.8'/></Cube>"),
        ),
      );
      await expectLater(
        noDate.fetchQuotes(),
        throwsA(
          isA<FxException>().having((e) => e.code, 'code', 'rate_invalid'),
        ),
      );

      final malformed = EcbClient(
        transport: FakeFxTransport(
          (uri, headers) =>
              fxOk("<Cube time='2026-12-15'><Cube currency='CNY'"),
        ),
      );
      await expectLater(
        malformed.fetchQuotes(),
        throwsA(isA<FxException>().having((e) => e.code, 'code', 'fx_network')),
      );
    });
  });

  group('URL 校验与自托管固定路径', () {
    test('自托管 HTTPS 基础地址追加固定路径，保留前缀与端口', () async {
      final transport = FakeFxTransport((uri, headers) {
        if (uri.path.endsWith('/v2/rates')) {
          return fxOk(
            '[{"date":"2026-12-15","base":"CNY","quote":"USD","rate":7.1}]',
          );
        }
        return fxOk(
          "<Cube time='2026-12-15'><Cube currency='CNY' rate='7.8'/></Cube>",
        );
      });
      final frankfurter = FrankfurterClient(transport: transport);
      await frankfurter.fetchQuotes(
        quoteCodes: const <String>['USD'],
        selfHostUrl: 'https://mirror.example.com:8443/proxy/',
      );
      expect(
        transport.uris.last.toString(),
        'https://mirror.example.com:8443/proxy/v2/rates?base=CNY&quotes=USD',
      );
      final ecb = EcbClient(transport: transport);
      await ecb.fetchQuotes(
        selfHostUrl: 'https://mirror.example.com:8443/proxy',
      );
      expect(
        transport.uris.last.toString(),
        'https://mirror.example.com:8443/proxy/stats/eurofxref/eurofxref-daily.xml',
      );
    });

    test('仅允许 HTTPS 基础地址：拒绝明文、查询/片段/凭据、非法字符、超长与空主机', () {
      expect(validateFxSelfHostUrl('  '), '');
      expect(
        validateFxSelfHostUrl('https://fx.example.com/proxy'),
        'https://fx.example.com/proxy',
      );
      final invalid = <String>[
        'http://fx.example.com',
        'ftp://fx.example.com',
        'https://fx.example.com/proxy?x=1',
        'https://fx.example.com/proxy#frag',
        'https://user:pass@fx.example.com/proxy',
        'https://fx.example.com/a b',
        'https://fx.example.com/a\\b',
        'https://fx.example.com/代理',
        'https://fx.example.com/${'a' * 520}',
        'https:///path',
        'https://bad_host.example.com/path',
        'https://',
      ];
      for (final raw in invalid) {
        expect(
          () => validateFxSelfHostUrl(raw),
          throwsA(
            isA<FxException>().having((e) => e.code, 'code', 'invalid_url'),
          ),
          reason: raw,
        );
      }
    });
  });
}
