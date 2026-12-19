// 3A-1 批 2a 组件回归（ADR-0083 纯数字收敛）：共享组件（DetailRow / DayGroupCard /
// StatTile / CoverCard）只显示数字、无币种胶囊/单位；Hero 胶囊仅首页 Hero 使用。
//
// 全部使用合成币种与合成 DTO，不触碰真实账单、数据库或原生库。

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/cover_card.dart';
import 'package:rstar_flutter/src/design/components/currency_pill.dart';
import 'package:rstar_flutter/src/design/components/day_group_card.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/components/stat_tile.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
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

DetailDto _detail({
  int id = 1,
  int detailType = 0,
  String sign = '-',
  int amountCents = 1234,
  int currencyId = 0,
  int currencyAmountCents = 0,
  String categoryName = 'Food',
  String accountName = 'Card',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: detailType,
  timeMs: DateTime(2026, 3, 15, 12, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: sign,
  categoryName: categoryName,
  accountName: accountName,
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: currencyAmountCents,
  currencyId: currencyId,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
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
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

Widget _host(
  Widget child, {
  CurrencyInfo currency = _cny,
  bool legacyAuditReadOnly = false,
  bool swapAmountColors = false,
  TextScaler? textScaler,
}) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: legacyAuditReadOnly,
  child: MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(swapAmountColors: swapAmountColors),
    builder: (BuildContext context, Widget? home) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: textScaler ?? TextScaler.noScaling),
      child: home ?? const SizedBox.shrink(),
    ),
    home: Scaffold(body: child),
  ),
);

