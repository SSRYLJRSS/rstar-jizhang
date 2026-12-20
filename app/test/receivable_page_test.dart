// 应收应付页（F2-02）：双页签、合计、部分确认与删除的展示层回归。
//
// 页面只依赖注入的 loader/confirmer/deleter，不启动 Rust；Rust 侧事务口径由
// bridge `pre_entries_stay_out_until_confirmed` 覆盖。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/receivable_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

DetailDto _row({
  required int id,
  required int detailType,
  required int amountCents,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: detailType,
  timeMs: DateTime(2026, 12, 2, 10, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: detailType == 1 ? '+' : '-',
  categoryName: detailType == 1 ? '工资' : '餐饮',
  accountName: '现金',
  remark: '',
  groupId: 0,
  categoryId: 0,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 1,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: false,
  dueDateMs: 0,
  photoCount: 0,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: '',

  comboName: '',

  splitParentId: 0,

  mergedIntoId: 0,

  importBatchId: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

Widget _host(Widget child) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  home: child,
);

void main() {
  final receive = <DetailDto>[
    _row(id: 1, detailType: 1, amountCents: 10_000),
    _row(id: 2, detailType: 1, amountCents: 20_000),
  ];
  final pay = <DetailDto>[_row(id: 3, detailType: 0, amountCents: 5_000)];

  testWidgets('应收/应付双页签与待确认合计', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var loads = 0;
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async {
            loads += 1;
            return type == 1 ? receive : pay;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('应收'), findsOneWidget);
    expect(find.text('应付'), findsOneWidget);
    expect(find.text('300.00'), findsNWidgets(2), reason: '应收合计');
    expect(find.text('工资'), findsNWidgets(2));

    await tester.tap(find.text('应付'));
    await tester.pumpAndSettle();
    expect(find.text('餐饮'), findsOneWidget);
    expect(find.text('50.00'), findsNWidgets(3), reason: '应付合计');
    expect(loads, greaterThanOrEqualTo(2));
  });

  testWidgets('长按多选后批量全额确认', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final batches = <List<int>>[];
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async =>
              type == 1 ? receive : const <DetailDto>[],
          batchConfirmer: (ids) async {
            batches.add(ids);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('工资').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('工资').last);
    await tester.pumpAndSettle();
    expect(find.text('已选 2 笔'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '批量确认'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认入账'));
    await tester.pumpAndSettle();

    expect(batches, <List<int>>[
      <int>[1, 2],
    ]);
  });

  testWidgets('部分确认按输入金额提交并刷新', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final confirmed = <(int, int)>[];
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async =>
              type == 1 ? receive : const <DetailDto>[],
          confirmer: (id, cents) async {
            confirmed.add((id, cents));
            return id;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('工资').first);
    await tester.pumpAndSettle();
    expect(find.text('确认应收应付'), findsOneWidget);
    final confirmField = tester.widget<TextField>(find.byType(TextField));
    expect(confirmField.decoration?.suffixText, isNull);
    expect(confirmField.decoration?.suffix, isNull);
    await tester.enterText(find.byType(TextField), '40.00');
    await tester.tap(find.text('确认入账'));
    await tester.pumpAndSettle();

    expect(confirmed, <(int, int)>[(1, 4000)]);
  });

  testWidgets('确认金额超过待确认金额时拒绝提交', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var calls = 0;
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async =>
              type == 1 ? receive : const <DetailDto>[],
          confirmer: (id, cents) async {
            calls += 1;
            return id;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('工资').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '100.01');
    await tester.tap(find.text('确认入账'));
    await tester.pumpAndSettle();

    expect(find.textContaining('确认金额需大于 0'), findsWidgets);
    expect(calls, 0);
  });

  testWidgets('删除待确认项先确认再回调', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final deleted = <int>[];
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async =>
              type == 1 ? receive : const <DetailDto>[],
          deleter: (id) async => deleted.add(id),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await tester.pumpAndSettle();
    expect(find.text('确认删除'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(deleted, <int>[1]);
  });

  testWidgets('确认金额 ≥1000 CNY 预填无千分位且可直接提交', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final confirmed = <(int, int)>[];
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async => type == 1
              ? <DetailDto>[_row(id: 1, detailType: 1, amountCents: 123456)]
              : const <DetailDto>[],
          confirmer: (id, cents) async {
            confirmed.add((id, cents));
            return id;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('工资').first);
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller?.text, '1234.56');
    await tester.tap(find.text('确认入账'));
    await tester.pumpAndSettle();
    expect(confirmed, <(int, int)>[(1, 123456)]);
  });

  testWidgets('次级页统一紧凑 AppBar 标题，行内不重复月日', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        ReceivablePage(
          initialBookId: 1,
          loader: (bookId, type) async =>
              type == 1 ? receive : const <DetailDto>[],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.widgetWithText(AppBar, '应收应付'), findsOneWidget);
    // 两笔同为 12-02：只保留日分组头一次，不在每行重复月日。
    expect(find.text('12-02'), findsOneWidget);
    expect(find.text('12-2'), findsNothing);
  });
}
