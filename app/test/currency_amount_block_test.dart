// 3A-1 金额块/行内金额/卡片头回归：有限宽度根、有界与无界父级、缩放不省略、
// 折算行格式与对齐、pending 占位与 l10n/语义、隐藏遮罩、MoneyText 数量。

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/currency_amount_block.dart';
import 'package:rstar_flutter/src/design/components/currency_pill.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';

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

Widget _host(
  Widget child, {
  ThemeData? theme,
  TextScaler? textScaler,
  Locale locale = const Locale('zh'),
}) => MaterialApp(
  theme: theme ?? buildLightTheme(),
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: Scaffold(body: Center(child: child)),
  builder: (BuildContext context, Widget? home) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: textScaler ?? TextScaler.noScaling),
    child: home ?? const SizedBox.shrink(),
  ),
);

Iterable<ConstrainedBox> _constrainedBoxes(WidgetTester tester) =>
    tester.widgetList<ConstrainedBox>(
      find.descendant(
        of: find.byType(CurrencyAmountBlock),
        matching: find.byType(ConstrainedBox),
      ),
    );

void _setSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  group('根节点与宽度预算', () {
    testWidgets('有界父级：根 ConstrainedBox 有限且长金额缩放不省略', (tester) async {
      _setSurface(tester, const Size(320, 800));
      await tester.pumpWidget(
        _host(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: Row(
                children: <Widget>[
                  const Expanded(
                    child: Text('a very long synthetic category title for row'),
                  ),
                  const SizedBox(width: Tokens.s8),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: 320 * 0.48),
                    child: const CurrencyAmountBlock(
                      cents: 123456789,
                      currency: _usd,
                      kind: MoneyKind.income,
                      explicitSign: '+',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byType(CurrencyAmountBlock),
          matching: find.text('+1,234,567.89'),
        ),
        findsOneWidget,
      );
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byType(CurrencyAmountBlock),
          matching: find.text('+1,234,567.89'),
        ),
      );
      expect(text.overflow, isNot(TextOverflow.ellipsis));
      expect(
        find.ancestor(
          of: find.text('+1,234,567.89'),
          matching: find.byType(FittedBox),
        ),
        findsWidgets,
      );
      // 胶囊不参与缩放（不在 FittedBox 内），宽度/高度保持档位下限。
      expect(
        find.ancestor(
          of: find.byType(CurrencyPill),
          matching: find.byType(FittedBox),
        ),
        findsNothing,
      );
      final pillSize = tester.getSize(find.byType(CurrencyPill));
      expect(pillSize.height, greaterThanOrEqualTo(Tokens.pillMinHeightRow));
      expect(pillSize.width, greaterThanOrEqualTo(Tokens.pillMinWidthRow));
      final boxes = _constrainedBoxes(tester);
      expect(
        boxes.any(
          (b) =>
              b.constraints.maxWidth.isFinite &&
              b.constraints.maxWidth <= 320 * 0.48 + 0.01,
        ),
        isTrue,
      );
      expect(
        tester.getSize(find.byType(CurrencyAmountBlock)).width,
        lessThanOrEqualTo(320 * 0.48 + 0.01),
      );
    });

    testWidgets('无界父级：GroupedListTile.trailing 不抛异常且受默认上限约束', (tester) async {
      _setSurface(tester, const Size(360, 800));
      final expectedMax = math.min(
        Tokens.trailingAmountMaxWidth,
        360 * Tokens.trailingAmountWidthFactor,
      );
      await tester.pumpWidget(
        _host(
          GroupedListTile(
            icon: Icons.receipt_long_outlined,
            title: '合成标题',
            trailing: const CurrencyAmountBlock(
              cents: 123456789,
              currency: _usd,
              kind: MoneyKind.expense,
              explicitSign: '-',
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final blockSize = tester.getSize(find.byType(CurrencyAmountBlock));
      expect(blockSize.width, lessThanOrEqualTo(expectedMax + 0.01));
      expect(
        _constrainedBoxes(tester).any(
          (b) =>
              b.constraints.maxWidth.isFinite &&
              (b.constraints.maxWidth - expectedMax).abs() < 0.01,
        ),
        isTrue,
      );
      expect(find.text('-1,234,567.89'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.byType(CurrencyPill),
          matching: find.byType(FittedBox),
        ),
        findsNothing,
      );
    });

    testWidgets('无界父级：ListTile.trailing 与普通 Row 尾部均安全', (tester) async {
      _setSurface(tester, const Size(360, 800));
      await tester.pumpWidget(
        _host(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: const <Widget>[
              ListTile(
                title: Text('合成行'),
                trailing: CurrencyAmountBlock(cents: 12345, currency: _usd),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text('标签'),
                  CurrencyAmountBlock(cents: 12345, currency: _cny),
                ],
              ),
            ],
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(CurrencyAmountBlock), findsNWidgets(2));
      for (final element in find.byType(CurrencyAmountBlock).evaluate()) {
        final size = tester.getSize(find.byWidget(element.widget));
        expect(size.width, lessThanOrEqualTo(160 + 0.01));
      }
    });

    testWidgets('textScale 1.5 下按实际胶囊宽度让出空间且不溢出', (tester) async {
      _setSurface(tester, const Size(320, 800));

      Future<double> pillWidthAt(double scale) async {
        await tester.pumpWidget(
          _host(
            const CurrencyAmountBlock(
              cents: 123456789,
              currency: _usd,
              kind: MoneyKind.expense,
              explicitSign: '-',
              maxWidth: 160,
            ),
            textScaler: TextScaler.linear(scale),
          ),
        );
        expect(tester.takeException(), isNull);
        return tester.getSize(find.byType(CurrencyPill)).width;
      }

      final basePill = await pillWidthAt(1.0);
      final largePill = await pillWidthAt(1.5);
      expect(largePill, greaterThan(basePill));
      final blockSize = tester.getSize(find.byType(CurrencyAmountBlock));
      expect(blockSize.width, lessThanOrEqualTo(160 + 0.01));
      expect(find.text('-1,234,567.89'), findsOneWidget);
      final blockRect = tester.getRect(find.byType(CurrencyAmountBlock));
      final pillRect = tester.getRect(find.byType(CurrencyPill));
      expect(pillRect.right, lessThanOrEqualTo(blockRect.right + 0.01));
      expect(
        find.ancestor(
          of: find.byType(CurrencyPill),
          matching: find.byType(FittedBox),
        ),
        findsNothing,
      );
    });
  });

  group('折算两行与格式', () {
    testWidgets('主行 + 折算行文字/胶囊/样式与中心对齐（允许 2dp）', (tester) async {
      _setSurface(tester, const Size(360, 800));
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock(
            cents: 1200,
            currency: _usd,
            kind: MoneyKind.expense,
            explicitSign: '-',
            convertedCents: 8640,
            convertedCurrency: _cny,
            maxWidth: 220,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('-12.00'), findsOneWidget);
      expect(find.text('≈ 86.40'), findsOneWidget);

      final pills = tester.widgetList<CurrencyPill>(find.byType(CurrencyPill));
      expect(pills.length, 2);
      expect(pills.first.code, 'USD');
      expect(pills.first.tier, CurrencyPillTier.row);
      expect(pills.first.muted, isFalse);
      expect(pills.last.code, 'CNY');
      expect(pills.last.tier, CurrencyPillTier.small);
      expect(pills.last.muted, isTrue);

      final converted = tester.widget<Text>(find.text('≈ 86.40'));
      expect(converted.maxLines, 1);
      expect(converted.softWrap, isFalse);
      expect(converted.style!.fontSize, Tokens.fontCaption);
      expect(converted.style!.color, Tokens.textTertiaryLight);
      expect(
        find.ancestor(
          of: find.text('≈ 86.40'),
          matching: find.byType(FittedBox),
        ),
        findsWidgets,
      );

      final mainMoney = find.descendant(
        of: find.byType(CurrencyAmountBlock),
        matching: find.byType(MoneyText),
      );
      final mainRect = tester.getRect(mainMoney);
      final pillFinder = find.byType(CurrencyPill);
      final mainPillRect = tester.getRect(pillFinder.at(0));
      final convertedRect = tester.getRect(find.text('≈ 86.40'));
      final convertedPillRect = tester.getRect(pillFinder.at(1));
      expect(
        (mainRect.center.dy - mainPillRect.center.dy).abs(),
        lessThanOrEqualTo(2.0),
      );
      expect(
        (convertedRect.center.dy - convertedPillRect.center.dy).abs(),
        lessThanOrEqualTo(2.0),
      );
    });

    testWidgets('折算行长文本也在 FittedBox 内缩放不换行', (tester) async {
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock(
            cents: 999999999,
            currency: _usd,
            explicitSign: '-',
            convertedCents: 123456789,
            convertedCurrency: _cny,
            maxWidth: 140,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('≈ 1,234,567.89'), findsOneWidget);
      final text = tester.widget<Text>(find.text('≈ 1,234,567.89'));
      expect(text.maxLines, 1);
      expect(text.softWrap, isFalse);
      expect(
        find.ancestor(
          of: find.text('≈ 1,234,567.89'),
          matching: find.byType(FittedBox),
        ),
        findsWidgets,
      );
    });

    testWidgets('0 位币种主行与折算', (tester) async {
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock(
            cents: 12400,
            currency: _jpy,
            kind: MoneyKind.expense,
            explicitSign: '-',
            convertedCents: 5830,
            convertedCurrency: _cny,
            maxWidth: 200,
          ),
        ),
      );
      expect(find.text('-124'), findsOneWidget);
      expect(find.text('≈ 58.30'), findsOneWidget);
      expect(find.text('JPY'), findsOneWidget);
      expect(find.text('CNY'), findsOneWidget);
    });

    testWidgets('符号：neutral + 显式负号、0 无号、reimburse 无号', (tester) async {
      await tester.pumpWidget(
        _host(
          const Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              CurrencyAmountBlock(
                cents: 1234,
                currency: _cny,
                kind: MoneyKind.neutral,
                explicitSign: '-',
              ),
              CurrencyAmountBlock(
                cents: 0,
                currency: _cny,
                kind: MoneyKind.expense,
                explicitSign: '-',
              ),
              CurrencyAmountBlock(
                cents: 4000,
                currency: _cny,
                kind: MoneyKind.neutral,
                explicitSign: '',
                convertedCents: 8640,
                convertedCurrency: _cny,
              ),
            ],
          ),
        ),
      );
      expect(find.text('-12.34'), findsOneWidget);
      expect(find.text('0.00'), findsOneWidget);
      expect(find.text('40.00'), findsOneWidget);
      expect(find.text('≈ 86.40'), findsOneWidget);
    });

    testWidgets('主行仅 1 个 MoneyText（折算行非 MoneyText）', (tester) async {
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock(
            cents: 4000,
            currency: _cny,
            kind: MoneyKind.neutral,
            explicitSign: '',
            convertedCents: 8640,
            convertedCurrency: _cny,
          ),
        ),
      );
      expect(
        find.descendant(
          of: find.byType(CurrencyAmountBlock),
          matching: find.byType(MoneyText),
        ),
        findsOneWidget,
      );
      expect(find.text('≈ 86.40'), findsOneWidget);
    });
  });

  group('pending 占位', () {
    testWidgets('中文：占位尺寸/文案/语义', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(const CurrencyAmountBlock.pending(maxWidth: 160)),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('加载币种…'), findsOneWidget);
      expect(find.text('…'), findsOneWidget);
      expect(find.text('CNY'), findsNothing);
      expect(find.byType(CurrencyPill), findsNothing);
      final node = tester.getSemantics(find.byType(CurrencyAmountBlock));
      expect(node.label, '正在加载币种');
      expect(find.bySemanticsLabel('正在加载币种'), findsOneWidget);
      final placeholderSize = tester.getSize(
        find
            .ancestor(of: find.text('…'), matching: find.byType(DecoratedBox))
            .first,
      );
      expect(
        placeholderSize.width,
        greaterThanOrEqualTo(Tokens.pillPendingMinWidth),
      );
      expect(
        placeholderSize.height,
        greaterThanOrEqualTo(Tokens.pillPendingMinHeight),
      );
      expect(
        tester.getSize(find.byType(CurrencyAmountBlock)).width,
        lessThanOrEqualTo(160 + 0.01),
      );
      semantics.dispose();
    });

    testWidgets('英文：占位文案与语义', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock.pending(maxWidth: 160),
          locale: const Locale('en'),
        ),
      );
      expect(find.text('Loading currency…'), findsOneWidget);
      final node = tester.getSemantics(find.byType(CurrencyAmountBlock));
      expect(node.label, 'Loading currency');
      semantics.dispose();
    });
  });

  group('语义', () {
    testWidgets('折算块合成单个语义节点不重复', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock(
            cents: 1200,
            currency: _usd,
            kind: MoneyKind.expense,
            explicitSign: '-',
            convertedCents: 8640,
            convertedCurrency: _cny,
          ),
        ),
      );
      final node = tester.getSemantics(find.byType(CurrencyAmountBlock));
      expect(node.label, '-12.00 USD / 折合 86.40 CNY');
      expect(find.bySemanticsLabel(RegExp('12\\.00')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('86\\.40')), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('单行块语义为主行数值 + code', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(
          const CurrencyAmountBlock(
            cents: 12345,
            currency: _usd,
            kind: MoneyKind.income,
            explicitSign: '+',
          ),
        ),
      );
      final node = tester.getSemantics(find.byType(CurrencyAmountBlock));
      expect(node.label, '+123.45 USD');
      semantics.dispose();
    });
  });

  group('隐藏遮罩（hideAmount 联动）', () {
    testWidgets('遮罩时数字与胶囊一起隐藏', (tester) async {
      Widget build(bool hide) => _host(
        hide
            ? const Text('••••')
            : const CurrencyAmountBlock(
                cents: 4000,
                currency: _cny,
                explicitSign: '',
              ),
      );
      await tester.pumpWidget(build(true));
      expect(find.text('••••'), findsOneWidget);
      expect(find.byType(CurrencyAmountBlock), findsNothing);
      expect(find.byType(CurrencyPill), findsNothing);
      expect(find.text('40.00'), findsNothing);

      await tester.pumpWidget(build(false));
      expect(find.byType(CurrencyAmountBlock), findsOneWidget);
      expect(find.byType(CurrencyPill), findsOneWidget);
      expect(find.text('40.00'), findsOneWidget);
      expect(find.text('••••'), findsNothing);
    });
  });

  group('CurrencyInlineAmount', () {
    testWidgets('数字 + small 胶囊、语义单节点', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(
          const CurrencyInlineAmount(
            12345,
            currency: _usd,
            kind: MoneyKind.expense,
            explicitSign: '-',
          ),
        ),
      );
      expect(find.text('-123.45'), findsOneWidget);
      final pill = tester.widget<CurrencyPill>(find.byType(CurrencyPill));
      expect(pill.code, 'USD');
      expect(pill.tier, CurrencyPillTier.small);
      final node = tester.getSemantics(find.byType(CurrencyInlineAmount));
      expect(node.label, '-123.45 USD');
      expect(
        find.descendant(
          of: find.byType(CurrencyInlineAmount),
          matching: find.byType(MoneyText),
        ),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets('0 位与正号', (tester) async {
      await tester.pumpWidget(
        _host(
          const CurrencyInlineAmount(
            12400,
            currency: _jpy,
            kind: MoneyKind.income,
            explicitSign: '+',
          ),
        ),
      );
      expect(find.text('+124'), findsOneWidget);
      expect(find.text('JPY'), findsOneWidget);
    });
  });

  group('CardCurrencyHeader', () {
    testWidgets('顺序 [标签, pill, action?] 且 320dp 长标签省略不溢出', (tester) async {
      _setSurface(tester, const Size(320, 800));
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
  });
}