Future<void> _setSurface(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

List<String> _allTexts(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
    .toList();

void main() {
  testWidgets('DetailRow 320dp+1.5x 长金额不溢出、无币种胶囊', (tester) async {
    await _setSurface(tester, const Size(320, 800));
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 320,
            child: DetailRow(
              avatar: const SizedBox(width: 24, height: 24),
              title: 'A very long synthetic category title for narrow layout',
              subtitle: '10:31 · synthetic merchant · synthetic account',
              amountCents: 123456789012,
              amountKind: MoneyKind.income,
              signed: true,
              currency: _usd,
              trailing: const Icon(Icons.autorenew, size: 16),
            ),
          ),
        ),
        textScaler: const TextScaler.linear(1.5),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('+1,234,567,890.12'), findsOneWidget);
    expect(find.byType(CurrencyPill), findsNothing);
    expect(find.byType(CardCurrencyHeader), findsNothing);
    final iconRect = tester.getRect(find.byIcon(Icons.autorenew));
    expect(iconRect.right, lessThanOrEqualTo(320));
    final moneyTexts = tester.widgetList<MoneyText>(find.byType(MoneyText));
    expect(moneyTexts, isNotEmpty);
    final texts = _allTexts(tester);
    expect(
      texts.where(
        (t) =>
            t.contains('¥') ||
            t.contains(r'$') ||
            t.contains('USD') ||
            t.contains('CNY'),
      ),
      isEmpty,
    );
  });

  testWidgets('DetailRow 旧外币明细只显示主币 amountCents 单行纯数字', (tester) async {
    await _setSurface(tester, const Size(360, 800));
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 360,
          child: DetailRow(
            avatar: const SizedBox(width: 24, height: 24),
            title: 'Travel',
            subtitle: '10:31 · synthetic',
            amountCents: 8640,
            amountKind: MoneyKind.expense,
            signed: true,
            detail: _detail(
              detailType: 0,
              sign: '-',
              amountCents: 8640,
              currencyId: 3,
              currencyAmountCents: 12400,
              categoryName: 'Travel',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    // 主币 amountCents（86.40）单行；不读原币 currencyAmountCents（12400 → 124）。
    expect(find.text('-86.40'), findsOneWidget);
    expect(find.text('-124'), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
    expect(find.byType(CurrencyPill), findsNothing);
    final texts = _allTexts(tester);
    expect(
      texts.where(
        (t) =>
            t.contains('¥') ||
            t.contains(r'$') ||
            t.contains('JPY') ||
            t.contains('CNY'),
      ),
      isEmpty,
    );
    final money = tester.widget<MoneyText>(find.byType(MoneyText));
    expect(money.kind, MoneyKind.expense);
    expect(money.explicitSign, '-');
  });

  testWidgets('DetailRow 由 detailType/sign 推导语义与符号；0 位按 scope 格式化', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        Column(
          children: <Widget>[
            DetailRow(
              title: 'Income',
              amountCents: 8800,
              signed: false,
              detail: _detail(detailType: 1, sign: '+', amountCents: 8800),
            ),
            DetailRow(
              title: 'Transfer',
              amountCents: 8800,
              detail: _detail(detailType: 2, sign: '⇄', amountCents: 8800),
            ),
            DetailRow(
              title: 'Zero',
              amountCents: 0,
              detail: _detail(detailType: 0, sign: '-', amountCents: 0),
            ),
            DetailRow(
              title: 'JPY',
              amountCents: 12350,
              signed: false,
              currency: _jpy,
            ),
          ],
        ),
        currency: _usd,
      ),
    );
    await tester.pump();
    expect(find.text('+88.00'), findsOneWidget);
    expect(find.text('88.00'), findsOneWidget);
    expect(find.text('0.00'), findsOneWidget);
    expect(find.text('124'), findsOneWidget);
    final moneyWidgets = tester.widgetList<MoneyText>(find.byType(MoneyText));
    expect(moneyWidgets.map((m) => m.kind).toList(), <MoneyKind>[
      MoneyKind.income,
      MoneyKind.neutral,
      MoneyKind.expense,
      MoneyKind.neutral,
    ]);
  });

  testWidgets('DetailRow 借贷/系统行保留调用方 amountKind（按 sign 保持收支配色）', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        Column(
          children: <Widget>[
            DetailRow(
              title: 'Loan in',
              amountCents: 8800,
              amountKind: MoneyKind.income,
              detail: _detail(detailType: 3, sign: '+', amountCents: 8800),
            ),
            DetailRow(
              title: 'Loan out',
              amountCents: 7700,
              amountKind: MoneyKind.expense,
              detail: _detail(detailType: 3, sign: '-', amountCents: 7700),
            ),
            DetailRow(
              title: 'System in',
              amountCents: 6600,
              amountKind: MoneyKind.income,
              detail: _detail(detailType: 4, sign: '+', amountCents: 6600),
            ),
            DetailRow(
              title: 'System out',
              amountCents: 5500,
              amountKind: MoneyKind.expense,
              detail: _detail(detailType: 4, sign: '-', amountCents: 5500),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    final moneyWidgets = tester.widgetList<MoneyText>(find.byType(MoneyText));
    expect(moneyWidgets.map((m) => m.kind).toList(), <MoneyKind>[
      MoneyKind.income,
      MoneyKind.expense,
      MoneyKind.income,
      MoneyKind.expense,
    ]);
    expect(find.text('+88.00'), findsOneWidget);
    expect(find.text('-77.00'), findsOneWidget);
    expect(find.text('+66.00'), findsOneWidget);
    expect(find.text('-55.00'), findsOneWidget);
  });

  testWidgets('DetailRow 颜色两态：swapAmountColors true/false 跟随 Tokens', (
    tester,
  ) async {
    for (final swap in <bool>[false, true]) {
      await tester.pumpWidget(
        _host(
          const Column(
            children: <Widget>[
              DetailRow(
                title: 'Expense',
                amountCents: 1234,
                amountKind: MoneyKind.expense,
                signed: true,
              ),
              DetailRow(
                title: 'Income',
                amountCents: 1234,
                amountKind: MoneyKind.income,
                signed: true,
              ),
            ],
          ),
          swapAmountColors: swap,
        ),
      );
      await tester.pumpAndSettle();
      final expectedExpense = swap ? Tokens.incomeLight : Tokens.expenseLight;
      final expectedIncome = swap ? Tokens.expenseLight : Tokens.incomeLight;
      final expenseText = tester.widget<Text>(find.text('-12.34'));
      final incomeText = tester.widget<Text>(find.text('+12.34'));
      final blockContext = tester.element(find.byType(DetailRow).first);
      expect(
        Tokens.expenseOf(blockContext),
        expectedExpense,
        reason: 'swap=$swap',
      );
      expect(
        Tokens.incomeOf(blockContext),
        expectedIncome,
        reason: 'swap=$swap',
      );
      expect(expenseText.style!.color, expectedExpense, reason: 'swap=$swap');
      expect(incomeText.style!.color, expectedIncome, reason: 'swap=$swap');
    }
  });

  testWidgets('DayGroupCard 320dp+1.5x 长金额：无胶囊、语义合并无 code、trailing 在最右', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await _setSurface(tester, const Size(320, 800));
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 320,
          child: DayGroupCard(
            dateLabel: '03-15 Sun',
            incomeCents: 1234567890,
            expenseCents: 987654321,
            trailing: const Icon(Icons.more_horiz, size: 16),
            children: const <Widget>[
              SizedBox(height: 48, child: Center(child: Text('row'))),
            ],
          ),
        ),
        currency: _usd,
        textScaler: const TextScaler.linear(1.5),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(CurrencyPill), findsNothing);
    expect(find.text('12,345,678.90'), findsOneWidget);
    expect(find.text('9,876,543.21'), findsOneWidget);
    final cardRect = tester.getRect(find.byType(DayGroupCard));
    final trailingRect = tester.getRect(find.byIcon(Icons.more_horiz));
    expect(
      (trailingRect.right - (cardRect.right - Tokens.s16)).abs(),
      lessThanOrEqualTo(1.0),
    );
    final dateParagraph = tester.renderObject<RenderParagraph>(
      find.text('03-15 Sun'),
    );
    expect(dateParagraph.didExceedMaxLines, isFalse);

    final merged = find.bySemanticsLabel('Inc 12,345,678.90 Exp 9,876,543.21');
    expect(merged, findsOneWidget);
    final texts = _allTexts(tester);
    expect(texts.where((t) => t.contains(r'$') || t.contains('USD')), isEmpty);
    handle.dispose();
  });

  testWidgets('DayGroupCard 393dp 短金额：无胶囊、有 trailing 贴右且日期不截断', (tester) async {
    await _setSurface(tester, const Size(393, 800));
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 393,
          child: DayGroupCard(
            dateLabel: '03-15 Sun',
            incomeCents: 0,
            expenseCents: 0,
            children: const <Widget>[
              SizedBox(height: 48, child: Center(child: Text('row'))),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(CurrencyPill), findsNothing);
    expect(
      tester
          .renderObject<RenderParagraph>(find.text('03-15 Sun'))
          .didExceedMaxLines,
      isFalse,
    );

    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 393,
          child: DayGroupCard(
            dateLabel: '03-15 Sun',
            incomeCents: 0,
            expenseCents: 0,
            trailing: const Icon(Icons.more_horiz, size: 16),
            children: const <Widget>[
              SizedBox(height: 48, child: Center(child: Text('row'))),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final cardRect = tester.getRect(find.byType(DayGroupCard));
    final trailingRect = tester.getRect(find.byIcon(Icons.more_horiz));
    expect(
      (trailingRect.right - (cardRect.right - Tokens.s16)).abs(),
      lessThanOrEqualTo(1.0),
    );
    expect(
      tester
          .renderObject<RenderParagraph>(find.text('03-15 Sun'))
          .didExceedMaxLines,
      isFalse,
    );
  });

  testWidgets('DayGroupCard 320dp 常规/1.5x 短金额：无胶囊、日期不截断、0 位生效', (tester) async {
    await _setSurface(tester, const Size(320, 800));
    for (final scale in <double>[1.0, 1.5]) {
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: DayGroupCard(
              dateLabel: '03-15 Sun',
              incomeCents: 12350,
              expenseCents: 0,
              children: const <Widget>[
                SizedBox(height: 48, child: Center(child: Text('row'))),
              ],
            ),
          ),
          currency: _jpy,
          textScaler: TextScaler.linear(scale),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'scale=$scale');
      expect(find.byType(CurrencyPill), findsNothing);
      expect(find.text('124'), findsOneWidget, reason: 'scale=$scale');
      expect(
        tester
            .renderObject<RenderParagraph>(find.text('03-15 Sun'))
            .didExceedMaxLines,
        isFalse,
        reason: 'scale=$scale',
      );
    }
  });

  testWidgets('StatTile 不画胶囊且无单位；CoverCard 卡头无胶囊/仅纯数字', (tester) async {
    await _setSurface(tester, const Size(360, 800));
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 360,
          child: Column(
            children: const <Widget>[
              StatTile(
                label: 'Expense',
                valueCents: 123456,
                kind: MoneyKind.expense,
                signed: true,
              ),
              CoverCard(
                balanceCents: 123456,
                incomeCents: 880000,
                expenseCents: 66700,
                balanceLabel: 'Balance',
                incomeLabel: 'Income',
                expenseLabel: 'Expense',
              ),
            ],
          ),
        ),
        currency: _usd,
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    final statTile = find.byType(StatTile);
    expect(
      find.descendant(of: statTile, matching: find.byType(CurrencyPill)),
      findsNothing,
    );
    expect(
      find.descendant(of: statTile, matching: find.text('-1,234.56')),
      findsOneWidget,
    );

    final cover = find.byType(CoverCard);
    expect(
      find.descendant(of: cover, matching: find.byType(CurrencyPill)),
      findsNothing,
    );
    expect(
      find.descendant(of: cover, matching: find.byType(CardCurrencyHeader)),
      findsNothing,
    );
    expect(
      find.descendant(of: cover, matching: find.text('Balance')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cover, matching: find.text('1,234.56')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cover, matching: find.text('8,800.00')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cover, matching: find.text('667.00')),
      findsOneWidget,
    );
    final texts = _allTexts(tester);
    expect(
      texts.where(
        (t) =>
            t.contains('¥') ||
            t.contains(r'$') ||
            t.contains('USD') ||
            t.contains('CNY'),
      ),
      isEmpty,
    );
  });

  testWidgets('CardCurrencyHeader 320dp 长标签省略、顺序 [标签, pill, action] 且可点击', (
    tester,
  ) async {
    await _setSurface(tester, const Size(320, 800));
    var tapped = 0;
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 320,
          child: CardCurrencyHeader(
            label:
                'a very long synthetic card header label that must ellipsize',
            code: 'CNY',
            action: IconButton(
              onPressed: () => tapped++,
              icon: const Icon(Icons.visibility_outlined),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final labelRect = tester.getRect(find.textContaining('a very long'));
    final pillRect = tester.getRect(find.byType(CurrencyPill));
    final actionRect = tester.getRect(find.byType(IconButton));
    expect(labelRect.left, lessThan(pillRect.left));
    expect(pillRect.right, lessThanOrEqualTo(actionRect.left + 0.01));
    expect(
      tester.widget<Text>(find.textContaining('a very long')).overflow,
      TextOverflow.ellipsis,
    );
    final pill = tester.widget<CurrencyPill>(find.byType(CurrencyPill));
    expect(pill.tier, CurrencyPillTier.balance);
    await tester.tap(find.byType(IconButton));
    expect(tapped, 1);
  });

  testWidgets('Hero 唯一胶囊：CardCurrencyHeader + CurrencyPill balance 档', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const SizedBox(
          width: 320,
          child: CardCurrencyHeader(
            label: 'Balance',
            code: 'CNY',
            tier: CurrencyPillTier.balance,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CardCurrencyHeader), findsOneWidget);
    expect(find.byType(CurrencyPill), findsOneWidget);
    final pill = tester.widget<CurrencyPill>(find.byType(CurrencyPill));
    expect(pill.code, 'CNY');
    expect(pill.tier, CurrencyPillTier.balance);
    expect(find.text('CNY'), findsOneWidget);
  });
}
