// UI-05 回归：搜索页全量合计与提示态、筛选页金额区间校验。
//
// 依据 docs/ui-migration-v5/02-page-specs.md §4.2 / 04-work-packages.md UI-05：
// - 搜索页只展示接口给出的 totalCount/totalAmountCents（当前页不得冒充全量）；
// - 占位文案「搜索金额、分类、备注」，无教学段落；最近搜索为空时整组隐藏；
// - 无结果提供「清除筛选」；
// - 筛选页最低金额高于最高金额时行内报错并禁用应用，主按钮显示真实「查看 N 笔」。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/saved_filter_store.dart';
import 'package:rstar_flutter/src/search_history_store.dart';

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'synthetic',
  currencyId: 0,
  monthStart: 1,
);

DetailDto _detail(int id, {int amountCents = 999, String name = 'row'}) =>
    DetailDto(
      comboGroupId: 0,
      id: id,
      detailType: 0,
      timeMs: 1_000 + id,
      amountCents: amountCents,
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
      bxState: 0,
      tagIds: Int64List(0),
      memberIds: Int64List(0),
      shopId: 0,
      shopName: '',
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
    );

SearchFilterDto _emptyFilter({int minCents = 0, int maxCents = 0}) =>
    SearchFilterDto(
      minCents: minCents,
      maxCents: maxCents,
      startMs: 0,
      endMs: 0,
      groupId: 0,
      categoryId: 0,
      accountId: 0,
      tagIds: Int64List(0),
      memberIds: Int64List(0),
      shopId: 0,
      currencyId: -1,
      bxState: -1,
      hasPhoto: false,
      hasRefund: false,
      hasPreferential: false,
      notIncludeOnly: false,
      sortByAmount: 0,
    );

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('en'),
  theme: buildLightTheme(),
  home: home,
);

