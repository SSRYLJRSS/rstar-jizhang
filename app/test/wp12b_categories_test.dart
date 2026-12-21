// WP-12b 回归：分类一级组顶栏重命名 / 二级行单击编辑 / _loadGen 竞态 / 错误兜底。

import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/categories_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'Test book',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

List<CategoryGroupTreeDto> _expenseTree() => const <CategoryGroupTreeDto>[
  CategoryGroupTreeDto(
    id: 10,
    name: '餐饮',
    detailType: 0,
    categories: <CategoryDto>[CategoryDto(id: 100, groupId: 10, name: '午餐')],
  ),
];

List<CategoryGroupTreeDto> _incomeTree() => const <CategoryGroupTreeDto>[
  CategoryGroupTreeDto(
    id: 20,
    name: '工资',
    detailType: 1,
    categories: <CategoryDto>[CategoryDto(id: 200, groupId: 20, name: '月薪')],
  ),
];

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: child,
);

void main() {
  testWidgets('顶栏 ⋮ 菜单提供一级组重命名并打开编辑表单，空名内联报错', (tester) async {
    await tester.pumpWidget(
      _host(
        CategoriesPage(load: (_) async => (info: _info, tree: _expenseTree())),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.groupMenu')),
    );
    await tester.pumpAndSettle();
    expect(find.text('重命名大类'), findsOneWidget);

    await tester.tap(find.text('重命名大类'));
    await tester.pumpAndSettle();
    expect(find.text('编辑分组'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, '餐饮'), '');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入大类名称'), findsOneWidget);
  });

  testWidgets('二级分类行单击打开编辑表单（B11-1）', (tester) async {
    await tester.pumpWidget(
      _host(
        CategoriesPage(load: (_) async => (info: _info, tree: _expenseTree())),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('午餐'));
    await tester.pumpAndSettle();
    expect(find.text('编辑分类'), findsOneWidget);
  });

  testWidgets('切档异步竞态：旧档位慢响应不覆盖新档位数据（_loadGen）', (tester) async {
    final slowExpense =
        Completer<({AppInfo info, List<CategoryGroupTreeDto> tree})>();
    var firstExpense = true;
    await tester.pumpWidget(
      _host(
        CategoriesPage(
          load: (detailType) async {
            if (detailType == 0 && firstExpense) {
              firstExpense = false;
              return slowExpense.future;
            }
            if (detailType == 1) {
              return (info: _info, tree: _incomeTree());
            }
            return (info: _info, tree: _expenseTree());
          },
        ),
      ),
    );
    await tester.pump();

    // 切到收入档并立即完成加载
    await tester.tap(find.text('收入'));
    await tester.pumpAndSettle();
    expect(find.text('月薪'), findsOneWidget);

    // 支出档慢响应迟到，不得覆盖当前收入档
    slowExpense.complete((info: _info, tree: _expenseTree()));
    await tester.pumpAndSettle();
    expect(find.text('月薪'), findsOneWidget);
    expect(find.text('午餐'), findsNothing);
  });

  testWidgets('分类加载失败显示错误提示与重试按钮', (tester) async {
    await tester.pumpWidget(
      _host(CategoriesPage(load: (_) async => throw StateError('boom'))),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('加载失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('未选一级组时菜单检查分类仍可用，重命名/删除逐项禁用', (tester) async {
    await tester.pumpWidget(
      _host(
        CategoriesPage(
          load: (_) async =>
              (info: _info, tree: const <CategoryGroupTreeDto>[]),
          checkLoader: (_) async => const CategoryCheckReportDto(
            scopeBookId: 1,
            scopeWritable: true,
            nodes: <CategoryCheckNodeDto>[],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.groupMenu')),
    );
    await tester.pumpAndSettle();

    final checkItem = tester.widget<PopupMenuItem<String>>(
      find.byKey(const ValueKey<String>('categories.groupMenu.check')),
    );
    final renameItem = tester.widget<PopupMenuItem<String>>(
      find.byKey(const ValueKey<String>('categories.groupMenu.rename')),
    );
    final deleteItem = tester.widget<PopupMenuItem<String>>(
      find.byKey(const ValueKey<String>('categories.groupMenu.delete')),
    );
    expect(checkItem.enabled, isTrue);
    expect(renameItem.enabled, isFalse);
    expect(deleteItem.enabled, isFalse);

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.groupMenu.check')),
    );
    await tester.pumpAndSettle();
    expect(find.text('分类状态良好，未发现问题'), findsOneWidget);
  });

  testWidgets('选中一级组时重命名/删除也启用', (tester) async {
    await tester.pumpWidget(
      _host(
        CategoriesPage(load: (_) async => (info: _info, tree: _expenseTree())),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.groupMenu')),
    );
    await tester.pumpAndSettle();

    final checkItem = tester.widget<PopupMenuItem<String>>(
      find.byKey(const ValueKey<String>('categories.groupMenu.check')),
    );
    final renameItem = tester.widget<PopupMenuItem<String>>(
      find.byKey(const ValueKey<String>('categories.groupMenu.rename')),
    );
    final deleteItem = tester.widget<PopupMenuItem<String>>(
      find.byKey(const ValueKey<String>('categories.groupMenu.delete')),
    );
    expect(checkItem.enabled, isTrue);
    expect(renameItem.enabled, isTrue);
    expect(deleteItem.enabled, isTrue);
  });

  testWidgets('检查分类删除成功后重载分类树', (tester) async {
    var loadCount = 0;
    var checkLoadCount = 0;
    var cleanupCalls = 0;
    final dirtyReport = CategoryCheckReportDto(
      scopeBookId: 1,
      scopeWritable: true,
      nodes: <CategoryCheckNodeDto>[
        CategoryCheckNodeDto(
          nodeKind: 1,
          id: 101,
          name: '重复',
          storedBookId: 1,
          storedDetailType: 0,
          scopeBookId: 1,
          effectiveDetailType: 0,
          parentGroupId: 10,
          parentGroupName: '餐饮',
          parentExists: true,
          parentDeleted: false,
          issues: Int64List.fromList(<int>[2]),
          duplicateGroupKey: 'cat:1:0:%E9%87%8D%E5%A4%8D',
          descendantLiveCount: 0,
          deletable: true,
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        CategoriesPage(
          load: (_) async {
            loadCount += 1;
            return (info: _info, tree: _expenseTree());
          },
          checkLoader: (_) async {
            checkLoadCount += 1;
            return checkLoadCount == 1
                ? dirtyReport
                : const CategoryCheckReportDto(
                    scopeBookId: 1,
                    scopeWritable: true,
                    nodes: <CategoryCheckNodeDto>[],
                  );
          },
          checkCleanup: (request) async {
            cleanupCalls += 1;
            return CategoryCleanupResultDto(
              affectedGroupIds: Int64List.fromList(const <int>[]),
              affectedCategoryIds: Int64List.fromList(<int>[101]),
              affectedGroups: 0,
              affectedCategories: 1,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loadCount, 1);

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.groupMenu')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categories.groupMenu.check')),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-101')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.confirmDelete')),
    );
    await tester.pumpAndSettle();

    expect(cleanupCalls, 1);
    expect(loadCount, 2, reason: 'onDeleted 应触发分类页重载树/样式/选中组');
    expect(find.text('已删除 1 个分类，剩余 0 项问题'), findsOneWidget);
    expect(find.text('分类状态良好，未发现问题'), findsOneWidget);
  });
}
