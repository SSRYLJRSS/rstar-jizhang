// 3A-1 纯逻辑与目录/会话回归：解析真值表、数值/符号格式、目录加载与恢复失效。
//
// 全部使用合成 DTO/数值与注入 loader，不触碰 Rust、数据库或真实账单。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const CurrencyInfo _cny = CurrencyInfo.cny;
const CurrencyInfo _usd = CurrencyInfo(
  id: 1,
  code: 'USD',
  symbol: r'$',
  decimals: 2,
);
const CurrencyInfo _jpy = CurrencyInfo(
  id: 3,
  code: 'JPY',
  symbol: 'JP¥',
  decimals: 0,
);
const CurrencyInfo _eur = CurrencyInfo(
  id: 2,
  code: 'EUR',
  symbol: '€',
  decimals: 2,
);

DetailDto _detail({
  int detailType = 0,
  int amountCents = 3700,
  String sign = '-',
  int currencyAmountCents = 0,
  int currencyId = 0,
}) => DetailDto(
  id: 1,
  detailType: detailType,
  timeMs: 0,
  amountCents: amountCents,
  sign: sign,
  categoryName: '',
  accountName: '',
  remark: '',
  groupId: 0,
  categoryId: 0,
  accountId: 0,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: currencyAmountCents,
  currencyId: currencyId,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
  preferentialCents: 0,
  refundCents: 0,
  comboGroupId: 0,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
  dueDateMs: 0,
  photoCount: 0,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: '',
);

CurrencyDto _dto({
  required int id,
  required String code,
  String symbol = '',
  int decimals = 2,
  bool enabled = true,
  bool decimalsUnknown = false,
  bool isBase = false,
}) => CurrencyDto(
  id: id,
  code: code,
  name: code,
  rateX1000: 1000,
  isBase: isBase,
  symbol: symbol,
  decimals: decimals,
  decimalsUnknown: decimalsUnknown,
  enabled: enabled,
  auto: false,
  custom: false,
  rateE8: 100000000,
  rateSource: 'base',
  rateDate: '',
  rateUpdatedMs: 0,
);

