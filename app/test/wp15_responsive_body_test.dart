// WP-15 C04：宽屏 640dp 版心回归。
//
// 覆盖 680dp 断点边界、居中与自定义最大宽度；核心页在宽屏下限宽 640dp，
// AppBar / FAB / 自绘键盘不被版心拉伸或收窄；窄屏保持原样铺满。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/responsive_body.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/accounts_page.dart';
import 'package:rstar_flutter/src/pages/cycles_page.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/pages/theme_settings_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

import 'support/fx_test_support.dart';
import 'support/l10n_test_harness.dart';

Future<String> Function()? previousDirectory;
Future<AppInfo> Function(String dir)? previousOpener;

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  themeAnimationDuration: Duration.zero,
  home: home,
);

void _setView(WidgetTester tester, double width, {double height = 900}) {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

HomeSnapshot _emptySnapshot() {
  final now = DateTime.now();
  final monthStart = DateTime(now.year, now.month).millisecondsSinceEpoch;
  final monthEnd = DateTime(now.year, now.month + 1).millisecondsSinceEpoch;
  return HomeSnapshot(
    summary: HomeSummary(
      todayExpenseCents: 0,
      todayIncomeCents: 0,
      monthExpenseCents: 0,
      monthIncomeCents: 0,
      monthTransferCents: 0,
      monthStartMs: monthStart,
      monthEndMs: monthEnd,
    ),
    month: MonthDetailDto(
      year: now.year,
      month: now.month,
      monthStartMs: monthStart,
      monthEndMs: monthEnd,
      expenseCents: 0,
      incomeCents: 0,
      transferCents: 0,
      days: const <DayGroupDto>[],
    ),
    budgets: const BudgetsPageDto(
      month: '2026-12',
      rows: <BudgetRowDto>[],
      totalLimitCents: 0,
      monthSpentCents: 0,
      hasTotalBudget: false,
      groups: <CategoryGroupDto>[],
      categories: <CategoryDto>[],
    ),
  );
}

void main() {
  setUp(() {
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    final api = FakeFxApi();
    RustLib.dispose();
    RustLib.initMock(api: api);
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-wp15-responsive-test',
    );
    previousOpener = replaceOpenerForTest((String dir) async => makeAppInfo());
  });

  tearDown(() {
    replaceDirectoryProviderForTest(previousDirectory!);
    final opener = previousOpener;
    if (opener != null) replaceOpenerForTest(opener);
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    RustLib.dispose();
    clearTestPlatformLocale();
  });

  group('ResponsiveBody 断点与居中', () {
    test('常量：断点 680dp、版心 640dp', () {
      expect(kResponsiveBreakpoint, 680);
      expect(kResponsiveBodyMaxWidth, 640);
    });

    testWidgets('679 铺满；680/800/1024 限宽 640 且水平居中', (tester) async {
      const childKey = ValueKey<String>('responsive-child');
      for (final width in <double>[679, 680, 800, 1024]) {
        _setView(tester, width);
        await tester.pumpWidget(
          _app(
            Scaffold(
              body: ResponsiveBody(child: SizedBox.expand(key: childKey)),
            ),
          ),
        );
        await tester.pump();
        final rect = tester.getRect(find.byKey(childKey));
        final expected = width < 680 ? width : 640.0;
        expect(rect.width, expected, reason: 'width=$width');
        expect(rect.height, 900, reason: 'height bounded');
        expect(rect.left, (width - expected) / 2, reason: 'width=$width');
      }
    });

    testWidgets('支持自定义 maxWidth，且不超过可用宽度', (tester) async {
      const childKey = ValueKey<String>('responsive-custom');
      _setView(tester, 800);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: ResponsiveBody(
              maxWidth: 400,
              child: SizedBox.expand(key: childKey),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.getRect(find.byKey(childKey)).width, 400);
      expect(tester.getRect(find.byKey(childKey)).left, 200);

      _setView(tester, 700);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: ResponsiveBody(
              maxWidth: 900,
              child: SizedBox.expand(key: childKey),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.getRect(find.byKey(childKey)).width, 700);
    });
  });

  group('核心页宽屏版心（C04）', () {
    testWidgets('SettingsPage：内容区 640 居中，AppBar 保持全宽；680 边界生效', (tester) async {
      Widget page() => SettingsPage(
        showUnfinished: false,
        readHolidayOnline: (String _) async => '',
        writeHolidayOnline: (String _, String _) async {},
      );

      _setView(tester, 679);
      await tester.pumpWidget(_app(page()));
      await tester.pumpAndSettle();
      expect(find.byType(ResponsiveBody), findsOneWidget);
      final narrow = tester.getRect(find.byType(ListView));
      expect(narrow.width, 679);
      expect(tester.getRect(find.byType(AppBar)).width, 679);

      _setView(tester, 680);
      await tester.pumpWidget(_app(page()));
      await tester.pumpAndSettle();
      final boundary = tester.getRect(find.byType(ListView));
      expect(boundary.width, 640);
      expect(boundary.left, 20);
      expect(tester.getRect(find.byType(AppBar)).width, 680);

      _setView(tester, 800);
      await tester.pumpWidget(_app(page()));
      await tester.pumpAndSettle();
      final wide = tester.getRect(find.byType(ListView));
      expect(wide.width, 640);
      expect(wide.left, 80);
      final appBar = tester.getRect(find.byType(AppBar));
      expect(appBar.width, 800);
      expect(appBar.left, 0);
    });

    testWidgets('ThemeSettingsPage：内容区 640 居中，AppBar 全宽', (tester) async {
      _setView(tester, 800);
      await tester.runAsync(() => ThemeController.instance.reload());
      await tester.pumpWidget(_app(const ThemeSettingsPage()));
      await tester.pumpAndSettle();
      expect(find.byType(ResponsiveBody), findsOneWidget);
      final content = tester.getRect(find.byType(ListView));
      expect(content.width, 640);
      expect(content.left, 80);
      expect(tester.getRect(find.byType(AppBar)).width, 800);
    });

    testWidgets('HomePage：内容区 640 居中', (tester) async {
      _setView(tester, 800);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => _emptySnapshot(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ResponsiveBody), findsOneWidget);
      final refresh = tester.getRect(find.byType(RefreshIndicator));
      expect(refresh.width, 640);
      expect(refresh.left, 80);
    });

    testWidgets('AccountsPage（嵌入）：内容区 640 居中', (tester) async {
      _setView(tester, 800);
      await tester.pumpWidget(
        _app(
          AccountsPage(
            embedded: true,
            loadSnapshot: () async => AccountsSnapshot(
              page: const AccountsPageDto(
                accounts: <AccountRowDto>[],
                netTotalCents: 0,
              ),
              hideAmount: false,
              collapsed: const <int>{},
              info: makeAppInfo(),
              sharedLimits: const <SharedLimitDto>[],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ResponsiveBody), findsOneWidget);
      final rect = tester.getRect(find.byType(RefreshIndicator));
      expect(rect.width, 640);
      expect(rect.left, 80);
    });

    testWidgets('CyclesPage：内容区 640 居中，FAB 留在屏幕右下角', (tester) async {
      _setView(tester, 800);
      await tester.pumpWidget(
        _app(
          CyclesPage(
            loadPage: () async => const CyclesPageDto(
              rows: <CycleRowDto>[],
              accounts: <AccountDto>[],
            ),
            readConfig: (String _) async => '0',
            writeConfig: (String _, String _) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ResponsiveBody), findsOneWidget);
      final content = tester.getRect(
        find
            .descendant(
              of: find.byType(ResponsiveBody),
              matching: find.byType(Column),
            )
            .first,
      );
      expect(content.width, 640);
      expect(content.left, 80);
      final fab = tester.getRect(find.byType(FloatingActionButton));
      expect(fab.right, greaterThan(700));
      expect(fab.right, lessThanOrEqualTo(800));
      if (find.byType(AppBar).evaluate().isNotEmpty) {
        expect(tester.getRect(find.byType(AppBar)).width, 800);
      }
    });

    testWidgets('自绘键盘不被版心收窄（保持全宽）', (tester) async {
      _setView(tester, 800);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: KeyPad(
              againLabel: 'Save & add another',
              saveLabel: 'Save',
              onDigit: (int _) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.getRect(find.byType(KeyPad)).width, 800);
    });
  });
}
