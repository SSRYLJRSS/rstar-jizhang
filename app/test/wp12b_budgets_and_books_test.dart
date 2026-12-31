// WP-12b 回归：预算分组可达 / 周期回填 / 详情缺失不转圈 / 弹层内联报错 / 紧凑键盘 / 翻月 / 账本内联报错。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/books/book_form_sheet.dart';
import 'package:rstar_flutter/src/pages/budget_items_view.dart';
import 'package:rstar_flutter/src/pages/budgets_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

AppInfo _info({int monthStart = 1}) => AppInfo(
  bookId: 1,
  bookName: '日常账本',
  currencyId: 0,
  monthStart: monthStart,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

BudgetItemDto _item({
  int id = 1,
  int groupId = 10,
  String name = '咖啡预算',
  int periodType = 4,
  int periodNum = 45,
}) => BudgetItemDto(
  id: id,
  bookId: 1,
  groupId: groupId,
  name: name,
  icon: 'restaurant',
  amountCents: 10000,
  detailType: 0,
  periodType: periodType,
  periodNum: periodNum,
  startMs: 0,
  endMs: 0,
  isRepeat: true,
  isCarryOver: false,
  nextCarryOverMs: 0,
  carryOverCents: 0,
  transferAmountCents: 0,
  scopeJson: '',
  sort: 0,
  showHome: true,
);

BudgetStatsDto _stats() => const BudgetStatsDto(
  expenseCents: 2000,
  incomeCents: 0,
  balanceCents: -2000,
  detailCount: 2,
);

BudgetsPageDto _page(String month, {List<BudgetRowDto> rows = const []}) =>
    BudgetsPageDto(
      month: month,
      rows: rows,
      totalLimitCents: 0,
      monthSpentCents: 0,
      hasTotalBudget: false,
      groups: const <CategoryGroupDto>[],
      categories: const <CategoryDto>[],
    );

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('周期预算首个分组的编辑与删除按钮可达且回调正确', (tester) async {
    BudgetGroupDto? edited;
    BudgetGroupDto? deleted;
    const g1 = BudgetGroupDto(id: 10, bookId: 1, name: '生活', sort: 0);
    await tester.pumpWidget(
      _host(
        BudgetItemsView(
          snapshot: BudgetItemsSnapshot(
            groups: const <BudgetGroupDto>[g1],
            rows: <BudgetItemRow>[
              BudgetItemRow(
                item: _item(groupId: 10),
                stats: _stats(),
                startMs: 0,
                endMs: 1000,
              ),
            ],
          ),
          onAdd: () {},
          onEdit: (_) {},
          onDelete: (_) {},
          onTransfer: () {},
          onAddGroup: () {},
          onEditGroup: (g) => edited = g,
          onDeleteGroup: (g) => deleted = g,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final editBtn = find.byTooltip('编辑预算组');
    final deleteBtn = find.byTooltip('删除预算组');
    expect(editBtn, findsOneWidget);
    expect(deleteBtn, findsOneWidget);

    await tester.tap(editBtn);
    await tester.tap(deleteBtn);
    expect(edited?.id, 10);
    expect(deleted?.id, 10);
  });

  testWidgets('周期预算编辑自定义周期回填 _periodNumText，非法天数内联报错不静默回退', (tester) async {
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showBudgetItemForm(
              context,
              bookId: 1,
              groups: const <BudgetGroupDto>[],
              edit: _item(periodType: 4, periodNum: 45),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('45'), findsOneWidget);

    final daysField = find.widgetWithText(TextField, '45');
    await tester.enterText(daysField, '0');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final errFinder = find.text('预算周期天数须为正整数');
    await tester.dragUntilVisible(
      errFinder,
      find.byType(ListView).last,
      const Offset(0, -300),
    );
    expect(errFinder, findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('预算范围选择在 await 后卸载时不调用 setState', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final title in <String>['二级分类', '账户']) {
      final completer = Completer<Set<int>?>();
      var pickerCalls = 0;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showBudgetItemForm(
                context,
                bookId: 1,
                groups: const <BudgetGroupDto>[],
                pickScopeIdsForTest: () {
                  pickerCalls++;
                  return completer.future;
                },
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final tile = find.text(title);
      await tester.dragUntilVisible(
        tile,
        find.byType(ListView).last,
        const Offset(0, -250),
      );
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pump();
      expect(pickerCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      completer.complete(<int>{});
      await tester.pump();
      expect(tester.takeException(), isNull, reason: title);
    }
  });

  testWidgets('月度预算详情缺失预算时停止转圈并展示返回按钮', (tester) async {
    final start = DateTime(2026, 3, 1).millisecondsSinceEpoch;
    final end = DateTime(2026, 4, 1).millisecondsSinceEpoch;
    await tester.pumpWidget(
      _host(
        buildBudgetDetailPageForTest(
          budgetId: 999,
          monthStartMs: start,
          loadSnapshot: () async => BudgetsSnapshot(
            page: _page('2026-03'),
            info: _info(),
            monthStartMs: start,
            monthEndMs: end,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('加载预算详情失败，请重试'), findsOneWidget);
    expect(find.text('返回'), findsOneWidget);
  });

  testWidgets('月度预算表单默认收起 KeyPad，点限额行展开 compact 键盘且金额为 0 保存内联报错', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => buildBudgetFormSheetForTest(
                monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
                monthText: '2026-03',
                groups: const <CategoryGroupDto>[],
                categories: const <CategoryDto>[],
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(KeyPad), findsNothing);

    await tester.tap(find.text('限额').last);
    await tester.pumpAndSettle();
    final pad = tester.widget<KeyPad>(find.byType(KeyPad));
    expect(pad.mode, KeyPadMode.compact);

    await tester.tap(find.byKey(const ValueKey<String>('budget-form-save')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('budget-form-error')),
      findsOneWidget,
    );
    expect(find.text('预算金额须大于 0'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('月度预算 AppBar 提供上月/下月翻月按钮（B11-1）', (tester) async {
    final requested = <String>[];
    await tester.pumpWidget(
      _host(
        BudgetsPage(
          loadSnapshotAt: (anchorMs) async {
            final win = CalendarWindows.billingMonthAt(anchorMs, 1);
            final label = CalendarWindows.monthLabel(win);
            requested.add(label);
            return BudgetsSnapshot(
              page: _page(label),
              info: _info(),
              monthStartMs: win.startMs,
              monthEndMs: win.endMs,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final initial = requested.last;
    await tester.tap(find.byKey(const ValueKey<String>('budgets-prev-month')));
    await tester.pumpAndSettle();
    final prev = requested.last;
    expect(prev, isNot(initial));

    await tester.tap(find.byKey(const ValueKey<String>('budgets-next-month')));
    await tester.pumpAndSettle();
    expect(requested.last, initial);
  });

  testWidgets('账本表单空名称保存弹层内联报错，不使用 SnackBar', (tester) async {
    tester.view.physicalSize = const Size(393, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _host(
        const BookFormSheet(
          currencies: <CurrencyDto>[
            CurrencyDto(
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
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('book-form-save')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('book-form-error')),
      findsOneWidget,
    );
    expect(find.text('请输入账本名称'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });
}
