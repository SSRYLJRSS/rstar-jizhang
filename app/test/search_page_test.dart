// UI-05 回归：搜索页全量合计与提示态、筛选页金额区间校验。
//
// 依据 v5 迁移期页面规格与工作包（内部文档已清理）：
// - 搜索页只展示接口给出的 totalCount / expenseCents / incomeCents（当前页不得冒充全量）；
// - 占位文案「搜索金额、分类、备注」，无教学段落；最近搜索为空时整组隐藏；
// - 无结果提供「清除筛选」；
// - 筛选页最低金额高于最高金额时行内报错并禁用应用，主按钮显示真实「查看 N 笔」。

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/category_avatar.dart';
import 'package:rstar_flutter/src/design/components/category_group_tile.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/list_page.dart' show DetailListRow;
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/photo/photo_thumb_strip.dart';
import 'package:rstar_flutter/src/record/model/record_models.dart';
import 'package:rstar_flutter/src/photo/photo_viewer_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/saved_filter_store.dart';
import 'package:rstar_flutter/src/search_history_store.dart';

import 'support/material_fonts.dart';

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'synthetic',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

DetailDto _detail(
  int id, {
  int amountCents = 999,
  String name = 'row',
  int photoCount = 0,
  String imgJson = '',
  int comboGroupId = 0,
  String accountName = 'cash',
  String remark = '',
  int fromSrc = 0,
  int refundCents = 0,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: comboGroupId,
  id: id,
  detailType: 0,
  timeMs: 1_000 + id,
  amountCents: amountCents,
  sign: '-',
  categoryName: name,
  accountName: accountName,
  remark: remark,
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: fromSrc,
  bxState: 0,
  preferentialCents: 0,
  refundCents: refundCents,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
  dueDateMs: 0,
  photoCount: photoCount,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: imgJson,

  comboName: '',

  splitParentId: 0,

  mergedIntoId: 0,

  importBatchId: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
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

List<({double width, Rect rect})> _amountSlots(
  WidgetTester tester,
  Finder scope,
) {
  final slots = find.descendant(
    of: scope,
    matching: find.byType(TrailingAmountColumn),
  );
  final out = <({double width, Rect rect})>[];
  for (var i = 0; i < slots.evaluate().length; i++) {
    final slot = slots.at(i);
    final width = tester.widget<TrailingAmountColumn>(slot).width;
    final rich = find.descendant(of: slot, matching: find.byType(RichText));
    expect(rich, findsOneWidget);
    out.add((width: width, rect: tester.getRect(rich)));
  }
  return out;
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
                expenseCents: 123456,
                incomeCents: 0,
                matchedNetCents: 0,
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
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 0,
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
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 0,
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

  testWidgets('筛选：首屏保留时间/金额/分类/账户，更多条件仅报销，币种与标签商家成员已隐藏', (tester) async {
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
    expect(find.text('Currency'), findsNothing);
    expect(find.text('Reimbursement'), findsNothing);
    expect(find.text('Tag'), findsNothing);
    expect(find.text('Merchant'), findsNothing);
    expect(find.text('Member'), findsNothing);

    await tester.ensureVisible(find.text('More filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('More filters'));
    await tester.pumpAndSettle();

    expect(find.text('Currency'), findsNothing);
    expect(find.text('Reimbursement'), findsOneWidget);
    expect(find.text('Tag'), findsNothing);
    expect(find.text('Merchant'), findsNothing);
    expect(find.text('Member'), findsNothing);
  });

  testWidgets('筛选：分类选择器复用直角分组行，左右两列无行间横线', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchFilterPage(
          initial: SearchFilterResult(
            filter: _emptyFilter(),
            bookId: 1,
            bookName: 'synthetic',
          ),
          loadData: (bookId, bookName) async => const SearchFilterData(
            tree: <CategoryGroupTreeDto>[
              CategoryGroupTreeDto(
                id: 1,
                name: 'Food',
                detailType: 0,
                categories: <CategoryDto>[
                  CategoryDto(id: 11, groupId: 1, name: 'Breakfast'),
                ],
              ),
              CategoryGroupTreeDto(
                id: 2,
                name: 'Transport',
                detailType: 0,
                categories: <CategoryDto>[
                  CategoryDto(id: 21, groupId: 2, name: 'Metro'),
                ],
              ),
            ],
          ),
          loadCount: (bookId, filter) async => 0,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Category'));
    await tester.pumpAndSettle();

    final context = tester.element(find.byKey(DualPanePicker.groupListKey));
    final hairline = Tokens.hairlineOf(context);
    final hairlineFinder = find.byWidgetPredicate(
      (Widget widget) =>
          widget is Container &&
          (widget.color == hairline ||
              (widget.decoration is BoxDecoration &&
                  (widget.decoration! as BoxDecoration).color == hairline)),
    );
    expect(find.byType(CategoryGroupTile), findsNWidgets(2));
    // 选择器内只剩两列之间的竖向分隔（Sheet 顶部的拖拽把手不属于双列）。
    expect(
      find.descendant(
        of: find.byType(DualPanePicker<RecordCategory>),
        matching: hairlineFinder,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(DualPanePicker.groupListKey),
        matching: hairlineFinder,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(DualPanePicker.itemListKey),
        matching: hairlineFinder,
      ),
      findsNothing,
    );
    final foodFinder = find.widgetWithText(CategoryGroupTile, 'Food');
    expect(tester.widget<CategoryGroupTile>(foodFinder).selected, isTrue);
    final bg =
        tester
                .widgetList<Container>(
                  find.descendant(
                    of: foodFinder,
                    matching: find.byType(Container),
                  ),
                )
                .firstWhere((Container c) => c.decoration is BoxDecoration)
                .decoration!
            as BoxDecoration;
    expect(bg.color, Tokens.fillOf(context));
    expect(bg.borderRadius, isNull);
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
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 0,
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
              expenseCents: 0,
              incomeCents: 0,
              matchedNetCents: 0,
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

  testWidgets('搜索：200 条结果首屏只构建视口内的行（SliverList 懒加载）', (tester) async {
    final rows = <DetailDto>[for (var i = 1; i <= 200; i++) _detail(i)];
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          pageSize: 200,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: rows,
                hasMore: false,
                totalCount: rows.length,
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 999 * rows.length,
              ),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');

    // 结果区确实走 sliver，而不是把 200 行一次性塞进 Column。
    expect(find.byType(SliverList), findsOneWidget);

    final built = tester.widgetList(find.byType(DetailListRow)).length;
    debugPrint('search_page 200-row first screen built rows = $built');
    expect(built, greaterThan(0));
    // 视口内 + cacheExtent 的行数上限（800×600 测试视口）。
    expect(built, lessThanOrEqualTo(16));
    expect(built, lessThan(200));

    // 摘要仍取接口全量，不受懒构建影响。
    expect(find.textContaining('200 entries'), findsOneWidget);
  });

  testWidgets('搜索：滚动一屏后构建行数仍受视口约束，加载更多照常触发', (tester) async {
    final offsets = <int>[];
    final firstPage = <DetailDto>[for (var i = 1; i <= 20; i++) _detail(i)];
    final secondPage = <DetailDto>[for (var i = 21; i <= 40; i++) _detail(i)];
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          pageSize: 20,
          loadPage: (book, keyword, filter, limit, offset) async {
            offsets.add(offset);
            return SearchPageDto(
              rows: offset == 0 ? firstPage : secondPage,
              hasMore: offset == 0,
              totalCount: 40,
              expenseCents: 0,
              incomeCents: 0,
              matchedNetCents: 999 * 40,
            );
          },
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
    await tester.pump();
    await tester.pump();

    // 滚动触底仍会按 offset 取下一页。
    expect(offsets, <int>[0, 20]);

    final built = tester.widgetList(find.byType(DetailListRow)).length;
    debugPrint('search_page after scroll built rows = $built');
    expect(built, lessThanOrEqualTo(24));
    expect(built, lessThan(40));

    await tester.pump();
  });

  testWidgets('搜索：结果卡保留表面色、行间分隔线与首末行圆角', (tester) async {
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          pageSize: 200,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: <DetailDto>[_detail(1), _detail(2), _detail(3)],
                hasMore: false,
                totalCount: 3,
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 999 * 3,
              ),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');

    // 行间仍是 1px 分隔线（3 行 → 2 条）。
    expect(find.byType(Divider), findsNWidgets(2));

    BoxDecoration decorationOf(Finder row) => tester
        .widgetList<DecoratedBox>(
          find.ancestor(of: row, matching: find.byType(DecoratedBox)),
        )
        .map((w) => w.decoration)
        .whereType<BoxDecoration>()
        .firstWhere((d) => d.border != null);

    final rows = find.byType(DetailListRow);
    final surface = buildLightTheme().colorScheme.surface;
    final first = decorationOf(rows.at(0));
    final middle = decorationOf(rows.at(1));
    final last = decorationOf(rows.at(2));

    // 卡片表面色 + 左右发丝线保留；浅色主题的分层阴影也随行保留。
    expect(first.color, surface);
    expect(first.border, isNotNull);
    expect(first.boxShadow, isNotEmpty);
    // 首行上圆角、末行下圆角，中间行直角（与原整卡观感一致）。
    BorderRadius radiusOf(BoxDecoration d) => d.borderRadius! as BorderRadius;
    expect(radiusOf(first).topLeft.x, 16);
    expect(radiusOf(first).bottomLeft.x, 0);
    expect(radiusOf(middle).topLeft.x, 0);
    expect(radiusOf(middle).bottomLeft.x, 0);
    expect(radiusOf(last).topLeft.x, 0);
    expect(radiusOf(last).bottomLeft.x, 16);
  });

  testWidgets('搜索：点结果行仍进入编辑页', (tester) async {
    int? openedId;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        theme: buildLightTheme(),
        home: SearchPage(
          initialInfo: _info,
          pageSize: 200,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: <DetailDto>[_detail(7), _detail(8), _detail(9)],
                hasMore: false,
                totalCount: 3,
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 999 * 3,
              ),
        ),
        onGenerateRoute: (settings) {
          if (settings.name == '/create') {
            openedId = settings.arguments as int?;
            return MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('edit')),
            );
          }
          return null;
        },
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');

    await tester.tap(find.byType(DetailListRow).first);
    await tester.pumpAndSettle();

    expect(openedId, 7);
    expect(find.text('edit'), findsOneWidget);
  });

  testWidgets('有图结果行显示缩略条，点击打开查看器；无图不占位', (tester) async {
    debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          pageSize: 10,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: <DetailDto>[
                  _detail(
                    1,
                    photoCount: 2,
                    imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
                  ),
                  _detail(2),
                ],
                hasMore: false,
                totalCount: 2,
                expenseCents: 0,
                incomeCents: 0,
                matchedNetCents: 1998,
              ),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');

    expect(find.byType(PhotoThumbStrip), findsOneWidget);
    await tester.tap(find.byKey(photoThumbKey(0)));
    await tester.pumpAndSettle();

    expect(find.byType(PhotoViewerPage), findsOneWidget);
    expect(find.text('1 / 2'), findsOneWidget);
  });

  testWidgets('旧保存筛选：currencyId=1 套用后防御性归一 -1，并能显示新 identity 明细', (
    tester,
  ) async {
    final saved = _FakeSavedFilters();
    saved.items.add(
      SavedFilter(
        id: '1',
        name: 'Legacy',
        filter: SearchFilterDto(
          minCents: 1000,
          maxCents: 0,
          startMs: 0,
          endMs: 0,
          groupId: 0,
          categoryId: 0,
          accountId: 0,
          currencyId: 1,
          bxState: -1,
          hasPhoto: false,
          hasRefund: false,
          hasPreferential: false,
          notIncludeOnly: false,
          sortByAmount: 0,
        ),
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
            return SearchPageDto(
              rows: <DetailDto>[_detail(1, amountCents: 1234, name: 'row')],
              hasMore: false,
              totalCount: 1,
              expenseCents: 1234,
              incomeCents: 0,
              matchedNetCents: 1234,
            );
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Legacy'));
    await tester.pumpAndSettle();

    expect(filters, isNotEmpty);
    expect(filters.last.currencyId, -1);
    expect(find.text('-12.34'), findsOneWidget);
    expect(find.text('12.34'), findsOneWidget);
  });

  testWidgets('旧保存筛选 JSON 载入/保存均归一 currencyId=-1', (tester) async {
    String? stored;
    final store = SavedFilterStore(
      readConfig: (String key) async {
        if (key != 'saved_filters_9') return '';
        return stored ??
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'id': 'old-1',
                'name': 'Old',
                'filter': <String, Object?>{
                  'minCents': 100,
                  'maxCents': 500,
                  'currencyId': 1,
                  'bxState': -1,
                },
              },
            ]);
      },
      writeConfig: (String key, String value) async => stored = value,
    );

    final loaded = await store.load(9);
    expect(loaded, hasLength(1));
    expect(loaded.single.name, 'Old');
    expect(loaded.single.filter.currencyId, -1);
    expect(loaded.single.filter.minCents.toInt(), 100);
    expect(loaded.single.filter.maxCents.toInt(), 500);

    final toSave = SearchFilterDto(
      minCents: 100,
      maxCents: 500,
      startMs: 0,
      endMs: 0,
      groupId: 0,
      categoryId: 0,
      accountId: 0,
      currencyId: 7,
      bxState: -1,
      hasPhoto: false,
      hasRefund: false,
      hasPreferential: false,
      notIncludeOnly: false,
      sortByAmount: 0,
    );
    final normalized = SavedFilterStore.normalizeFilter(toSave);
    expect(normalized.currencyId, -1);
    expect(normalized.minCents.toInt(), 100);
    expect(normalized.maxCents.toInt(), 500);

    await store.save(9, 'Saved', toSave);
    final decoded = jsonDecode(stored!) as List<dynamic>;
    final savedJson = decoded.cast<Map<String, dynamic>>().firstWhere(
      (m) => m['name'] == 'Saved',
    );
    final filterJson = savedJson['filter'] as Map<String, dynamic>;
    expect(filterJson['currencyId'], -1);
    final reloaded = await store.load(9);
    final savedItem = reloaded.firstWhere((item) => item.name == 'Saved');
    expect(savedItem.filter.currencyId, -1);
  });

  testWidgets('筛选切到跨账本 JPY 0 位：结果汇总与行按目标小数位显示纯数字', (tester) async {
    const cnyBook = BookDto(
      id: 1,
      name: '人民币账本',
      currencyId: 0,
      currencyCode: 'CNY',
      monthStart: 1,
      icon: '',
      isCurrent: true,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
    );
    const jpyBook = BookDto(
      id: 3,
      name: '日元账本',
      currencyId: 3,
      currencyCode: 'JPY',
      monthStart: 1,
      icon: '',
      isCurrent: false,
      displayCurrencyCode: 'JPY',
      displayCurrencySymbol: 'JP¥',
      displayCurrencyDecimals: 0,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
    );
    const books = <BookDto>[cnyBook, jpyBook];
    final loadedBooks = <int>[];
    final searchBookIds = <int>[];
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          historyStore: _FakeHistory(),
          savedFilterStore: _FakeSavedFilters(),
          filterDataLoader: (int bookId, String bookName) async {
            loadedBooks.add(bookId);
            return const SearchFilterData(books: books);
          },
          filterCountLoader: (int bookId, SearchFilterDto filter) async => 1,
          loadPage: (book, keyword, filter, limit, offset) async {
            searchBookIds.add(book);
            return SearchPageDto(
              rows: <DetailDto>[_detail(1, amountCents: 12350, name: 'row')],
              hasMore: false,
              totalCount: 1,
              expenseCents: 12350,
              incomeCents: 0,
              matchedNetCents: 12350,
            );
          },
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');
    expect(searchBookIds, <int>[1]);
    expect(find.text('12,350.00'), findsNothing);
    expect(find.text('123.50'), findsOneWidget);

    // 打开高级筛选，切换到 JPY 0 位目标账本。
    await tester.tap(find.byIcon(Icons.filter_alt_outlined));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Book'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日元账本').last);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(loadedBooks, contains(3));
    await tester.tap(find.widgetWithText(FilledButton, 'View 1 entry'));
    await tester.pumpAndSettle();

    expect(searchBookIds.last, 3);
    // 12350 分按 0 位 half-up：汇总 124，行 -124；无单位/代码/符号。
    expect(find.text('124'), findsOneWidget);
    expect(find.text('-124'), findsOneWidget);
    expect(find.text('123.50'), findsNothing);
    expect(find.textContaining('¥'), findsNothing);
    expect(find.textContaining('JPY'), findsNothing);
    expect(find.textContaining('CNY'), findsNothing);
  });

  group('搜索 · 金额列固定槽（Item 72B）', () {
    setUpAll(loadCachedRoboto);

    testWidgets('320dp：结果行共用同一 A、右缘对齐、组合只读 mark 无按钮、账户在副行', (tester) async {
      const s = RstarStringsEn();
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            pageSize: 20,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[
                    _detail(
                      1,
                      amountCents: 1234,
                      name: 'Food',
                      accountName: 'Cash',
                      remark: 'Lunch',
                      comboGroupId: 5,
                    ),
                    _detail(
                      2,
                      amountCents: 123456,
                      name: 'A very long category name for narrow screens',
                      accountName: 'Credit card',
                      remark: '',
                    ),
                  ],
                  hasMore: false,
                  totalCount: 2,
                  expenseCents: 1234 + 123456,
                  incomeCents: 0,
                  matchedNetCents: 1234 + 123456,
                ),
          ),
        ),
      );
      await tester.pump();
      await _searchFor(tester, 'x');
      expect(tester.takeException(), isNull);
      final rows = tester
          .widgetList<DetailListRow>(find.byType(DetailListRow))
          .toList();
      expect(rows, hasLength(2));
      for (final row in rows) {
        expect(row.amountColumnWidth, isNotNull);
        expect(row.amountColumnWidth, inInclusiveRange(88, 100));
      }
      expect(rows[0].amountColumnWidth, rows[1].amountColumnWidth);
      final slots = _amountSlots(tester, find.byType(SearchPage));
      expect(slots, hasLength(2));
      for (final slot in slots) {
        expect(slot.width, closeTo(rows.first.amountColumnWidth!, 0.001));
        expect(slot.rect.right, closeTo(slots.first.rect.right, 0.5));
      }
      final rowRect = tester.getRect(find.byType(DetailListRow).first);
      final slotRect = tester.getRect(find.byType(TrailingAmountColumn).first);
      expect(slotRect.right, closeTo(rowRect.right - Tokens.s16, 0.5));
      // 搜索页组合仅只读 mark，无组合按钮；周期无图标。
      expect(find.byIcon(Icons.account_tree_outlined), findsNothing);
      expect(find.text(s.comboAccount), findsOneWidget);
      expect(find.byIcon(Icons.autorenew), findsNothing);
      final slotFinder = find.byType(TrailingAmountColumn);
      expect(
        find.descendant(of: slotFinder, matching: find.textContaining('Cash')),
        findsNothing,
      );
      expect(find.textContaining('Cash'), findsOneWidget);
      final longTitle = tester.widget<Text>(
        find.text('A very long category name for narrow screens'),
      );
      expect(longTitle.maxLines, 1);
      expect(longTitle.overflow, TextOverflow.ellipsis);
    });

    testWidgets(
      '批量态 320dp 1x/2x：Checkbox-only、无分类头像/组合按钮、只读组合 mark、A∈[88,92]',
      (tester) async {
        const s = RstarStringsEn();
        tester.view.physicalSize = const Size(320, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        for (final scale in const <double>[1.0, 2.0]) {
          await tester.pumpWidget(
            _app(
              Builder(
                builder: (BuildContext context) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: SearchPage(
                    key: UniqueKey(),
                    initialInfo: _info,
                    pageSize: 20,
                    loadPage: (book, keyword, filter, limit, offset) async =>
                        SearchPageDto(
                          rows: <DetailDto>[
                            _detail(
                              1,
                              amountCents: 1234,
                              name: 'An extremely long category name that should be ellipsized',
                              accountName: 'Cash',
                              remark: 'Lunch',
                              comboGroupId: 9,
                            ),
                            _detail(
                              2,
                              amountCents: 4321,
                              name: 'Food',
                              accountName: 'Card',
                              remark: '',
                            ),
                          ],
                          hasMore: false,
                          totalCount: 2,
                          expenseCents: 5555,
                          incomeCents: 0,
                          matchedNetCents: 5555,
                        ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await _searchFor(tester, 'x');
          await tester.longPress(find.byType(DetailListRow).first);
          await tester.pumpAndSettle();
          final exception = tester.takeException();
          // 批量标题栏文本不在金额列契约内，回退字体的宽字模不应放大为页面失败。
          if (scale == 1.0 || isRobotoLoaded) {
            expect(exception, isNull, reason: 'scale=$scale');
          }

          final checkboxes = find.byType(Checkbox);
          expect(checkboxes, findsNWidgets(2));
          for (var i = 0; i < 2; i++) {
            final size = tester.getSize(checkboxes.at(i));
            expect(size.width, greaterThanOrEqualTo(48));
            expect(size.height, greaterThanOrEqualTo(48));
          }
          expect(find.byType(CategoryAvatar), findsNothing);
          expect(find.byIcon(Icons.account_tree_outlined), findsNothing);
          expect(find.text(s.comboAccount), findsOneWidget);
          expect(find.byIcon(Icons.autorenew), findsNothing);

          final rows = tester
              .widgetList<DetailListRow>(find.byType(DetailListRow))
              .toList();
          expect(rows, hasLength(2));
          for (final row in rows) {
            expect(row.selectable, isTrue);
            expect(row.amountColumnWidth, isNotNull);
            expect(row.amountColumnWidth, inInclusiveRange(88, 92));
          }
          expect(rows[0].amountColumnWidth, rows[1].amountColumnWidth);
          final slots = _amountSlots(tester, find.byType(SearchPage));
          expect(slots, hasLength(2));
          for (final slot in slots) {
            expect(slot.width, closeTo(rows.first.amountColumnWidth!, 0.001));
            expect(slot.rect.right, closeTo(slots.first.rect.right, 0.5));
          }
          final titleFinder = find.text(
            'An extremely long category name that should be ellipsized',
          );
          final title = tester.widget<Text>(titleFinder);
          expect(title.maxLines, 1);
          expect(title.overflow, TextOverflow.ellipsis);
          expect(tester.getSize(titleFinder).width, greaterThanOrEqualTo(96));
          expect(
            find.descendant(
              of: find.byType(TrailingAmountColumn),
              matching: find.textContaining('Cash'),
            ),
            findsNothing,
          );
        }
      },
    );
  });

  testWidgets('批量全选排除受保护退款行，allSelected 变为可清空，批量删除只删普通行', (tester) async {
    final deleted = <List<int>>[];
    final rows = <DetailDto>[
      _detail(1, name: 'Normal A'),
      _detail(2, name: 'Refund child', fromSrc: 5),
      _detail(3, name: 'Refunded parent', refundCents: 100),
      _detail(4, name: 'Normal B'),
    ];
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage: (book, keyword, filter, limit, offset) async =>
              SearchPageDto(
                rows: rows,
                hasMore: false,
                totalCount: 4,
                expenseCents: 400,
                incomeCents: 0,
                matchedNetCents: 0,
              ),
          deleteDetails: (ids) async =>
              deleted.add(ids.map((id) => id.toInt()).toList()),
        ),
      ),
    );
    await tester.pump();
    await _searchFor(tester, 'x');
    await tester.pumpAndSettle();
    expect(find.text('Normal A'), findsOneWidget);

    // 长按普通行进入批量态并选中它。
    await tester.longPress(find.text('Normal A'));
    await tester.pumpAndSettle();

    // 全选只选普通行（2 笔）；allSelected 立即为真 → 动作变「清空」。
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    expect(find.text('Clear'), findsOneWidget);
    // 批量栏与顶栏各显示一次已选笔数。
    expect(find.text('2 selected'), findsNWidgets(2));

    // 清空后再次全选仍只含普通行。
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Select all'), findsOneWidget);
    expect(find.text('0 selected'), findsNWidgets(2));
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    expect(find.text('Clear'), findsOneWidget);

    // 批量删除成功（不再被退款删除守卫拦下），只删普通行 id 1、4。
    await tester.tap(find.byKey(const Key('searchBatchDelete')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(deleted, <List<int>>[
      <int>[1, 4],
    ]);
    expect(find.text('Deleted 2 entries'), findsOneWidget);
  });
}
