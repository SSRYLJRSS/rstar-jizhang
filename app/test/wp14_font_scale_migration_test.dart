// WP-14 B02：旧 configs.font_scale 幂等迁移、不与系统缩放叠加、主题设置页一键切回系统。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart' show buildScaledAppContent;
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/theme_settings_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

import 'support/fx_test_support.dart';

const RstarStringsZh zh = RstarStringsZh();

late FakeFxApi api;
Future<String> Function()? previousDirectory;
Future<AppInfo> Function(String dir)? previousOpener;

Future<void> _reloadTheme() => ThemeController.instance.reload();

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  themeAnimationDuration: Duration.zero,
  home: home,
);

double _effectiveScale(ThemeSettings settings, double system) =>
    settings.resolveTextScaler(TextScaler.linear(system)).scale(10) / 10;

class _CountingApi extends FakeFxApi {
  final Map<String, int> reads = <String, int>{};

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      reads[key] = (reads[key] ?? 0) + 1;
    }
    return super.noSuchMethod(invocation);
  }
}

class _ClearFailApi extends FakeFxApi {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiSetConfig &&
        invocation.namedArguments[#key] == 'font_scale') {
      return Future<void>.error(StateError('clear legacy font_scale failed'));
    }
    return super.noSuchMethod(invocation);
  }
}

void _useMock(FakeFxApi custom) {
  RustLib.dispose();
  RustLib.initMock(api: custom);
}

