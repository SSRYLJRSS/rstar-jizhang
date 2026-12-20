// WP-14/WP-15 B02：五档字体大小滑块、旧键幂等迁移、不叠加系统缩放与主题设置页交互。

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart' show buildScaledAppContent;
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/theme_settings_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

import 'support/fx_test_support.dart';

const RstarStringsZh zh = RstarStringsZh();
const RstarStringsEn en = RstarStringsEn();

const ValueKey<String> _sliderKey = ValueKey<String>('theme-font-size-slider');
const ValueKey<String> _currentLabelKey = ValueKey<String>(
  'theme-font-size-current-label',
);
const ValueKey<String> _systemSwitchKey = ValueKey<String>(
  'theme-font-size-system-switch',
);

late FakeFxApi api;
Future<String> Function()? previousDirectory;
Future<AppInfo> Function(String dir)? previousOpener;

Future<void> _reloadTheme() => ThemeController.instance.reload();

Widget _app(
  Widget home, {
  Locale locale = const Locale('zh'),
  double textScale = 1.0,
}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  themeAnimationDuration: Duration.zero,
  builder: (BuildContext context, Widget? child) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: child ?? const SizedBox.shrink(),
  ),
  home: home,
);

void _setView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

double _effectiveScale(ThemeSettings settings, double system) =>
    settings.resolveTextScaler(TextScaler.linear(system)).scale(10) / 10;

class _CountingApi extends FakeFxApi {
  final Map<String, int> reads = <String, int>{};
  final Map<String, int> writes = <String, int>{};
  final List<String> written = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      reads[key] = (reads[key] ?? 0) + 1;
    }
    if (invocation.memberName == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      final value = invocation.namedArguments[#value] as String;
      writes[key] = (writes[key] ?? 0) + 1;
      written.add('$key=$value');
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

class _NormalizeFailApi extends FakeFxApi {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiSetConfig &&
        invocation.namedArguments[#key] == ThemeController.keyFontScaleMode) {
      return Future<void>.error(StateError('normalize write failed'));
    }
    return super.noSuchMethod(invocation);
  }
}

class _FontScaleWriteFailApi extends FakeFxApi {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiSetConfig &&
        invocation.namedArguments[#key] == ThemeController.keyFontScaleMode) {
      return Future<void>.error(StateError('font size save failed'));
    }
    return super.noSuchMethod(invocation);
  }
}

void _useMock(FakeFxApi custom) {
  RustLib.dispose();
  RustLib.initMock(api: custom);
}

Future<void> _pumpThemePage(
  WidgetTester tester, {
  Locale locale = const Locale('zh'),
  Size size = const Size(393, 900),
  double textScale = 1.0,
}) async {
  _setView(tester, size);
  await tester.pumpWidget(
    _app(const ThemeSettingsPage(), locale: locale, textScale: textScale),
  );
  await tester.pumpAndSettle();
}

Future<void> _settlePersist(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 200)),
  );
  await tester.pumpAndSettle();
}

Future<void> _ensureSliderVisible(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(_sliderKey));
  await tester.pumpAndSettle();
}

double _sliderTrackWidth(Rect rect) => (rect.width - 48).clamp(0.0, rect.width);

Offset _sliderStop(WidgetTester tester, int index) {
  final rect = tester.getRect(find.byKey(_sliderKey));
  const inset = 24.0;
  final trackWidth = _sliderTrackWidth(rect);
  return Offset(rect.left + inset + trackWidth * (index / 4), rect.center.dy);
}

String _currentLabel(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(_currentLabelKey)).data!;

String _labelFor(RstarStrings s, String mode) => switch (mode) {
  ThemeController.fontScaleModeFixedXs => s.themeFontSizeExtraSmall,
  ThemeController.fontScaleModeFixedS => s.themeFontSizeSmall,
  ThemeController.fontScaleModeFixedM => s.themeFontSizeMedium,
  ThemeController.fontScaleModeFixedL => s.themeFontSizeLarge,
  ThemeController.fontScaleModeFixedXl => s.themeFontSizeExtraLarge,
  ThemeController.fontScaleModeSystem => s.themeFontSizeFollowSystem,
  _ => s.themeFontSizeMedium,
};

