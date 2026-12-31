// WP-11b 回归：搜索净收支口径、分类样式、批量删除、常用筛选跨账本一致、
// 筛选截止日回显/倒挂拦截/单项清除/非法金额/账本重试、芯片条移除与报销页。
//
// 全程使用合成数据与注入 loader，不触达 bridge 与真实账单。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/category_avatar.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/list_page.dart' show DetailListRow;
import 'package:rstar_flutter/src/pages/reimburse_page.dart';
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/saved_filter_store.dart';

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'MainBook',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

const BookDto _book1 = BookDto(
  id: 1,
  name: 'MainBook',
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

const BookDto _book2 = BookDto(
  id: 2,
  name: 'TravelBook',
  currencyId: 0,
  currencyCode: 'CNY',
  monthStart: 1,
  icon: '',
  isCurrent: false,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
);

DetailDto _detail(
  int id, {
  int detailType = 0,
  int amountCents = 1000,
  int categoryId = 11,
  int groupId = 1,
  String categoryName = 'Coffee',
  int bxState = 0,
  int fromSrc = 0,
  int refundCents = 0,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: detailType,
  timeMs: DateTime(2026, 6, 10, 12).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: detailType == 1 ? '+' : '-',
  categoryName: categoryName,
  accountName: 'Card',
  remark: '',
  groupId: groupId,
  categoryId: categoryId,
  accountId: 7,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: fromSrc,
  bxState: bxState,
  preferentialCents: 0,
  refundCents: refundCents,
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

SearchFilterDto _filter({
  int minCents = 0,
  int maxCents = 0,
  int startMs = 0,
  int endMs = 0,
  int groupId = 0,
  int categoryId = 0,
  int accountId = 0,
  int bxState = -1,
  bool hasPhoto = false,
  bool hasRefund = false,
  bool hasPreferential = false,
  bool notIncludeOnly = false,
}) => SearchFilterDto(
  minCents: minCents,
  maxCents: maxCents,
  startMs: startMs,
  endMs: endMs,
  groupId: groupId,
  categoryId: categoryId,
  accountId: accountId,
  currencyId: -1,
  bxState: bxState,
  hasPhoto: hasPhoto,
  hasRefund: hasRefund,
  hasPreferential: hasPreferential,
  notIncludeOnly: notIncludeOnly,
  sortByAmount: 0,
);

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => MaterialApp(
  locale: locale,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: buildLightTheme(),
  home: home,
);

Future<void> _searchFor(WidgetTester tester, String keyword) async {
  await tester.enterText(find.byType(TextField), keyword);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pumpAndSettle();
}

class _BookScopedSavedFilterStore extends SavedFilterStore {
  final Map<int, List<SavedFilter>> byBook = <int, List<SavedFilter>>{};
  final List<int> loadedBookIds = <int>[];
  final List<(int, String)> deletedCalls = <(int, String)>[];
  bool failDelete = false;
  int? failLoadBookId;

  @override
  Future<List<SavedFilter>> load(int bookId) async {
    loadedBookIds.add(bookId);
    if (failLoadBookId == bookId) throw StateError('load_error');
    return List<SavedFilter>.of(byBook[bookId] ?? const <SavedFilter>[]);
  }

  @override
  Future<List<SavedFilter>> delete(int bookId, String id) async {
    deletedCalls.add((bookId, id));
    if (failDelete) throw StateError('disk_error');
    final list = byBook[bookId] ?? <SavedFilter>[];
    list.removeWhere((item) => item.id == id);
    byBook[bookId] = list;
    return List<SavedFilter>.of(list);
  }
}

void main() {
  group('SearchPage · WP-11b', () {
    testWidgets('展示计入支出/计入收入且不混用 matchedNetCents，320dp 宽不溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(1, amountCents: 12345)],
                  hasMore: false,
                  totalCount: 5,
                  expenseCents: 123456,
                  incomeCents: 78900,
                  // 故意设置不同的净额值，验证搜索页绝不混用。
                  matchedNetCents: 999999,
                ),
          ),
        ),
      );
      await tester.pump();
      await _searchFor(tester, 'a');

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('searchCountedExpenseStat')), findsOneWidget);
      expect(find.byKey(const Key('searchCountedIncomeStat')), findsOneWidget);
      expect(find.textContaining('计入支出'), findsOneWidget);
      expect(find.textContaining('计入收入'), findsOneWidget);
      expect(find.text('1,234.56'), findsOneWidget);
      expect(find.text('789.00'), findsOneWidget);
      expect(find.text('9,999.99'), findsNothing);
    });

    testWidgets('接入分类自定义样式且 const 空列表不抛异常', (tester) async {
      final loadedStyleBooks = <int>[];
      final paletteColor = Tokens.categoryPalette[2];
      final hexColor =
          '#${(paletteColor.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            loadStyles: (bookId) async {
              loadedStyleBooks.add(bookId);
              return <CategoryStyleDto>[
                CategoryStyleDto(id: 11, icon: '2', color: hexColor),
              ];
            },
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(1, categoryId: 11)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 1000,
                  incomeCents: 0,
                  matchedNetCents: 1000,
                ),
          ),
        ),
      );
      await tester.pump();
      await _searchFor(tester, 'coffee');

      expect(loadedStyleBooks, <int>[1]);
      final avatar = tester.widget<CategoryAvatar>(find.byType(CategoryAvatar));
      expect(avatar.color, paletteColor);

      // const 空列表同样安全渲染，不触发变异异常。
      await tester.pumpWidget(
        _app(
          SearchPage(
            key: const Key('empty-style-search'),
            initialInfo: _info,
            loadStyles: (_) async => const <CategoryStyleDto>[],
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(2, categoryId: 11)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 1000,
                  incomeCents: 0,
                  matchedNetCents: 1000,
                ),
          ),
        ),
      );
      await tester.pump();
      await _searchFor(tester, 'coffee');
      expect(tester.takeException(), isNull);
    });

    testWidgets('批量选择、PopScope 退出多选、删除确认与成功后重搜刷新', (tester) async {
      var rows = <DetailDto>[_detail(1), _detail(2, categoryName: 'Tea')];
      final deleted = <List<int>>[];
      var searchCalls = 0;

      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            deleteDetails: (ids) async {
              deleted.add(List<int>.of(ids));
              rows = rows.where((r) => !ids.contains(r.id)).toList();
            },
            loadPage: (book, keyword, filter, limit, offset) async {
              searchCalls++;
              return SearchPageDto(
                rows: rows,
                hasMore: false,
                totalCount: rows.length,
                expenseCents: rows.fold(0, (s, r) => s + r.amountCents.toInt()),
                incomeCents: 0,
                matchedNetCents: rows.fold(
                  0,
                  (s, r) => s + r.amountCents.toInt(),
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();
      await _searchFor(tester, 'x');
      expect(searchCalls, 1);

      // 进入多选并按返回触发 PopScope 退出多选。
      await tester.tap(find.byKey(const Key('searchBatchEnter')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('searchBatchBar')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('searchBatchBar')), findsNothing);

      // 再次长按第一行进入多选，点选第二行并执行批量删除。
      await tester.longPress(find.byType(DetailListRow).first);
      await tester.pumpAndSettle();
      expect(find.text('已选 1 笔'), findsWidgets);

      await tester.tap(find.byType(DetailListRow).at(1));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 笔'), findsWidgets);

      await tester.tap(find.byKey(const Key('searchBatchDelete')));
      await tester.pumpAndSettle();
      expect(find.text('删除选中的 2 笔搜索结果？删除后可在回收站找回'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();

      expect(deleted, <List<int>>[
        <int>[1, 2],
      ]);
      expect(searchCalls, 2);
      expect(find.text('已删除 2 笔明细'), findsOneWidget);
      expect(find.byKey(const Key('searchBatchBar')), findsNothing);
    });

    testWidgets('批量删除拦截退款关联行并处理删除失败提示', (tester) async {
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            deleteDetails: (_) async => throw StateError('boom'),
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[
                    _detail(1, refundCents: 100),
                    _detail(2, categoryName: 'Normal'),
                  ],
                  hasMore: false,
                  totalCount: 2,
                  expenseCents: 2000,
                  incomeCents: 0,
                  matchedNetCents: 2000,
                ),
          ),
        ),
      );
      await tester.pump();
      await _searchFor(tester, 'x');

      // 选中含退款行：本地拦截并提示，不弹窗不调用删除。
      await tester.longPress(find.byType(DetailListRow).first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('searchBatchDelete')));
      await tester.pumpAndSettle();
      expect(find.text('这笔支出有退款，请先撤销退款再删除'), findsOneWidget);

      // 改选普通行：后端失败给 SnackBar 提示不崩。
      await tester.tap(find.byType(DetailListRow).first);
      await tester.tap(find.byType(DetailListRow).at(1));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('searchBatchDelete')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      // userError 将未知异常收敛为本地化兜底提示，不泄露原始异常文本。
      expect(find.text('删除失败'), findsOneWidget);
      expect(find.textContaining('boom'), findsNothing);
    });

    testWidgets('常用筛选跨账本读写删统一按 query.bookId，删除失败有提示', (tester) async {
      final store = _BookScopedSavedFilterStore();
      store.byBook[1] = <SavedFilter>[
        SavedFilter(
          id: 'b1-f1',
          name: 'Book1Filter',
          filter: _filter(minCents: 100),
        ),
      ];
      store.byBook[2] = <SavedFilter>[
        SavedFilter(
          id: 'b2-f1',
          name: 'Book2Filter',
          filter: _filter(minCents: 500),
        ),
      ];

      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            savedFilterStore: store,
            filterDataLoader: (bookId, bookName) async =>
                const SearchFilterData(books: <BookDto>[_book1, _book2]),
            filterCountLoader: (bookId, filter) async => 1,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(1)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 1000,
                  incomeCents: 0,
                  matchedNetCents: 1000,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(store.loadedBookIds, <int>[1]);
      expect(find.text('Book1Filter'), findsOneWidget);

      // 进高级筛选切换到账本 2 并确认，搜索页应按 bookId=2 重读常用筛选。
      await tester.tap(find.byIcon(Icons.filter_alt_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('账本'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TravelBook').last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.widgetWithText(FilledButton, '查看 1 笔'));
      await tester.pumpAndSettle();

      expect(store.loadedBookIds.last, 2);
      // 移除账本芯片回到主账本，或直接先看芯片条；再切换为无条件看 bookId=2 常用筛选。
      expect(find.byKey(const Key('searchFilterChip-book')), findsOneWidget);
      expect(find.text('账本：TravelBook'), findsOneWidget);

      // 移除账本芯片：回到 bookId=1 并重新读取 bookId=1 常用筛选。
      await tester.tap(find.byKey(const Key('searchFilterChipRemove-book')));
      await tester.pumpAndSettle();
      expect(store.loadedBookIds.last, 1);
      expect(find.byKey(const Key('searchFilterChipStrip')), findsNothing);

      // 常用筛选删除失败时弹错误提示而非静默吞异常。
      store.failDelete = true;
      await tester.longPress(find.text('Book1Filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.text('存储异常，请重试'), findsOneWidget);
      expect(find.textContaining('disk_error'), findsNothing);
      expect(store.deletedCalls, <(int, String)>[(1, 'b1-f1')]);
    });

    testWidgets('顶部筛选芯片条支持单项 ✕ 移除并即时重查', (tester) async {
      final seenFilters = <SearchFilterDto>[];
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            filterDataLoader: (bookId, bookName) async =>
                const SearchFilterData(
                  books: <BookDto>[_book1],
                  accounts: <AccountDto>[
                    AccountDto(
                      id: 7,
                      name: 'VisaCard',
                      kind: 0,
                      balanceCents: 0,
                    ),
                  ],
                  tree: <CategoryGroupTreeDto>[
                    CategoryGroupTreeDto(
                      id: 1,
                      name: 'Food',
                      detailType: 0,
                      categories: <CategoryDto>[
                        CategoryDto(id: 11, groupId: 1, name: 'Coffee'),
                      ],
                    ),
                  ],
                ),
            filterCountLoader: (bookId, filter) async => 1,
            loadPage: (book, keyword, filter, limit, offset) async {
              seenFilters.add(filter);
              return SearchPageDto(
                rows: <DetailDto>[_detail(1)],
                hasMore: false,
                totalCount: 1,
                expenseCents: 1000,
                incomeCents: 0,
                matchedNetCents: 1000,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 无条件时芯片条隐藏。
      expect(find.byKey(const Key('searchFilterChipStrip')), findsNothing);

      await tester.tap(find.byIcon(Icons.filter_alt_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('分类'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Coffee').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('账户'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('VisaCard').last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.widgetWithText(FilledButton, '查看 1 笔'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('searchFilterChip-category')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('searchFilterChip-account')), findsOneWidget);
      expect(find.text('Coffee'), findsWidgets);
      expect(find.text('VisaCard'), findsOneWidget);

      // 仅移除分类芯片，保留账户条件并重查。
      await tester.tap(
        find.byKey(const Key('searchFilterChipRemove-category')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('searchFilterChip-category')), findsNothing);
      expect(find.byKey(const Key('searchFilterChip-account')), findsOneWidget);
      expect(seenFilters.last.categoryId.toInt(), 0);
      expect(seenFilters.last.accountId.toInt(), 7);
    });

    testWidgets('换账本后重载分类样式；常用筛选加载失败清空旧账本方案防错配', (tester) async {
      final store = _BookScopedSavedFilterStore()
        ..failLoadBookId = 2
        ..byBook[1] = <SavedFilter>[
          SavedFilter(
            id: 'b1-f1',
            name: 'OldBookFilter',
            filter: _filter(minCents: 200),
          ),
        ];
      final styleBooks = <int>[];

      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            savedFilterStore: store,
            loadStyles: (bookId) async {
              styleBooks.add(bookId);
              return const <CategoryStyleDto>[];
            },
            filterDataLoader: (bookId, bookName) async =>
                const SearchFilterData(books: <BookDto>[_book1, _book2]),
            filterCountLoader: (bookId, filter) async => 1,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(1)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 1000,
                  incomeCents: 0,
                  matchedNetCents: 1000,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(styleBooks, <int>[1]);
      expect(find.text('OldBookFilter'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.filter_alt_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('账本'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TravelBook').last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.widgetWithText(FilledButton, '查看 1 笔'));
      await tester.pumpAndSettle();

      // 样式按新账本重载，旧账本常用筛选已清空并提示加载失败。
      expect(styleBooks, <int>[1, 2]);
      expect(find.text('加载常用筛选失败，请重试'), findsOneWidget);
      await tester.tap(find.byKey(const Key('searchFilterChipRemove-book')));
      await tester.pumpAndSettle();
      expect(styleBooks.last, 1);
      expect(find.text('OldBookFilter'), findsOneWidget);
    });
  });

  group('SearchFilterPage · WP-11b', () {
    testWidgets('截止日选择器 initialDate 为 _endMs - 1（不偏移 +1 天）', (tester) async {
      final startMs = DateTime(2026, 6, 10).millisecondsSinceEpoch;
      final endExclusiveMs = DateTime(2026, 6, 16).millisecondsSinceEpoch;

      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: SearchFilterResult(
              filter: _filter(startMs: startMs, endMs: endExclusiveMs),
              bookId: 1,
              bookName: 'MainBook',
            ),
            loadData: (_, _) async =>
                const SearchFilterData(books: <BookDto>[_book1]),
            loadCount: (_, _) async => 2,
          ),
          locale: const Locale('en'),
        ),
      );
      await tester.pumpAndSettle();

      // 页面回显截止日 2026-06-15（而非 2026-06-16）。
      expect(find.text('2026-06-15'), findsOneWidget);
      await tester.tap(find.text('2026-06-15'));
      await tester.pumpAndSettle();

      final dialog = tester.widget<DatePickerDialog>(
        find.byType(DatePickerDialog),
      );
      // DatePickerDialog 内部会对 initialDate 执行 dateOnly 归一化。
      expect(dialog.initialDate, DateTime(2026, 6, 15));
    });

    testWidgets('日期区间倒挂显示红字并禁用应用，暂停笔数查询', (tester) async {
      var countCalls = 0;
      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: SearchFilterResult(
              filter: _filter(
                startMs: DateTime(2026, 6, 20).millisecondsSinceEpoch,
                endMs: DateTime(2026, 6, 16).millisecondsSinceEpoch,
              ),
              bookId: 1,
              bookName: 'MainBook',
            ),
            loadData: (_, _) async =>
                const SearchFilterData(books: <BookDto>[_book1]),
            loadCount: (_, _) async {
              countCalls++;
              return 5;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('起始日期不能晚于截止日期'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '确定'),
      );
      expect(button.onPressed, isNull);
      expect(countCalls, 0);
    });

    testWidgets('分类与账户行支持单项 ✕ 清除且互不影响', (tester) async {
      SearchFilterDto? lastFilter;
      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: SearchFilterResult(
              filter: _filter(groupId: 1, categoryId: 11, accountId: 7),
              bookId: 1,
              bookName: 'MainBook',
            ),
            loadData: (_, _) async => const SearchFilterData(
              books: <BookDto>[_book1],
              accounts: <AccountDto>[
                AccountDto(id: 7, name: 'Cash', kind: 0, balanceCents: 0),
              ],
              tree: <CategoryGroupTreeDto>[
                CategoryGroupTreeDto(
                  id: 1,
                  name: 'Food',
                  detailType: 0,
                  categories: <CategoryDto>[
                    CategoryDto(id: 11, groupId: 1, name: 'Coffee'),
                  ],
                ),
              ],
            ),
            loadCount: (_, f) async {
              lastFilter = f;
              return 3;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Coffee'), findsOneWidget);
      expect(find.text('Cash'), findsOneWidget);

      await tester.tap(find.byTooltip('清除分类筛选'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Coffee'), findsNothing);
      expect(find.text('Cash'), findsOneWidget);
      expect(lastFilter?.categoryId.toInt(), 0);
      expect(lastFilter?.accountId.toInt(), 7);

      await tester.tap(find.byTooltip('清除账户筛选'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Cash'), findsNothing);
      expect(lastFilter?.accountId.toInt(), 0);
    });

    testWidgets('_pickBook 读取账本列表失败时弹可重试提示而不吞异常', (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: SearchFilterResult(
              filter: _filter(),
              bookId: 1,
              bookName: 'MainBook',
            ),
            loadData: (_, _) async => const SearchFilterData(),
            loadCount: (_, _) async => 0,
            loadBooks: () async {
              calls++;
              if (calls == 1) throw StateError('db_busy');
              return const <BookDto>[_book1, _book2];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('账本'));
      await tester.pumpAndSettle();
      expect(find.text('加载账本列表失败，请重试'), findsOneWidget);
      expect(find.textContaining('db_busy'), findsNothing);
      expect(find.widgetWithText(SnackBarAction, '重试'), findsOneWidget);

      await tester.tap(find.widgetWithText(SnackBarAction, '重试'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('TravelBook'), findsOneWidget);
    });
  });

  group('ReimbursePage · WP-11b', () {
    testWidgets('待报销不宣称已扣退款；已报销合计严格使用 matchedNetCents', (tester) async {
      await tester.pumpWidget(
        _app(
          ReimbursePage(
            initialBookId: 1,
            // 模拟 listWaitReimbursePage：含 30.00 退款的 100.00 待报销记录，合计仍为未扣退款 100.00。
            loadPending: (book, limit, offset) async => ReimbursePageDto(
              rows: <DetailDto>[
                _detail(1, bxState: 1, amountCents: 10000, refundCents: 3000),
              ],
              totalCents: 10000,
              hasMore: false,
              totalCount: 1,
            ),
            loadDone: (book, filter, limit, offset) async => SearchPageDto(
              rows: <DetailDto>[
                _detail(10, bxState: 2, amountCents: 10000, refundCents: 1500),
              ],
              hasMore: false,
              totalCount: 1,
              // 故意把 expenseCents 置 0，验证绝不使用 expenseCents。
              expenseCents: 0,
              incomeCents: 0,
              matchedNetCents: 8500,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 待报销合计取 SUM(amount_cents) 未扣退款，不得展示「已扣退款」净额文案。
      expect(
        find.descendant(
          of: find.byKey(bxPendingTotalKey),
          matching: find.text('待报销合计'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(bxPendingTotalKey),
          matching: find.text('100.00'),
        ),
        findsOneWidget,
      );
      expect(find.text('待报销净额（已扣退款）'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(bxPendingTotalKey),
          matching: find.textContaining('已扣退款'),
        ),
        findsNothing,
      );

      await tester.tap(find.byType(Tab).at(1));
      await tester.pumpAndSettle();

      expect(find.text('已报销净额（已扣退款）'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(bxDoneTotalKey),
          matching: find.text('85.00'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('nextState 与 setStateFn 注入成功路径推进状态并刷新', (tester) async {
      var pendingCalls = 0;
      final writes = <(int, int)>[];

      await tester.pumpWidget(
        _app(
          ReimbursePage(
            initialBookId: 1,
            nextState: (s) async => s == 1 ? 2 : 0,
            setStateFn: (id, state) async => writes.add((id, state)),
            loadPending: (book, limit, offset) async {
              pendingCalls++;
              return pendingCalls == 1
                  ? ReimbursePageDto(
                      rows: <DetailDto>[_detail(9, bxState: 1)],
                      totalCents: 1000,
                      hasMore: false,
                      totalCount: 1,
                    )
                  : const ReimbursePageDto(
                      rows: <DetailDto>[],
                      totalCents: 0,
                      hasMore: false,
                      totalCount: 0,
                    );
            },
            loadDone: (book, filter, limit, offset) async =>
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
      await tester.pumpAndSettle();
      await tester.tap(find.text('标记已报销'));
      await tester.pumpAndSettle();

      expect(writes, <(int, int)>[(9, 2)]);
      expect(pendingCalls, 2);
      expect(find.byKey(bxRowKey(9)), findsNothing);
    });

    testWidgets('_goCreate 与行点击进编辑返回后均触发刷新，nextBxState 失败有提示', (tester) async {
      var pendingCalls = 0;
      final routeArgs = <Object?>[];

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: buildLightTheme(),
          home: ReimbursePage(
            initialBookId: 1,
            nextState: (_) async => throw StateError('state_err'),
            openCreate: (BuildContext ctx) =>
                Navigator.of(ctx).pushNamed<void>('/create'),
            loadPending: (book, limit, offset) async {
              pendingCalls++;
              if (pendingCalls == 1) {
                return const ReimbursePageDto(
                  rows: <DetailDto>[],
                  totalCents: 0,
                  hasMore: false,
                  totalCount: 0,
                );
              }
              return ReimbursePageDto(
                rows: <DetailDto>[_detail(42, bxState: 1)],
                totalCents: 1000,
                hasMore: false,
                totalCount: 1,
              );
            },
            loadDone: (book, filter, limit, offset) async =>
                const SearchPageDto(
                  rows: <DetailDto>[],
                  hasMore: false,
                  totalCount: 0,
                  expenseCents: 0,
                  incomeCents: 0,
                  matchedNetCents: 0,
                ),
          ),
          onGenerateRoute: (settings) {
            if (settings.name == '/create') {
              routeArgs.add(settings.arguments);
              return MaterialPageRoute<void>(
                builder: (ctx) => Scaffold(
                  body: TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('close-create'),
                  ),
                ),
              );
            }
            return null;
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(pendingCalls, 1);

      // 空态点「去记一笔」，返回后自动刷新。
      await tester.tap(find.text('去记一笔'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('close-create'));
      await tester.pumpAndSettle();
      expect(pendingCalls, 2);
      expect(find.byKey(bxRowKey(42)), findsOneWidget);

      // 点击报销行进入编辑（传明细 id），返回后再次刷新。
      await tester.tap(find.byKey(bxRowKey(42)));
      await tester.pumpAndSettle();
      expect(routeArgs.last, 42);
      await tester.tap(find.text('close-create'));
      await tester.pumpAndSettle();
      expect(pendingCalls, 3);

      // 点标记已报销：nextBxState 抛错时捕获并显示 SnackBar 提示不崩。
      await tester.tap(find.text('标记已报销'));
      await tester.pumpAndSettle();
      expect(find.text('更新报销状态失败，请重试'), findsOneWidget);
      expect(find.textContaining('state_err'), findsNothing);
    });
  });
}
