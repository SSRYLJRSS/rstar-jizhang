// WP-11a 回归：账户即流水（B01+A04）、三态账户表单与纯 Bug（A12）、
// 明细全量扁平金额排序与批量（B06/B10）、回收站 6 档计数与多 Scope 原子批量（B10/A11）。
//
// 仅使用合成数据与注入回调，不触碰真实账单与原生库。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart' show parseCreateRouteArgs;
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/accounts_page.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/pages/recycle_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const AppInfo _testInfo = AppInfo(
  bookId: 7,
  bookName: 'Synthetic',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

AccountRowDto _acc({
  required int id,
  required String name,
  int kind = 0,
  int balanceCents = 0,
  int billingDate = 0,
  int repayDate = 0,
  String sharedLimitGroup = '',
  int expireDateMs = 0,
  String cardNum = '',
  bool checked = false,
}) => AccountRowDto(
  id: id,
  name: name,
  kind: kind,
  balanceCents: balanceCents,
  limitCents: 0,
  maxLimitCents: 0,
  cardNum: cardNum,
  icon: '',
  expireDateMs: expireDateMs,
  sharedLimitGroup: sharedLimitGroup,
  billingDayMode: 0,
  includeInNet: true,
  billingDate: billingDate,
  repayDate: repayDate,
  repayDayType: 0,
  hideType: 0,
  sort: 0,
  currencyId: 0,
  checked: checked,
);

DetailDto _det({
  required int id,
  int detailType = 0,
  int amountCents = 100,
  int timeMs = 0,
  int accountId = 1,
  int targetAccountId = 0,
  String categoryName = 'Food',
  String accountName = 'Cash',
  String targetAccountName = '',
}) => DetailDto(
  id: id,
  bookId: 7,
  detailType: detailType,
  timeMs: timeMs,
  amountCents: amountCents,
  sign: switch (detailType) {
    1 => '+',
    2 => '⇄',
    _ => '-',
  },
  categoryName: categoryName,
  accountName: accountName,
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: accountId,
  targetAccountId: targetAccountId,
  targetAccountName: targetAccountName,
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
  preferentialCents: 0,
  refundCents: 0,
  comboGroupId: 0,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: 0,
  includeInBudget: true,
  budgetExclude: false,
  countsInRegularStats: detailType == 0 || detailType == 1,
  paid: true,
  dueDateMs: 0,
  photoCount: 0,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: '',
);

RecycleRowDto _rRow(int tab, int id, String title) => RecycleRowDto(
  tab: tab,
  id: id,
  title: title,
  amountText: tab == 0 ? '-12.00' : '',
  timeMs: 0,
  detailType: 0,
  remark: '',
  kind: 0,
  monthStart: 1,
  isPause: false,
  period: 0,
  imported: false,
);

Widget _app(
  Widget home, {
  Locale locale = const Locale('en'),
  Map<String, WidgetBuilder> routes = const <String, WidgetBuilder>{},
}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  routes: routes,
  home: home,
);

void main() {
  group('B01 + A04 · 账户即流水与转账目标腿', () {
    test('ListDrillFilter.fromRoute 兼容 /list?accountId= 查询参数与目标腿匹配', () {
      final drill = ListDrillFilter.fromRoute(
        const RouteSettings(name: '/list?accountId=42&title=CreditCard'),
      );
      expect(drill.accountId, 42);
      expect(drill.title, 'CreditCard');

      final sourceLeg = _det(
        id: 1,
        detailType: 2,
        accountId: 42,
        targetAccountId: 9,
      );
      final targetLeg = _det(
        id: 2,
        detailType: 2,
        accountId: 1,
        targetAccountId: 42,
      );
      final unrelated = _det(
        id: 3,
        detailType: 0,
        accountId: 1,
        targetAccountId: 0,
      );
      expect(drill.matches(sourceLeg), isTrue);
      expect(drill.matches(targetLeg), isTrue);
      expect(drill.matches(unrelated), isFalse);
    });

    testWidgets('账户流水展示转入目标腿方向标识、本月/全部切换与完整账户菜单', (tester) async {
      final calls = <(int startMs, int endMs)>[];
      final day1 = DateTime(2026, 3, 10, 9, 30).millisecondsSinceEpoch;
      final creditCard = _acc(id: 2, name: 'Visa', kind: 2, checked: true);
      final repayment = _det(
        id: 10,
        detailType: 2,
        amountCents: 50000,
        timeMs: day1,
        accountId: 1,
        targetAccountId: 2,
        categoryName: 'Transfer',
        accountName: 'Bank',
        targetAccountName: 'Visa',
      );

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
          theme: buildLightTheme(),
          onGenerateRoute: (settings) => MaterialPageRoute<void>(
            settings: const RouteSettings(
              name: '/list',
              arguments: <String, Object>{'accountId': 2, 'title': 'Visa'},
            ),
            builder: (_) => ListPage(
              initialInfo: _testInfo,
              loadAccountRows: (_) async => <AccountRowDto>[creditCard],
              loadMonth:
                  ({
                    required int bookId,
                    required int startMs,
                    required int endMs,
                    required int year,
                    required int month,
                    required int utcOffsetMs,
                  }) async {
                    calls.add((startMs, endMs));
                    return MonthDetailDto(
                      year: year,
                      month: month,
                      monthStartMs: startMs,
                      monthEndMs: endMs,
                      expenseCents: 0,
                      incomeCents: 0,
                      transferCents: 50000,
                      days: <DayGroupDto>[
                        DayGroupDto(
                          year: 2026,
                          month: 3,
                          day: 10,
                          weekdayIndex: 2,
                          expenseCents: 0,
                          incomeCents: 0,
                          rows: <DetailDto>[repayment],
                        ),
                      ],
                    );
                  },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 命中目标腿并展示 Incoming 方向标识；账户名移入副行后与时间同串。
      expect(find.text('Incoming'), findsOneWidget);
      expect(find.textContaining('Bank →Visa'), findsOneWidget);

      // 默认本月（startMs > 0），切全部后 startMs == 0。
      expect(calls.first.$1, greaterThan(0));
      await tester.tap(find.byKey(const Key('accountScopeAll')));
      await tester.pumpAndSettle();
      expect(calls.last.$1, 0);

      // 顶栏账户菜单保留全部原账户能力。
      await tester.tap(find.byKey(const Key('listAccountMenu')));
      await tester.pumpAndSettle();
      expect(find.text('Add entry for account'), findsOneWidget);
      expect(find.text('Edit account'), findsOneWidget);
      expect(find.text('Reconcile'), findsOneWidget);
      expect(find.text('Undo reconciliation'), findsOneWidget);
      expect(find.text('Unmark checked'), findsOneWidget);
      expect(find.text('Annual fee'), findsOneWidget);
    });

    test('parseCreateRouteArgs 兼容 int editId 与 Map{editId, initialAccountId, initialOccurredMs}', () {
      expect(parseCreateRouteArgs(42), (
        editId: 42,
        initialAccountId: null,
        initialOccurredMs: null,
      ));
      expect(parseCreateRouteArgs(<String, Object?>{'editId': 9}), (
        editId: 9,
        initialAccountId: null,
        initialOccurredMs: null,
      ));
      expect(parseCreateRouteArgs(<String, Object?>{'initialAccountId': 3}), (
        editId: null,
        initialAccountId: 3,
        initialOccurredMs: null,
      ));
      expect(
        parseCreateRouteArgs(<String, Object?>{
          'editId': 9,
          'initialAccountId': 3,
          'initialOccurredMs': 1700000000000,
        }),
        (editId: 9, initialAccountId: 3, initialOccurredMs: 1700000000000),
      );
      expect(parseCreateRouteArgs(null), (
        editId: null,
        initialAccountId: null,
        initialOccurredMs: null,
      ));
      expect(parseCreateRouteArgs('bad'), (
        editId: null,
        initialAccountId: null,
        initialOccurredMs: null,
      ));
      expect(parseCreateRouteArgs(<String, Object?>{}), (
        editId: null,
        initialAccountId: null,
        initialOccurredMs: null,
      ));
      expect(
        parseCreateRouteArgs(<String, Object?>{
          'editId': 'x',
          'initialAccountId': 'y',
          'initialOccurredMs': 'z',
        }),
        (editId: null, initialAccountId: null, initialOccurredMs: null),
      );
    });

    testWidgets('账户菜单「按此账户记一笔」向 /create 传 initialAccountId 并返回刷新', (
      tester,
    ) async {
      final pushedCreateArgs = <Object?>[];
      var monthLoads = 0;
      final day1 = DateTime(2026, 3, 10, 9, 30).millisecondsSinceEpoch;
      final creditCard = _acc(id: 2, name: 'Visa', kind: 2, checked: true);
      final expense = _det(
        id: 10,
        detailType: 0,
        amountCents: 3000,
        timeMs: day1,
        accountId: 2,
        categoryName: 'Lunch',
        accountName: 'Visa',
      );

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
          theme: buildLightTheme(),
          onGenerateRoute: (settings) {
            if (settings.name == '/create') {
              pushedCreateArgs.add(settings.arguments);
              final parsed = parseCreateRouteArgs(settings.arguments);
              return MaterialPageRoute<bool>(
                settings: settings,
                builder: (ctx) => Scaffold(
                  body: Column(
                    children: <Widget>[
                      Text(
                        'create:edit=${parsed.editId},acc=${parsed.initialAccountId}',
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(true),
                        child: const Text('mock-save'),
                      ),
                    ],
                  ),
                ),
              );
            }
            return MaterialPageRoute<void>(
              settings: const RouteSettings(
                name: '/list',
                arguments: <String, Object>{'accountId': 2, 'title': 'Visa'},
              ),
              builder: (_) => ListPage(
                initialInfo: _testInfo,
                loadAccountRows: (_) async => <AccountRowDto>[creditCard],
                loadMonth:
                    ({
                      required int bookId,
                      required int startMs,
                      required int endMs,
                      required int year,
                      required int month,
                      required int utcOffsetMs,
                    }) async {
                      monthLoads++;
                      return MonthDetailDto(
                        year: year,
                        month: month,
                        monthStartMs: startMs,
                        monthEndMs: endMs,
                        expenseCents: 3000,
                        incomeCents: 0,
                        transferCents: 0,
                        days: <DayGroupDto>[
                          DayGroupDto(
                            year: 2026,
                            month: 3,
                            day: 10,
                            weekdayIndex: 2,
                            expenseCents: 3000,
                            incomeCents: 0,
                            rows: <DetailDto>[expense],
                          ),
                        ],
                      );
                    },
              ),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(monthLoads, 1);

      // 账户菜单 → 按此账户记一笔 → 传 Map{initialAccountId: 2} 且保存返回触发重载。
      await tester.tap(find.byKey(const Key('listAccountMenu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add entry for account'));
      await tester.pumpAndSettle();
      expect(pushedCreateArgs.last, <String, Object?>{'initialAccountId': 2});
      expect(find.text('create:edit=null,acc=2'), findsOneWidget);
      await tester.tap(find.text('mock-save'));
      await tester.pumpAndSettle();
      expect(monthLoads, 2);

      // 点明细行仍传 int editId（向后兼容）。
      await tester.tap(find.text('Lunch'));
      await tester.pumpAndSettle();
      expect(pushedCreateArgs.last, 10);
      expect(find.text('create:edit=10,acc=null'), findsOneWidget);
      await tester.tap(find.text('mock-save'));
      await tester.pumpAndSettle();
      expect(monthLoads, 3);

      // 点 FAB 仍传 null。
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(pushedCreateArgs.last, isNull);
      expect(find.text('create:edit=null,acc=null'), findsOneWidget);
    });
  });

  group('A12 + 账户页纯 Bug', () {
    test('跨月还款日与短月月末钳位提醒（含当天、未来 3 天及账单日）', () {
      const s = RstarStringsEn();
      final card2 = _acc(id: 1, name: 'CMB', kind: 2, repayDate: 2);
      expect(
        creditTipForDate(<AccountRowDto>[card2], DateTime(2026, 12, 30), s),
        s.creditRepayNextMonthSoon('CMB', 3),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card2], DateTime(2026, 2, 28), s),
        s.creditRepayNextMonthSoon('CMB', 2),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card2], DateTime(2028, 2, 29), s),
        s.creditRepayNextMonthSoon('CMB', 2),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card2], DateTime(2026, 3, 2), s),
        s.creditRepayToday('CMB'),
      );

      // 短月月末钳位：当天提醒（4/30<-31、平年 2/28<-30/31、闰年 2/29<-30/31）。
      final card30 = _acc(id: 2, name: 'C30', kind: 2, repayDate: 30);
      final card31 = _acc(id: 3, name: 'C31', kind: 2, repayDate: 31);
      expect(
        creditTipForDate(<AccountRowDto>[card31], DateTime(2026, 4, 30), s),
        s.creditRepayToday('C31'),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card30], DateTime(2026, 2, 28), s),
        s.creditRepayToday('C30'),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card31], DateTime(2026, 2, 28), s),
        s.creditRepayToday('C31'),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card30], DateTime(2028, 2, 29), s),
        s.creditRepayToday('C30'),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card31], DateTime(2028, 2, 29), s),
        s.creditRepayToday('C31'),
      );

      // 短月月末未来 1..3 天提醒同样按钳位有效日计算。
      expect(
        creditTipForDate(<AccountRowDto>[card31], DateTime(2026, 4, 28), s),
        s.creditRepaySoon('C31', 2),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card31], DateTime(2026, 2, 26), s),
        s.creditRepaySoon('C31', 2),
      );
      expect(
        creditTipForDate(<AccountRowDto>[card31], DateTime(2028, 2, 26), s),
        s.creditRepaySoon('C31', 3),
      );

      // billingDate 短月月末钳位当天提醒。
      final billCard = _acc(id: 4, name: 'B31', kind: 2, billingDate: 31);
      expect(
        creditTipForDate(<AccountRowDto>[billCard], DateTime(2026, 4, 30), s),
        s.creditBillToday('B31'),
      );
      expect(
        creditTipForDate(<AccountRowDto>[billCard], DateTime(2026, 2, 28), s),
        s.creditBillToday('B31'),
      );
    });

    testWidgets('共享额度组清空回传 clearSharedLimitGroup: true，到期日清空同理', (
      tester,
    ) async {
      AccountSaveInput? captured;
      final edit = _acc(
        id: 7,
        name: 'Visa',
        kind: 2,
        sharedLimitGroup: 'family',
        expireDateMs: DateTime(2028, 6, 1).millisecondsSinceEpoch,
        cardNum: '6222',
      );
      await tester.pumpWidget(
        _app(
          CurrencyScope(
            currency: const CurrencyInfo(
              id: 0,
              code: 'CNY',
              symbol: '¥',
              decimals: 2,
            ),
            legacyAuditReadOnly: false,
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (_) => AccountFormSheet(
                      bookId: 7,
                      edit: edit,
                      save: (input) async => captured = input,
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('accountForm.clearSharedLimit')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('accountForm.clearSharedLimit')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Shared limit group cleared'), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('accountForm.clearExpireDate')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('accountForm.clearExpireDate')),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(captured, isNotNull);
      expect(captured!.sharedLimitGroup, isNull);
      expect(captured!.clearSharedLimitGroup, isTrue);
      expect(captured!.expireDateMs, isNull);
      expect(captured!.clearExpireDateMs, isTrue);
      expect(captured!.cardNum, '6222');
      expect(captured!.clearCardNum, isFalse);
    });

    testWidgets('maxLimit 禁止负数并报红字阻止保存', (tester) async {
      var saved = false;
      final edit = _acc(id: 7, name: 'Visa', kind: 2);
      await tester.pumpWidget(
        _app(
          CurrencyScope(
            currency: const CurrencyInfo(
              id: 0,
              code: 'CNY',
              symbol: '¥',
              decimals: 2,
            ),
            legacyAuditReadOnly: false,
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (_) => AccountFormSheet(
                      bookId: 7,
                      edit: edit,
                      save: (_) async => saved = true,
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final maxLimitField = find.byType(TextField).last;
      await tester.ensureVisible(maxLimitField);
      await tester.enterText(maxLimitField, '-500');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(saved, isFalse);
      expect(find.text('Limit cannot be negative'), findsWidgets);
    });

    testWidgets('对账弹窗非法输入保留原文并报错，合法输入返回分', (tester) async {
      int? result;
      final card = _acc(id: 3, name: 'Cash', balanceCents: 10000);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showAccountReconcileDialog(
                    context,
                    account: card,
                  );
                },
                child: const Text('reconcile'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('reconcile'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'abc');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Enter a valid actual balance'), findsOneWidget);
      expect(find.text('abc'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '123.45');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(result, 12345);
    });
  });

  group('B06 + B10 · 全量扁平金额排序与批量操作', () {
    testWidgets('全量扁平金额降序 + 行内 MM-dd HH:mm', (tester) async {
      final t1 = DateTime(2026, 3, 1, 8, 15).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 3, 2, 19, 45).millisecondsSinceEpoch;
      final t3 = DateTime(2026, 3, 3, 12, 0).millisecondsSinceEpoch;
      final small = _det(
        id: 1,
        amountCents: 500,
        timeMs: t3,
        categoryName: 'Small',
      );
      final big = _det(
        id: 2,
        amountCents: 90000,
        timeMs: t1,
        categoryName: 'Big',
      );
      final mid = _det(
        id: 3,
        amountCents: 12000,
        timeMs: t2,
        categoryName: 'Mid',
      );

      await tester.pumpWidget(
        _app(
          ListPage(
            initialInfo: _testInfo,
            loadMonth:
                ({
                  required int bookId,
                  required int startMs,
                  required int endMs,
                  required int year,
                  required int month,
                  required int utcOffsetMs,
                }) async => MonthDetailDto(
                  year: year,
                  month: month,
                  monthStartMs: startMs,
                  monthEndMs: endMs,
                  expenseCents: 0,
                  incomeCents: 0,
                  transferCents: 0,
                  days: <DayGroupDto>[
                    DayGroupDto(
                      year: 2026,
                      month: 3,
                      day: 3,
                      weekdayIndex: 2,
                      expenseCents: 500,
                      incomeCents: 0,
                      rows: <DetailDto>[small],
                    ),
                    DayGroupDto(
                      year: 2026,
                      month: 3,
                      day: 2,
                      weekdayIndex: 1,
                      expenseCents: 12000,
                      incomeCents: 0,
                      rows: <DetailDto>[mid],
                    ),
                    DayGroupDto(
                      year: 2026,
                      month: 3,
                      day: 1,
                      weekdayIndex: 0,
                      expenseCents: 90000,
                      incomeCents: 0,
                      rows: <DetailDto>[big],
                    ),
                  ],
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Sort:'));
      await tester.pumpAndSettle();

      expect(
        find.text('Sorted by amount (descending) across the current window'),
        findsOneWidget,
      );
      expect(find.textContaining('03-01 08:15'), findsOneWidget);
      expect(find.textContaining('03-02 19:45'), findsOneWidget);
      expect(find.textContaining('03-03 12:00'), findsOneWidget);

      final bigY = tester.getTopLeft(find.text('Big')).dy;
      final midY = tester.getTopLeft(find.text('Mid')).dy;
      final smallY = tester.getTopLeft(find.text('Small')).dy;
      expect(bigY, lessThan(midY));
      expect(midY, lessThan(smallY));
    });

    testWidgets('批量改日期保留原时分(timesMs)、批量取消核对、PopScope 退出多选、查询异常兜底', (
      tester,
    ) async {
      final t1 = DateTime(2026, 3, 1, 9, 25).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 3, 2, 21, 5).millisecondsSinceEpoch;
      BatchUpdateInput? updated;
      bool? checkedArg;
      List<int>? checkedIds;

      await tester.pumpWidget(
        _app(
          ListPage(
            initialInfo: _testInfo,
            updateBatch: (input) async => updated = input,
            setChecked: (ids, checked) async {
              checkedIds = ids;
              checkedArg = checked;
            },
            loadGroups: (_, _) async => throw Exception('boom'),
            loadMonth:
                ({
                  required int bookId,
                  required int startMs,
                  required int endMs,
                  required int year,
                  required int month,
                  required int utcOffsetMs,
                }) async => MonthDetailDto(
                  year: year,
                  month: month,
                  monthStartMs: startMs,
                  monthEndMs: endMs,
                  expenseCents: 0,
                  incomeCents: 0,
                  transferCents: 0,
                  days: <DayGroupDto>[
                    DayGroupDto(
                      year: 2026,
                      month: 3,
                      day: 1,
                      weekdayIndex: 0,
                      expenseCents: 200,
                      incomeCents: 0,
                      rows: <DetailDto>[
                        _det(id: 11, timeMs: t1, categoryName: 'One'),
                        _det(id: 22, timeMs: t2, categoryName: 'Two'),
                      ],
                    ),
                  ],
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // AppBar 批量按钮进入多选，系统返回优先退出多选。
      await tester.tap(find.byKey(const Key('listBatchToggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsNothing);

      // 再次进入并全选，测试批量取消核对。
      await tester.tap(find.byKey(const Key('listBatchToggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select all'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchAction_uncheck')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      expect(checkedIds, <int>[11, 22]);
      expect(checkedArg, isFalse);
      expect(find.text('Unchecked 2 entries'), findsOneWidget);

      // 批量改分类查询失败有兜底提示，不抛未捕获异常。
      await tester.tap(find.byKey(const Key('listBatchToggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select all'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchAction_category')));
      await tester.pumpAndSettle();
      expect(find.text('Failed to load entries; please retry'), findsOneWidget);

      // 批量改日期保留原有时分（timesMs 数组）。
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchAction_date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(updated, isNotNull);
      expect(updated!.timeMs, 0);
      expect(updated!.timesMs, isNotNull);
      expect(updated!.timesMs!.length, 2);
      final d1 = DateTime.fromMillisecondsSinceEpoch(
        updated!.timesMs![0].toInt(),
      );
      final d2 = DateTime.fromMillisecondsSinceEpoch(
        updated!.timesMs![1].toInt(),
      );
      expect((d1.hour, d1.minute), (9, 25));
      expect((d2.hour, d2.minute), (21, 5));
      expect(find.text('Updated date for 2 entries'), findsOneWidget);
    });
  });

  group('B10 + A11 · 回收站 6 档计数与多 Scope 原子批量', () {
    RecycleDto fullBin() => RecycleDto(
      details: <RecycleRowDto>[_rRow(0, 10, 'Lunch')],
      accounts: <RecycleRowDto>[_rRow(1, 20, 'Card')],
      groups: <RecycleRowDto>[_rRow(2, 30, 'FoodGrp')],
      categories: <RecycleRowDto>[_rRow(3, 31, 'Noodles')],
      books: <RecycleRowDto>[_rRow(4, 40, 'OldBook')],
      budgetGroups: <RecycleRowDto>[_rRow(5, 50, 'BGrp')],
      budgets: <RecycleRowDto>[_rRow(6, 51, 'FoodBudget')],
      cycles: <RecycleRowDto>[_rRow(7, 60, 'Rent')],
    );

    testWidgets('顶部 6 档计数正确合并 2+3 与 5+6', (tester) async {
      await tester.pumpWidget(
        _app(RecyclePage(loader: () async => fullBin(), bookId: 7)),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('recycle-count-category')),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('recycle-count-budget')),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('recycle-count-book')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('recycle-count-cycle')),
        findsOneWidget,
      );
    });

    testWidgets('三 scope 参数、组合分片提示、全回收站确认文案与整批回滚提示', (tester) async {
      final restored = <BatchRecycleInput>[];
      final purged = <BatchRecycleInput>[];
      var shouldFailRefund = false;

      await tester.pumpWidget(
        _app(
          RecyclePage(
            loader: () async => fullBin(),
            bookId: 7,
            batchRestore: (input) async {
              restored.add(input);
              if (shouldFailRefund) {
                throw const BridgeError(message: '退款父单仍在回收站，请先恢复父单');
              }
              return const BatchRecycleReportDto(
                requested: 1,
                affected: 1,
                extraComboMembers: 2,
              );
            },
            batchPurge: (input) async {
              purged.add(input);
              return const BatchRecycleReportDto(
                requested: 2,
                affected: 2,
                extraComboMembers: 0,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // scope=0 多选恢复：提示组合整组恢复并显示连带组合分片数。
      await tester.tap(find.byKey(const Key('recycleBatchToggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select all'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('recycleBatchRestoreBtn')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('entire group will be restored'),
        findsOneWidget,
      );
      await tester.tap(find.text('Restore'));
      await tester.pumpAndSettle();
      expect(restored.single.scope, 0);
      expect(restored.single.targets.single.tab, 0);
      expect(
        find.text('Restored 1 items (including 2 linked split parts)'),
        findsOneWidget,
      );

      // 退款父单仍在回收站时整批回滚并显示明确提示。
      shouldFailRefund = true;
      await tester.tap(find.text('Restore'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('restore it before restoring this refund'),
        findsOneWidget,
      );
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // 切到分类页签（2+3），scope=1 清空当前页签应传 internalTabs = [2, 3]。
      await tester.tap(
        find.byKey(const ValueKey<String>('recycle-count-category')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('recycleMoreMenu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear current tab'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete forever'));
      await tester.pumpAndSettle();
      expect(purged.first.scope, 1);
      expect(purged.first.internalTabs, Int64List.fromList(<int>[2, 3]));

      // scope=2 清空全回收站确认文案包含当前账本项数(7)与全局已删账本数(1)。
      await tester.tap(find.byKey(const Key('recycleMoreMenu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Empty entire recycle bin'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Permanently delete all 7 recycled items in the current book and 1 deleted books globally. This cannot be undone!',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Empty entire recycle bin'));
      await tester.pumpAndSettle();
      expect(purged.last.scope, 2);
      expect(purged.last.internalTabs, isEmpty);
    });
  });
}
