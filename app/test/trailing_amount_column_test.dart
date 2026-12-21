// Item 72A 回归：金额列固定槽、统一宽度解析公式与 W 集成口径。
//
// 覆盖规划「需补测试」中的 resolver 纯函数与 W 集成、真实绘制文本右缘、
// 可读性物理字号公式与 1.0x/1.5x/2.0x 预算表、cap<88/0/<0 兜底、
// explicitSign/color 透传与隐藏掩码采样。

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';

import 'support/material_fonts.dart';

const CurrencyInfo _cny = CurrencyInfo(
  id: 0,
  code: 'CNY',
  symbol: '¥',
  decimals: 2,
);
const CurrencyInfo _jpy = CurrencyInfo(
  id: 3,
  code: 'JPY',
  symbol: 'JP¥',
  decimals: 0,
);

/// 与生产 `amountColumnBodyStyle` 相同口径的测量样式（MaterialApp bodyMedium 继承 Roboto）。
final TextStyle _amountStyle = buildLightTheme().textTheme.bodyMedium!.merge(
  const TextStyle(
    fontSize: Tokens.fontBody,
    fontWeight: FontWeight.w600,
    height: Tokens.lineTight,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  ),
);

double _measureWith(String text, TextStyle style, TextScaler textScaler) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
    textScaler: textScaler,
    maxLines: 1,
  )..layout();
  return painter.width;
}

double _measure(String text, {double scale = 1}) =>
    _measureWith(text, _amountStyle, TextScaler.linear(scale));

String _money(
  int cents, {
  CurrencyInfo currency = _cny,
  MoneyKind kind = MoneyKind.neutral,
  bool signed = false,
  String? explicitSign,
}) => moneyNumberTextOf(
  cents,
  currency: currency,
  kind: kind,
  signed: signed,
  explicitSign: explicitSign,
);

/// 用当前字体独立测量并重算 resolver 应返回的槽宽。
double _expectedAmountWidth({
  required double containerWidth,
  required double leadingFixed,
  required double trailingSlotWidth,
  required Iterable<String> strings,
  required TextStyle amountStyle,
  required TextScaler textScaler,
}) {
  final cap = math.min(
    Tokens.trailingAmountMaxWidth,
    containerWidth -
        leadingFixed -
        trailingSlotWidth -
        kAmountColumnGap -
        kAmountColumnMinTitleWidth,
  );
  if (cap >= kAmountColumnMinWidth) {
    final measuredMax = strings
        .map((String text) => _measureWith(text, amountStyle, textScaler))
        .reduce(math.max);
    return (measuredMax.ceilToDouble() + 2)
        .clamp(kAmountColumnMinWidth, cap)
        .toDouble();
  }
  if (cap >= 0) return cap.floorToDouble();
  return 0;
}

double _expected320({
  double containerWidth = 256,
  double leadingFixed = Tokens.avatarMd + Tokens.s12,
  double trailingSlotWidth = 0,
  required Iterable<String> strings,
  double scale = 1,
}) => _expectedAmountWidth(
  containerWidth: containerWidth,
  leadingFixed: leadingFixed,
  trailingSlotWidth: trailingSlotWidth,
  strings: strings,
  amountStyle: _amountStyle,
  textScaler: TextScaler.linear(scale),
);

/// 320dp 普通账户行/明细行行内容宽 W=256、leadingFixed=52、trailingSlot=0 → cap=100。
double _resolve320({
  double containerWidth = 256,
  double leadingFixed = Tokens.avatarMd + Tokens.s12,
  double trailingSlotWidth = 0,
  required Iterable<String> strings,
  double scale = 1,
  CurrencyInfo currency = _cny,
}) => resolveAmountColumnWidth(
  containerWidth: containerWidth,
  leadingFixed: leadingFixed,
  trailingSlotWidth: trailingSlotWidth,
  amountStrings: strings,
  currency: currency,
  textScaler: TextScaler.linear(scale),
  amountStyle: _amountStyle,
);

