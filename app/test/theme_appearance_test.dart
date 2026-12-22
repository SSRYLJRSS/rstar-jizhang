// Item 89-2: shared appearance helpers for homepage ThemeSettings and the
// versioned record-panel payload appearance snapshot.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart' show buildScaledAppContent;
import 'package:rstar_flutter/src/design/amount_palette.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

void main() {
  test('ThemeAppearance.fromJson parses payload fields and safe defaults', () {
    final ThemeAppearance parsed = ThemeAppearance.fromJson(
      const <String, Object?>{
        'themeMode': 'dark',
        'dynamicTheme': true,
        'seedColor': 4283215696,
        'amountColorSwap': false,
        'fontScaleMode': 'fixed_l',
        'lang': 'en',
      },
    );
    expect(parsed.themeMode, kThemeModeDark);
    expect(parsed.resolvedThemeMode, ThemeMode.dark);
    expect(parsed.dynamicTheme, isTrue);
    expect(parsed.seedColor, 4283215696);
    expect(parsed.amountColorSwap, isFalse);
    expect(parsed.fontScaleMode, kFontScaleModeFixedL);
    expect(parsed.lang, kAppLanguageEn);
    expect(parsed.locale, const Locale('en'));

    final ThemeAppearance defaults = ThemeAppearance.fromJson(
      const <String, Object?>{},
    );
    expect(defaults.themeMode, kThemeModeSystem);
    expect(defaults.resolvedThemeMode, ThemeMode.system);
    expect(defaults.dynamicTheme, isFalse);
    expect(defaults.seedColor, 0);
    expect(defaults.amountColorSwap, isTrue);
    expect(defaults.fontScaleMode, kFontScaleModeFixedM);
    expect(defaults.lang, kAppLanguageZh);
    expect(defaults.locale, const Locale('zh'));

    final ThemeAppearance invalid = ThemeAppearance.fromJson(
      const <String, Object?>{
        'themeMode': 'neon',
        'dynamicTheme': 'yes',
        'seedColor': '8',
        'amountColorSwap': 0,
        'fontScaleMode': 'bogus',
        'lang': 'fr',
      },
    );
    expect(invalid.resolvedThemeMode, ThemeMode.system);
    expect(invalid.dynamicTheme, isFalse);
    expect(invalid.seedColor, 0);
    expect(invalid.amountColorSwap, isTrue);
    expect(invalid.fontScaleMode, kFontScaleModeFixedM);
    expect(invalid.lang, kAppLanguageZh);

    expect(
      ThemeAppearance.fromJson(const <String, Object?>{
        'fontScaleMode': 'fixed_large',
      }).fontScaleMode,
      kFontScaleModeFixedL,
    );
    expect(normalizeEffectiveLangTag('en-US'), 'en');
    expect(normalizeEffectiveLangTag(' zh-CN '), 'zh');
    expect(normalizeEffectiveLangTag(null), 'zh');
    expect(localeForEffectiveLang('en'), const Locale('en'));
  });

  test('system host overrides apply only to system theme/font modes', () {
    final ThemeAppearance system = ThemeAppearance.fromJson(
      const <String, Object?>{
        'themeMode': 'system',
        'fontScaleMode': 'system',
        'systemDark': true,
        'systemFontScale': 1.35,
      },
    );
    expect(system.systemDark, isTrue);
    expect(system.systemFontScale, closeTo(1.35, 1e-9));
    expect(system.resolvedThemeMode, ThemeMode.dark);
    expect(
      system.resolveTextScaler(const TextScaler.linear(1.0)).scale(10),
      closeTo(13.5, 1e-9),
    );

    expect(
      ThemeAppearance.fromJson(const <String, Object?>{
        'themeMode': 'system',
        'systemDark': false,
      }).resolvedThemeMode,
      ThemeMode.light,
    );

    final ThemeAppearance explicitLight = ThemeAppearance.fromJson(
      const <String, Object?>{
        'themeMode': 'light',
        'fontScaleMode': 'fixed_xl',
        'systemDark': true,
        'systemFontScale': 1.75,
      },
    );
    expect(explicitLight.resolvedThemeMode, ThemeMode.light);
    expect(
      explicitLight.resolveTextScaler(const TextScaler.linear(2.0)).scale(10),
      closeTo(12.0, 1e-9),
    );
    expect(
      ThemeAppearance.fromJson(const <String, Object?>{
        'themeMode': 'dark',
        'systemDark': false,
      }).resolvedThemeMode,
      ThemeMode.dark,
    );

    expect(
      ThemeAppearance(
        fontScaleMode: kFontScaleModeSystem,
        systemFontScale: 3.0,
      ).resolveTextScaler(const TextScaler.linear(1.0)).scale(10),
      closeTo(20.0, 1e-9),
    );
    expect(
      ThemeAppearance(
        fontScaleMode: kFontScaleModeSystem,
        systemFontScale: 0.1,
      ).resolveTextScaler(const TextScaler.linear(1.0)).scale(10),
      closeTo(8.5, 1e-9),
    );

    final ThemeAppearance invalid = ThemeAppearance.fromJson(
      const <String, Object?>{
        'themeMode': 'system',
        'fontScaleMode': 'system',
        'systemDark': 'yes',
        'systemFontScale': -1,
      },
    );
    expect(invalid.systemDark, isNull);
    expect(invalid.systemFontScale, isNull);
    expect(invalid.resolvedThemeMode, ThemeMode.system);
    expect(
      invalid.resolveTextScaler(const TextScaler.linear(1.8)).scale(10),
      closeTo(18.0, 1e-9),
    );
  });

  test('appearance resolver matches ThemeSettings and homepage inputs', () {
    const TextScaler platform = TextScaler.linear(1.8);
    const List<Map<String, Object?>> cases = <Map<String, Object?>>[
      <String, Object?>{
        'themeMode': 'dark',
        'dynamicTheme': true,
        'seedColor': 4283215696,
        'amountColorSwap': false,
        'fontScaleMode': 'fixed_l',
        'lang': 'en',
      },
      <String, Object?>{
        'themeMode': 'light',
        'dynamicTheme': false,
        'seedColor': 0,
        'amountColorSwap': true,
        'fontScaleMode': 'system',
        'lang': 'zh',
      },
      <String, Object?>{
        'themeMode': 'system',
        'dynamicTheme': true,
        'seedColor': 0xFF884422,
        'amountColorSwap': false,
        'fontScaleMode': 'fixed_xs',
        'lang': 'zh',
      },
    ];
    for (final Map<String, Object?> raw in cases) {
      final ThemeAppearance appearance = ThemeAppearance.fromJson(raw);
      final ThemeSettings settings = ThemeSettings(
        themeMode: appearance.resolvedThemeMode,
        dynamicTheme: appearance.dynamicTheme,
        seedColor: appearance.seedColor,
        amountColorSwap: appearance.amountColorSwap,
        fontScaleMode: appearance.fontScaleMode,
        appLanguage: appearance.lang == kAppLanguageEn
            ? ThemeController.appLanguageEn
            : ThemeController.appLanguageZh,
      );
      expect(appearance.resolvedThemeMode, settings.themeMode);

      final double appearanceScale = appearance
          .resolveTextScaler(platform)
          .scale(10);
      final double homeScale = settings.resolveTextScaler(platform).scale(10);
      expect(appearanceScale, closeTo(homeScale, 1e-9), reason: '$raw');

      const int systemAccent = 0xFF112233;
      final Color? seed = resolveThemeSeedColor(
        dynamicTheme: settings.dynamicTheme,
        systemAccent: systemAccent,
        seedColor: settings.seedColor,
      );
      expect(
        appearance.seedColorFor(systemAccent: systemAccent),
        seed,
        reason: '$raw',
      );
      final ThemeData expectedLight = buildLightTheme(
        swapAmountColors: settings.amountColorSwap,
        seedColor: seed,
      );
      final ThemeData expectedDark = buildDarkTheme(
        swapAmountColors: settings.amountColorSwap,
        seedColor: seed,
      );
      final ThemeData light = appearance.lightTheme(systemAccent: systemAccent);
      final ThemeData dark = appearance.darkTheme(systemAccent: systemAccent);
      expect(light.colorScheme.primary, expectedLight.colorScheme.primary);
      expect(dark.colorScheme.primary, expectedDark.colorScheme.primary);
      expect(
        light.extension<AmountPalette>()!.expense,
        expectedLight.extension<AmountPalette>()!.expense,
      );
      expect(
        light.extension<AmountPalette>()!.income,
        expectedLight.extension<AmountPalette>()!.income,
      );
      expect(
        dark.extension<AmountPalette>()!.expense,
        expectedDark.extension<AmountPalette>()!.expense,
      );
      expect(
        dark.extension<AmountPalette>()!.income,
        expectedDark.extension<AmountPalette>()!.income,
      );
      expect(
        appearance.locale,
        resolveAppLocale(
          appLanguage: settings.appLanguage,
          platformLocales: const <Locale>[Locale('zh')],
        ),
      );
    }
  });

  test('seed color resolution honors dynamic accent and zero seed', () {
    const int accent = 0xFF00AA55;
    const int seed = 0xFF884422;
    expect(
      resolveThemeSeedColor(
        dynamicTheme: true,
        systemAccent: accent,
        seedColor: seed,
      ),
      const Color(accent),
    );
    expect(
      resolveThemeSeedColor(
        dynamicTheme: false,
        systemAccent: accent,
        seedColor: seed,
      ),
      const Color(seed),
    );
    expect(
      resolveThemeSeedColor(
        dynamicTheme: true,
        systemAccent: null,
        seedColor: seed,
      ),
      const Color(seed),
    );
    expect(
      resolveThemeSeedColor(
        dynamicTheme: false,
        systemAccent: null,
        seedColor: 0,
      ),
      isNull,
    );
  });

  testWidgets(
    'buildScaledContent matches buildScaledAppContent for fixed and system',
    (WidgetTester tester) async {
      Future<double> measure(
        Widget Function(Widget child) wrap,
        double platformScale,
      ) async {
        late double observed;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (BuildContext context) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(platformScale)),
                child: wrap(
                  Builder(
                    builder: (BuildContext inner) {
                      observed = MediaQuery.of(inner).textScaler.scale(10) / 10;
                      return const SizedBox.shrink();
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        return observed;
      }

      for (final String mode in <String>[
        kFontScaleModeFixedXs,
        kFontScaleModeFixedL,
        kFontScaleModeSystem,
      ]) {
        for (final double platform in <double>[0.5, 1.5, 3.0]) {
          final ThemeAppearance appearance = ThemeAppearance(
            fontScaleMode: mode,
          );
          final ThemeSettings settings = ThemeSettings(fontScaleMode: mode);
          final double byAppearance = await measure(
            (Widget child) => appearance.buildScaledContent(child: child),
            platform,
          );
          final double byHome = await measure(
            (Widget child) =>
                buildScaledAppContent(settings: settings, child: child),
            platform,
          );
          expect(
            byAppearance,
            closeTo(byHome, 1e-9),
            reason: 'mode=$mode platform=$platform',
          );
        }
      }
      expect(fixedFontScaleFor(kFontScaleModeFixedL), kFontScaleFixedL);
      expect(normalizeFontScaleMode('fixed_small'), kFontScaleModeFixedM);

      final double hostSystem = await measure(
        (Widget child) => ThemeAppearance(
          fontScaleMode: kFontScaleModeSystem,
          systemFontScale: 1.5,
        ).buildScaledContent(child: child),
        0.5,
      );
      expect(hostSystem, closeTo(1.5, 1e-9));
      final double hostFixed = await measure(
        (Widget child) => ThemeAppearance(
          fontScaleMode: kFontScaleModeFixedM,
          systemFontScale: 1.5,
        ).buildScaledContent(child: child),
        2.0,
      );
      expect(hostFixed, closeTo(1.0, 1e-9));
    },
  );
}
