// UI-03 回归：首页账名下拉与抽屉。
//
// 依据 docs/ui-migration-v5/02-page-specs.md §2 / 04-work-packages.md UI-03：
// - 账名下拉含现有账本（当前项 check）、管理账本、新增账本；
// - 选择其他账本回调账本 id；切换编排先切库再刷新；
// - 抽屉不再重复账本名/本月结余，顶部无渐变，真实入口保留；
// - 应收应付已放开（B04），帮助仍受 kShowUnfinishedEntries 门控。
//
// 测试直接注入合成账本列表与回调，不触碰真实数据库。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

BookDto _book(int id, String name, {bool current = false}) => BookDto(
  id: id,
  name: name,
  currencyId: 0,
  currencyCode: 'CNY',
  monthStart: 1,
  icon: '',
  isCurrent: current,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
);

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: Scaffold(body: child),
);

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  group('首页账名下拉', () {
    testWidgets('显示当前账本 check、管理账本与新增账本，触控高度 ≥ 48dp', (tester) async {
      await tester.pumpWidget(
        _host(
          HomeBookMenu(
            bookName: '日常账本',
            books: <BookDto>[_book(1, '日常账本', current: true), _book(2, '旅行账本')],
            currentBookId: 1,
            onSelectBook: (_) {},
            onManageBooks: () {},
            onAddBook: () {},
          ),
        ),
      );

      final size = tester.getSize(find.byKey(homeBookMenuKey));
      expect(size.height, greaterThanOrEqualTo(48));

      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<CheckedPopupMenuItem<int>>(find.byKey(bookMenuItemKey(1)))
            .checked,
        isTrue,
      );
      expect(
        tester
            .widget<CheckedPopupMenuItem<int>>(find.byKey(bookMenuItemKey(2)))
            .checked,
        isFalse,
      );
      expect(find.text('管理账本'), findsOneWidget);
      expect(find.text('新增账本'), findsOneWidget);
    });

    testWidgets('选择其他账本回调 id；点当前账本不重复切换', (tester) async {
      final selected = <int>[];
      await tester.pumpWidget(
        _host(
          HomeBookMenu(
            bookName: '日常账本',
            books: <BookDto>[_book(1, '日常账本', current: true), _book(2, '旅行账本')],
            currentBookId: 1,
            onSelectBook: selected.add,
            onManageBooks: () {},
            onAddBook: () {},
          ),
        ),
      );

      // 点当前账本：菜单关闭但不触发切换。
      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuItemKey(1)));
      await tester.pumpAndSettle();
      expect(selected, isEmpty);

      // 点其他账本：回调其 id。
      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuItemKey(2)));
      await tester.pumpAndSettle();
      expect(selected, <int>[2]);
    });

    testWidgets('管理账本与新增账本分别进入真实入口回调', (tester) async {
      var managed = 0;
      var added = 0;
      await tester.pumpWidget(
        _host(
          HomeBookMenu(
            bookName: '日常账本',
            books: <BookDto>[_book(1, '日常账本', current: true)],
            currentBookId: 1,
            onSelectBook: (_) {},
            onManageBooks: () => managed++,
            onAddBook: () => added++,
          ),
        ),
      );

      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuManageKey));
      await tester.pumpAndSettle();
      expect(managed, 1);

      await tester.tap(find.byKey(homeBookMenuKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(bookMenuAddKey));
      await tester.pumpAndSettle();
      expect(added, 1);
    });
  });

  group('账本切换编排', () {
    test('先调用切换账本，再刷新首页', () async {
      final calls = <String>[];
      await switchBookAndRefresh(
        bookId: 7,
        doSwitch: (int id) async => calls.add('switch:$id'),
        refresh: () async => calls.add('refresh'),
      );
      expect(calls, <String>['switch:7', 'refresh']);
    });

    test('切换失败时不刷新首页', () async {
      final calls = <String>[];
      await expectLater(
        switchBookAndRefresh(
          bookId: 7,
          doSwitch: (int id) async => throw Exception('切换失败'),
          refresh: () async => calls.add('refresh'),
        ),
        throwsException,
      );
      expect(calls, isEmpty);
    });
  });

  group('启动提示链与联网总开关', () {
    testWidgets('总开关开启：先升级提示再 FX 同意；关闭：只保留本地升级提示', (tester) async {
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final calls = <String>[];
      Future<void> run() => showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async => calls.add('upgrade'),
        showFxConsent: () async => calls.add('fx-consent'),
      );

      await run();
      expect(calls, <String>['upgrade', 'fx-consent']);

      calls.clear();
      NetworkGate.instance.overrideForTest(enabled: false);
      await run();
      expect(calls, <String>['upgrade']);
    });

    testWidgets('gate 加载中跳过 FX 同意；attach 完成并开启后才进入，不被 _loading 误跳过', (
      tester,
    ) async {
      NetworkGate.instance.resetForTest();
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final calls = <String>[];
      final blocker = Completer<String>();
      NetworkGate.instance.configureForTest(
        readConfig: (String key) => blocker.future,
      );
      final attaching = NetworkGate.instance.attachStoreAndReload();
      expect(NetworkGate.instance.loading, isTrue);
      await showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async => calls.add('upgrade-loading'),
        showFxConsent: () async => calls.add('fx-consent-loading'),
      );
      expect(calls, <String>['upgrade-loading']);

      blocker.complete('1');
      await attaching;
      expect(NetworkGate.instance.enabled, isTrue);
      await showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async => calls.add('upgrade-ready'),
        showFxConsent: () async => calls.add('fx-consent-ready'),
      );
      expect(calls, <String>[
        'upgrade-loading',
        'upgrade-ready',
        'fx-consent-ready',
      ]);
    });

    testWidgets('启动 FX 同意：总开关关闭时不弹窗、不写 fx_consent_version/fx_enabled', (
      tester,
    ) async {
      final api = FakeFxApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      NetworkGate.instance.overrideForTest(enabled: false);
      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await showStartupNoticesSequence(
        context: ctx,
        showUpgradeNotices: () async {},
        showFxConsent: () => showFxConsentIfNeeded(
          context: ctx,
          acceptOnly: true,
          readConfig: (String key) => getConfig(key: key),
          loadSettings: fxGetSettings,
          acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
          updateSettings:
              ({
                required bool enabled,
                required String selfHostUrl,
                required List<String> sourceOrder,
              }) => fxSetSettings(
                input: FxSettingsInput(
                  enabled: enabled,
                  selfHostUrl: selfHostUrl,
                  sourceOrder: sourceOrder,
                ),
              ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('fx.consentDialog')),
        findsNothing,
      );
      expect(api.acceptConsentVersions, isEmpty);
      expect(api.setSettingsInputs, isEmpty);
      expect(api.config.containsKey(kFxConsentVersionKey), isFalse);
      expect(api.config.containsKey(kFxEnabledKey), isFalse);
    });
  });

  group('外壳悬浮球', () {
    test('「记一笔」只在首页显示', () {
      expect(shellFabVisible(0), isTrue);
      expect(shellFabVisible(1), isFalse);
      expect(shellFabVisible(2), isFalse);
    });
  });

  group('抽屉', () {
    testWidgets('无账本名/本月结余/渐变头部，已实装入口仍在', (tester) async {
      final routes = <String>[];
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: AppDrawer(onSelected: routes.add, showUnfinished: true),
          ),
        ),
      );

      // 不再重复账本上下文与装饰页头。
      expect(find.text('日常账本'), findsNothing);
      expect(find.text('本月结余'), findsNothing);
      expect(find.textContaining('已陪伴'), findsNothing);
      final gradientContainers = tester
          .widgetList<Container>(find.byType(Container))
          .where((Container c) {
            final decoration = c.decoration;
            return decoration is BoxDecoration && decoration.gradient != null;
          });
      expect(gradientContainers, isEmpty);

      // 真实入口全部保留。
      const labels = <String>[
        '自动记账',
        '周期记账',
        '报销管理',
        '设置',
        '数据备份与恢复',
        '账单导入与导出',
        '回收站',
        '应收应付',
      ];
      for (final label in labels) {
        expect(find.text(label), findsOneWidget, reason: '缺少抽屉入口: $label');
      }

      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(routes, contains('/settings'));

      await tester.tap(find.text('回收站'));
      await tester.pumpAndSettle();
      expect(routes, contains('/recycle'));
    });

    testWidgets('release 门控放开应收应付（B04）并继续隐藏帮助', (tester) async {
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: AppDrawer(onSelected: (_) {}, showUnfinished: false),
          ),
        ),
      );
      expect(find.text('应收应付'), findsOneWidget);
      expect(find.text('帮助与反馈'), findsNothing);
      expect(find.text('设置'), findsOneWidget);
    });
  });
}
