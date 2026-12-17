// 3A-1 批 2a 组件回归：切换后的共享组件（DetailRow / DayGroupCard / StatTile /
// CoverCard）的胶囊、无单位数字、折算对齐、颜色两态、基金语义与窄屏布局。
//
// 全部使用合成币种与合成 DTO，不触碰真实账单、数据库或原生库。

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/cover_card.dart';
import 'package:rstar_flutter/src/design/components/currency_amount_block.dart';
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
  Map<int, CurrencyInfo> currencies = const <int, CurrencyInfo>{},
  bool catalogReady = true,
  bool legacyAuditReadOnly = false,
  bool swapAmountColors = false,
  TextScaler? textScaler,
}) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: legacyAuditReadOnly,
  currencies: currencies,
  catalogReady: catalogReady,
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

void main() {
  testWidgets('CurrencyAmountBlock 无界 trailing 320dp+1.5x 长金额不溢出、胶囊不缩放', (
    tester,
  ) async {
    await _setSurface(tester, const Size(320, 800));
    await tester.pumpWidget(
      _host(
        Column(
          children: <Widget>[
            ListTile(
              title: const Text('bounded trailing'),
              trailing: const CurrencyAmountBlock(
                cents: 123456789012,
                currency: _usd,
                kind: MoneyKind.income,
                explicitSign: '+',
                maxWidth: 128,
              ),
            ),
            Row(
              children: const <Widget>[
                Expanded(child: Text('row tail')),
                CurrencyAmountBlock(
                  cents: 987654321098,
                  currency: _cny,
                  kind: MoneyKind.expense,
                  explicitSign: '-',
                ),
              ],
            ),
          ],
        ),
        textScaler: const TextScaler.linear(1.5),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('+1,234,567,890.12'), findsOneWidget);
    expect(find.text('-9,876,543,210.98'), findsOneWidget);
    final blocks = find.byType(CurrencyAmountBlock);
    expect(blocks, findsNWidgets(2));
    for (final element in blocks.evaluate()) {
      final size = element.size!;
      expect(size.width, lessThanOrEqualTo(128.0));
    }
    expect(
      find.ancestor(
        of: find.byType(CurrencyPill),
        matching: find.byType(FittedBox),
      ),
      findsNothing,
    );
  });

  testWidgets('DetailRow 318dp+1.5x 长金额不溢出，胶囊在 trailing 图标左侧', (tester) async {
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
    expect(find.byType(CurrencyPill), findsOneWidget);
    expect(
      find.ancestor(
        of: find.byType(CurrencyPill),
        matching: find.byType(FittedBox),
      ),
      findsNothing,
    );
    final pillRect = tester.getRect(find.byType(CurrencyPill));
    final iconRect = tester.getRect(find.byIcon(Icons.autorenew));
    expect(pillRect.right, lessThanOrEqualTo(iconRect.left));
    expect(iconRect.right, lessThanOrEqualTo(320));
  });

  testWidgets('DetailRow 外币两行折算：主行原币 + ≈ 折算 + 弱档胶囊且两行对齐', (tester) async {
    final handle = tester.ensureSemantics();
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
        currencies: const <int, CurrencyInfo>{3: _jpy},
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('-124'), findsOneWidget);
    expect(find.text('≈ 86.40'), findsOneWidget);
    expect(
      find.ancestor(of: find.text('≈ 86.40'), matching: find.byType(FittedBox)),
      findsWidgets,
    );

    final pills = tester
        .widgetList<CurrencyPill>(find.byType(CurrencyPill))
        .toList();
    expect(pills, hasLength(2));
    expect(pills[0].code, 'JPY');
    expect(pills[0].tier, CurrencyPillTier.row);
    expect(pills[0].muted, isFalse);
    expect(pills[1].code, 'CNY');
    expect(pills[1].tier, CurrencyPillTier.small);
    expect(pills[1].muted, isTrue);

    final mainMoney = find.descendant(
      of: find.byType(CurrencyAmountBlock),
      matching: find.byType(MoneyText),
    );
    expect(mainMoney, findsOneWidget);
    final mainRect = tester.getRect(mainMoney);
    final mainPillRect = tester.getRect(
      find.byWidgetPredicate((w) => w is CurrencyPill && !w.muted),
    );
    final convertedRect = tester.getRect(find.text('≈ 86.40'));
    final convertedPillRect = tester.getRect(
      find.byWidgetPredicate((w) => w is CurrencyPill && w.muted),
    );
    expect(
      (mainRect.center.dy - mainPillRect.center.dy).abs(),
      lessThanOrEqualTo(2.0),
    );
    expect(
      (convertedRect.center.dy - convertedPillRect.center.dy).abs(),
      lessThanOrEqualTo(2.0),
    );

    final convertedText = tester.widget<Text>(find.text('≈ 86.40'));
    final convertedContext = tester.element(find.text('≈ 86.40'));
    expect(convertedText.maxLines, 1);
    expect(convertedText.softWrap, isFalse);
    expect(convertedText.style!.color, Tokens.textTertiaryOf(convertedContext));

    final node = tester.getSemantics(find.byType(CurrencyAmountBlock));
    expect(node.label, '-124 JPY / Equivalent to 86.40 CNY');
    handle.dispose();
  });

  testWidgets('DetailRow 外币目录未就绪显示 pending 占位与语义', (tester) async {
    final handle = tester.ensureSemantics();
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
              amountCents: 8640,
              currencyId: 3,
              currencyAmountCents: 12400,
            ),
          ),
        ),
        catalogReady: false,
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Loading currency…'), findsOneWidget);
    expect(find.byType(CurrencyPill), findsNothing);
    expect(find.text('-86.40'), findsNothing);
    final node = tester.getSemantics(find.byType(CurrencyAmountBlock));
    expect(node.label, 'Loading currency');
    handle.dispose();
  });

  testWidgets('金额块颜色两态：swapAmountColors true/false 跟随 Tokens', (tester) async {
    for (final swap in <bool>[false, true]) {
      await tester.pumpWidget(
        _host(
          const Column(
            children: <Widget>[
              CurrencyAmountBlock(
                cents: 1234,
                currency: _usd,
                kind: MoneyKind.expense,
                explicitSign: '-',
                maxWidth: 160,
              ),
              CurrencyAmountBlock(
                cents: 1234,
                currency: _usd,
                kind: MoneyKind.income,
                explicitSign: '+',
                maxWidth: 160,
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
      final blockContext = tester.element(
        find.byType(CurrencyAmountBlock).first,
      );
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

  testWidgets(
    'DayGroupCard 320dp+1.5x 长金额：收/支共用一枚 small 胶囊、语义合并、trailing 在最右',
    (tester) async {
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
      expect(find.byType(CurrencyPill), findsOneWidget);
      final pill = tester.widget<CurrencyPill>(find.byType(CurrencyPill));
      expect(pill.code, 'USD');
      expect(pill.tier, CurrencyPillTier.small);
      expect(pill.muted, isFalse);
      expect(find.text('12,345,678.90'), findsOneWidget);
      expect(find.text('9,876,543.21'), findsOneWidget);
      final moneyTexts = tester.widgetList<MoneyText>(find.byType(MoneyText));
      expect(moneyTexts, isNotEmpty);
      expect(moneyTexts.every((m) => !m.showUnit), isTrue);
      final cardRect = tester.getRect(find.byType(DayGroupCard));
      final pillRect = tester.getRect(find.byType(CurrencyPill));
      final trailingRect = tester.getRect(find.byIcon(Icons.more_horiz));
      expect(pillRect.right, lessThanOrEqualTo(trailingRect.left));
      expect(
        (trailingRect.right - (cardRect.right - Tokens.s16)).abs(),
        lessThanOrEqualTo(1.0),
      );
      final dateParagraph = tester.renderObject<RenderParagraph>(
        find.text('03-15 Sun'),
      );
      expect(dateParagraph.didExceedMaxLines, isFalse);

      final merged = find.bySemanticsLabel(
        'Inc 12,345,678.90 Exp 9,876,543.21 USD',
      );
      expect(merged, findsOneWidget);
      handle.dispose();
    },
  );

  testWidgets('DayGroupCard 393dp 短金额：无 trailing 胶囊贴内右缘，有 trailing 贴右', (
    tester,
  ) async {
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
    var cardRect = tester.getRect(find.byType(DayGroupCard));
    var pillRect = tester.getRect(find.byType(CurrencyPill));
    expect(
      (pillRect.right - (cardRect.right - Tokens.s16)).abs(),
      lessThanOrEqualTo(1.0),
    );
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
    cardRect = tester.getRect(find.byType(DayGroupCard));
    pillRect = tester.getRect(find.byType(CurrencyPill));
    final trailingRect = tester.getRect(find.byIcon(Icons.more_horiz));
    expect(
      (trailingRect.right - (cardRect.right - Tokens.s16)).abs(),
      lessThanOrEqualTo(1.0),
    );
    expect(pillRect.right, lessThanOrEqualTo(trailingRect.left));
    expect(
      (trailingRect.left - pillRect.right - Tokens.s8).abs(),
      lessThanOrEqualTo(1.0),
    );
    expect(
      tester
          .renderObject<RenderParagraph>(find.text('03-15 Sun'))
          .didExceedMaxLines,
      isFalse,
    );
  });

  testWidgets('DayGroupCard 320dp 常规/1.5x 短金额：胶囊贴右、日期不截断', (tester) async {
    await _setSurface(tester, const Size(320, 800));
    for (final scale in <double>[1.0, 1.5]) {
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: DayGroupCard(
              dateLabel: '03-15 Sun',
              incomeCents: 0,
              expenseCents: 0,
              children: const <Widget>[
                SizedBox(height: 48, child: Center(child: Text('row'))),
              ],
            ),
          ),
          textScaler: TextScaler.linear(scale),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'scale=$scale');
      final cardRect = tester.getRect(find.byType(DayGroupCard));
      final pillRect = tester.getRect(find.byType(CurrencyPill));
      expect(
        (pillRect.right - (cardRect.right - Tokens.s16)).abs(),
        lessThanOrEqualTo(1.0),
        reason: 'scale=$scale',
      );
      expect(
        tester
            .renderObject<RenderParagraph>(find.text('03-15 Sun'))
            .didExceedMaxLines,
        isFalse,
        reason: 'scale=$scale',
      );
    }
  });

  testWidgets('CurrencyInlineAmount 有界窄宽 + 1.5x 长金额：数字缩放、胶囊不缩放', (
    tester,
  ) async {
    await _setSurface(tester, const Size(320, 800));
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 160,
            child: Align(
              alignment: Alignment.centerLeft,
              child: const CurrencyInlineAmount(
                123456789012,
                currency: _usd,
                kind: MoneyKind.expense,
                explicitSign: '-',
              ),
            ),
          ),
        ),
        textScaler: const TextScaler.linear(1.5),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('-1,234,567,890.12'), findsOneWidget);
    final pillRect = tester.getRect(find.byType(CurrencyPill));
    expect(pillRect.right, lessThanOrEqualTo(160.0));
    expect(
      find.ancestor(
        of: find.byType(CurrencyPill),
        matching: find.byType(FittedBox),
      ),
      findsNothing,
    );
    expect(
      tester
          .renderObject<RenderParagraph>(find.text('-1,234,567,890.12'))
          .didExceedMaxLines,
      isFalse,
    );
  });

  testWidgets('StatTile 不画胶囊且金额无单位；CoverCard 卡头一枚 balance 胶囊', (tester) async {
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
    final statMoney = tester.widget<MoneyText>(
      find.descendant(of: statTile, matching: find.byType(MoneyText)),
    );
    expect(statMoney.showUnit, isFalse);

    final cover = find.byType(CoverCard);
    expect(
      find.descendant(of: cover, matching: find.byType(CurrencyPill)),
      findsOneWidget,
    );
    final coverPill = tester.widget<CurrencyPill>(
      find.descendant(of: cover, matching: find.byType(CurrencyPill)),
    );
    expect(coverPill.code, 'USD');
    expect(coverPill.tier, CurrencyPillTier.balance);
    expect(
      find.descendant(of: cover, matching: find.text('1,234.56')),
      findsOneWidget,
    );
    final coverMoney = tester.widgetList<MoneyText>(
      find.descendant(of: cover, matching: find.byType(MoneyText)),
    );
    expect(coverMoney.every((m) => !m.showUnit), isTrue);
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
        .toList();
    expect(texts.where((t) => t.contains('¥') || t.contains(r'$')), isEmpty);
  });
}
