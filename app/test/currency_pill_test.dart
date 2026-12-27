// 3A-1 币种胶囊回归：三档尺寸、未知代码、缩放不裁剪、语义单节点、
// 浅/深色配色与对比度、主题扩展覆盖（不写死浅色）。

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/currency_pill.dart';
import 'package:rstar_flutter/src/design/pill_palette.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';

Widget _host(
  Widget child, {
  bool dark = false,
  TextScaler? textScaler,
  List<ThemeExtension<dynamic>>? extensions,
}) => MaterialApp(
  theme: (dark ? buildDarkTheme() : buildLightTheme()).copyWith(
    extensions: extensions ?? <ThemeExtension<dynamic>>[],
  ),
  home: Scaffold(body: Center(child: child)),
  builder: (BuildContext context, Widget? home) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: textScaler ?? TextScaler.noScaling),
    child: home ?? const SizedBox.shrink(),
  ),
);

BoxDecoration _decorationOf(WidgetTester tester) {
  final box = tester.widget<DecoratedBox>(
    find
        .descendant(
          of: find.byType(CurrencyPill),
          matching: find.byType(DecoratedBox),
        )
        .first,
  );
  return box.decoration as BoxDecoration;
}

Color _textColorOf(WidgetTester tester, String label) =>
    tester.widget<Text>(find.text(label)).style!.color!;