Widget _app({required Widget home, double textScale = 1, ThemeData? theme}) =>
    MaterialApp(
      theme: theme ?? buildLightTheme(),
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCachedRoboto);

  group('resolveAmountColumnWidth · cap 公式与预算', () {
    testWidgets('320dp cap=100 与 390dp cap=160 均按实测 M 落在预算内', (tester) async {
      await tester.pumpWidget(const SizedBox());
      final budgetStrings = <String>[
        _money(-999999, currency: _cny),
        _money(123456, currency: _cny, kind: MoneyKind.income, signed: true),
      ];
      expect(budgetStrings, <String>['-9,999.99', '+1,234.56']);
      final a320 = _resolve320(strings: budgetStrings);
      expect(a320, _expected320(strings: budgetStrings));
      expect(a320, inInclusiveRange(88, 100));
      // 名称列 T = W - leadingFixed - gap - A = 256-52-8-A = 108..96，恒 ≥96。
      expect(256 - 52 - Tokens.s8 - a320, inInclusiveRange(96, 108));
      expect(
        _resolve320(strings: <String>[_money(0, currency: _cny)]),
        kAmountColumnMinWidth,
      );

      // 长金额触到 cap=100。
      final longText = _money(
        1234567890,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      expect(_measure(longText), greaterThan(98));
      expect(_resolve320(strings: <String>[longText]), 100);

      // 390dp：W = 390 - 32 - 32 = 326，cap = min(160, 326-52-8-96=170) = 160。
      final hugeText = _money(
        12345678901234567,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      expect(_measure(hugeText), greaterThan(158));
      final a390 = resolveAmountColumnWidth(
        containerWidth: 326,
        leadingFixed: 52,
        amountStrings: <String>[hugeText],
        currency: _cny,
        textScaler: TextScaler.noScaling,
        amountStyle: _amountStyle,
      );
      expect(a390, 160);
      // 390dp 下可超过 320dp 的 100 上限，按实测 M 增长到 cap=160。
      final midText = _money(
        123456789012,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      final midM = _measure(midText);
      expect(midM, greaterThan(0));
      expect(
        resolveAmountColumnWidth(
          containerWidth: 326,
          leadingFixed: 52,
          amountStrings: <String>[midText],
          currency: _cny,
          textScaler: TextScaler.noScaling,
          amountStyle: _amountStyle,
        ),
        _expectedAmountWidth(
          containerWidth: 326,
          leadingFixed: 52,
          trailingSlotWidth: 0,
          strings: <String>[midText],
          amountStyle: _amountStyle,
          textScaler: TextScaler.noScaling,
        ),
      );
    });

    testWidgets('组头合计计入 M 且组头/账户共用 A；T = 256-24-8-A = 136..124', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      const accounts = <String>['400.00', '500.00', '600.00'];
      final headerTotal = _money(150000, currency: _cny);
      expect(headerTotal, '1,500.00');
      final groupA = _resolve320(
        strings: <String>[headerTotal, ...accounts, '••••'],
      );
      expect(groupA, inInclusiveRange(88, 100));
      // 组头前导仅 chevron 20 + s4 = 24，但 A 用全组最大前导 52 算出的同一个值。
      final headerTitleWidth = 256 - 24 - Tokens.s8 - groupA;
      expect(headerTitleWidth, inInclusiveRange(124, 136));
      expect(headerTitleWidth, greaterThanOrEqualTo(96));

      // 组头合计位数多于任一账户：M 以组头合计为准。
      final bigHeader = _money(999999999999, currency: _cny);
      expect(_measure(bigHeader), greaterThan(98));
      final withHeader = _resolve320(strings: <String>[bigHeader, ...accounts]);
      final accountsOnly = _resolve320(strings: accounts);
      expect(accountsOnly, _expected320(strings: accounts));
      expect(accountsOnly, inInclusiveRange(88, 100));
      expect(withHeader, 100);
      expect(withHeader, greaterThan(accountsOnly));
    });

    testWidgets('批量选择 leadingFixed=60 → cap=92；A∈[88,92]、T=100..96', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final strings = <String>['-9,999.99', '+1,234.56'];
      final batch = _resolve320(
        leadingFixed: Tokens.touchTarget + Tokens.s12,
        strings: strings,
      );
      expect(Tokens.touchTarget + Tokens.s12, 60);
      expect(batch, _expected320(leadingFixed: 60, strings: strings));
      expect(batch, inInclusiveRange(88, 92));
      expect(256 - 60 - Tokens.s8 - batch, inInclusiveRange(96, 100));

      final batch2x = _resolve320(leadingFixed: 60, strings: strings, scale: 2);
      expect(
        batch2x,
        _expected320(leadingFixed: 60, strings: strings, scale: 2),
      );
      expect(_measure(strings.first, scale: 2), greaterThan(92));
      expect(batch2x, 92);
      expect(256 - 60 - Tokens.s8 - batch2x, 96);
    });

    testWidgets('保留 trailingSlotWidth=28：cap=72<88 兜底 A=72、T=96', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final a = _resolve320(
        trailingSlotWidth: 28,
        strings: <String>['-9,999.99', '+1,234.56'],
      );
      expect(a, 72);
      expect(256 - 52 - 28 - Tokens.s8 - a, 96);
    });

    testWidgets('cap<88 兜底：cap=88/87/52/0/<0 不抛 clamp 异常', (tester) async {
      await tester.pumpWidget(const SizedBox());
      const strings = <String>['-9,999.99'];
      // cap=88：W = 52+8+96+88 = 244，clamp 下限=上限=88 合法。
      expect(_resolve320(containerWidth: 244, strings: strings), 88);
      // cap=87.x → floor = 87（不调用 clamp，不抛 ArgumentError）。
      expect(_resolve320(containerWidth: 243.9, strings: strings), 87);
      expect(_resolve320(containerWidth: 243, strings: strings), 87);
      // 普通行 W=208 → cap=52 → A=52、T=96。
      expect(_resolve320(containerWidth: 208, strings: strings), 52);
      expect(208 - 52 - Tokens.s8 - 52, 96);
      // 批量行 W=216、leadingFixed=60 → cap=52 → A=52、T=96。
      expect(
        _resolve320(containerWidth: 216, leadingFixed: 60, strings: strings),
        52,
      );
      expect(216 - 60 - Tokens.s8 - 52, 96);
      // cap=0：W = 52+8+96 = 156 → A=0。
      expect(_resolve320(containerWidth: 156, strings: strings), 0);
      // cap<0：W=140 → cap=-16 → A=0。
      expect(_resolve320(containerWidth: 140, strings: strings), 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('M 采样含隐藏掩码；A 不小于掩码宽', (tester) async {
      await tester.pumpWidget(const SizedBox());
      const mask = '••••';
      final maskM = _measure(mask);
      final small = _money(0, currency: _cny); // "0.00"
      final a = _resolve320(
        containerWidth: 326,
        leadingFixed: 0,
        strings: <String>[small, mask],
      );
      final expectedM = math.max(_measure(small), maskM);
      final cap = math.min(160.0, 326 - 0 - 0 - 8 - 96);
      final expected = (expectedM.ceilToDouble() + 2).clamp(88.0, cap);
      expect(a, expected);
      expect(a, greaterThanOrEqualTo(maskM));
    });

    testWidgets('去重与按 (textScaler, amountStyle, decimals) 缓存测量', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      debugResetAmountColumnMeasureCache();
      final strings = <String>['-9,999.99', '-9,999.99', '+1,234.56'];
      final a1 = _resolve320(strings: strings);
      expect(a1, _expected320(strings: strings));
      expect(debugAmountColumnMeasureCount, 2);
      final a2 = _resolve320(strings: strings);
      expect(a2, a1);
      expect(debugAmountColumnMeasureCount, 2);
      // 小数位不同 → 缓存键不同，重新测量。
      _resolve320(strings: strings, currency: _jpy);
      expect(debugAmountColumnMeasureCount, 4);
      // 字号缩放不同 → 缓存键不同，重新测量。
      _resolve320(strings: strings, scale: 1.5);
      expect(debugAmountColumnMeasureCount, 6);
    });
  });

  group('AmountColumnLayout · 真实卡片约束得到 W=256（不得误传 288）', () {
    testWidgets('页面级 320dp 传 horizontalPadding=64 → W=256/cap=100/A=100', (
      tester,
    ) async {
      late double capturedA;
      late double capturedW;
      final longText = _money(
        1234567890,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      await tester.pumpWidget(
        _app(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: AmountColumnLayout(
                  horizontalPadding: 64,
                  leadingFixed: 52,
                  trailingSlotWidth: 0,
                  amountStrings: <String>[longText],
                  currency: _cny,
                  amountStyle: _amountStyle,
                  builder: (BuildContext context, double a, double w) {
                    capturedA = a;
                    capturedW = w;
                    return const SizedBox(height: 1);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      expect(capturedW, 256);
      expect(capturedA, 100);
      expect(capturedA, isNot(132));
    });

    testWidgets('已在 288dp 卡片内层只传 32 → W=256/cap=100；误传 288 会得 cap=132', (
      tester,
    ) async {
      late double capturedA;
      late double capturedW;
      final longText = _money(
        1234567890,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      await tester.pumpWidget(
        _app(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 288,
                child: AmountColumnLayout(
                  horizontalPadding: 32,
                  leadingFixed: 52,
                  trailingSlotWidth: 0,
                  amountStrings: <String>[longText],
                  currency: _cny,
                  amountStyle: _amountStyle,
                  builder: (BuildContext context, double a, double w) {
                    capturedA = a;
                    capturedW = w;
                    return const SizedBox(height: 1);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      expect(capturedW, 256);
      expect(capturedA, 100);
      // 契约测试禁止的错误口径：把卡片宽 288 当 W 会让 cap 放宽到 132
      // （用任意长文本触顶时 A=132，而正确 W=256 时上限才是 100）。
      final hugeText = _money(
        12345678901234567,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      expect(
        resolveAmountColumnWidth(
          containerWidth: 288,
          leadingFixed: 52,
          amountStrings: <String>[hugeText],
          currency: _cny,
          textScaler: TextScaler.noScaling,
          amountStyle: _amountStyle,
        ),
        132,
      );
    });

    testWidgets('批量 leadingFixed=60 → W=256/cap=92；MediaQuery 缩放传播', (
      tester,
    ) async {
      late double capturedA;
      late double capturedW;
      final longText = _money(
        1234567890,
        currency: _cny,
        kind: MoneyKind.income,
        signed: true,
        explicitSign: '+',
      );
      await tester.pumpWidget(
        _app(
          textScale: 2.0,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: AmountColumnLayout(
                  horizontalPadding: 64,
                  leadingFixed: 60,
                  trailingSlotWidth: 0,
                  amountStrings: <String>[longText],
                  currency: _cny,
                  amountStyle: _amountStyle,
                  builder: (BuildContext context, double a, double w) {
                    capturedA = a;
                    capturedW = w;
                    return const SizedBox(height: 1);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      expect(capturedW, 256);
      expect(capturedA, 92);
    });
  });

  group('TrailingAmountColumn · 固定槽与参数透传', () {
    testWidgets('width<=0 不渲染子级；正宽右对齐无溢出', (tester) async {
      await tester.pumpWidget(
        _app(
          home: const Scaffold(
            body: Center(
              child: TrailingAmountColumn(
                width: 0,
                child: Text('should-not-render'),
              ),
            ),
          ),
        ),
      );
      expect(find.text('should-not-render'), findsNothing);

      await tester.pumpWidget(
        _app(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 100,
                child: Row(
                  children: <Widget>[
                    const Spacer(),
                    TrailingAmountColumn(
                      width: 60,
                      child: MoneyText(
                        123456,
                        kind: MoneyKind.income,
                        signed: true,
                        currency: _cny,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final column = tester.getRect(find.byType(TrailingAmountColumn));
      final amount = tester.getRect(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: find.byType(RichText),
        ),
      );
      expect(column.width, 60);
      expect(amount.right, closeTo(column.right, 0.5));
      expect(
        tester.widget<Text>(find.text('+1,234.56')).overflow,
        isNot(TextOverflow.ellipsis),
      );
    });

    testWidgets('money 构造与 child 构造原样透传 explicitSign/color 等全部字段', (
      tester,
    ) async {
      const color = Color(0xFF123456);
      await tester.pumpWidget(
        _app(
          home: Scaffold(
            body: Column(
              children: <Widget>[
                TrailingAmountColumn.money(
                  width: 120,
                  cents: 123456,
                  kind: MoneyKind.income,
                  size: MoneySize.label,
                  signed: true,
                  color: color,
                  textAlign: TextAlign.center,
                  currency: _jpy,
                  explicitSign: '+',
                ),
                TrailingAmountColumn(
                  width: 120,
                  child: MoneyText(
                    -1234,
                    explicitSign: '-',
                    color: color,
                    currency: _jpy,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final texts = tester
          .widgetList<MoneyText>(find.byType(MoneyText))
          .toList();
      expect(texts, hasLength(2));
      final viaMoney = texts[0];
      expect(viaMoney.cents, 123456);
      expect(viaMoney.kind, MoneyKind.income);
      expect(viaMoney.size, MoneySize.label);
      expect(viaMoney.signed, isTrue);
      expect(viaMoney.color, color);
      expect(viaMoney.textAlign, TextAlign.center);
      expect(viaMoney.currency, _jpy);
      expect(viaMoney.explicitSign, '+');
      expect(find.text('+1,235'), findsOneWidget);

      final viaChild = texts[1];
      expect(viaChild.cents, -1234);
      expect(viaChild.explicitSign, '-');
      expect(viaChild.color, color);
      expect(viaChild.currency, _jpy);
      expect(find.text('-12'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('可读性：物理字号公式与 1x/1.5x/2.0x 约束', () {
    Future<
      ({double a, double fittedScale, double physical, RenderParagraph para})
    >
    measureScale(
      WidgetTester tester,
      double scale, {
      double leadingFixed = 52,
    }) async {
      late double a;
      late double expectedA;
      await tester.pumpWidget(
        _app(
          textScale: scale,
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (BuildContext context) {
                  final strings = <String>[
                    _money(-999999, currency: _cny),
                    _money(
                      123456,
                      currency: _cny,
                      kind: MoneyKind.income,
                      signed: true,
                    ),
                  ];
                  final amountStyle = amountColumnBodyStyle(context);
                  final textScaler = MediaQuery.textScalerOf(context);
                  a = resolveAmountColumnWidth(
                    containerWidth: 256,
                    leadingFixed: leadingFixed,
                    trailingSlotWidth: 0,
                    amountStrings: strings,
                    currency: _cny,
                    textScaler: textScaler,
                    amountStyle: amountStyle,
                  );
                  expectedA = _expectedAmountWidth(
                    containerWidth: 256,
                    leadingFixed: leadingFixed,
                    trailingSlotWidth: 0,
                    strings: strings,
                    amountStyle: amountStyle,
                    textScaler: textScaler,
                  );
                  return SizedBox(
                    width: 256,
                    child: Row(
                      children: <Widget>[
                        const Spacer(),
                        const SizedBox(width: Tokens.s8),
                        TrailingAmountColumn(
                          width: a,
                          child: MoneyText(
                            -999999,
                            kind: MoneyKind.expense,
                            signed: true,
                            currency: _cny,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(a, closeTo(expectedA, 0.001));
      final rich = find.descendant(
        of: find.byType(TrailingAmountColumn),
        matching: find.byType(RichText),
      );
      final para = tester.renderObject<RenderParagraph>(rich);
      // RenderParagraph 布局宽为经 TextScaler 放大后的固有宽；外层 FittedBox(scaleDown)
      // 只在固有宽超过槽宽 A 时按 A/naturalWidth 整体缩放（不放大）。
      final naturalWidth = para.size.width;
      final fittedScale = a >= naturalWidth ? 1.0 : a / naturalWidth;
      final textScaler = TextScaler.linear(scale);
      final physical = Tokens.fontBody * textScaler.scale(1) * fittedScale;
      expect(
        physical,
        closeTo(textScaler.scale(Tokens.fontBody) * fittedScale, 0.001),
      );
      expect(fittedScale, inInclusiveRange(0.0, 1.0));
      expect(fittedScale, greaterThan(0.0));
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: find.byType(Text),
        ),
      );
      expect(text.maxLines, 1);
      expect(text.overflow, isNot(TextOverflow.ellipsis));
      return (a: a, fittedScale: fittedScale, physical: physical, para: para);
    }

    testWidgets('1.0x：A 落在预算内且缩放不超过 1.0', (tester) async {
      final r = await measureScale(tester, 1.0);
      expect(r.a, inInclusiveRange(88, 100));
      expect(r.fittedScale, inInclusiveRange(0.0, 1.0));
      // 数值预算按 Material Roboto 字模制定；回退字体由实测与缩放约束覆盖。
      if (isRobotoLoaded) {
        expect(r.a, 88);
        expect(r.fittedScale, closeTo(1.0, 0.01));
        expect(r.physical, closeTo(15.0, 0.05));
        expect(r.physical, greaterThanOrEqualTo(11.0));
      }
    });

    testWidgets('1.5x：A 落在预算内且只向下缩放', (tester) async {
      final r = await measureScale(tester, 1.5);
      expect(r.a, inInclusiveRange(88, 100));
      expect(r.fittedScale, inInclusiveRange(0.0, 1.0));
      if (isRobotoLoaded) {
        expect(r.a, inInclusiveRange(92, 100));
        expect(r.fittedScale, inInclusiveRange(0.78, 1.001));
        expect(r.physical, inInclusiveRange(17.6, 22.51));
        expect(r.physical, greaterThanOrEqualTo(15.0));
        expect(r.physical, greaterThanOrEqualTo(11.0));
      }
    });

    testWidgets('2.0x：A 落在预算内且只向下缩放', (tester) async {
      final r = await measureScale(tester, 2.0);
      expect(r.a, inInclusiveRange(88, 100));
      expect(r.fittedScale, inInclusiveRange(0.0, 1.0));
      if (isRobotoLoaded) {
        expect(r.a, 100);
        expect(r.fittedScale, inInclusiveRange(0.59, 0.83));
        expect(r.physical, inInclusiveRange(17.6, 25.01));
        expect(r.physical, greaterThanOrEqualTo(15.0));
        expect(r.physical, greaterThanOrEqualTo(11.0));
      }
    });

    testWidgets('批量选择行 cap=92：2.0x A 落在预算内且只向下缩放', (tester) async {
      final r = await measureScale(tester, 2.0, leadingFixed: 60);
      expect(r.a, inInclusiveRange(88, 92));
      expect(r.fittedScale, inInclusiveRange(0.0, 1.0));
      if (isRobotoLoaded) {
        expect(r.a, 92);
        expect(r.physical, inInclusiveRange(16.2, 23.01));
        expect(r.physical, greaterThanOrEqualTo(15.0));
        expect(r.physical, greaterThanOrEqualTo(11.0));
      }
    });

    testWidgets('超长金额只缩放不省略、无溢出', (tester) async {
      late double a;
      await tester.pumpWidget(
        _app(
          textScale: 2.0,
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) {
                final strings = <String>[
                  _money(
                    99999999999,
                    currency: _cny,
                    kind: MoneyKind.income,
                    signed: true,
                    explicitSign: '+',
                  ),
                ];
                a = resolveAmountColumnWidth(
                  containerWidth: 256,
                  leadingFixed: 52,
                  amountStrings: strings,
                  currency: _cny,
                  textScaler: MediaQuery.textScalerOf(context),
                  amountStyle: amountColumnBodyStyle(context),
                );
                return TrailingAmountColumn.money(
                  width: a,
                  cents: 99999999999,
                  kind: MoneyKind.income,
                  signed: true,
                  explicitSign: '+',
                  currency: _cny,
                );
              },
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(a, 100);
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: find.byType(Text),
        ),
      );
      expect(text.overflow, isNot(TextOverflow.ellipsis));
      final para = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: find.byType(RichText),
        ),
      );
      final naturalWidth = para.size.width;
      final fittedScale = a >= naturalWidth ? 1.0 : a / naturalWidth;
      final physical = Tokens.fontBody * 2.0 * fittedScale;
      expect(physical, greaterThan(0));
    });
  });
}