void main() {
  setUp(() {
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    api = FakeFxApi();
    RustLib.initMock(api: api);
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-wp14-font-test',
    );
    previousOpener = replaceOpenerForTest((dir) async => makeAppInfo());
  });

  tearDown(() {
    replaceDirectoryProviderForTest(previousDirectory!);
    final opener = previousOpener;
    if (opener != null) replaceOpenerForTest(opener);
    resetInflightForTest();
    RustLib.dispose();
  });

  group('B02 迁移映射与不叠加', () {
    test('旧 small → fixed_small；系统 2.0x 下仍是 0.9x，绝不叠加成 1.8x', () async {
      api.config['font_scale'] = 'small';
      await _reloadTheme();
      final settings = ThemeController.instance.settings.value;
      expect(settings.fontScaleMode, ThemeController.fontScaleModeFixedSmall);
      expect(api.config['font_scale_mode'], 'fixed_small');
      expect(api.config['font_scale'], '');
      expect(_effectiveScale(settings, 2.0), closeTo(0.9, 1e-9));
      expect(_effectiveScale(settings, 2.0), isNot(closeTo(1.8, 1e-9)));
    });

    test('旧 large → fixed_large；系统 2.0x 下仍是 1.15x，绝不叠加成 2.3x', () async {
      api.config['font_scale'] = 'large';
      await _reloadTheme();
      final settings = ThemeController.instance.settings.value;
      expect(settings.fontScaleMode, ThemeController.fontScaleModeFixedLarge);
      expect(api.config['font_scale_mode'], 'fixed_large');
      expect(api.config['font_scale'], '');
      expect(_effectiveScale(settings, 2.0), closeTo(1.15, 1e-9));
      expect(_effectiveScale(settings, 2.0), isNot(closeTo(2.3, 1e-9)));
    });

    test('旧 standard / 非法值 / 缺失 → system，系统倍率精确钳制 0.85–2.0', () async {
      for (final legacy in <String>['standard', 'bogus', '']) {
        api.config.clear();
        if (legacy.isNotEmpty) api.config['font_scale'] = legacy;
        await _reloadTheme();
        final settings = ThemeController.instance.settings.value;
        expect(
          settings.fontScaleMode,
          ThemeController.fontScaleModeSystem,
          reason: 'legacy=$legacy',
        );
        expect(api.config['font_scale_mode'], 'system');
        expect(api.config['font_scale'], '');
        expect(_effectiveScale(settings, 2.0), closeTo(2.0, 1e-9));
        expect(_effectiveScale(settings, 3.0), closeTo(2.0, 1e-9));
        expect(_effectiveScale(settings, 0.5), closeTo(0.85, 1e-9));
        expect(_effectiveScale(settings, 0.85), closeTo(0.85, 1e-9));
        expect(_effectiveScale(settings, 1.5), closeTo(1.5, 1e-9));
      }
    });

    test('幂等回归①：large 迁移后手动切回 system，模拟重启仍为 system', () async {
      api.config['font_scale'] = 'large';
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedLarge,
      );
      expect(api.config['font_scale'], '');

      await ThemeController.instance.setFontScaleMode(
        ThemeController.fontScaleModeSystem,
      );
      expect(api.config['font_scale_mode'], 'system');

      // 模拟重启：重新加载同一份 configs；旧键已被清空，不再覆盖新选择。
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeSystem,
      );
      expect(api.config['font_scale_mode'], 'system');
    });

    test('幂等回归②：font_scale_mode 已存在时绝不重跑迁移覆盖新键', () async {
      api.config['font_scale_mode'] = 'fixed_small';
      api.config['font_scale'] = 'large';
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedSmall,
      );
      expect(api.config['font_scale_mode'], 'fixed_small');
      // 新键已在时不读取/不重写新键；旧键也不会被当作迁移输入。
      expect(api.config['font_scale'], 'large');
    });

    test('新键存在但旧键残留：不读取旧键、不改写新键也不清旧键', () async {
      final counting = _CountingApi()
        ..config['font_scale_mode'] = 'fixed_small'
        ..config['font_scale'] = 'large';
      _useMock(counting);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedSmall,
      );
      expect(counting.config['font_scale_mode'], 'fixed_small');
      expect(counting.config['font_scale'], 'large');
      expect(counting.reads['font_scale_mode'], 1);
      expect(counting.reads['font_scale'] ?? 0, 0);
    });

    test('新键存在但值非法：回落 system 且不读取旧键、不重跑迁移', () async {
      final counting = _CountingApi()
        ..config['font_scale_mode'] = 'bogus'
        ..config['font_scale'] = 'small';
      _useMock(counting);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeSystem,
      );
      expect(counting.config['font_scale_mode'], 'bogus');
      expect(counting.config['font_scale'], 'small');
      expect(counting.reads['font_scale'] ?? 0, 0);
    });

    test('清旧键写入失败 best-effort：保留已迁移模式，不回落 system', () async {
      final failing = _ClearFailApi()..config['font_scale'] = 'large';
      _useMock(failing);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedLarge,
      );
      expect(failing.config['font_scale_mode'], 'fixed_large');
      // 清旧键失败只留日志；本次启动仍使用已读到的新模式。
      expect(failing.config['font_scale'], 'large');
    });

    test('迁移纯函数：small/standard/large/非法/缺失', () {
      expect(ThemeController.migrateLegacyFontScale('small'), 'fixed_small');
      expect(ThemeController.migrateLegacyFontScale('large'), 'fixed_large');
      expect(ThemeController.migrateLegacyFontScale('standard'), 'system');
      expect(ThemeController.migrateLegacyFontScale('huge'), 'system');
      expect(ThemeController.migrateLegacyFontScale(''), 'system');
      expect(ThemeController.migrateLegacyFontScale(null), 'system');
    });
  });

  group('main.dart 根级字体缩放接线', () {
    Future<double> pumpEffective(
      WidgetTester tester,
      String mode,
      double sys,
    ) async {
      double? captured;
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(sys)),
          child: buildScaledAppContent(
            settings: ThemeSettings(fontScaleMode: mode),
            child: Builder(
              builder: (BuildContext context) {
                captured = MediaQuery.textScalerOf(context).scale(10) / 10;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      return captured!;
    }

    testWidgets('system 钳制 0.85–2.0；固定档独立替换不与系统 2.0x 叠加', (tester) async {
      expect(await pumpEffective(tester, 'system', 2.0), closeTo(2.0, 1e-9));
      expect(await pumpEffective(tester, 'system', 3.0), closeTo(2.0, 1e-9));
      expect(await pumpEffective(tester, 'system', 0.5), closeTo(0.85, 1e-9));
      expect(
        await pumpEffective(tester, 'fixed_small', 2.0),
        closeTo(0.9, 1e-9),
      );
      expect(
        await pumpEffective(tester, 'fixed_large', 2.0),
        closeTo(1.15, 1e-9),
      );
    });
  });

  group('主题设置页 · 字体大小与色点无障碍', () {
    testWidgets('可选择固定小档并一键切回「跟随系统」', (tester) async {
      api.config.clear();
      await tester.runAsync(_reloadTheme);
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_app(const ThemeSettingsPage()));
      await tester.pumpAndSettle();

      expect(find.text(zh.themeFontSize), findsOneWidget);
      expect(find.text(zh.themeModeSystem), findsNWidgets(2));

      await tester.tap(find.text(zh.themeFontSize));
      await tester.pumpAndSettle();
      await tester.tap(find.text(zh.themeFontSizeSmall));
      await tester.pumpAndSettle();
      // 点击后的落库会触发 ensureDb 的真实文件 IO，在 FakeAsync 中需借 runAsync 推进。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();
      expect(api.config['font_scale_mode'], 'fixed_small');
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedSmall,
      );
      expect(find.text(zh.themeFontSizeSmall), findsOneWidget);

      // 一键切回「跟随系统」。
      await tester.tap(find.text(zh.themeFontSize));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byWidgetPredicate((Widget w) => w is PickerSheet),
          matching: find.text(zh.themeModeSystem),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();
      expect(api.config['font_scale_mode'], 'system');
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeSystem,
      );
      expect(find.text(zh.themeModeSystem), findsNWidgets(2));
    });

    testWidgets('色点 48dp 热区、Semantics 标签与 Tooltip 均非空', (tester) async {
      api.config.clear();
      await tester.runAsync(_reloadTheme);
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_app(const ThemeSettingsPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.text(zh.themeSeed));
      await tester.pumpAndSettle();

      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      final tooltips = tester
          .widgetList<Tooltip>(
            find.descendant(of: dialog, matching: find.byType(Tooltip)),
          )
          .toList();
      expect(tooltips, isNotEmpty);
      for (final tooltip in tooltips) {
        expect(tooltip.message, isNotNull);
        expect(tooltip.message!.trim(), isNotEmpty);
      }
      final inkWells = tester
          .widgetList<InkWell>(
            find.descendant(of: dialog, matching: find.byType(InkWell)),
          )
          .toList();
      expect(inkWells, isNotEmpty);
      for (final element
          in find
              .descendant(of: dialog, matching: find.byType(InkWell))
              .evaluate()) {
        final size = element.size!;
        expect(size.width, greaterThanOrEqualTo(48));
        expect(size.height, greaterThanOrEqualTo(48));
      }
      final semantics = tester
          .widgetList<Semantics>(
            find.descendant(of: dialog, matching: find.byType(Semantics)),
          )
          .where((w) => w.properties.label != null)
          .toList();
      expect(semantics, isNotEmpty);
      expect(
        semantics.every((w) => w.properties.label!.trim().isNotEmpty),
        isTrue,
      );
    });
  });
}
