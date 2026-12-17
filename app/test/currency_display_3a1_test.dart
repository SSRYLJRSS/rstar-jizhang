// 3A-1 纯逻辑与目录/会话回归：解析真值表、数值/符号格式、目录加载与恢复失效。
//
// 全部使用合成 DTO/数值与注入 loader，不触碰 Rust、数据库或真实账单。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/currency_display.dart';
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

    test('MoneyText.text 默认单位不变，explicitSign 组合 unit', () {
      expect(MoneyText(12345, currency: _usd).text, r'123.45 $ USD');
      expect(
        MoneyText(1234, currency: _usd, explicitSign: '').text,
        r'12.34 $ USD',
      );
      expect(
        MoneyText(1234, currency: _usd, explicitSign: '-').text,
        r'-12.34 $ USD',
      );
      expect(
        MoneyText(
          1234,
          currency: _usd,
          explicitSign: '-',
          showUnit: false,
        ).text,
        '-12.34',
      );
      expect(MoneyText(1234, explicitSign: '-').text, '-12.34');
      expect(
        MoneyText(0, currency: _usd, explicitSign: '-').text,
        r'0.00 $ USD',
      );
      expect(
        MoneyText(
          1234,
          kind: MoneyKind.expense,
          signed: true,
          currency: _usd,
        ).text,
        r'-12.34 $ USD',
      );
    });
  });

  group('resolveDetailAmount 真值表', () {
    test('legacyAuditReadOnly 优先：单行主币、保留只读', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 1,
          currencyAmountCents: 5000,
          amountCents: 3700,
          detailType: 0,
          sign: '-',
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{1: _usd},
        catalogReady: false,
        legacyAuditReadOnly: true,
      );
      expect(resolved.state, CurrencyResolutionState.ready);
      expect(resolved.primaryCents, 3700);
      expect(resolved.primaryCurrency, _cny);
      expect(resolved.hasConversion, isFalse);
      expect(resolved.explicitSign, '-');
      expect(resolved.kind, MoneyKind.expense);
    });

    test('currencyId==0 主币直记单行，不依赖目录', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 0,
          amountCents: 1234,
          sign: '+',
          detailType: 1,
        ),
        displayCurrency: _usd,
        catalog: const <int, CurrencyInfo>{},
        catalogReady: false,
        legacyAuditReadOnly: false,
      );
      expect(resolved.state, CurrencyResolutionState.ready);
      expect(resolved.primaryCents, 1234);
      expect(resolved.primaryCurrency, _usd);
      expect(resolved.hasConversion, isFalse);
      expect(resolved.kind, MoneyKind.income);
      expect(resolved.explicitSign, '+');
    });

    test(
      'currencyId!=0 且 currencyAmountCents==0 立刻 fallbackMain（未就绪也不 pending）',
      () {
        for (final ready in <bool>[false, true]) {
          final resolved = resolveDetailAmount(
            detail: _detail(
              currencyId: 6,
              currencyAmountCents: 0,
              amountCents: 8800,
              sign: '-',
              detailType: 0,
            ),
            displayCurrency: _cny,
            catalog: const <int, CurrencyInfo>{1: _usd},
            catalogReady: ready,
            legacyAuditReadOnly: false,
          );
          expect(resolved.state, CurrencyResolutionState.fallbackMain);
          expect(resolved.primaryCents, 8800);
          expect(resolved.primaryCurrency, _cny);
          expect(resolved.convertedCents, isNull);
          expect(resolved.kind, MoneyKind.expense);
        }
      },
    );

    test('外币候选目录未就绪 → pending，不猜不回落', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 1,
          currencyAmountCents: 5000,
          amountCents: 3700,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{1: _usd},
        catalogReady: false,
        legacyAuditReadOnly: false,
      );
      expect(resolved.state, CurrencyResolutionState.pending);
      expect(resolved.hasConversion, isFalse);
    });

    test('目录就绪：原币主行 + 折算行（无号、绝对值）', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 1,
          currencyAmountCents: 1200,
          amountCents: 8640,
          sign: '-',
          detailType: 0,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );
      expect(resolved.state, CurrencyResolutionState.ready);
      expect(resolved.primaryCents, 1200);
      expect(resolved.primaryCurrency, _usd);
      expect(resolved.convertedCents, 8640);
      expect(resolved.convertedCurrency, _cny);
      expect(resolved.explicitSign, '-');
      expect(resolved.kind, MoneyKind.expense);
    });

    test('折算恒取绝对值，与主行/负数原值无关', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 1,
          currencyAmountCents: 5000,
          amountCents: -3700,
          sign: '+',
          detailType: 1,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );
      expect(resolved.primaryCents, 5000);
      expect(resolved.convertedCents, 3700);
      expect(resolved.kind, MoneyKind.income);
      expect(resolved.explicitSign, '+');
    });

    test('同 code 不同 id → 单行主币（比较 code 不比较 id）', () {
      const sameCodeCny = CurrencyInfo(
        id: 7,
        code: 'CNY',
        symbol: '¥',
        decimals: 2,
      );
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 7,
          currencyAmountCents: 5000,
          amountCents: 5000,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{7: sameCodeCny},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );
      expect(resolved.state, CurrencyResolutionState.ready);
      expect(resolved.primaryCents, 5000);
      expect(resolved.primaryCurrency, _cny);
      expect(resolved.hasConversion, isFalse);
    });

    test('目录缺该币种 → fallbackMain 单行主币', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 42,
          currencyAmountCents: 5000,
          amountCents: 3700,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{1: _usd},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );
      expect(resolved.state, CurrencyResolutionState.fallbackMain);
      expect(resolved.primaryCents, 3700);
      expect(resolved.primaryCurrency, _cny);
      expect(resolved.hasConversion, isFalse);
    });

    test('0 位币种与停用/decimalsUnknown 目录项仍解析', () {
      final resolved = resolveDetailAmount(
        detail: _detail(
          currencyId: 3,
          currencyAmountCents: 12400,
          amountCents: 5830,
          sign: '-',
          detailType: 0,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{3: _jpy},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );
      expect(resolved.state, CurrencyResolutionState.ready);
      expect(resolved.primaryCurrency.decimals, 0);
      expect(resolved.primaryCents, 12400);
      expect(resolved.convertedCents, 5830);
      expect(formatMoneyNumber(resolved.primaryCents, decimals: 0), '124');
      expect(formatMoneyNumber(resolved.convertedCents!), '58.30');

      final unknownDto = _dto(
        id: 8,
        code: 'XAU',
        decimals: 2,
        enabled: false,
        decimalsUnknown: true,
      );
      final info = currencyInfoFromDto(unknownDto);
      expect(info.code, 'XAU');
      expect(info.decimals, 2);
      final fromCatalog = resolveDetailAmount(
        detail: _detail(
          currencyId: 8,
          currencyAmountCents: 100,
          amountCents: 720,
        ),
        displayCurrency: _cny,
        catalog: <int, CurrencyInfo>{8: info},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );
      expect(fromCatalog.primaryCurrency.code, 'XAU');
      expect(fromCatalog.convertedCents, 720);
    });

    test('符号/语义色映射：- / + / ⇄ / 借贷箭头 / 空 / 0 值', () {
      CurrencyResolution run(
        String sign, {
        int detailType = 0,
        int currencyAmountCents = 0,
        int amountCents = 1234,
      }) => resolveDetailAmount(
        detail: _detail(
          detailType: detailType,
          sign: sign,
          currencyId: 0,
          amountCents: amountCents,
          currencyAmountCents: currencyAmountCents,
        ),
        displayCurrency: _cny,
        catalog: const <int, CurrencyInfo>{},
        catalogReady: true,
        legacyAuditReadOnly: false,
      );

      final expense = run('-', detailType: 0);
      expect(expense.kind, MoneyKind.expense);
      expect(expense.explicitSign, '-');
      expect(
        moneyNumberTextOf(
          expense.primaryCents,
          currency: expense.primaryCurrency,
          explicitSign: expense.explicitSign,
        ),
        '-12.34',
      );

      final income = run('+', detailType: 1);
      expect(income.kind, MoneyKind.income);
      expect(income.explicitSign, '+');
      expect(
        moneyNumberTextOf(
          income.primaryCents,
          currency: income.primaryCurrency,
          explicitSign: income.explicitSign,
        ),
        '+12.34',
      );

      final transfer = run('⇄', detailType: 2);
      expect(transfer.kind, MoneyKind.neutral);
      expect(transfer.explicitSign, '');
      expect(
        moneyNumberTextOf(
          transfer.primaryCents,
          currency: transfer.primaryCurrency,
          explicitSign: transfer.explicitSign,
        ),
        '12.34',
      );

      final loan = run('←', detailType: 3);
      expect(loan.kind, MoneyKind.neutral);
      expect(loan.explicitSign, '');

      final system = run('', detailType: 4);
      expect(system.kind, MoneyKind.neutral);
      expect(system.explicitSign, '');

      final zero = run('-', detailType: 0, amountCents: 0);
      expect(
        moneyNumberTextOf(
          zero.primaryCents,
          currency: zero.primaryCurrency,
          explicitSign: zero.explicitSign,
        ),
        '0.00',
      );

      final neutralNegative = run('-', detailType: 2);
      expect(neutralNegative.kind, MoneyKind.neutral);
      expect(
        moneyNumberTextOf(
          neutralNegative.primaryCents,
          currency: neutralNegative.primaryCurrency,
          explicitSign: neutralNegative.explicitSign,
          kind: neutralNegative.kind,
        ),
        '-12.34',
      );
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
