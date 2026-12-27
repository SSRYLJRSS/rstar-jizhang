// RP-33：搜索 / 报销分页 UI 状态测试（空结果、加载中、失败重试、旧请求失效、
// 全量合计展示）。Rust 侧的 200/201、300/301 翻页不重不漏由 cargo test 覆盖；
// 这里通过注入 loader 验证页面状态机，不加载原生库。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/pages/reimburse_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

DetailDto _detail(int id, {int amount = 100, String name = 'row'}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: 1_000 + id,
  amountCents: amount,
  sign: '-',
  categoryName: name,
  accountName: 'cash',
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 1,
  preferentialCents: 0,
  refundCents: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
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

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'test',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

SearchPageDto _searchPage(
  List<DetailDto> rows, {
  bool hasMore = false,
  int totalCount = 0,
  int totalAmount = 0,
  int expenseCents = 0,
}) => SearchPageDto(
  rows: rows,
  hasMore: hasMore,
  totalCount: totalCount,
  expenseCents: expenseCents,
  incomeCents: 0,
  matchedNetCents: totalAmount,
);

ReimbursePageDto _pendingPage(
  List<DetailDto> rows, {
  bool hasMore = false,
  int totalCount = 0,
  int totalCents = 0,
}) => ReimbursePageDto(
  rows: rows,
  totalCents: totalCents,
  hasMore: hasMore,
  totalCount: totalCount,
);

Widget _app(Widget home) => MaterialApp(locale: const Locale('en'), home: home);

/// 进入搜索页并触发一次带关键字的搜索（300ms 防抖）。
Future<void> _searchFor(WidgetTester tester, String keyword) async {
  await tester.enterText(find.byType(TextField), keyword);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

void main() {
  testWidgets('搜索：空结果显示空态', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) async =>
              _searchPage(const <DetailDto>[], totalCount: 0),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'none');
    expect(find.byType(EmptyState), findsOneWidget);
  });

  testWidgets('搜索：加载中显示转圈，完成后显示全量合计', (tester) async {
    final gate = Completer<SearchPageDto>();
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) => gate.future,
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // 本页 2 行，但 totalCount/expenseCents 是 4 笔全量：界面必须展示 4 笔/4.00
    gate.complete(
      _searchPage(
        <DetailDto>[_detail(3, name: 'third'), _detail(2, name: 'second')],
        hasMore: true,
        totalCount: 4,
        totalAmount: 400,
        expenseCents: 400,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('4 entries'), findsOneWidget);
    expect(find.text('4.00'), findsOneWidget);
  });

  testWidgets('搜索：失败显示重试，重试成功恢复结果', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) async {
            calls++;
            if (calls == 1) throw StateError('boom');
            return _searchPage(<DetailDto>[_detail(1, name: 'recovered')]);
          },
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');
    await tester.pump();
    expect(find.textContaining('Load failed'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('recovered'), findsOneWidget);
    expect(find.textContaining('Load failed'), findsNothing);
  });

  testWidgets('搜索：旧请求晚到不会覆盖新查询结果', (tester) async {
    final first = Completer<SearchPageDto>();
    final second = Completer<SearchPageDto>();
    var calls = 0;
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) {
            calls++;
            return calls == 1 ? first.future : second.future;
          },
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'a');
    await _searchFor(tester, 'b');
    second.complete(_searchPage(<DetailDto>[_detail(2, name: 'second')]));
    await tester.pump();
    await tester.pump();
    // 旧请求晚到：token 已失效，必须丢弃
    first.complete(_searchPage(<DetailDto>[_detail(1, name: 'first')]));
    await tester.pump();
    await tester.pump();
    expect(find.text('second'), findsOneWidget);
    expect(find.text('first'), findsNothing);
  });

  testWidgets('报销：待报销合计取全量，已报销页签使用自身全量合计', (tester) async {
    await tester.pumpWidget(
      _app(
        ReimbursePage(
          initialBookId: 1,
          loadPending: (book, limit, offset) async => _pendingPage(
            <DetailDto>[_detail(1, amount: 1)],
            totalCount: 3,
            totalCents: 999,
          ),
          loadDone: (book, filter, limit, offset) async => _searchPage(
            const <DetailDto>[],
            totalCount: 0,
            totalAmount: 5_000,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    // 一行 0.01，但合计必须是 DTO 的全量 9.99
    expect(find.text('9.99'), findsOneWidget);

    await tester.tap(find.byType(Tab).at(1));
    await tester.pumpAndSettle();
    expect(find.text('50.00'), findsOneWidget);
  });

  testWidgets('报销：失败显示重试，重试成功恢复合计', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      _app(
        ReimbursePage(
          initialBookId: 1,
          loadPending: (book, limit, offset) async {
            calls++;
            if (calls == 1) throw StateError('boom');
            return _pendingPage(
              <DetailDto>[_detail(1, amount: 1)],
              totalCount: 1,
              totalCents: 100,
            );
          },
          loadDone: (book, filter, limit, offset) async =>
              _searchPage(const <DetailDto>[]),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Load failed'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('1.00'), findsOneWidget);
  });
}
