// 多币种 C5 纯 Dart 单测：币种映射真值表、0/2 位金额格式化与解析、MoneyText 文本。
//
// 全部使用合成 DTO/数值，不触碰 Rust、数据库或真实账单。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/amount.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const CurrencyInfo _usd = CurrencyInfo(
  id: 1,
  code: 'USD',
  symbol: r'$',
  decimals: 2,
);

const CurrencyInfo _jpy = CurrencyInfo(
  id: 3,
  code: 'JPY',
  symbol: '¥',
  decimals: 0,
);

AppInfo _info({
  required int currencyId,
  required String displayCode,
  required String displaySymbol,
  required int displayDecimals,
  required int audit,
}) => AppInfo(
  bookId: 1,
  bookName: '合成账本',
  currencyId: currencyId,
  monthStart: 1,
  displayCurrencyCode: displayCode,
  displayCurrencySymbol: displaySymbol,
  displayCurrencyDecimals: displayDecimals,
  currencyAudit: audit,
  legacyAuditReadOnly: currencyId != 0 && audit == 1,
  pendingMigration: false,
);

void main() {
  test('displayCurrencyForBook 真值表：新币/旧非 RMB/已审计/CNY 均可写只读正确', () {
    final newUsd = displayCurrencyForBook(
      currencyId: 1,
      currencyAudit: 0,
      displayCurrencyCode: 'USD',
      displayCurrencySymbol: r'$',
      displayCurrencyDecimals: 2,
    );
    expect(newUsd, _usd);
    expect(
      legacyAuditReadOnlyForBook(currencyId: 1, currencyAudit: 0),
      isFalse,
    );

    final legacyOld = displayCurrencyForBook(
      currencyId: 1,
      currencyAudit: 1,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
    );
    expect(
      legacyOld,
      const CurrencyInfo(id: 1, code: 'CNY', symbol: '¥', decimals: 2),
    );
    expect(legacyAuditReadOnlyForBook(currencyId: 1, currencyAudit: 1), isTrue);

    final auditedUsd = displayCurrencyForBook(
      currencyId: 1,
      currencyAudit: 2,
      displayCurrencyCode: 'USD',
      displayCurrencySymbol: r'$',
      displayCurrencyDecimals: 2,
    );
    expect(auditedUsd, _usd);
    expect(
      legacyAuditReadOnlyForBook(currencyId: 1, currencyAudit: 2),
      isFalse,
    );

    final cnyAudit = displayCurrencyForBook(
      currencyId: 0,
      currencyAudit: 1,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
    );
    expect(cnyAudit.code, 'CNY');
    expect(
      legacyAuditReadOnlyForBook(currencyId: 0, currencyAudit: 1),
      isFalse,
    );
  });

  test('displayCurrencyForBook 重复调用幂等且只映射输入字段', () {
    CurrencyInfo call() => displayCurrencyForBook(
      currencyId: 1,
      currencyAudit: 0,
      displayCurrencyCode: 'USD',
      displayCurrencySymbol: r'$',
      displayCurrencyDecimals: 2,
    );
    final a = call();
    final b = call();
    expect(a, b);
    expect(identical(a, b), isFalse);
    // 只映射 display_currency_*，不重新判断币种。
    final mapped = displayCurrencyForBook(
      currencyId: 9,
      currencyAudit: 1,
      displayCurrencyCode: 'EUR',
      displayCurrencySymbol: '€',
      displayCurrencyDecimals: 2,
    );
    expect(mapped.id, 9);
    expect(mapped.code, 'EUR');
    expect(mapped.symbol, '€');
  });

  test('AppInfo / BookDto 映射委托 helper', () {
    final info = _info(
      currencyId: 1,
      displayCode: 'CNY',
      displaySymbol: '¥',
      displayDecimals: 2,
      audit: 1,
    );
    expect(displayCurrencyForAppInfo(info).code, 'CNY');
    const book = BookDto(
      id: 8,
      name: '旧非 RMB',
      currencyId: 1,
      currencyCode: 'USD',
      monthStart: 1,
      icon: '',
      isCurrent: false,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 1,
      legacyAuditReadOnly: true,
    );
    expect(displayCurrencyForBookDto(book).code, 'CNY');
    expect(legacyAuditReadOnlyForBookDto(book), isTrue);
  });

  test('CurrencyInfo.unit 符号为空时退化为代码', () {
    expect(_usd.unit, r'$ USD');
    expect(_jpy.unit, '¥ JPY');
    expect(
      const CurrencyInfo(id: 4, code: 'GBP', symbol: '', decimals: 2).unit,
      'GBP',
    );
    expect(CurrencyInfo.cny.unit, '¥ CNY');
  });

  test('CurrencySessionController 由 AppInfo 更新并去重通知', () {
    final controller = CurrencySessionController();
    expect(controller.value, CurrencySession.defaults);
    expect(controller.value.currency, CurrencyInfo.cny);
    expect(controller.value.legacyAuditReadOnly, isFalse);
    expect(controller.value.catalogReady, isFalse);
    expect(controller.value.catalogFailed, isFalse);
    expect(controller.value.currencies, isEmpty);
    var notified = 0;
    controller.addListener(() => notified++);
    controller.updateFromAppInfo(
      _info(
        currencyId: 1,
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
        audit: 1,
      ),
    );
    expect(notified, 1);
    expect(controller.value.currency.id, 1);
    expect(controller.value.currency.code, 'CNY');
    expect(controller.value.legacyAuditReadOnly, isTrue);

    controller.updateFromAppInfo(
      _info(
        currencyId: 1,
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
        audit: 1,
      ),
    );
    expect(notified, 1);

    controller.updateFromAppInfo(
      _info(
        currencyId: 1,
        displayCode: 'USD',
        displaySymbol: r'$',
        displayDecimals: 2,
        audit: 0,
      ),
    );
    expect(notified, 2);
    expect(controller.value.currency.code, 'USD');
    expect(controller.value.legacyAuditReadOnly, isFalse);

    controller.reset();
    expect(notified, 3);
    expect(controller.value, CurrencySession.defaults);
    expect(controller.value.catalogReady, isFalse);
    expect(controller.value.catalogFailed, isFalse);
    expect(controller.value.currencies, isEmpty);

    controller.reset();
    expect(notified, 3);
  });

  test('formatCents 0 位按 half-up 四舍五入到主单位', () {
    expect(formatCents(0, decimals: 0), '0');
    expect(formatCents(12349, decimals: 0), '123');
    expect(formatCents(12350, decimals: 0), '124');
    expect(formatCents(12351, decimals: 0), '124');
    expect(formatCents(-12345, decimals: 0), '-123');
    expect(formatCents(-12350, decimals: 0), '-124');
  });

  test('formatCents 2 位保持既有输出', () {
    expect(formatCents(0), '0.00');
    expect(formatCents(12345), '123.45');
    expect(formatCents(-7), '-0.07');
    expect(formatCents(-123456), '-1234.56');
  });

  test('AmountInput(decimals: 0) 拒绝小数点、长度 10 且按主单位落分', () {
    final input = AmountInput(decimals: 0);
    expect(input.maxLength, 10);
    expect(input.emptyDisplay, '0');
    expect(input.pushDot(), isFalse);
    expect(input.isEmpty, isTrue);
    for (final d in <int>[1, 2, 3]) {
      expect(input.pushDigit(d), isTrue);
    }
    expect(input.display, '123');
    expect(input.cents, 12300);
    input.toggleSign();
    expect(input.cents, -12300);
    expect(input.pushBackspace(), isTrue);
    expect(input.display, '-12');
  });

  test('AmountInput(decimals: 0) 最多 10 位整数', () {
    final input = AmountInput(decimals: 0);
    for (var i = 0; i < 10; i++) {
      expect(input.pushDigit(i == 0 ? 1 : 0), isTrue);
    }
    expect(input.display.length, 10);
    expect(input.pushDigit(9), isFalse);
  });

  test('AmountInput(decimals: 2) 保持旧规则：13 位、允许一个点、两位小数', () {
    final input = AmountInput();
    expect(input.maxLength, 13);
    expect(input.emptyDisplay, '0.00');
    expect(input.pushDot(), isTrue);
    expect(input.display, '0.');
    expect(input.pushDot(), isFalse);
    expect(input.pushDigit(5), isTrue);
    expect(input.pushDigit(6), isTrue);
    expect(input.pushDigit(7), isFalse);
    expect(input.cents, 56);
  });

  test('prefillCents 0 位按 half-up 回填并保留输入位数', () {
    final input = AmountInput(decimals: 0);
    prefillCents(input, 12350, decimals: 0);
    expect(input.display, '124');
    expect(input.cents, 12400);

    final rounded = AmountInput(decimals: 0);
    prefillCents(rounded, 12349);
    expect(rounded.display, '123');

    final two = AmountInput();
    prefillCents(two, 500);
    expect(two.display, '5');
    expect(two.cents, 500);
  });

  test('tryParseAmountText 0 位：整数、千分位逗号、负数域控制、拒绝小数点与溢出', () {
    expect(tryParseAmountText('123', decimals: 0), 12300);
    expect(tryParseAmountText('0', decimals: 0), 0);
    expect(tryParseAmountText('1,234', decimals: 0), 123400);
    expect(tryParseAmountText('-5', decimals: 0), isNull);
    expect(tryParseAmountText('-5', decimals: 0, allowNegative: true), -500);
    expect(tryParseAmountText('12.', decimals: 0), isNull);
    expect(tryParseAmountText('12.3', decimals: 0), isNull);
    expect(tryParseAmountText('', decimals: 0), isNull);
    expect(tryParseAmountText('-', decimals: 0), isNull);
    expect(tryParseAmountText('1a', decimals: 0), isNull);
    expect(
      tryParseAmountText('92233720368547758', decimals: 0),
      9223372036854775800,
    );
    expect(tryParseAmountText('92233720368547759', decimals: 0), isNull);
  });

  test('tryParseAmountText 2 位：小数、千分位逗号、负数域控制、非法与边界', () {
    expect(tryParseAmountText('12.34'), 1234);
    expect(tryParseAmountText('12.'), 1200);
    expect(tryParseAmountText('0.5'), 50);
    expect(tryParseAmountText('1,234.56'), 123456);
    expect(tryParseAmountText('1,000'), 100000);
    expect(tryParseAmountText('-0.01'), isNull);
    expect(tryParseAmountText('-0.01', allowNegative: true), -1);
    expect(tryParseAmountText(' 7 '), 700);
    expect(tryParseAmountText('1.234'), isNull);
    expect(tryParseAmountText('abc'), isNull);
    expect(tryParseAmountText('-'), isNull);
    expect(tryParseAmountText('1 2'), isNull);
    expect(tryParseAmountText('92233720368547759'), isNull);
    expect(tryParseAmountText('9223372036854775807'), isNull);
  });

  test('moneyInputTextOf 预填不带千分位且可直接 parse 回分', () {
    const cny = CurrencyInfo(id: 0, code: 'CNY', symbol: '¥', decimals: 2);
    expect(moneyInputTextOf(123456, currency: cny), '1234.56');
    expect(tryParseAmountText(moneyInputTextOf(123456, currency: cny)), 123456);
    expect(moneyInputTextOf(12350, currency: _jpy), '124');
    expect(
      tryParseAmountText(moneyInputTextOf(12350, currency: _jpy), decimals: 0),
      12400,
    );
    // 无币种上下文仍按 2 位纯数值输出。
    expect(moneyInputTextOf(100000), '1000.00');
  });

  test('splitEvenlyCents 0 位按主单位整数均分，2 位按分均分', () {
    expect(splitEvenlyCents(300, 3, decimals: 0), <int>[100, 100, 100]);
    expect(splitEvenlyCents(300, 2, decimals: 0), <int>[200, 100]);
    expect(splitEvenlyCents(1000, 3, decimals: 0), <int>[400, 300, 300]);
    expect(splitEvenlyCents(100, 3, decimals: 2), <int>[34, 33, 33]);
    expect(splitEvenlyCents(123456, 2, decimals: 2), <int>[61728, 61728]);
    expect(splitEvenlyCents(100, 0), isEmpty);
  });

  test('formatMoney 支持 decimals 与末尾单位，默认输出不变', () {
    expect(formatMoney(123456), '1,234.56');
    expect(formatMoney(-123456), '1,234.56');
    expect(formatMoney(0), '0.00');
    expect(formatMoney(123456, unit: r'$ USD'), r'1,234.56 $ USD');
    expect(formatMoney(12350, decimals: 0, unit: 'JPY'), '124 JPY');
    expect(formatMoney(0, decimals: 0, unit: 'JPY'), '0 JPY');
    expect(formatMoney(123456, unit: ''), '1,234.56');
  });

  test('formatMoneySigned 负号最前、单位最后、0 不带号', () {
    expect(
      formatMoneySigned(1234, negative: true, unit: r'$ USD'),
      r'-12.34 $ USD',
    );
    expect(
      formatMoneySigned(1234, negative: false, positive: true, unit: r'$ USD'),
      r'+12.34 $ USD',
    );
    expect(
      formatMoneySigned(0, negative: true, positive: true, unit: r'$ USD'),
      r'0.00 $ USD',
    );
    expect(
      formatMoneySigned(12350, negative: false, decimals: 0, unit: 'JPY'),
      '124 JPY',
    );
    expect(formatMoneySigned(-1234, negative: true, positive: false), '-12.34');
  });

  test('MoneyText.text 只基于显式 currency，无显式时旧格式', () {
    expect(MoneyText(12345, currency: _usd).text, r'123.45 $ USD');
    expect(MoneyText(12345, currency: _usd, showUnit: false).text, '123.45');
    expect(MoneyText(12350, currency: _jpy).text, '124 ¥ JPY');
    expect(MoneyText(0, currency: _jpy).text, '0 ¥ JPY');
    expect(MoneyText(12345).text, '123.45');
    expect(
      MoneyText(
        1234,
        kind: MoneyKind.expense,
        signed: true,
        currency: _usd,
      ).text,
      r'-12.34 $ USD',
    );
    expect(
      MoneyText(
        1234,
        kind: MoneyKind.income,
        signed: true,
        currency: _usd,
      ).text,
      r'+12.34 $ USD',
    );
  });

  test('moneyTextOf 按币种输出符号、signed 与 showUnit 组合', () {
    expect(moneyTextOf(12345, currency: _usd), r'123.45 $ USD');
    expect(moneyTextOf(12345, currency: _usd, showUnit: false), '123.45');
    expect(moneyTextOf(12350, currency: _jpy), '124 ¥ JPY');
    expect(
      moneyTextOf(500, currency: _usd, kind: MoneyKind.expense, signed: true),
      r'-5.00 $ USD',
    );
    expect(
      moneyTextOf(500, currency: _usd, kind: MoneyKind.income, signed: true),
      r'+5.00 $ USD',
    );
    expect(
      moneyTextOf(0, currency: _usd, kind: MoneyKind.expense, signed: true),
      r'0.00 $ USD',
    );
    expect(moneyTextOf(12345), '123.45');
    expect(
      moneyTextOf(12345, kind: MoneyKind.expense, signed: true),
      '-123.45',
    );
  });
}
