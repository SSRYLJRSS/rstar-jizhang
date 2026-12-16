// 原始 JSON/XML 扫描测试：汇率保持十进制原文、严格语法边界与目录/ECB 过滤。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/fx/fx_json_scanner.dart';

void main() {
  group('JSON 扫描器', () {
    test('数字保持原始字面量，不经过 num/double；空白/BOM/转义/未知字段可容忍', () {
      const raw =
          '﻿ \n { "big" : 12345678901234567890.12345678, '
          '"exp": 1e2, "text": "caf\\u00e9\\n\\uD83D\\uDE00", '
          '"arr": [true, false, null, -0.5], "nested": {"k": "v"} } \r\n';
      final root = parseFxJson(raw);
      expect(root, isA<FxJsonObject>());
      final obj = root as FxJsonObject;
      expect(
        (obj.fields['big'] as FxJsonNumber).raw,
        '12345678901234567890.12345678',
      );
      expect((obj.fields['exp'] as FxJsonNumber).raw, '1e2');
      expect((obj.fields['text'] as FxJsonString).value, 'café\n😀');
      final arr = obj.fields['arr'] as FxJsonArray;
      expect((arr.items[0] as FxJsonBool).value, isTrue);
      expect((arr.items[1] as FxJsonBool).value, isFalse);
      expect(arr.items[2], isA<FxJsonNull>());
      expect((arr.items[3] as FxJsonNumber).raw, '-0.5');
      final nested = obj.fields['nested'] as FxJsonObject;
      expect((nested.fields['k'] as FxJsonString).value, 'v');
    });

    test('严格拒绝非法 JSON：尾随逗号、前导零、坏转义、未闭合、尾随垃圾、过深嵌套', () {
      final samples = <String>[
        '',
        '[1,]',
        '{"a":1,}',
        '{a:1}',
        '[01]',
        '[+1]',
        '[1.]',
        '[1e]',
        '["unterminated]',
        '{"a":"\\x"}',
        '{"a":"raw\nnewline"}',
        '[] trailing',
        '[1 2]',
        '[2020] [2021]',
        '${'[' * 40}1${']' * 40}',
      ];
      for (final sample in samples) {
        expect(
          () => parseFxJson(sample),
          throwsFormatException,
          reason: sample,
        );
      }
    });
  });

  group('Frankfurter 报价扫描', () {
    test('逐项取 date/base/quote/rate（混合日期），跳过坏条目但保留精确十进制串', () {
      const body = '''
      [
        {"date":"2026-12-15","base":"CNY","quote":"USD","rate":0.14123456},
        {"date":"2026-12-14","base":"CNY","quote":"JPY","rate":"24.199"},
        {"date":"2026-12-15","base":"CNY","quote":"GBP","rate":8.812345678},
        {"date":"2026-12-15","base":"EUR","quote":"EUR","rate":1},
        {"date":"2026-12-15","base":"CNY","quote":"CHF"},
        {"date":"2026-12-15","base":"CNY","quote":"KRW","rate":true},
        "not-an-object"
      ]
      ''';
      final quotes = scanFrankfurterRatesJson(body);
      expect(quotes.map((q) => q.quoteCode), <String>['USD', 'JPY', 'GBP']);
      expect(quotes.map((q) => q.rateDate), <String>[
        '2026-12-15',
        '2026-12-14',
        '2026-12-15',
      ]);
      expect(quotes[0].rateDecimal, '0.14123456');
      expect(quotes[1].rateDecimal, '24.199');
      expect(quotes[2].rateDecimal, '8.812345678');
    });

    test('顶层不是数组抛 FormatException', () {
      expect(
        () => scanFrankfurterRatesJson('{"date":"2026-12-15"}'),
        throwsFormatException,
      );
    });
  });

  group('Frankfurter 目录扫描', () {
    test('只保留 type=currency、3 位大写代码、字段形状合法且处于有效期内的条目', () {
      const body = '''
      [
        {"iso_code":"USD","name":"US Dollar","symbol":"\$","type":"currency",
         "start_date":"1999-01-01","end_date":null},
        {"iso_code":"JPY","name":"Japanese Yen","symbol":null,"type":"currency",
         "start_date":null,"end_date":null},
        {"iso_code":"EUR","name":"Euro","symbol":"€","type":"currency",
         "start_date":"1999-01-01","end_date":"2026-12-14"},
        {"iso_code":"AUD","name":"Australian Dollar","symbol":"\$","type":"currency",
         "start_date":"2026-12-16","end_date":null},
        {"iso_code":"BTC","name":"Bitcoin","symbol":"₿","type":"cryptocurrency",
         "start_date":"2010-01-01","end_date":null},
        {"iso_code":"usd","name":"Bad Code","symbol":"\$","type":"currency",
         "start_date":"1999-01-01","end_date":null},
        {"iso_code":"GBP","name":"Pound","symbol":"£","type":"currency",
         "start_date":"2026-02-30","end_date":null},
        {"iso_code":"CHF","name":"Franc","symbol":123,"type":"currency",
         "start_date":"1999-01-01","end_date":null},
        {"iso_code":"CAD","name":"  ","symbol":"\$","type":"currency",
         "start_date":"1999-01-01","end_date":null},
        {"iso_code":"USD","name":"Duplicate","symbol":"US\$","type":"currency",
         "start_date":"1999-01-01","end_date":null}
      ]
      ''';
      final entries = scanFrankfurterCatalogJson(body, todayIso: '2026-12-15');
      expect(entries.map((e) => e.code), <String>['USD', 'JPY']);
      expect(entries[0].name, 'US Dollar');
      expect(entries[0].symbol, '\$');
      expect(entries[1].name, 'Japanese Yen');
      expect(entries[1].symbol, '');
    });
  });

  group('ISO 日期', () {
    test('真实日历校验与格式化', () {
      expect(isValidIsoDate('2024-02-29'), isTrue);
      expect(isValidIsoDate('2025-02-29'), isFalse);
      expect(isValidIsoDate('2026-12-15'), isTrue);
      expect(isValidIsoDate('2026-13-01'), isFalse);
      expect(isValidIsoDate('2026-1-01'), isFalse);
      expect(isValidIsoDate('2026-12-15T00:00:00'), isFalse);
      expect(formatIsoDate(DateTime(2026, 1, 5)), '2026-01-05');
    });
  });

  group('ECB XML 扫描', () {
    test('识别单/双引号 Cube time 与 currency/rate，属性顺序不限并跳过注释', () {
      const xml = '''
      <?xml version="1.0" encoding="UTF-8"?>
      <!-- synthetic feed -->
      <gesmes:Envelope xmlns:gesmes="http://www.gesmes.org/xml/2002-08-01">
        <Cube time='2026-12-15'>
          <Cube currency='USD' rate='1.0754'/>
          <Cube rate="24.199" currency="JPY" />
          <Cube currency='CNY' rate='7.8000'/>
          <Cube currency='USD' rate='9.9999'/>
        </Cube>
      </gesmes:Envelope>
      ''';
      final daily = parseEcbDailyXml(xml);
      expect(daily.date, '2026-12-15');
      expect(daily.quotes.map((q) => q.currency), <String>[
        'USD',
        'JPY',
        'CNY',
      ]);
      expect(daily.quotes[0].rateDecimal, '1.0754');
      expect(daily.quotes[1].rateDecimal, '24.199');
      expect(daily.quotes[2].rateDecimal, '7.8000');
    });

    test('结构损坏、未闭合引号、残缺报价、冲突日期均抛 FormatException', () {
      final samples = <String>[
        "<Cube time='2026-12-15'><Cube currency='USD' rate='1.0/>",
        "<Cube time='2026-12-15'><Cube currency='USD'/></Cube>",
        "<Cube time='2026-12-15'><Cube currency='USD' rate=''/></Cube>",
        "<Cube time='2026-12-15'><Cube time='2026-12-16'/></Cube>",
        '<Cube time=2026-12-15></Cube>',
        "<Cube time='2026-12-15'><Cube currency='USD' rate='1.0'/>",
        "<Cube time='2026-12-15'><Cube currency='USD' rate='1.0'/></Envelope>",
        "<Cube time='2026-12-15'><Cube currency='USD' rate='1.0'></Cube>",
        "<!-- unterminated",
      ];
      for (final sample in samples) {
        expect(
          () => parseEcbDailyXml(sample),
          throwsFormatException,
          reason: sample,
        );
      }
    });
  });
}
