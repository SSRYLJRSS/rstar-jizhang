// 多币种 C5 widget 回归：MoneyText、DetailRow、KeyPad、Recycle、Search 筛选金额区间。
//
// 全部使用合成 DTO 与固定币种 scope，不触碰 Rust、数据库或真实账单。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/currency_amount_block.dart';
import 'package:rstar_flutter/src/design/components/currency_pill.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/recycle_page.dart';
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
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
  symbol: 'JP¥',
  decimals: 0,
);

Widget _host(
  Widget child, {
  CurrencyInfo currency = CurrencyInfo.cny,
  bool legacyAuditReadOnly = false,
  Locale locale = const Locale('en'),
  TextScaler? textScaler,
}) {
  return CurrencyScope(
    currency: currency,
    legacyAuditReadOnly: legacyAuditReadOnly,
    child: MaterialApp(
      locale: locale,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      theme: buildLightTheme(),
      builder: (BuildContext context, Widget? home) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: textScaler ?? TextScaler.noScaling),
        child: home ?? const SizedBox.shrink(),
      ),
      home: Scaffold(body: child),
    ),
  );
}

SearchFilterDto _emptyFilter({int minCents = 0, int maxCents = 0}) =>
    SearchFilterDto(
      minCents: minCents,
      maxCents: maxCents,
      startMs: 0,
      endMs: 0,
      groupId: 0,
      categoryId: 0,
      accountId: 0,
      currencyId: -1,
      bxState: -1,
      hasPhoto: false,
      hasRefund: false,
      hasPreferential: false,
      notIncludeOnly: false,
      sortByAmount: 0,
    );

class _ScopeProbe extends StatelessWidget {
  const _ScopeProbe();

  @override
  Widget build(BuildContext context) {
    final scope = CurrencyScope.maybeOf(context);
    return Text(
      '${CurrencyScope.currencyOf(context).code}|'
      '${CurrencyScope.legacyAuditReadOnlyOf(context)}|'
      '${scope == null}',
    );
  }
}