/// 输入关键字并越过 300ms 防抖。
Future<void> _searchFor(WidgetTester tester, String keyword) async {
  await tester.enterText(find.byType(TextField), keyword);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

/// 内存搜索历史（不触碰 config/DB）。
class _FakeHistory extends SearchHistoryStore {
  final List<String> items = <String>[];

  @override
  Future<List<String>> load(int bookId) async => List<String>.of(items);

  @override
  Future<List<String>> add(int bookId, String text) async {
    items
      ..remove(text)
      ..insert(0, text);
    return List<String>.of(items);
  }

  @override
  Future<void> clear(int bookId) async => items.clear();
}

/// 内存常用筛选（不触碰 config/DB）。
class _FakeSavedFilters extends SavedFilterStore {
  final List<SavedFilter> items = <SavedFilter>[];

  @override
  Future<List<SavedFilter>> load(int bookId) async =>
      List<SavedFilter>.of(items);

  @override
  Future<List<SavedFilter>> save(
    int bookId,
    String name,
    SearchFilterDto filter,
  ) async {
    items.removeWhere((item) => item.name == name);
    items.insert(
      0,
      SavedFilter(id: '${items.length + 1}', name: name, filter: filter),
    );
    return List<SavedFilter>.of(items);
  }

  @override
  Future<List<SavedFilter>> delete(int bookId, String id) async {
    items.removeWhere((item) => item.id == id);
    return List<SavedFilter>.of(items);
  }
}

void main() {
  testWidgets('搜索：合计与笔数来自接口全量，不是当前页求和', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          pageSize: 2,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: <DetailDto>[
                  _detail(1, amountCents: 999, name: 'pageRow'),
                ],
                hasMore: true,
                totalCount: 37,
                totalAmountCents: 123456,
              ),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');

    // 当前页 1 笔 9.99，但全量是 37 笔 1,234.56。
    expect(find.textContaining('37 entries'), findsOneWidget);
    expect(find.text('1,234.56'), findsOneWidget);
    expect(find.text('-9.99'), findsOneWidget);
    expect(find.textContaining('1 entries'), findsNothing);
  });

  testWidgets('搜索：提示态只用占位文案，最近搜索为空时整组隐藏', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: const <DetailDto>[],
                hasMore: false,
                totalCount: 0,
                totalAmountCents: 0,
              ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Search amount, category or note'), findsOneWidget);
    // 不再显示教学段落与空的「最近搜索」分组。
    expect(
      find.text('Search by amount, category, tag, merchant and note'),
      findsNothing,
    );
    expect(find.text('Recent searches'), findsNothing);
  });

  testWidgets('搜索：无结果提供清除筛选并回到提示态', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: const <DetailDto>[],
                hasMore: false,
                totalCount: 0,
                totalAmountCents: 0,
              ),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'none');

    expect(find.byType(EmptyState), findsOneWidget);
    expect(find.text('Clear filters'), findsOneWidget);

    await tester.tap(find.text('Clear filters'));
    await tester.pump();
    await tester.pump();

    expect(find.byType(EmptyState), findsNothing);
    expect(find.text('Search amount, category or note'), findsOneWidget);
  });

  testWidgets('筛选：最低金额高于最高金额时行内报错并禁用应用', (tester) async {
    var countCalls = 0;
    await tester.pumpWidget(
      _app(
        SearchFilterPage(
          initial: SearchFilterResult(
            filter: _emptyFilter(minCents: 5000, maxCents: 1000),
            bookId: 1,
            bookName: 'synthetic',
          ),
          loadData: (bookId, bookName) async => const SearchFilterData(),
          loadCount: (bookId, filter) async {
            countCalls++;
            return 3;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text("Min amount can't be higher than max"), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'OK'),
    );
    expect(button.onPressed, isNull);
    // 非法区间不发查询。
    expect(countCalls, 0);
  });

  testWidgets('筛选：主按钮显示接口给出的「查看 N 笔」', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchFilterPage(
          initial: SearchFilterResult(
            filter: _emptyFilter(minCents: 1000, maxCents: 5000),
            bookId: 1,
            bookName: 'synthetic',
          ),
          loadData: (bookId, bookName) async => const SearchFilterData(),
          loadCount: (bookId, filter) async => 3,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('View 3 entries'), findsOneWidget);
  });

  testWidgets('筛选：首屏保留时间/金额/分类/账户，标签商家成员在更多条件内', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchFilterPage(
          initial: SearchFilterResult(
            filter: _emptyFilter(),
            bookId: 1,
            bookName: 'synthetic',
          ),
          loadData: (bookId, bookName) async => const SearchFilterData(),
          loadCount: (bookId, filter) async => 0,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Amount range'), findsOneWidget);
    expect(find.text('Date range'), findsOneWidget);
    expect(find.text('Category'), findsOneWidget);
    expect(find.text('Account'), findsOneWidget);
    expect(find.text('More filters'), findsOneWidget);

    // 折叠态不渲染「更多条件」里的行。
    expect(find.text('Tag'), findsNothing);
    expect(find.text('Merchant'), findsNothing);
    expect(find.text('Member'), findsNothing);

    await tester.tap(find.text('More filters'));
    await tester.pumpAndSettle();

    expect(find.text('Tag'), findsOneWidget);
    expect(find.text('Merchant'), findsOneWidget);
    expect(find.text('Member'), findsOneWidget);
  });

  testWidgets('搜索历史：提交后留存、空输入展示、可一键清空', (tester) async {
    final history = _FakeHistory();
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          historyStore: history,
          loadPage: (book, keyword, filter, limit, offset) async =>
              const SearchPageDto(
                rows: <DetailDto>[],
                hasMore: false,
                totalCount: 0,
                totalAmountCents: 0,
              ),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'milk');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(history.items, <String>['milk']);

    // 清空关键字 → 提示态展示历史 chip。
    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Recent searches'), findsOneWidget);
    expect(find.text('milk'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Clear'));
    await tester.pumpAndSettle();
    expect(history.items, isEmpty);
    expect(find.text('milk'), findsNothing);
  });

  testWidgets('常用筛选：点按套用条件重搜，长按删除方案', (tester) async {
    final saved = _FakeSavedFilters();
    saved.items.add(
      SavedFilter(
        id: '1',
        name: 'Coffee',
        filter: _emptyFilter(minCents: 1000, maxCents: 2000),
      ),
    );
    final filters = <SearchFilterDto>[];
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          savedFilterStore: saved,
          historyStore: _FakeHistory(),
          loadPage: (book, keyword, filter, limit, offset) async {
            filters.add(filter);
            return const SearchPageDto(
              rows: <DetailDto>[],
              hasMore: false,
              totalCount: 0,
              totalAmountCents: 0,
            );
          },
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Saved filters'), findsOneWidget);
    await tester.tap(find.text('Coffee'));
    await tester.pumpAndSettle();

    expect(filters, hasLength(1));
    expect(filters.single.minCents.toInt(), 1000);
    expect(filters.single.maxCents.toInt(), 2000);

    // 清空条件回到提示态，长按方案确认删除。
    await tester.tap(find.text('Clear filters'));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('Coffee'));
    await tester.pumpAndSettle();
    expect(find.text('Delete this saved filter?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(saved.items, isEmpty);
    expect(find.text('Coffee'), findsNothing);
  });
}