double _channel(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _channel(c.r) + 0.7152 * _channel(c.g) + 0.0722 * _channel(c.b);

double _contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  group('CurrencyPill 三档尺寸', () {
    testWidgets('最小高度/宽度与字号档位', (tester) async {
      final cases = <CurrencyPillTier, List<double>>{
        CurrencyPillTier.balance: <double>[
          Tokens.pillMinHeightBalance,
          Tokens.pillMinWidthBalance,
        ],
        CurrencyPillTier.row: <double>[
          Tokens.pillMinHeightRow,
          Tokens.pillMinWidthRow,
        ],
        CurrencyPillTier.small: <double>[
          Tokens.pillMinHeightSmall,
          Tokens.pillMinWidthSmall,
        ],
      };
      for (final entry in cases.entries) {
        await tester.pumpWidget(_host(CurrencyPill('CNY', tier: entry.key)));
        final size = tester.getSize(find.byType(CurrencyPill));
        expect(
          size.height,
          greaterThanOrEqualTo(entry.value[0]),
          reason: '${entry.key} height',
        );
        expect(
          size.width,
          greaterThanOrEqualTo(entry.value[1]),
          reason: '${entry.key} width',
        );
        final text = tester.widget<Text>(find.text('CNY'));
        final expectedFont = switch (entry.key) {
          CurrencyPillTier.balance => Tokens.pillFontBalance,
          CurrencyPillTier.row => Tokens.pillFontRow,
          CurrencyPillTier.small => Tokens.pillFontSmall,
        };
        expect(text.style!.fontSize, expectedFont);
        expect(text.style!.fontWeight, FontWeight.w700);
        expect(
          text.style!.letterSpacing,
          closeTo(expectedFont * Tokens.pillLetterSpacingEm, 0.0001),
        );
        final decoration = _decorationOf(tester);
        expect(decoration.borderRadius, Tokens.brFull);
      }
    });

    testWidgets('三档高度关系：balance > row > small（未固定高度）', (tester) async {
      final heights = <CurrencyPillTier, double>{};
      for (final tier in CurrencyPillTier.values) {
        await tester.pumpWidget(_host(CurrencyPill('USD', tier: tier)));
        heights[tier] = tester.getSize(find.byType(CurrencyPill)).height;
      }
      expect(
        heights[CurrencyPillTier.balance]!,
        greaterThan(heights[CurrencyPillTier.row]!),
      );
      expect(
        heights[CurrencyPillTier.row]!,
        greaterThan(heights[CurrencyPillTier.small]!),
      );
    });
  });

  group('未知与长代码', () {
    testWidgets('空代码显示 ?，小写转大写，绝不回退 CNY', (tester) async {
      await tester.pumpWidget(_host(const CurrencyPill('')));
      expect(find.text('?'), findsOneWidget);
      expect(find.text('CNY'), findsNothing);

      await tester.pumpWidget(_host(const CurrencyPill('zzz')));
      expect(find.text('ZZZ'), findsOneWidget);
      expect(find.text('CNY'), findsNothing);
    });

    testWidgets('长代码在受限宽度内 FittedBox 缩放不溢出', (tester) async {
      await tester.pumpWidget(
        _host(const SizedBox(width: 52, child: CurrencyPill('LONGCODE'))),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('LONGCODE'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('LONGCODE'),
          matching: find.byType(FittedBox),
        ),
        findsWidgets,
      );
      final size = tester.getSize(find.byType(CurrencyPill));
      expect(size.width, lessThanOrEqualTo(52));
    });
  });

  group('textScale 撑高不裁剪', () {
    testWidgets('1.15x / 1.5x 高度增长且文本不越界', (tester) async {
      final heights = <double, double>{};
      for (final scale in <double>[1.0, 1.15, 1.5]) {
        await tester.pumpWidget(
          _host(
            const CurrencyPill('CNY', tier: CurrencyPillTier.row),
            textScaler: TextScaler.linear(scale),
          ),
        );
        expect(tester.takeException(), isNull);
        final pillSize = tester.getSize(find.byType(CurrencyPill));
        final textSize = tester.getSize(find.text('CNY'));
        expect(textSize.height, lessThanOrEqualTo(pillSize.height + 0.01));
        expect(textSize.width, lessThanOrEqualTo(pillSize.width + 0.01));
        heights[scale] = pillSize.height;
        expect(pillSize.height, greaterThanOrEqualTo(Tokens.pillMinHeightRow));
      }
      expect(heights[1.15]!, greaterThan(heights[1.0]!));
      expect(heights[1.5]!, greaterThan(heights[1.15]!));
      expect(heights[1.5]!, greaterThan(Tokens.pillMinHeightRow));
    });

    testWidgets('balance 档 1.5x 同样撑高', (tester) async {
      await tester.pumpWidget(
        _host(
          const CurrencyPill('CNY', tier: CurrencyPillTier.balance),
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      expect(tester.takeException(), isNull);
      final size = tester.getSize(find.byType(CurrencyPill));
      expect(size.height, greaterThan(Tokens.pillMinHeightBalance));
    });
  });

  group('语义', () {
    testWidgets('单节点 label 为规范化代码', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(const CurrencyPill('usd', tier: CurrencyPillTier.row)),
      );
      final node = tester.getSemantics(find.byType(CurrencyPill));
      expect(node.label, 'USD');
      expect(find.bySemanticsLabel('USD'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('空代码语义为 ?', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_host(const CurrencyPill('')));
      final node = tester.getSemantics(find.byType(CurrencyPill));
      expect(node.label, '?');
      semantics.dispose();
    });
  });

  group('浅/深色与对比度', () {
    testWidgets('浅色主档/弱档取浅色令牌', (tester) async {
      await tester.pumpWidget(_host(const CurrencyPill('CNY')));
      expect(_decorationOf(tester).color, Tokens.pillBackgroundLight);
      expect(_textColorOf(tester, 'CNY'), Tokens.pillForegroundLight);

      await tester.pumpWidget(_host(const CurrencyPill('CNY', muted: true)));
      expect(_decorationOf(tester).color, Tokens.pillMutedBackgroundLight);
      expect(_textColorOf(tester, 'CNY'), Tokens.pillMutedForegroundLight);
    });

    testWidgets('深色主档/弱档取深色令牌', (tester) async {
      await tester.pumpWidget(_host(const CurrencyPill('CNY'), dark: true));
      expect(_decorationOf(tester).color, Tokens.pillBackgroundDark);
      expect(_textColorOf(tester, 'CNY'), Tokens.pillForegroundDark);

      await tester.pumpWidget(
        _host(const CurrencyPill('CNY', muted: true), dark: true),
      );
      expect(_decorationOf(tester).color, Tokens.pillMutedBackgroundDark);
      expect(_textColorOf(tester, 'CNY'), Tokens.pillMutedForegroundDark);
    });

    test('对比度：主档 ≥4.5、dark muted ≥4.5、light muted 已知债务', () {
      final lightPrimary = _contrast(
        Tokens.pillForegroundLight,
        Tokens.pillBackgroundLight,
      );
      final darkPrimary = _contrast(
        Tokens.pillForegroundDark,
        Tokens.pillBackgroundDark,
      );
      final darkMuted = _contrast(
        Tokens.pillMutedForegroundDark,
        Tokens.pillMutedBackgroundDark,
      );
      final lightMuted = _contrast(
        Tokens.pillMutedForegroundLight,
        Tokens.pillMutedBackgroundLight,
      );
      expect(lightPrimary, greaterThanOrEqualTo(4.5));
      expect(darkPrimary, greaterThanOrEqualTo(4.5));
      expect(darkMuted, greaterThanOrEqualTo(4.5));
      // 浅色弱档按设计稿保留，低于 4.5:1，记录为已知对比度债务。
      expect(lightMuted, greaterThanOrEqualTo(3.7));
      expect(lightMuted, lessThanOrEqualTo(3.9));
    });
  });

  group('主题扩展覆盖（颜色不写死）', () {
    testWidgets('自定义 PillPalette 优先级高于亮暗令牌', (tester) async {
      const custom = PillPalette(
        foreground: Color(0xFF112233),
        background: Color(0xFF445566),
        mutedForeground: Color(0xFF778899),
        mutedBackground: Color(0xFFAABBCC),
      );
      await tester.pumpWidget(
        _host(
          const CurrencyPill('CNY'),
          extensions: const <ThemeExtension<dynamic>>[custom],
        ),
      );
      expect(_decorationOf(tester).color, const Color(0xFF445566));
      expect(_textColorOf(tester, 'CNY'), const Color(0xFF112233));

      await tester.pumpWidget(
        _host(
          const CurrencyPill('CNY', muted: true),
          extensions: const <ThemeExtension<dynamic>>[custom],
        ),
      );
      expect(_decorationOf(tester).color, const Color(0xFFAABBCC));
      expect(_textColorOf(tester, 'CNY'), const Color(0xFF778899));
    });

    testWidgets('深色主题取深色扩展而非浅色', (tester) async {
      await tester.pumpWidget(_host(const CurrencyPill('CNY'), dark: true));
      expect(_decorationOf(tester).color, isNot(Tokens.pillBackgroundLight));
      expect(_textColorOf(tester, 'CNY'), isNot(Tokens.pillForegroundLight));
    });
  });
}
