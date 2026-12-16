// 多币种 C5 输入回归：千分位预填、0 位均分、负号域与小数位切换。
//
// 全部使用合成 DTO/固定币种 scope，不触碰 Rust、数据库或真实账单。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/budget_items_view.dart';
import 'package:rstar_flutter/src/pages/create/attr_picker_sheets.dart';
import 'package:rstar_flutter/src/pages/create/calculator_sheet.dart';
import 'package:rstar_flutter/src/pages/create/combo_account_sheet.dart';
import 'package:rstar_flutter/src/pages/create/refund_sheet.dart';
import 'package:rstar_flutter/src/rust/api.dart';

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

const List<AccountDto> _accounts = <AccountDto>[
  AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 0),
  AccountDto(id: 2, name: '储蓄卡', kind: 1, balanceCents: 0),
  AccountDto(id: 3, name: '信用卡', kind: 2, balanceCents: 0),
];

const List<MemberDto> _members = <MemberDto>[
  MemberDto(id: 1, bookId: 1, name: '甲', isDefault: true, avatarPath: ''),
  MemberDto(id: 2, bookId: 1, name: '乙', isDefault: false, avatarPath: ''),
  MemberDto(id: 3, bookId: 1, name: '丙', isDefault: false, avatarPath: ''),
];