Future<void> _scrollPageThrough(WidgetTester tester) async {
  final scrollable = tester.state<ScrollableState>(
    find.byType(Scrollable).first,
  );
  final max = scrollable.position.maxScrollExtent;
  for (var offset = 0.0; offset <= max; offset += 200) {
    scrollable.position.jumpTo(offset.clamp(0.0, max));
    await tester.pump();
    expect(tester.takeException(), isNull);
  }
  scrollable.position.jumpTo(max);
  await tester.pump();
  expect(tester.takeException(), isNull);
  scrollable.position.jumpTo(0);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    api = FakeFxApi();
    RustLib.dispose();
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

  group('B02 迁移映射与规范化（幂等）', () {
    test('旧 small → fixed_m；写新键、清旧键，系统 2.0x 下仍是 1.00x', () async {
      api.config['font_scale'] = 'small';
      await _reloadTheme();
      final settings = ThemeController.instance.settings.value;
      expect(settings.fontScaleMode, ThemeController.fontScaleModeFixedM);
      expect(api.config['font_scale_mode'], 'fixed_m');
      expect(api.config['font_scale'], '');
      expect(_effectiveScale(settings, 2.0), closeTo(1.00, 1e-9));
      expect(_effectiveScale(settings, 2.0), isNot(closeTo(2.00, 1e-9)));
    });

    test('旧 large → fixed_l；系统 2.0x 下仍是 1.10x，不叠加成 2.2x', () async {
      api.config['font_scale'] = 'large';
      await _reloadTheme();
      final settings = ThemeController.instance.settings.value;
      expect(settings.fontScaleMode, ThemeController.fontScaleModeFixedL);
      expect(api.config['font_scale_mode'], 'fixed_l');
      expect(api.config['font_scale'], '');
      expect(_effectiveScale(settings, 2.0), closeTo(1.10, 1e-9));
      expect(_effectiveScale(settings, 2.0), isNot(closeTo(2.20, 1e-9)));
    });

    test('旧 standard / 非法 / 缺失 → fixed_m，并写新键清旧键', () async {
      for (final legacy in <String>['standard', 'bogus', '']) {
        api.config.clear();
        if (legacy.isNotEmpty) api.config['font_scale'] = legacy;
        await _reloadTheme();
        final settings = ThemeController.instance.settings.value;
        expect(
          settings.fontScaleMode,
          ThemeController.fontScaleModeFixedM,
          reason: 'legacy=$legacy',
        );
        expect(api.config['font_scale_mode'], 'fixed_m');
        expect(api.config['font_scale'], '');
        expect(_effectiveScale(settings, 2.0), closeTo(1.00, 1e-9));
      }
    });

    test('幂等①：large 迁移后切回 system，模拟重启仍为 system', () async {
      api.config['font_scale'] = 'large';
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedL,
      );
      expect(api.config['font_scale'], '');

      await ThemeController.instance.setFontScaleMode(
        ThemeController.fontScaleModeSystem,
      );
      expect(api.config['font_scale_mode'], 'system');

      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeSystem,
      );
      expect(api.config['font_scale_mode'], 'system');
    });

    test('幂等②：font_scale_mode 已存在时绝不重跑旧键迁移/不读旧键', () async {
      final counting = _CountingApi()
        ..config['font_scale_mode'] = 'fixed_l'
        ..config['font_scale'] = 'large';
      _useMock(counting);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedL,
      );
      expect(counting.config['font_scale_mode'], 'fixed_l');
      expect(counting.config['font_scale'], 'large');
      expect(counting.reads['font_scale_mode'], 1);
      expect(counting.reads['font_scale'] ?? 0, 0);
      expect(counting.writes['font_scale_mode'] ?? 0, 0);
    });

    test(
      'WP-14 旧新键值规范化回写：fixed_small→fixed_m、fixed_large→fixed_l，幂等',
      () async {
        for (final entry in <(String, String)>[
          ('fixed_small', 'fixed_m'),
          ('fixed_large', 'fixed_l'),
        ]) {
          final counting = _CountingApi()
            ..config['font_scale_mode'] = entry.$1
            ..config['font_scale'] = 'large';
          _useMock(counting);
          await _reloadTheme();
          expect(
            ThemeController.instance.settings.value.fontScaleMode,
            entry.$2,
            reason: entry.$1,
          );
          expect(counting.config['font_scale_mode'], entry.$2);
          expect(counting.config['font_scale'], 'large');
          expect(counting.reads['font_scale'] ?? 0, 0);
          expect(counting.writes['font_scale_mode'], 1);
          expect(counting.written, <String>['font_scale_mode=${entry.$2}']);

          await _reloadTheme();
          expect(
            ThemeController.instance.settings.value.fontScaleMode,
            entry.$2,
            reason: '二次读取 ${entry.$1}',
          );
          expect(counting.writes['font_scale_mode'], 1);
        }
      },
    );

    test('新键为 system 时保持 system，不读旧键也不改旧键', () async {
      final counting = _CountingApi()
        ..config['font_scale_mode'] = 'system'
        ..config['font_scale'] = 'large';
      _useMock(counting);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeSystem,
      );
      expect(counting.config['font_scale_mode'], 'system');
      expect(counting.config['font_scale'], 'large');
      expect(counting.reads['font_scale'] ?? 0, 0);
      expect(counting.writes['font_scale_mode'] ?? 0, 0);
    });

    test('新键值非法：回落 fixed_m 并回写规范化值，不读旧键', () async {
      final counting = _CountingApi()
        ..config['font_scale_mode'] = 'bogus'
        ..config['font_scale'] = 'small';
      _useMock(counting);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedM,
      );
      expect(counting.config['font_scale_mode'], 'fixed_m');
      expect(counting.config['font_scale'], 'small');
      expect(counting.reads['font_scale'] ?? 0, 0);
      expect(counting.writes['font_scale_mode'], 1);

      await _reloadTheme();
      expect(counting.writes['font_scale_mode'], 1);
    });

    test('清旧键写入失败 best-effort：保留已迁移模式', () async {
      final failing = _ClearFailApi()..config['font_scale'] = 'large';
      _useMock(failing);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedL,
      );
      expect(failing.config['font_scale_mode'], 'fixed_l');
      expect(failing.config['font_scale'], 'large');
    });

    test('规范化回写失败 best-effort：内存仍使用规范化后的中档', () async {
      final failing = _NormalizeFailApi()
        ..config['font_scale_mode'] = 'fixed_small';
      _useMock(failing);
      await _reloadTheme();
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedM,
      );
      expect(failing.config['font_scale_mode'], 'fixed_small');
    });

    test('迁移与规范化纯函数：旧键与遗留新值全映射', () {
      expect(ThemeController.migrateLegacyFontScale('small'), 'fixed_m');
      expect(ThemeController.migrateLegacyFontScale('standard'), 'fixed_m');
      expect(ThemeController.migrateLegacyFontScale('large'), 'fixed_l');
      expect(ThemeController.migrateLegacyFontScale('bogus'), 'fixed_m');
      expect(ThemeController.migrateLegacyFontScale(''), 'fixed_m');
      expect(ThemeController.migrateLegacyFontScale(null), 'fixed_m');

      for (final mode in ThemeController.fontScaleFixedModes) {
        expect(ThemeController.normalizeFontScaleMode(mode), mode);
      }
      expect(ThemeController.normalizeFontScaleMode('system'), 'system');
      expect(ThemeController.normalizeFontScaleMode('fixed_small'), 'fixed_m');
      expect(ThemeController.normalizeFontScaleMode('fixed_large'), 'fixed_l');
      expect(ThemeController.normalizeFontScaleMode('bogus'), 'fixed_m');
      expect(ThemeController.normalizeFontScaleMode(''), 'fixed_m');
      expect(ThemeController.normalizeFontScaleMode(null), 'fixed_m');
    });

    test('setFontScaleMode 写入前规范化非法/遗留值', () async {
      await ThemeController.instance.setFontScaleMode('fixed_small');
      expect(api.config['font_scale_mode'], 'fixed_m');
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedM,
      );
      await ThemeController.instance.setFontScaleMode('bogus');
      expect(api.config['font_scale_mode'], 'fixed_m');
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

    testWidgets('五档固定倍率独立替换且不与系统 2.0x 叠加；system 仍钳制', (tester) async {
      const scales = <String, double>{
        ThemeController.fontScaleModeFixedXs: 0.80,
        ThemeController.fontScaleModeFixedS: 0.90,
        ThemeController.fontScaleModeFixedM: 1.00,
        ThemeController.fontScaleModeFixedL: 1.10,
        ThemeController.fontScaleModeFixedXl: 1.20,
      };
      for (final entry in scales.entries) {
        expect(
          await pumpEffective(tester, entry.key, 2.0),
          closeTo(entry.value, 1e-9),
          reason: entry.key,
        );
      }
      expect(
        await pumpEffective(tester, ThemeController.fontScaleModeSystem, 2.0),
        closeTo(2.0, 1e-9),
      );
      expect(
        await pumpEffective(tester, ThemeController.fontScaleModeSystem, 3.0),
        closeTo(2.0, 1e-9),
      );
      expect(
        await pumpEffective(tester, ThemeController.fontScaleModeSystem, 0.5),
        closeTo(0.85, 1e-9),
      );
      expect(await pumpEffective(tester, 'huge', 2.0), closeTo(1.0, 1e-9));
    });
  });

  group('主题设置页 · 五档字体滑块与可访问性', () {
    testWidgets('五档停靠点可点击切换、标签显示并持久化；重启保持', (tester) async {
      api.config.clear();
      await tester.runAsync(_reloadTheme);
      await _pumpThemePage(tester);
      await _ensureSliderVisible(tester);

      expect(find.text(zh.themeFontSize), findsOneWidget);
      expect(_currentLabel(tester), zh.themeFontSizeMedium);
      for (final mode in ThemeController.fontScaleFixedModes) {
        expect(
          find.byKey(ValueKey<String>('theme-font-size-tick-$mode')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(ValueKey<String>('theme-font-size-tick-$mode')),
              )
              .data,
          _labelFor(zh, mode),
        );
      }
      expect(
        tester.widget<Slider>(find.byKey(_sliderKey)).value,
        closeTo(2.0, 1e-9),
      );

      for (final index in <int>[0, 4, 1, 3, 2]) {
        await tester.tapAt(_sliderStop(tester, index));
        await _settlePersist(tester);
        final mode = ThemeController.fontScaleFixedModes[index];
        expect(api.config['font_scale_mode'], mode, reason: 'index=$index');
        expect(
          ThemeController.instance.settings.value.fontScaleMode,
          mode,
          reason: 'index=$index',
        );
        expect(_currentLabel(tester), _labelFor(zh, mode));
        expect(
          tester.widget<Slider>(find.byKey(_sliderKey)).value,
          closeTo(index.toDouble(), 1e-9),
        );
      }

      // 停在「大」(fixed_l)，模拟重启后从 configs 恢复。
      await tester.tapAt(_sliderStop(tester, 3));
      await _settlePersist(tester);
      expect(api.config['font_scale_mode'], 'fixed_l');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(_reloadTheme);
      await tester.pumpWidget(_app(const ThemeSettingsPage()));
      await tester.pumpAndSettle();
      await _ensureSliderVisible(tester);
      expect(_currentLabel(tester), zh.themeFontSizeLarge);
      expect(
        tester.widget<Slider>(find.byKey(_sliderKey)).value,
        closeTo(3.0, 1e-9),
      );
    });

    testWidgets('拖动中实时更新标签且不落库，松手仅落库一次', (tester) async {
      final counting = _CountingApi()..config['font_scale_mode'] = 'fixed_m';
      _useMock(counting);
      await tester.runAsync(_reloadTheme);
      await _pumpThemePage(tester);
      await _ensureSliderVisible(tester);
      expect(_currentLabel(tester), zh.themeFontSizeMedium);
      final sliderRect = tester.getRect(find.byKey(_sliderKey));
      final gesture = await tester.startGesture(sliderRect.center);
      await tester.pump();
      await gesture.moveBy(Offset(sliderRect.width * 0.6, 0));
      await tester.pump();
      expect(_currentLabel(tester), zh.themeFontSizeExtraLarge);
      expect(
        tester.widget<Slider>(find.byKey(_sliderKey)).value,
        closeTo(4.0, 1e-9),
      );
      expect(counting.writes['font_scale_mode'] ?? 0, 0);
      await gesture.up();
      await _settlePersist(tester);
      expect(counting.writes['font_scale_mode'], 1);
      expect(counting.written, <String>['font_scale_mode=fixed_xl']);
      expect(counting.config['font_scale_mode'], 'fixed_xl');
      expect(_currentLabel(tester), zh.themeFontSizeExtraLarge);
    });

    testWidgets('跟随系统开关：开启禁用滑块，关闭回到上次固定档', (tester) async {
      api.config.clear();
      await tester.runAsync(_reloadTheme);
      await _pumpThemePage(tester);
      await _ensureSliderVisible(tester);

      // 先切到大档，再开启跟随系统。
      await tester.tapAt(_sliderStop(tester, 3));
      await _settlePersist(tester);
      expect(api.config['font_scale_mode'], 'fixed_l');
      await tester.tap(find.byKey(_systemSwitchKey));
      await _settlePersist(tester);
      expect(api.config['font_scale_mode'], 'system');
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeSystem,
      );
      expect(tester.widget<Switch>(find.byKey(_systemSwitchKey)).value, isTrue);
      final disabled = tester.widget<Slider>(find.byKey(_sliderKey));
      expect(disabled.onChanged, isNull);
      expect(disabled.onChangeEnd, isNull);
      expect(_currentLabel(tester), zh.themeFontSizeFollowSystem);
      expect(find.text(zh.themeFontSizeFollowSystemHint), findsOneWidget);
      expect(find.text(zh.themeFontSizeFixedHint), findsNothing);

      // 开启时拖动/点击滑块不应改变设置或写库。
      await tester.tapAt(_sliderStop(tester, 0));
      await _settlePersist(tester);
      expect(api.config['font_scale_mode'], 'system');

      // 关闭跟随系统回到上一次固定档 fixed_l。
      await tester.tap(find.byKey(_systemSwitchKey));
      await _settlePersist(tester);
      expect(api.config['font_scale_mode'], 'fixed_l');
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedL,
      );
      expect(
        tester.widget<Switch>(find.byKey(_systemSwitchKey)).value,
        isFalse,
      );
      expect(
        tester.widget<Slider>(find.byKey(_sliderKey)).onChanged,
        isNotNull,
      );
      expect(_currentLabel(tester), zh.themeFontSizeLarge);
      expect(find.text(zh.themeFontSizeFixedHint), findsOneWidget);
      expect(find.text(zh.themeFontSizeFollowSystemHint), findsNothing);
    });

    testWidgets('初始为 system 时关闭跟随系统回落到中档 fixed_m', (tester) async {
      api.config.clear();
      api.config['font_scale_mode'] = 'system';
      await tester.runAsync(_reloadTheme);
      await _pumpThemePage(tester);
      await _ensureSliderVisible(tester);
      expect(tester.widget<Switch>(find.byKey(_systemSwitchKey)).value, isTrue);
      expect(_currentLabel(tester), zh.themeFontSizeFollowSystem);
      await tester.tap(find.byKey(_systemSwitchKey));
      await _settlePersist(tester);
      expect(api.config['font_scale_mode'], 'fixed_m');
      expect(_currentLabel(tester), zh.themeFontSizeMedium);
      expect(
        tester.widget<Slider>(find.byKey(_sliderKey)).value,
        closeTo(2.0, 1e-9),
      );
    });

    testWidgets('滑块持久化失败：SnackBar 提示并回滚标签与档位', (tester) async {
      final failing = _FontScaleWriteFailApi()
        ..config['font_scale_mode'] = 'fixed_m';
      _useMock(failing);
      await tester.runAsync(_reloadTheme);
      await _pumpThemePage(tester);
      await _ensureSliderVisible(tester);
      expect(_currentLabel(tester), zh.themeFontSizeMedium);

      await tester.tapAt(_sliderStop(tester, 4));
      await _settlePersist(tester);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text(zh.settingsSaveFailed), findsOneWidget);
      expect(failing.config['font_scale_mode'], 'fixed_m');
      expect(
        ThemeController.instance.settings.value.fontScaleMode,
        ThemeController.fontScaleModeFixedM,
      );
      expect(_currentLabel(tester), zh.themeFontSizeMedium);
      expect(
        tester.widget<Slider>(find.byKey(_sliderKey)).value,
        closeTo(2.0, 1e-9),
      );
    });

    testWidgets('320×640@2.0x 中文/英文主题页不溢出，滑块与开关可访问且命中区 ≥48dp', (tester) async {
      for (final testCase in <({Locale locale, RstarStrings s, String mode})>[
        (
          locale: const Locale('zh'),
          s: zh,
          mode: ThemeController.fontScaleModeFixedXl,
        ),
        (
          locale: const Locale('en'),
          s: en,
          mode: ThemeController.fontScaleModeFixedXl,
        ),
        (
          locale: const Locale('zh'),
          s: zh,
          mode: ThemeController.fontScaleModeSystem,
        ),
        (
          locale: const Locale('en'),
          s: en,
          mode: ThemeController.fontScaleModeSystem,
        ),
      ]) {
        api.config.clear();
        api.config['font_scale_mode'] = testCase.mode;
        await tester.runAsync(_reloadTheme);
        await _pumpThemePage(
          tester,
          locale: testCase.locale,
          size: const Size(320, 640),
          textScale: 2.0,
        );
        await _scrollPageThrough(tester);
        await _ensureSliderVisible(tester);
        expect(tester.takeException(), isNull, reason: '${testCase.locale}');
        final s = testCase.s;
        expect(find.text(s.themeFontSize), findsOneWidget);
        expect(_currentLabel(tester), isNotEmpty);
        for (final mode in ThemeController.fontScaleFixedModes) {
          final tick = find.byKey(
            ValueKey<String>('theme-font-size-tick-$mode'),
          );
          expect(tick, findsOneWidget);
          final rect = tester.getRect(tick);
          expect(rect.width, greaterThan(0));
          expect(rect.height, greaterThan(0));
        }
        final sliderFinder = find.byKey(_sliderKey);
        final sliderRect = tester.getRect(sliderFinder);
        expect(sliderRect.width, greaterThanOrEqualTo(48));
        expect(sliderRect.height, greaterThanOrEqualTo(48));
        expect(
          find.ancestor(
            of: sliderFinder,
            matching: find.byWidgetPredicate(
              (Widget w) =>
                  w is Semantics &&
                  (w.properties.label?.trim().isNotEmpty ?? false),
            ),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: sliderFinder,
            matching: find.byWidgetPredicate(
              (Widget w) =>
                  w is Tooltip && (w.message?.trim().isNotEmpty ?? false),
            ),
          ),
          findsWidgets,
        );
        final switchFinder = find.byKey(_systemSwitchKey);
        final switchRect = tester.getRect(switchFinder);
        expect(switchRect.width, greaterThanOrEqualTo(48));
        expect(switchRect.height, greaterThanOrEqualTo(48));
        expect(
          find.ancestor(
            of: switchFinder,
            matching: find.byWidgetPredicate(
              (Widget w) =>
                  w is Semantics &&
                  (w.properties.label?.trim().isNotEmpty ?? false),
            ),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: switchFinder,
            matching: find.byWidgetPredicate(
              (Widget w) =>
                  w is Tooltip && (w.message?.trim().isNotEmpty ?? false),
            ),
          ),
          findsWidgets,
        );
        final isSystem = testCase.mode == ThemeController.fontScaleModeSystem;
        final hint = isSystem
            ? s.themeFontSizeFollowSystemHint
            : s.themeFontSizeFixedHint;
        final otherHint = isSystem
            ? s.themeFontSizeFixedHint
            : s.themeFontSizeFollowSystemHint;
        await tester.scrollUntilVisible(
          find.text(hint),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text(hint), findsOneWidget);
        expect(find.text(otherHint), findsNothing);
        final hintParagraph = tester.renderObject<RenderParagraph>(
          find.text(hint),
        );
        expect(
          hintParagraph.didExceedMaxLines,
          isFalse,
          reason: '${testCase.locale}/${testCase.mode}: $hint',
        );
        final hintRect = tester.getRect(find.text(hint));
        expect(hintRect.width, greaterThan(0));
        expect(hintRect.height, greaterThan(0));
        expect(hintRect.left, greaterThanOrEqualTo(0));
        expect(hintRect.right, lessThanOrEqualTo(320));
      }
    });

    testWidgets('色点 48dp 热区、Semantics 标签与 Tooltip 均非空', (tester) async {
      api.config.clear();
      await tester.runAsync(_reloadTheme);
      await _pumpThemePage(tester);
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
