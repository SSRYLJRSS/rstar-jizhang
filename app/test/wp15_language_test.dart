// WP-15 B03：应用语言（system / zh / en）全链路回归。
//
// 覆盖：locale 解析与不支持语言回退中文、configs.app_language 持久化、
// Android 13+ 平台通道调用与 <13 / 平台异常安全降级、设置页切换后即时刷新
// 与重启/返回后保持。

import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart' show resolveAppLocale;
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

import 'support/fx_test_support.dart';
import 'support/l10n_test_harness.dart';

const MethodChannel _platformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

late FakeFxApi api;
final List<MethodCall> channelCalls = <MethodCall>[];
Future<String> Function()? previousDirectory;
Future<AppInfo> Function(String dir)? previousOpener;
Object? Function(MethodCall call) channelHandler = (_) => true;

TestDefaultBinaryMessenger _messenger() =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

Future<void> _flushPlatformCalls() async {
  // 用微任务而非 Timer：testWidgets 的 fake async 下 Future.delayed 不会自动
  // 完成，直接 await 会挂死；平台通道 mock 回调只需几轮微任务即可执行完。
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

Widget _harness({Key? key}) => ValueListenableBuilder<ThemeSettings>(
  key: key,
  valueListenable: ThemeController.instance.settings,
  builder: (BuildContext context, ThemeSettings settings, Widget? _) =>
      MaterialApp(
        locale: switch (settings.appLanguage) {
          ThemeController.appLanguageZh => const Locale('zh'),
          ThemeController.appLanguageEn => const Locale('en'),
          _ => null,
        },
        localeListResolutionCallback:
            (List<Locale>? locales, Iterable<Locale> supportedLocales) =>
                resolveAppLocale(
                  appLanguage: settings.appLanguage,
                  platformLocales: locales ?? const <Locale>[],
                ),
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        theme: buildLightTheme(),
        home: SettingsPage(
          showUnfinished: false,
          readHolidayOnline: (String _) async => '',
          writeHolidayOnline: (String _, String _) async {},
        ),
      ),
);

Future<void> _tapLanguageOption(WidgetTester tester, String value) async {
  await tester.scrollUntilVisible(
    find.byKey(settingsLanguageEntryKey),
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.tap(find.byKey(settingsLanguageEntryKey));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(settingsLanguageOptionKey(value)));
  await _settlePersist(tester);
}

/// 落库会触发 ensureDb 的真实文件 IO，FakeAsync 下需借 runAsync 推进后再重建。
Future<void> _settlePersist(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    channelCalls.clear();
    channelHandler = (MethodCall call) => true;
    api = FakeFxApi();
    RustLib.dispose();
    RustLib.initMock(api: api);
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-wp15-language-test',
    );
    previousOpener = replaceOpenerForTest((String dir) async => makeAppInfo());
    PlatformChannel.debugForceNative = true;
    _messenger().setMockMethodCallHandler(_platformChannel, (
      MethodCall call,
    ) async {
      channelCalls.add(call);
      return channelHandler(call);
    });
    await ThemeController.instance.reload();
    await _flushPlatformCalls();
    channelCalls.clear();
  });

  tearDown(() {
    _messenger().setMockMethodCallHandler(_platformChannel, null);
    PlatformChannel.debugForceNative = null;
    replaceDirectoryProviderForTest(previousDirectory!);
    final opener = previousOpener;
    if (opener != null) replaceOpenerForTest(opener);
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    RustLib.dispose();
    clearTestPlatformLocale();
  });

  group('resolveAppLocale（B03）', () {
    test('显式 zh / en 优先于平台语言', () {
      expect(
        resolveAppLocale(
          appLanguage: ThemeController.appLanguageZh,
          platformLocales: const <Locale>[Locale('en', 'US')],
        ),
        const Locale('zh'),
      );
      expect(
        resolveAppLocale(
          appLanguage: ThemeController.appLanguageEn,
          platformLocales: const <Locale>[Locale('zh', 'CN')],
        ),
        const Locale('en'),
      );
    });

    test('system 跟随平台首选支持语言，不支持语言回退中文', () {
      expect(
        resolveAppLocale(
          appLanguage: ThemeController.appLanguageSystem,
          platformLocales: const <Locale>[Locale('en', 'US'), Locale('zh')],
        ),
        const Locale('en'),
      );
      expect(
        resolveAppLocale(
          appLanguage: ThemeController.appLanguageSystem,
          platformLocales: const <Locale>[Locale('zh', 'CN')],
        ),
        const Locale('zh'),
      );
      expect(
        resolveAppLocale(
          appLanguage: ThemeController.appLanguageSystem,
          platformLocales: const <Locale>[Locale('fr', 'FR'), Locale('ja')],
        ),
        const Locale('zh'),
      );
      expect(
        resolveAppLocale(
          appLanguage: ThemeController.appLanguageSystem,
          platformLocales: const <Locale>[],
        ),
        const Locale('zh'),
      );
    });

    test('未知 appLanguage 值按 system 处理', () {
      expect(
        resolveAppLocale(
          appLanguage: 'fr',
          platformLocales: const <Locale>[Locale('en')],
        ),
        const Locale('en'),
      );
    });
  });

  group(
    'PlatformChannel.setApplicationLanguage（Android 13+ LocaleManager）',
    () {
      test('透传 language 参数并返回原生结果', () async {
        expect(await PlatformChannel.setApplicationLanguage('en'), isTrue);
        expect(channelCalls, hasLength(1));
        expect(channelCalls.single.method, 'setApplicationLanguage');
        expect(channelCalls.single.arguments, <String, Object?>{
          'language': 'en',
        });
      });

      test('Android <13 原生返回 false 时安全降级', () async {
        channelHandler = (_) => false;
        expect(await PlatformChannel.setApplicationLanguage('zh'), isFalse);

        channelHandler = (_) => null;
        expect(await PlatformChannel.setApplicationLanguage('system'), isFalse);
      });

      test('平台异常与缺失实现均安全降级为 false', () async {
        channelHandler = (_) =>
            throw PlatformException(code: 'locale_manager_failed');
        expect(await PlatformChannel.setApplicationLanguage('en'), isFalse);

        _messenger().setMockMethodCallHandler(_platformChannel, null);
        expect(await PlatformChannel.setApplicationLanguage('en'), isFalse);
      });
    },
  );

  group('ThemeController app_language 持久化', () {
    test('读取合法值并同步原生语言；非法值回落 system', () async {
      api.config[ThemeController.keyAppLanguage] = 'en';
      await ThemeController.instance.reload();
      await _flushPlatformCalls();
      expect(
        ThemeController.instance.settings.value.appLanguage,
        ThemeController.appLanguageEn,
      );
      expect(
        channelCalls.where(
          (MethodCall c) => c.method == 'setApplicationLanguage',
        ),
        isNotEmpty,
      );
      expect(channelCalls.last.arguments, <String, Object?>{'language': 'en'});

      channelCalls.clear();
      api.config[ThemeController.keyAppLanguage] = 'fr';
      await ThemeController.instance.reload();
      await _flushPlatformCalls();
      expect(
        ThemeController.instance.settings.value.appLanguage,
        ThemeController.appLanguageSystem,
      );
      expect(channelCalls.last.arguments, <String, Object?>{
        'language': 'system',
      });
    });

    test('setAppLanguage 写 configs.app_language、广播快照并同步原生', () async {
      await ThemeController.instance.setAppLanguage(
        ThemeController.appLanguageZh,
      );
      await _flushPlatformCalls();
      expect(api.config[ThemeController.keyAppLanguage], 'zh');
      expect(
        ThemeController.instance.settings.value.appLanguage,
        ThemeController.appLanguageZh,
      );
      expect(channelCalls.last.arguments, <String, Object?>{'language': 'zh'});

      await ThemeController.instance.setAppLanguage('bogus');
      await _flushPlatformCalls();
      expect(api.config[ThemeController.keyAppLanguage], 'system');
      expect(
        ThemeController.instance.settings.value.appLanguage,
        ThemeController.appLanguageSystem,
      );
      expect(channelCalls.last.arguments, <String, Object?>{
        'language': 'system',
      });
    });
  });

  group('设置页语言切换（B03）', () {
    testWidgets('zh → en 即时刷新、通知原生、返回/重启后保持', (tester) async {
      tester.view.physicalSize = const Size(480, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 平台为英文，显式 zh 仍应优先显示中文。
      setTestPlatformLocale(kTestLocaleEn);
      api.config[ThemeController.keyAppLanguage] =
          ThemeController.appLanguageZh;
      await tester.runAsync(() async {
        await ThemeController.instance.reload();
        await _flushPlatformCalls();
      });
      channelCalls.clear();

      await tester.pumpWidget(_harness());
      await tester.pumpAndSettle();
      expect(find.text('语言'), findsOneWidget);
      expect(find.text('简体中文'), findsOneWidget);

      // 打开语言选择弹层：三个选项 + Android 13 边界说明。
      await tester.scrollUntilVisible(
        find.byKey(settingsLanguageEntryKey),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(settingsLanguageEntryKey));
      await tester.pumpAndSettle();
      expect(find.text('跟随系统'), findsOneWidget);
      expect(find.text('英文'), findsOneWidget);
      expect(find.textContaining('Android 13'), findsOneWidget);

      await tester.tap(find.byKey(settingsLanguageOptionKey('en')));
      await _settlePersist(tester);
      expect(api.config[ThemeController.keyAppLanguage], 'en');
      expect(channelCalls.last.arguments, <String, Object?>{'language': 'en'});
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('English'), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('语言'), findsNothing);

      // 模拟离开再返回/重启：重新从 configs 读取并重建根应用，仍为英文。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await ThemeController.instance.reload();
        await _flushPlatformCalls();
      });
      await tester.pumpWidget(_harness(key: const ValueKey<String>('restart')));
      await tester.pumpAndSettle();
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('English'), findsOneWidget);
      expect(find.text('语言'), findsNothing);
    });

    testWidgets('system 跟随平台语言，平台切换后重建生效；显式 zh 覆盖平台', (tester) async {
      tester.view.physicalSize = const Size(480, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      setTestPlatformLocale(kTestLocaleEn);
      api.config[ThemeController.keyAppLanguage] =
          ThemeController.appLanguageSystem;
      await tester.runAsync(() async {
        await ThemeController.instance.reload();
        await _flushPlatformCalls();
      });
      channelCalls.clear();

      await tester.pumpWidget(_harness());
      await tester.pumpAndSettle();
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('Follow system'), findsOneWidget);

      // 平台语言改为中文：system 下重建根应用即显示中文。
      setTestPlatformLocale(kTestLocaleZh);
      await tester.pumpWidget(_harness(key: const ValueKey<String>('zh-sys')));
      await tester.pumpAndSettle();
      expect(find.text('语言'), findsOneWidget);
      expect(find.text('跟随系统'), findsOneWidget);

      // 平台改回英文，显式选择 zh：界面与原生都固定中文。
      setTestPlatformLocale(kTestLocaleEn);
      await tester.pumpWidget(_harness(key: const ValueKey<String>('en-sys')));
      await tester.pumpAndSettle();
      expect(find.text('Language'), findsOneWidget);
      await _tapLanguageOption(tester, ThemeController.appLanguageZh);
      expect(api.config[ThemeController.keyAppLanguage], 'zh');
      expect(channelCalls.last.arguments, <String, Object?>{'language': 'zh'});
      expect(find.text('语言'), findsOneWidget);
      expect(find.text('简体中文'), findsOneWidget);
      expect(find.text('Language'), findsNothing);

      // 切回 system 后原生清空应用级覆盖，界面回到平台英文。
      await _tapLanguageOption(tester, ThemeController.appLanguageSystem);
      expect(api.config[ThemeController.keyAppLanguage], 'system');
      expect(channelCalls.last.arguments, <String, Object?>{
        'language': 'system',
      });
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('Follow system'), findsOneWidget);
    });

    testWidgets('system 且平台为不支持语言（fr）时回退中文', (tester) async {
      tester.view.physicalSize = const Size(480, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      setTestPlatformLocale(const Locale('fr'));
      api.config[ThemeController.keyAppLanguage] =
          ThemeController.appLanguageSystem;
      await tester.runAsync(() async {
        await ThemeController.instance.reload();
        await _flushPlatformCalls();
      });

      await tester.pumpWidget(_harness());
      await tester.pumpAndSettle();
      expect(find.text('语言'), findsOneWidget);
      expect(find.text('跟随系统'), findsOneWidget);
      expect(find.text('Language'), findsNothing);
    });
  });
}