AppInfo _info({
  int currencyId = 0,
  String displayCode = 'CNY',
  String displaySymbol = '¥',
  int displayDecimals = 2,
  int audit = 0,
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
  group('formatMoneyNumber', () {
    test('自出负号、千分位、0 无号', () {
      expect(formatMoneyNumber(12345), '123.45');
      expect(formatMoneyNumber(-1234), '-12.34');
      expect(formatMoneyNumber(-123456), '-1,234.56');
      expect(formatMoneyNumber(-7), '-0.07');
      expect(formatMoneyNumber(0), '0.00');
      // 旧 formatMoney 仍不输出负号（行为不动）。
      expect(formatMoney(-123456), '1,234.56');
    });

    test('0 位按 half-up 输出主单位整数且负号正确', () {
      expect(formatMoneyNumber(-12400, decimals: 0), '-124');
      expect(formatMoneyNumber(12400, decimals: 0), '124');
      expect(formatMoneyNumber(12350, decimals: 0), '124');
      expect(formatMoneyNumber(-12349, decimals: 0), '-123');
      expect(formatMoneyNumber(0, decimals: 0), '0');
    });
  });

  group('moneyNumberTextOf / MoneyText.explicitSign', () {
    test('显式符号覆盖：负号/正号/无号，0 恒无号', () {
      expect(moneyNumberTextOf(1234, explicitSign: '-'), '-12.34');
      expect(moneyNumberTextOf(1234, explicitSign: '+'), '+12.34');
      expect(moneyNumberTextOf(1234, explicitSign: ''), '12.34');
      expect(moneyNumberTextOf(0, explicitSign: '-'), '0.00');
      expect(moneyNumberTextOf(0, explicitSign: '+'), '0.00');
      expect(
        moneyNumberTextOf(1234, currency: _usd, explicitSign: '-'),
        '-12.34',
      );
      expect(
        moneyNumberTextOf(1234, kind: MoneyKind.neutral, explicitSign: '-'),
        '-12.34',
      );
      expect(
        moneyNumberTextOf(12400, currency: _jpy, explicitSign: '-'),
        '-124',
      );
      expect(moneyNumberTextOf(12400, currency: _jpy), '124');
      expect(moneyNumberTextOf(0, currency: _jpy, explicitSign: '-'), '0');
    });

    test('explicitSign 为 null 时走旧规则', () {
      expect(
        moneyNumberTextOf(
          1234,
          currency: _usd,
          kind: MoneyKind.expense,
          signed: true,
        ),
        '-12.34',
      );
      expect(
        moneyNumberTextOf(
          1234,
          currency: _usd,
          kind: MoneyKind.income,
          signed: true,
        ),
        '+12.34',
      );
      expect(
        moneyNumberTextOf(
          1234,
          currency: _usd,
          kind: MoneyKind.neutral,
          signed: true,
        ),
        '+12.34',
      );
      expect(moneyNumberTextOf(1234, currency: _usd), '12.34');
      expect(moneyNumberTextOf(-1234, currency: _usd), '-12.34');
      expect(
        moneyNumberTextOf(0, kind: MoneyKind.expense, signed: true),
        '0.00',
      );
    });

    test('MoneyText.text 恒输出纯数字（decimals 取 currency）', () {
      expect(MoneyText(12345, currency: _usd).text, '123.45');
      expect(MoneyText(1234, currency: _usd, explicitSign: '').text, '12.34');
      expect(MoneyText(1234, currency: _usd, explicitSign: '-').text, '-12.34');
      expect(MoneyText(1234, currency: _usd, explicitSign: '-').text, '-12.34');
      expect(MoneyText(1234, explicitSign: '-').text, '-12.34');
      expect(MoneyText(0, currency: _usd, explicitSign: '-').text, '0.00');
      expect(
        MoneyText(
          1234,
          kind: MoneyKind.expense,
          signed: true,
          currency: _usd,
        ).text,
        '-12.34',
      );
      expect(
        MoneyText(
          1234,
          kind: MoneyKind.income,
          signed: true,
          currency: _usd,
        ).text,
        '+12.34',
      );
      expect(MoneyText(12350, currency: _jpy).text, '124');
    });
  });

  group('detail 语义推导 helper', () {
    test('moneyKindForDetailType：0 支出 / 1 收入 / 其余中性', () {
      expect(moneyKindForDetailType(0), MoneyKind.expense);
      expect(moneyKindForDetailType(1), MoneyKind.income);
      expect(moneyKindForDetailType(2), MoneyKind.neutral);
      expect(moneyKindForDetailType(3), MoneyKind.neutral);
      expect(moneyKindForDetailType(4), MoneyKind.neutral);
    });

    test('explicitSignForDetailType：- / + 映射，其余空串', () {
      expect(explicitSignForDetailType('-'), '-');
      expect(explicitSignForDetailType('+'), '+');
      expect(explicitSignForDetailType('⇄'), '');
      expect(explicitSignForDetailType('←'), '');
      expect(explicitSignForDetailType(''), '');
    });

    test('旧外币明细只按主币 amountCents 单行纯数字展示（不读原币快照）', () {
      final detail = _detail(
        currencyId: 1,
        currencyAmountCents: 5000,
        amountCents: 3700,
        sign: '-',
        detailType: 0,
      );
      final text = moneyNumberTextOf(
        detail.amountCents.toInt(),
        currency: _cny,
        kind: moneyKindForDetailType(detail.detailType.toInt()),
        explicitSign: explicitSignForDetailType(detail.sign),
      );
      expect(text, '-37.00');
      expect(text, isNot(contains('50.00')));
      expect(text, isNot(contains('USD')));
      expect(text, isNot(contains(r'$')));
    });
  });

  group('currencyInfoFromDto 与 CurrencySession', () {
    test('DTO 映射保留停用币种与小数位', () {
      final info = currencyInfoFromDto(
        _dto(id: 2, code: 'EUR', symbol: '€', decimals: 2, enabled: false),
      );
      expect(info, _eur);
      expect(
        currencyInfoFromDto(
          _dto(id: 0, code: 'CNY', symbol: '¥', isBase: true),
        ),
        _cny,
      );
    });

    test('CurrencySession 相等性纳入目录与状态', () {
      const base = CurrencySession(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        catalogFailed: false,
      );
      const same = CurrencySession(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        catalogFailed: false,
      );
      expect(base, same);
      expect(base.hashCode, same.hashCode);
      expect(
        base ==
            const CurrencySession(
              currency: _cny,
              legacyAuditReadOnly: false,
              currencies: <int, CurrencyInfo>{1: _jpy},
              catalogReady: true,
              catalogFailed: false,
            ),
        isFalse,
      );
      expect(
        base ==
            const CurrencySession(
              currency: _cny,
              legacyAuditReadOnly: false,
              currencies: <int, CurrencyInfo>{1: _usd},
              catalogReady: false,
              catalogFailed: true,
            ),
        isFalse,
      );
    });

    test('默认初始与 reset 为未就绪空目录，构造不调用 loader', () {
      var calls = 0;
      final controller = CurrencySessionController(
        loadCurrencies: () async {
          calls++;
          return <CurrencyDto>[_dto(id: 0, code: 'CNY', symbol: '¥')];
        },
      );
      expect(calls, 0);
      expect(controller.value.catalogReady, isFalse);
      expect(controller.value.currencies, isEmpty);
      controller.reset();
      expect(controller.value, CurrencySession.defaults);
    });

    test('ensureCatalogLoaded 加载全量目录（含停用）并去重并发', () async {
      var calls = 0;
      final completer = Completer<List<CurrencyDto>>();
      final controller = CurrencySessionController(
        loadCurrencies: () {
          calls++;
          return completer.future;
        },
      );
      final first = controller.ensureCatalogLoaded();
      final second = controller.ensureCatalogLoaded();
      expect(calls, 1);
      completer.complete(<CurrencyDto>[
        _dto(id: 0, code: 'CNY', symbol: '¥', isBase: true),
        _dto(id: 1, code: 'USD', symbol: r'$'),
        _dto(id: 2, code: 'EUR', symbol: '€', enabled: false),
      ]);
      await Future.wait(<Future<void>>[first, second]);
      expect(calls, 1);
      expect(controller.value.catalogReady, isTrue);
      expect(controller.value.catalogFailed, isFalse);
      expect(controller.value.currencies.keys, containsAll(<int>[0, 1, 2]));
      expect(controller.value.currencies[2], _eur);
      // 已就绪且非 force：不再调用 loader。
      await controller.ensureCatalogLoaded();
      expect(calls, 1);
      // force：重新加载。
      await controller.ensureCatalogLoaded(force: true);
      expect(calls, 2);
    });

    test('加载失败标记 catalogFailed 不抛出，保留旧目录，可重试', () async {
      var shouldFail = false;
      var calls = 0;
      final controller = CurrencySessionController(
        loadCurrencies: () async {
          calls++;
          if (shouldFail) throw StateError('synthetic failure');
          return <CurrencyDto>[
            _dto(id: 0, code: 'CNY', symbol: '¥'),
            _dto(id: 1, code: 'USD', symbol: r'$'),
          ];
        },
      );
      shouldFail = true;
      await controller.ensureCatalogLoaded();
      expect(controller.value.catalogReady, isFalse);
      expect(controller.value.catalogFailed, isTrue);
      expect(controller.value.currencies, isEmpty);

      shouldFail = false;
      await controller.ensureCatalogLoaded();
      expect(controller.value.catalogReady, isTrue);
      expect(controller.value.catalogFailed, isFalse);
      expect(controller.value.currencies[1], _usd);

      // 已就绪后强制刷新失败：保留旧目录但置未就绪/失败态，可重试。
      shouldFail = true;
      await controller.ensureCatalogLoaded(force: true);
      expect(controller.value.catalogReady, isFalse);
      expect(controller.value.catalogFailed, isTrue);
      expect(controller.value.currencies[1], _usd);
      expect(calls, 3);
    });

    test('updateFromAppInfo 保留目录与状态', () async {
      final controller = CurrencySessionController(
        loadCurrencies: () async => <CurrencyDto>[
          _dto(id: 0, code: 'CNY', symbol: '¥'),
          _dto(id: 1, code: 'USD', symbol: r'$'),
        ],
      );
      await controller.ensureCatalogLoaded();
      controller.updateFromAppInfo(
        _info(currencyId: 1, displayCode: 'USD', displaySymbol: r'$', audit: 0),
      );
      expect(controller.value.currency, _usd);
      expect(controller.value.catalogReady, isTrue);
      expect(controller.value.currencies[1], _usd);
    });

    test('applyRestored 默认清空目录置未就绪，force 重载与丢弃旧请求', () async {
      final oldCompleter = Completer<List<CurrencyDto>>();
      final newCompleter = Completer<List<CurrencyDto>>();
      var calls = 0;
      final controller = CurrencySessionController(
        loadCurrencies: () {
          calls++;
          return calls == 1 ? oldCompleter.future : newCompleter.future;
        },
      );
      final stale = controller.ensureCatalogLoaded();
      expect(calls, 1);

      controller.applyRestored(
        _info(currencyId: 1, displayCode: 'USD', displaySymbol: r'$', audit: 0),
      );
      expect(controller.value.currency, _usd);
      expect(controller.value.currencies, isEmpty);
      expect(controller.value.catalogReady, isFalse);
      expect(controller.value.catalogFailed, isFalse);

      final fresh = controller.ensureCatalogLoaded(force: true);
      expect(calls, 2);

      // 旧库的在途请求先返回：不得把旧目录写成 ready。
      oldCompleter.complete(<CurrencyDto>[
        _dto(id: 7, code: 'OLD', symbol: 'O'),
      ]);
      await stale;
      expect(controller.value.currencies, isEmpty);
      expect(controller.value.catalogReady, isFalse);

      newCompleter.complete(<CurrencyDto>[
        _dto(id: 0, code: 'CNY', symbol: '¥'),
        _dto(id: 2, code: 'EUR', symbol: '€'),
      ]);
      await fresh;
      expect(controller.value.catalogReady, isTrue);
      expect(controller.value.currencies.containsKey(7), isFalse);
      expect(controller.value.currencies[2], _eur);
    });

    test('applyRestored(invalidateCatalog: false) 保留目录', () async {
      final controller = CurrencySessionController(
        loadCurrencies: () async => <CurrencyDto>[
          _dto(id: 1, code: 'USD', symbol: r'$'),
        ],
      );
      await controller.ensureCatalogLoaded();
      controller.applyRestored(
        _info(currencyId: 0, displayCode: 'CNY', audit: 0),
        invalidateCatalog: false,
      );
      expect(controller.value.currency, _cny);
      expect(controller.value.catalogReady, isTrue);
      expect(controller.value.currencies[1], _usd);
    });

    test('restoreCurrencySession 更新共享会话（合成 AppInfo）', () async {
      final previous = currencySessionController.value;
      addTearDown(currencySessionController.reset);
      await restoreCurrencySession(
        _info(currencyId: 1, displayCode: 'USD', displaySymbol: r'$', audit: 0),
      );
      expect(currencySessionController.value.currency, _usd);
      expect(currencySessionController.value.legacyAuditReadOnly, isFalse);
      expect(previous, isNotNull);
    });
  });

  group('l10n 新 key（3A-1）', () {
    test('中英文案齐全且符合约定', () {
      const zh = RstarStringsZh();
      const en = RstarStringsEn();
      expect(zh.currencyLoading, '加载币种…');
      expect(en.currencyLoading, 'Loading currency…');
      expect(zh.currencyLoadingSemantics, '正在加载币种');
      expect(en.currencyLoadingSemantics, 'Loading currency');
      expect(zh.currencyDisplayLoadFailed, '币种加载失败');
      expect(en.currencyDisplayLoadFailed, 'Failed to load currencies');
      expect(zh.currencyRetry, '重试');
      expect(en.currencyRetry, 'Retry');
      expect(zh.currencyConvertedSemantics('86.40', 'CNY'), '折合 86.40 CNY');
      expect(
        en.currencyConvertedSemantics('86.40', 'CNY'),
        'Equivalent to 86.40 CNY',
      );
      expect(zh.xxjzSheetCountText(1), '1 笔');
      expect(zh.xxjzSheetCountText(3), '3 笔');
      expect(en.xxjzSheetCountText(1), '1 entry');
      expect(en.xxjzSheetCountText(3), '3 entries');
      expect(zh.xxjzSheetResultLabel, '合计');
      expect(en.xxjzSheetResultLabel, 'Total');
      // 旧 key 原样保留。
      expect(zh.xxjzSheetCountAmount(2, '8.46'), '2 笔 · 8.46');
      expect(en.xxjzSheetResultAmount('113.46'), 'Total 113.46');
      // ADR-0083 新 key（中英成对）。
      expect(zh.singleCurrencyNoticeTitle, '提示');
      expect(en.singleCurrencyNoticeTitle, 'Notice');
      expect(zh.singleCurrencyNoticeBody, '虽然现在支持多个货币，但一个账本只能用一个货币');
      expect(
        en.singleCurrencyNoticeBody,
        'Although multiple currencies are supported, each ledger can use only one currency.',
      );
      expect(zh.singleCurrencyNoticeAction, '知道了');
      expect(en.singleCurrencyNoticeAction, 'Got it');
      expect(zh.legacyForeignTemplateHint, '旧外币模板，需重新保存');
      expect(
        en.legacyForeignTemplateHint,
        'Legacy foreign-currency template; save it again',
      );
      expect(zh.legacyForeignTemplateApplied, '旧外币模板的金额不再沿用，请按当前账本金额重新填写');
      expect(
        en.legacyForeignTemplateApplied,
        'Amount from a legacy foreign-currency template was not applied; enter it in the current ledger currency.',
      );
      expect(zh.reportCompareMixedCurrencyNotice, '所选账本口径不同，数字不可直接比较');
      expect(zh.reportCompareMixedCurrencyNotice, isNot(contains('币种')));
      expect(
        en.reportCompareMixedCurrencyNotice,
        'Selected books use different accounting bases; amounts are not directly comparable.',
      );
      expect(zh.reportCompareBooksHint, '选择账本后按各自口径分别展示（不跨账本相加）');
      expect(zh.reportCompareBooksHint, isNot(contains('币种')));
      expect(
        en.reportCompareBooksHint,
        'Choose books to display each on its own basis (not added across books).',
      );
    });
  });

  group('CurrencyScope 目录/状态透传', () {
    testWidgets('getter 读取新字段', (tester) async {
      late Map<int, CurrencyInfo>? seenCurrencies;
      late bool? seenReady;
      late bool? seenFailed;
      await tester.pumpWidget(
        CurrencyScope(
          currency: _usd,
          legacyAuditReadOnly: false,
          currencies: const <int, CurrencyInfo>{1: _usd},
          catalogReady: false,
          catalogFailed: true,
          child: Builder(
            builder: (BuildContext context) {
              seenCurrencies = CurrencyScope.maybeCurrenciesOf(context);
              seenReady = CurrencyScope.maybeCatalogReadyOf(context);
              seenFailed = CurrencyScope.maybeCatalogFailedOf(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(seenCurrencies, const <int, CurrencyInfo>{1: _usd});
      expect(seenReady, isFalse);
      expect(seenFailed, isTrue);
    });

    test('updateShouldNotify 比较目录与状态', () {
      const child = SizedBox.shrink();
      const oldScope = CurrencyScope(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        catalogFailed: false,
        child: child,
      );
      const same = CurrencyScope(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        catalogFailed: false,
        child: child,
      );
      const differentCurrencies = CurrencyScope(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _jpy},
        catalogReady: true,
        catalogFailed: false,
        child: child,
      );
      const notReady = CurrencyScope(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _usd},
        catalogReady: false,
        catalogFailed: false,
        child: child,
      );
      const failed = CurrencyScope(
        currency: _cny,
        legacyAuditReadOnly: false,
        currencies: <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        catalogFailed: true,
        child: child,
      );
      expect(same.updateShouldNotify(oldScope), isFalse);
      expect(differentCurrencies.updateShouldNotify(oldScope), isTrue);
      expect(notReady.updateShouldNotify(oldScope), isTrue);
      expect(failed.updateShouldNotify(oldScope), isTrue);
    });
  });
}
