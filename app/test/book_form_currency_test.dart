// 多国货币 Stage 1 / C7：新建账本币种轮盘与编辑账本币种只读回归。
//
// 合成 DTO + RustLib mock，不触碰真实账本或 Rust。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/books/book_form_sheet.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

const CurrencyDto _cny = CurrencyDto(
  id: 0,
  code: 'CNY',
  name: '人民币',
  rateX1000: 1000,
  isBase: true,
  symbol: '¥',
  decimals: 2,
  decimalsUnknown: false,
  enabled: true,
  auto: false,
  custom: false,
  rateE8: 100000000,
  rateSource: 'base',
  rateDate: '',
  rateUpdatedMs: 0,
);

const CurrencyDto _usd = CurrencyDto(
  id: 2,
  code: 'USD',
  name: '美元',
  rateX1000: 7123,
  isBase: false,
  symbol: r'US$',
  decimals: 2,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 712340000,
  rateSource: 'manual',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _jpy = CurrencyDto(
  id: 4,
  code: 'JPY',
  name: '日元',
  rateX1000: 48,
  isBase: false,
  symbol: 'JP¥',
  decimals: 0,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 4800000,
  rateSource: 'frankfurter',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _bhd = CurrencyDto(
  id: 5,
  code: 'BHD',
  name: '第纳尔',
  rateX1000: 18000,
  isBase: false,
  symbol: '',
  decimals: 3,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 1800000000,
  rateSource: 'frankfurter',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

class _FakeBookApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};
  final List<({String name, int monthStart, int currencyId})> insertCalls =
      <({String name, int monthStart, int currencyId})>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiGetConfig:
        final key = invocation.namedArguments[#key] as String;
        return Future<String>.value(configs[key] ?? '');
      case #crateApiSetConfig:
        final key = invocation.namedArguments[#key] as String;
        configs[key] = invocation.namedArguments[#value] as String;
        return Future<void>.value();
      case #crateApiInsertBook:
        final name = invocation.namedArguments[#name] as String;
        final monthStart = (invocation.namedArguments[#monthStart] as int)
            .toInt();
        final currencyId = (invocation.namedArguments[#currencyId] as int)
            .toInt();
        insertCalls.add((
          name: name,
          monthStart: monthStart,
          currencyId: currencyId,
        ));
        return Future<AppInfo>.value(
          AppInfo(
            bookId: 9,
            bookName: name,
            currencyId: currencyId,
            monthStart: monthStart,
            displayCurrencyCode: currencyId == 2 ? 'USD' : 'CNY',
            displayCurrencySymbol: currencyId == 2 ? r'US$' : '¥',
            displayCurrencyDecimals: 2,
            currencyAudit: 0,
            legacyAuditReadOnly: false,
            pendingMigration: false,
          ),
        );
      case #crateApiUpdateBookIcon:
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

Widget _app({required WidgetBuilder sheetBuilder}) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  home: Scaffold(
    body: Builder(
      builder: (BuildContext context) => Center(
        child: TextButton(
          key: const ValueKey<String>('openSheet'),
          onPressed: () => showModalBottomSheet<void>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            backgroundColor: Tokens.transparent,
            builder: sheetBuilder,
          ),
          child: const Text('open'),
        ),
      ),
    ),
  ),
);

void main() {
  late _FakeBookApi api;

  setUp(() {
    api = _FakeBookApi();
    RustLib.initMock(api: api);
  });

  tearDown(() {
    RustLib.dispose();
  });

  Future<void> openSheet(WidgetTester tester, BookFormSheet sheet) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(_app(sheetBuilder: (_) => sheet));
    await tester.tap(find.byKey(const ValueKey<String>('openSheet')));
    await tester.pumpAndSettle();
  }

  testWidgets('新建账本用轮盘选择外币并写入 insertBook', (WidgetTester tester) async {
    await openSheet(
      tester,
      const BookFormSheet(currencies: <CurrencyDto>[_cny, _usd, _jpy, _bhd]),
    );

    expect(find.text('¥ CNY'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('bookForm.currency')));
    await tester.pumpAndSettle();
    expect(find.text('选择币种'), findsOneWidget);
    // 3 位小数币种不出现。
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.group.all')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-5')),
      findsNothing,
    );
    expect(find.textContaining('BHD'), findsNothing);

    await tester.drag(
      find.byKey(const ValueKey<String>('currencyWheel.wheel')),
      const Offset(0, -48),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text(r'US$ USD'), findsOneWidget);
    expect(find.text('美元'), findsOneWidget);
    expect(api.configs['fx_recent_currency_ids'], '2');

    await tester.enterText(find.byType(TextField).first, '美元账本');
    await tester.pumpAndSettle();
    final saveButton = find.widgetWithText(FilledButton, '保存');
    await tester.ensureVisible(saveButton);
    await tester.pumpAndSettle();
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(api.insertCalls, hasLength(1));
    expect(api.insertCalls.single.name, '美元账本');
    expect(api.insertCalls.single.currencyId, 2);
  });

  Future<void> openWheel(
    WidgetTester tester, {
    List<CurrencyDto> currencies = const <CurrencyDto>[_cny, _usd, _jpy, _bhd],
  }) async {
    await openSheet(tester, BookFormSheet(currencies: currencies));
    await tester.tap(find.byKey(const ValueKey<String>('bookForm.currency')));
    await tester.pumpAndSettle();
  }

  testWidgets('币种弹层为全宽底部 sheet：单标题、单关闭、顶圆角与拖把手', (WidgetTester tester) async {
    await openWheel(tester);
    final panelFinder = find.byKey(
      const ValueKey<String>('currencyWheel.panel'),
    );
    expect(panelFinder, findsOneWidget);
    expect(
      find.descendant(of: panelFinder, matching: find.text('选择币种')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.close')),
      findsOneWidget,
    );
    expect(find.byTooltip('取消'), findsOneWidget);
    expect(tester.getSize(panelFinder).width, 393);
    final material = tester.widget<Material>(panelFinder);
    final shape = material.shape as RoundedSuperellipseBorder;
    expect(shape.borderRadius, Tokens.brTop28);
    expect(material.color, buildLightTheme().colorScheme.surfaceContainerLow);
    final handle = find.byKey(const ValueKey<String>('currencyWheel.handle'));
    expect(handle, findsOneWidget);
    expect(tester.getSize(handle), const Size(32, 4));
  });

  testWidgets('关闭 X 不改变原币种', (WidgetTester tester) async {
    await openWheel(tester);
    await tester.tap(find.byKey(const ValueKey<String>('currencyWheel.close')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.panel')),
      findsNothing,
    );
    expect(find.text('¥ CNY'), findsOneWidget);
  });

  testWidgets('点遮罩与系统返回都保持原币种', (WidgetTester tester) async {
    await openWheel(tester);
    await tester.tapAt(const Offset(20, 80));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.panel')),
      findsNothing,
    );
    expect(find.text('¥ CNY'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('bookForm.currency')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.panel')),
      findsOneWidget,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.panel')),
      findsNothing,
    );
    expect(find.text('¥ CNY'), findsOneWidget);
  });

  testWidgets('最近分组列出已记录币种并可确认选币', (WidgetTester tester) async {
    api.configs['fx_recent_currency_ids'] = '4';
    await openWheel(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.group.recent')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-4')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-2')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text('JP¥ JPY'), findsOneWidget);
    expect(api.configs['fx_recent_currency_ids'], '4');
  });

  testWidgets('无可选币种时显示空态且确定禁用', (WidgetTester tester) async {
    await openWheel(tester, currencies: const <CurrencyDto>[]);
    final panelFinder = find.byKey(
      const ValueKey<String>('currencyWheel.panel'),
    );
    expect(
      find.descendant(of: panelFinder, matching: find.text('选择币种')),
      findsOneWidget,
    );
    expect(find.text('没有可用币种'), findsWidgets);
    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey<String>('currencyWheel.confirm')),
    );
    expect(confirm.onPressed, isNull);
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.panel')),
      findsNothing,
    );
  });

  testWidgets('分组与候选行暴露按钮/选中无障碍语义', (WidgetTester tester) async {
    final semantics = tester.ensureSemantics();
    await openWheel(tester);
    final commonTab = find.ancestor(
      of: find.byKey(const ValueKey<String>('currencyWheel.group.common')),
      matching: find.byWidgetPredicate(
        (Widget w) => w is Semantics && w.properties.button == true,
      ),
    );
    expect(commonTab, findsOneWidget);
    final tabProps = tester.widget<Semantics>(commonTab).properties;
    expect(tabProps.button, isTrue);
    expect(tabProps.selected, isTrue);
    final selectedRow = find.descendant(
      of: find.byKey(const ValueKey<String>('currencyWheel.item-0')),
      matching: find.byWidgetPredicate(
        (Widget w) => w is Semantics && w.properties.button == true,
      ),
    );
    expect(selectedRow, findsOneWidget);
    final rowProps = tester.widget<Semantics>(selectedRow).properties;
    expect(rowProps.label, 'CNY 人民币');
    expect(rowProps.selected, isTrue);
    semantics.dispose();
  });

  testWidgets('编辑账本不改币种且保留旧非 RMB 只读提示', (WidgetTester tester) async {
    const legacy = BookDto(
      id: 1,
      name: '旧美元账本',
      currencyId: 2,
      currencyCode: 'USD',
      monthStart: 1,
      icon: '',
      isCurrent: true,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 1,
      legacyAuditReadOnly: true,
    );
    await openSheet(
      tester,
      const BookFormSheet(edit: legacy, currencies: <CurrencyDto>[_cny, _usd]),
    );

    expect(find.text('创建后币种不可修改'), findsOneWidget);
    expect(find.textContaining('待币种审计'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('bookForm.currency')),
      findsNothing,
    );
  });
}
