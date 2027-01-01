// WP-13 C01：主题色对比度、默认色点常量与勾选标记可读性回归。
//
// 只测主题与纯函数：不触发 Rust bridge。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/theme_settings_page.dart';

double _contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

Widget _captureContext({
  required ThemeData theme,
  required void Function(BuildContext) onContext,
}) => MaterialApp(
  theme: theme,
  themeAnimationDuration: Duration.zero,
  home: Builder(
    builder: (context) {
      onContext(context);
      return const SizedBox();
    },
  ),
);

void main() {
  test('8 个调色板种子色与默认种子在浅/深主题下 primary/onPrimary 均达到 WCAG AA（≥4.5）', () {
    expect(Tokens.categoryPalette.length, 8);
    for (final seed in <Color>[...Tokens.categoryPalette, Tokens.seed]) {
      for (final dark in <bool>[false, true]) {
        final brightness = dark ? Brightness.dark : Brightness.light;
        final theme = dark
            ? buildDarkTheme(seedColor: seed)
            : buildLightTheme(seedColor: seed);
        final scheme = theme.colorScheme;
        final pure = ColorScheme.fromSeed(
          seedColor: seed,
          brightness: brightness,
        );
        // primary/onPrimary 完全由 fromSeed 生成，不再手写覆盖。
        expect(scheme.primary, pure.primary, reason: 'seed=$seed dark=$dark');
        expect(
          scheme.onPrimary,
          pure.onPrimary,
          reason: 'seed=$seed dark=$dark',
        );
        expect(
          _contrast(scheme.primary, scheme.onPrimary),
          greaterThanOrEqualTo(4.5),
          reason: 'primary/onPrimary seed=$seed dark=$dark',
        );
        expect(
          _contrast(scheme.surface, scheme.onSurface),
          greaterThanOrEqualTo(4.5),
          reason: 'surface/onSurface seed=$seed dark=$dark',
        );
      }
    }
  });

  test('默认浅色主色锁定为 fromSeed 生成值，主色柔底对 primary 文字达到 AA（浅/深/自选 seed）', () {
    final pure = ColorScheme.fromSeed(seedColor: Tokens.seed);
    expect(pure.primary, const Color(0xFF3F5F90));
    expect(buildLightTheme().colorScheme.primary, pure.primary);
    for (final seed in <Color>[...Tokens.categoryPalette, Tokens.seed]) {
      for (final dark in <bool>[false, true]) {
        final scheme = dark
            ? buildDarkTheme(seedColor: seed).colorScheme
            : buildLightTheme(seedColor: seed).colorScheme;
        final softOnSurface = Color.alphaBlend(
          scheme.primary.withValues(alpha: Tokens.alphaMedium),
          scheme.surface,
        );
        final softOnContainer = Color.alphaBlend(
          scheme.primary.withValues(alpha: Tokens.alphaMedium),
          scheme.surfaceContainerHighest,
        );
        expect(
          _contrast(scheme.primary, softOnSurface),
          greaterThanOrEqualTo(4.5),
          reason: 'primary/柔底(surface) seed=$seed dark=$dark',
        );
        expect(
          _contrast(scheme.primary, softOnContainer),
          greaterThanOrEqualTo(4.5),
          reason: 'primary/柔底(surfaceContainerHighest) seed=$seed dark=$dark',
        );
      }
    }
  });

  testWidgets('默认色点恒取 Tokens.accentLight/Dark，不随自选种子色或 primary 改变', (
    tester,
  ) async {
    late BuildContext lightCtx;
    late BuildContext darkCtx;
    await tester.pumpWidget(
      _captureContext(
        theme: buildLightTheme(seedColor: Tokens.categoryPalette.first),
        onContext: (c) => lightCtx = c,
      ),
    );
    expect(Tokens.accentOf(lightCtx), Theme.of(lightCtx).colorScheme.primary);
    expect(Theme.of(lightCtx).colorScheme.primary, isNot(Tokens.accentLight));
    expect(seedDotColor(lightCtx, 0, null), Tokens.accentLight);
    expect(
      seedDotColor(lightCtx, 0, Tokens.categoryPalette.first),
      Tokens.accentLight,
      reason: '默认项即使传入颜色也必须固定品牌蓝常量',
    );
    expect(
      seedDotColor(lightCtx, 0x123456, Tokens.categoryPalette.first),
      Tokens.categoryPalette.first,
      reason: '自选项显示自身颜色',
    );

    await tester.pumpWidget(
      _captureContext(
        theme: buildDarkTheme(seedColor: Tokens.categoryPalette.first),
        onContext: (c) => darkCtx = c,
      ),
    );
    expect(seedDotColor(darkCtx, 0, null), Tokens.accentDark);
    expect(
      seedDotColor(darkCtx, 0, Tokens.categoryPalette.first),
      Tokens.accentDark,
      reason: '深色模式默认项也固定品牌蓝常量，不采用传入颜色',
    );
  });

  test('勾选标记按底色亮度在黑白间取对比度更高者（≥4.5）', () {
    final backgrounds = <Color>[
      ...Tokens.categoryPalette,
      Tokens.accentLight,
      Tokens.accentDark,
    ];
    for (final bg in backgrounds) {
      final fg = seedDotCheckColor(bg);
      expect(fg == Tokens.inkWhite || fg == Tokens.inkBlack, isTrue);
      final expectedWhite =
          _contrast(Tokens.inkWhite, bg) >= _contrast(Tokens.inkBlack, bg);
      expect(fg, expectedWhite ? Tokens.inkWhite : Tokens.inkBlack);
      expect(
        _contrast(fg, bg),
        greaterThanOrEqualTo(4.5),
        reason: 'bg=$bg fg=$fg',
      );
    }
  });

  testWidgets('主题与显示二级页采用紧凑 AppBar 与 16dp 外边距', (tester) async {
    const s = RstarStringsEn();
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        theme: buildLightTheme(),
        themeAnimationDuration: Duration.zero,
        home: const ThemeSettingsPage(),
      ),
    );
    await tester.pumpAndSettle();

    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(appBar.title, isA<Text>());
    expect((appBar.title! as Text).data, s.settingsThemeTitle);
    expect(find.text(s.settingsThemeTitle), findsOneWidget);
    expect(
      tester.widget<Text>(find.text(s.settingsThemeTitle)).style?.fontSize,
      isNot(Tokens.fontHeadline),
      reason: '二级页标题走 AppBar titleLarge，不再用正文 32sp 大标题',
    );

    final listView = tester.widget<ListView>(
      find.byWidgetPredicate((w) => w is ListView && w.padding != null).first,
    );
    final padding = listView.padding! as EdgeInsets;
    expect(padding.left, Tokens.s16);
    expect(padding.right, Tokens.s16);
  });

  testWidgets('FilledButton.tonal 恢复次级容器底色而非主色', (tester) async {
    final theme = buildLightTheme();
    final scheme = theme.colorScheme;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Column(
            children: <Widget>[
              FilledButton.tonal(onPressed: () {}, child: const Text('tonal')),
              FilledButton(onPressed: () {}, child: const Text('filled')),
            ],
          ),
        ),
      ),
    );
    Color? materialColor(String label) => tester
        .widget<Material>(
          find
              .ancestor(of: find.text(label), matching: find.byType(Material))
              .first,
        )
        .color;
    expect(materialColor('tonal'), scheme.secondaryContainer);
    expect(materialColor('filled'), scheme.primary);
    expect(materialColor('tonal'), isNot(scheme.primary));
  });

  test('filledButtonTheme 不再覆盖底色/前景，保留 16dp 圆角与 48dp 最小高度', () {
    for (final seed in <Color>[
      Tokens.seed,
      Tokens.categoryPalette.first,
      Tokens.categoryPalette.last,
    ]) {
      final style = buildLightTheme(seedColor: seed).filledButtonTheme.style!;
      expect(style.backgroundColor, isNull, reason: '不覆盖 FilledButton 底色');
      expect(style.foregroundColor, isNull, reason: '不覆盖 FilledButton 前景');
      final shape = style.shape?.resolve(<WidgetState>{});
      expect(shape, isA<RoundedSuperellipseBorder>());
      expect((shape! as RoundedSuperellipseBorder).borderRadius, Tokens.br16);
      final minSize = style.minimumSize?.resolve(<WidgetState>{});
      expect(minSize, isNotNull);
      expect(minSize!.height, greaterThanOrEqualTo(Tokens.touchTarget));
      expect(minSize.width, greaterThanOrEqualTo(Tokens.touchTarget));
    }
  });
}