void main() {
  testWidgets('MoneyText 读取 CNY 作用域：数值 + 单位 + FittedBox', (tester) async {
    await tester.pumpWidget(
      _host(const SizedBox(width: 220, child: MoneyText(123456))),
    );
    expect(find.text('1,234.56 ¥ CNY'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('1,234.56 ¥ CNY'),
        matching: find.byType(FittedBox),
      ),
      findsOneWidget,
    );
  });

  testWidgets('MoneyText 作用域 USD 与显式 0 位币种覆盖', (tester) async {
    await tester.pumpWidget(
      _host(
        const Column(
          children: <Widget>[
            SizedBox(width: 220, child: MoneyText(123456)),
            SizedBox(width: 220, child: MoneyText(123456, currency: _jpy)),
          ],
        ),
        currency: _usd,
      ),
    );
    expect(find.text(r'1,234.56 $ USD'), findsOneWidget);
    expect(find.text('1,235 JP¥ JPY'), findsOneWidget);
  });

  testWidgets('MoneyText showUnit=false 与零值按 decimals 输出', (tester) async {
    await tester.pumpWidget(
      _host(
        const Column(
          children: <Widget>[
            SizedBox(width: 220, child: MoneyText(12345, showUnit: false)),
            SizedBox(width: 220, child: MoneyText(0)),
            SizedBox(width: 220, child: MoneyText(0, currency: _jpy)),
            SizedBox(
              width: 220,
              child: MoneyText(0, currency: _jpy, showUnit: false),
            ),
          ],
        ),
        currency: _usd,
      ),
    );
    expect(find.text('123.45'), findsOneWidget);
    expect(find.text(r'0.00 $ USD'), findsOneWidget);
    expect(find.text('0 JP¥ JPY'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);
  });

  testWidgets('MoneyText signed 负号在前、单位在后且 0 不带号', (tester) async {
    await tester.pumpWidget(
      _host(
        const Column(
          children: <Widget>[
            SizedBox(
              width: 220,
              child: MoneyText(1234, kind: MoneyKind.expense, signed: true),
            ),
            SizedBox(
              width: 220,
              child: MoneyText(1234, kind: MoneyKind.income, signed: true),
            ),
            SizedBox(
              width: 220,
              child: MoneyText(0, kind: MoneyKind.expense, signed: true),
            ),
          ],
        ),
        currency: _usd,
      ),
    );
    expect(find.text(r'-12.34 $ USD'), findsOneWidget);
    expect(find.text(r'+12.34 $ USD'), findsOneWidget);
    expect(find.text(r'0.00 $ USD'), findsOneWidget);
  });

  testWidgets('DetailRow 320dp 宽长标题不溢出且右列为数值 + USD 胶囊', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 320,
            child: DetailRow(
              avatar: const SizedBox(width: 24, height: 24),
              title: 'A very long synthetic category title for 320 width',
              subtitle: '10:31 · a very long synthetic merchant name',
              amountCents: 12345,
              amountKind: MoneyKind.expense,
              signed: true,
              amountMeta: 'synthetic long account name',
              currency: _usd,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('-123.45'), findsOneWidget);
    expect(find.byType(CurrencyAmountBlock), findsOneWidget);
    expect(find.byType(CurrencyPill), findsOneWidget);
    final pill = tester.widget<CurrencyPill>(find.byType(CurrencyPill));
    expect(pill.code, 'USD');
    expect(pill.tier, CurrencyPillTier.row);
    expect(
      find.ancestor(of: find.text('-123.45'), matching: find.byType(FittedBox)),
      findsWidgets,
    );
    expect(
      find.ancestor(
        of: find.byType(CurrencyPill),
        matching: find.byType(FittedBox),
      ),
      findsNothing,
    );
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
        .toList();
    expect(texts.where((t) => t.contains('¥') || t.contains(r'$')), isEmpty);
  });

  testWidgets('DetailRow 320dp 1.5x 字号不溢出且金额数值不省略、胶囊不缩放', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 320,
            child: DetailRow(
              avatar: const SizedBox(width: 24, height: 24),
              title: 'A very long synthetic category title for 1.5x scaling',
              subtitle: '10:31 · synthetic merchant',
              amountCents: 123456789,
              amountKind: MoneyKind.income,
              signed: true,
              currency: _usd,
            ),
          ),
        ),
        textScaler: const TextScaler.linear(1.5),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('+1,234,567.89'), findsOneWidget);
    expect(find.byType(CurrencyPill), findsOneWidget);
    expect(
      find.ancestor(
        of: find.byType(CurrencyPill),
        matching: find.byType(FittedBox),
      ),
      findsNothing,
    );
    final amountText = tester.widget<Text>(find.text('+1,234,567.89'));
    expect(amountText.overflow, isNot(TextOverflow.ellipsis));
  });

  testWidgets('KeyPad allowDecimal=false 时小数点键不可点', (tester) async {
    var dotCalls = 0;
    await tester.pumpWidget(
      _host(
        Center(
          child: SizedBox(
            width: 360,
            child: KeyPad(
              allowDecimal: false,
              onDigit: (_) {},
              onDot: () => dotCalls++,
              againLabel: 'again',
              saveLabel: 'save',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('.'), warnIfMissed: false);
    await tester.pump();
    expect(dotCalls, 0);
  });

  testWidgets('KeyPad allowDecimal=true 时小数点键回调生效', (tester) async {
    var dotCalls = 0;
    await tester.pumpWidget(
      _host(
        Center(
          child: SizedBox(
            width: 360,
            child: KeyPad(
              allowDecimal: true,
              onDigit: (_) {},
              onDot: () => dotCalls++,
              againLabel: 'again',
              saveLabel: 'save',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('.'));
    await tester.pump();
    expect(dotCalls, 1);
  });

  testWidgets('CurrencyScope 同时传递币种与旧非 RMB 只读标记', (tester) async {
    await tester.pumpWidget(
      _host(const _ScopeProbe(), currency: _jpy, legacyAuditReadOnly: true),
    );
    expect(find.text('JPY|true|false'), findsOneWidget);
  });

  testWidgets('回收站行金额追加当前有效单位并缩放不省略', (tester) async {
    const dto = RecycleDto(
      details: <RecycleRowDto>[
        RecycleRowDto(
          tab: 0,
          id: 7,
          title: 'Synthetic lunch',
          amountText: '-12.34',
          timeMs: 1764000000000,
          detailType: 0,
          remark: '',
          kind: 0,
          monthStart: 0,
          isPause: false,
          period: 0,
          imported: false,
        ),
      ],
      accounts: <RecycleRowDto>[],
      groups: <RecycleRowDto>[],
      categories: <RecycleRowDto>[],
      books: <RecycleRowDto>[],
      budgetGroups: <RecycleRowDto>[],
      budgets: <RecycleRowDto>[],
      cycles: <RecycleRowDto>[],
    );
    await tester.pumpWidget(
      _host(RecyclePage(loader: () async => dto), currency: _usd),
    );
    await tester.pumpAndSettle();
    expect(find.text(r'-12.34 $ USD'), findsOneWidget);
  });

  testWidgets('搜索筛选金额区间按目标账本有效币种（JPY 0 位）驱动', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const jpyBook = BookDto(
      id: 1,
      name: 'JPY Book',
      currencyId: 3,
      currencyCode: 'JPY',
      monthStart: 1,
      icon: '',
      isCurrent: true,
      displayCurrencyCode: 'JPY',
      displayCurrencySymbol: 'JP¥',
      displayCurrencyDecimals: 0,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
    );
    int? lastMin;
    await tester.pumpWidget(
      _host(
        SearchFilterPage(
          initial: SearchFilterResult(
            filter: _emptyFilter(minCents: 12350),
            bookId: 1,
            bookName: 'JPY Book',
          ),
          loadData: (bookId, bookName) async =>
              const SearchFilterData(books: <BookDto>[jpyBook]),
          loadCount: (bookId, filter) async {
            lastMin = filter.minCents;
            return 1;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    // 12350 分按 0 位 half-up 显示为不含单位的 124，币种由范围卡头胶囊承载。
    expect(find.text('124'), findsOneWidget);
    expect(find.byType(CurrencyPill), findsOneWidget);
    expect(tester.widget<CurrencyPill>(find.byType(CurrencyPill)).code, 'JPY');
    expect(find.text('124 JP¥ JPY'), findsNothing);

    await tester.tap(find.text('124'));
    await tester.pumpAndSettle();
    // 输入后缀保留旧的「符号 + 代码」格式。
    expect(find.text('JP¥ JPY'), findsOneWidget);
    final sheetField = find.byType(TextField).first;
    await tester.enterText(sheetField, '200');
    await tester.tap(find.widgetWithText(FilledButton, 'OK'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('200'), findsOneWidget);
    expect(lastMin, 20000);

    // 展开更多条件可见币种筛选保留原作者币种与金额区间说明。
    await tester.tap(find.text('More filters'));
    await tester.pumpAndSettle();
    expect(
      find.text(const RstarStringsEn().filterAmountRangeNote),
      findsOneWidget,
    );
    expect(find.text('Currency'), findsOneWidget);
  });

  testWidgets('搜索筛选金额区间拒绝负数输入（非负域）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    int? lastMin;
    await tester.pumpWidget(
      _host(
        SearchFilterPage(
          initial: SearchFilterResult(
            filter: SearchFilterDto(
              minCents: 0,
              maxCents: 0,
              startMs: 0,
              endMs: 0,
              groupId: 0,
              categoryId: 0,
              accountId: 0,
              currencyId: -1,
              bxState: -1,
              hasPhoto: false,
              hasRefund: false,
              hasPreferential: false,
              notIncludeOnly: false,
              sortByAmount: 0,
            ),
            bookId: 1,
            bookName: 'CNY Book',
          ),
          loadData: (bookId, bookName) async =>
              const SearchFilterData(books: <BookDto>[]),
          loadCount: (bookId, filter) async {
            lastMin = filter.minCents;
            return 1;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Min amount'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '-5');
    await tester.tap(find.widgetWithText(FilledButton, 'OK'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(lastMin, 0);
  });
}