Widget _host(
  CurrencyInfo currency,
  Future<void> Function(BuildContext context) onOpen,
) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    theme: buildLightTheme(),
    locale: const Locale('zh'),
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: Builder(
      builder: (BuildContext context) => Scaffold(
        body: Center(
          child: TextButton(
            onPressed: () => onOpen(context),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  ),
);

Widget _switchingHost(ValueNotifier<CurrencyInfo> currency, Widget child) =>
    ValueListenableBuilder<CurrencyInfo>(
      valueListenable: currency,
      builder: (BuildContext context, CurrencyInfo value, _) => CurrencyScope(
        currency: value,
        legacyAuditReadOnly: false,
        child: MaterialApp(
          theme: buildLightTheme(),
          locale: const Locale('zh'),
          supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: child,
        ),
      ),
    );

Future<void> _largeSurface(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(800, 1200));
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

Future<void> _openSheet(WidgetTester tester) async {
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

List<String> _fieldTexts(WidgetTester tester) => <String>[
  for (final f in tester.widgetList<TextField>(find.byType(TextField)))
    f.controller?.text ?? '',
];

void main() {
  testWidgets('成员分摊：≥1000 CNY 预填无千分位且可直接保存', (tester) async {
    await _largeSurface(tester);
    List<MemberShareDto>? result;
    await tester.pumpWidget(
      _host(_cny, (BuildContext context) async {
        result = await MemberSplitSheet.show(
          context: context,
          members: _members.sublist(0, 2),
          totalCents: 200000,
          initial: const <MemberShareDto>[
            MemberShareDto(memberId: 1, amountCents: 100000, isCustom: true),
            MemberShareDto(memberId: 2, amountCents: 100000, isCustom: true),
          ],
        );
      }),
    );
    await _openSheet(tester);
    expect(_fieldTexts(tester), <String>['1000.00', '1000.00']);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.map((MemberShareDto x) => x.amountCents), <int>[
      100000,
      100000,
    ]);
  });

  testWidgets('成员分摊 JPY 0 位均分：按主单位整数分配后可直接保存', (tester) async {
    await _largeSurface(tester);
    List<MemberShareDto>? result;
    await tester.pumpWidget(
      _host(_jpy, (BuildContext context) async {
        result = await MemberSplitSheet.show(
          context: context,
          members: _members.sublist(0, 2),
          totalCents: 300,
          initial: const <MemberShareDto>[],
        );
      }),
    );
    await _openSheet(tester);
    await tester.tap(find.text('平均分摊'));
    await tester.pumpAndSettle();
    expect(_fieldTexts(tester), <String>['2', '1']);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.map((MemberShareDto x) => x.amountCents), <int>[200, 100]);
  });

  testWidgets('成员分摊拒绝负号输入（非负域）', (tester) async {
    await _largeSurface(tester);
    List<MemberShareDto>? result;
    await tester.pumpWidget(
      _host(_cny, (BuildContext context) async {
        result = await MemberSplitSheet.show(
          context: context,
          members: _members.sublist(0, 2),
          totalCents: 100,
          initial: const <MemberShareDto>[
            MemberShareDto(memberId: 1, amountCents: 50, isCustom: true),
            MemberShareDto(memberId: 2, amountCents: 50, isCustom: true),
          ],
        );
      }),
    );
    await _openSheet(tester);
    await tester.enterText(find.byType(TextField).at(0), '-0.5');
    await tester.enterText(find.byType(TextField).at(1), '1.5');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(result, isNull);
    expect(find.text('分摊合计需等于账单金额'), findsOneWidget);
  });

  testWidgets('组合分账：≥1000 CNY 预填无千分位且可直接保存', (tester) async {
    await _largeSurface(tester);
    List<ComboPartInput>? result;
    await tester.pumpWidget(
      _host(_cny, (BuildContext context) async {
        result = await ComboAccountSheet.show(
          context: context,
          accounts: _accounts.sublist(0, 2),
          totalCents: 200000,
          initial: const <ComboPartInput>[
            ComboPartInput(
              accountId: 1,
              amountCents: 100000,
              targetAccountId: 0,
            ),
            ComboPartInput(
              accountId: 2,
              amountCents: 100000,
              targetAccountId: 0,
            ),
          ],
        );
      }),
    );
    await _openSheet(tester);
    expect(_fieldTexts(tester), <String>['1000.00', '1000.00']);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.map((ComboPartInput x) => x.amountCents), <int>[
      100000,
      100000,
    ]);
  });

  testWidgets('组合分账 JPY 0 位均分：按主单位整数分配后可直接保存', (tester) async {
    await _largeSurface(tester);
    List<ComboPartInput>? result;
    await tester.pumpWidget(
      _host(_jpy, (BuildContext context) async {
        result = await ComboAccountSheet.show(
          context: context,
          accounts: _accounts,
          totalCents: 400,
          initial: const <ComboPartInput>[],
        );
      }),
    );
    await _openSheet(tester);
    await tester.tap(find.text('平均分摊'));
    await tester.pumpAndSettle();
    expect(_fieldTexts(tester), <String>['2', '1', '1']);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.map((ComboPartInput x) => x.amountCents), <int>[
      200,
      100,
      100,
    ]);
  });

  testWidgets('组合分账拒绝负号输入（非负域）', (tester) async {
    await _largeSurface(tester);
    List<ComboPartInput>? result;
    await tester.pumpWidget(
      _host(_cny, (BuildContext context) async {
        result = await ComboAccountSheet.show(
          context: context,
          accounts: _accounts.sublist(0, 2),
          totalCents: 100,
          initial: const <ComboPartInput>[
            ComboPartInput(accountId: 1, amountCents: 50, targetAccountId: 0),
            ComboPartInput(accountId: 2, amountCents: 50, targetAccountId: 0),
          ],
        );
      }),
    );
    await _openSheet(tester);
    await tester.enterText(find.byType(TextField).at(0), '-0.5');
    await tester.enterText(find.byType(TextField).at(1), '1.5');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(result, isNull);
    expect(find.text('各账户金额合计需等于账单金额'), findsOneWidget);
  });

  testWidgets('退款编辑：≥1000 CNY 预填无千分位、可直接保存；负差额被拒绝', (tester) async {
    await _largeSurface(tester);
    final refund = RefundDto(
      id: 7,
      parentId: 1,
      accountId: 1,
      accountName: '现金',
      amountCents: 123456,
      differenceCents: 654321,
      timeMs: DateTime(2026, 12, 2, 10, 30).millisecondsSinceEpoch,
      remark: '合成退款',
    );
    RefundSaveInput? saved;
    await tester.pumpWidget(
      _host(_cny, (BuildContext context) async {
        await RefundManageSheet.show(
          context: context,
          parentId: 1,
          parentAmountCents: 2000000,
          parentAccountId: 1,
          defaultTimeMs: refund.timeMs,
          accounts: _accounts.sublist(0, 1),
          initial: <RefundDto>[refund],
          reload: () async => <RefundDto>[refund],
          onSave: (RefundSaveInput input) async => saved = input,
          onDelete: (_) async {},
        );
      }),
    );
    await _openSheet(tester);
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    final texts = _fieldTexts(tester);
    expect(texts[0], '1234.56');
    expect(texts[2], '6543.21');

    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.amountCents, 123456);
    expect(saved!.differenceCents, 654321);

    // 再次打开编辑器，负差额不在非负域接受。
    saved = null;
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(2), '-1');
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
    expect(find.text('退款差额格式不正确'), findsOneWidget);
  });

  testWidgets('计算器弹层在小数位 2↔0 切换后重建输入缓冲', (tester) async {
    await _largeSurface(tester);
    final currency = ValueNotifier<CurrencyInfo>(_cny);
    addTearDown(currency.dispose);
    await tester.pumpWidget(
      _switchingHost(
        currency,
        Builder(
          builder: (BuildContext context) => Center(
            child: TextButton(
              onPressed: () => CalculatorSheet.show(context: context),
              child: const Text('calc'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('calc'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('1'));
    await tester.pump();
    await tester.tap(find.text('2'));
    await tester.pump();
    await tester.tap(find.text('.'));
    await tester.pump();
    await tester.tap(find.text('3'));
    await tester.pump();
    expect(find.text('12.3'), findsOneWidget);

    currency.value = _jpy;
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);

    await tester.tap(find.text('.'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('12'), findsOneWidget);
  });

  testWidgets('周期预算编辑：≥1000 CNY 预填无千分位，保存校验不因逗号失败', (tester) async {
    await _largeSurface(tester);
    const edit = BudgetItemDto(
      id: 9,
      bookId: 1,
      groupId: 0,
      name: 'Synthetic budget',
      icon: '',
      amountCents: 123456,
      carryOverCents: 0,
      nextCarryOverMs: 0,
      transferAmountCents: 0,
      detailType: 0,
      periodType: 0,
      periodNum: 1,
      startMs: 0,
      endMs: 0,
      isRepeat: true,
      isCarryOver: false,
      scopeJson: '',
      sort: 0,
      showHome: true,
    );
    await tester.pumpWidget(
      _host(_cny, (BuildContext context) async {
        await showBudgetItemForm(
          context,
          bookId: 1,
          groups: const <BudgetGroupDto>[],
          edit: edit,
        );
      }),
    );
    await _openSheet(tester);
    final fields = tester
        .widgetList<TextField>(find.byType(TextField))
        .toList();
    expect(fields[1].controller?.text, '1234.56');

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('请填写有效金额'), findsNothing);
  });
}
