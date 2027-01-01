// 分类管理页回归：左列双击改名 / 长按拖动，右列单击无动作 / 长按拖动，
// ⋮ 菜单只留「属性 / 删除」，拖动按整批 reorderGroups / reorderCategories 落库。
//
// 全部使用合成树与 RustLib 桩，不打开数据库、不调用真实 bridge。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/category_group_tile.dart';
import 'package:rstar_flutter/src/design/components/delayed_drag_start_listener.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/categories_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

class _FakeApi implements RustLibApi {
  _FakeApi({
    required this.tree,
    this.onReorderGroups,
    this.onReorderCategories,
    this.onDeleteCategory,
  });

  final List<CategoryGroupTreeDto> tree;
  final void Function(List<int>)? onReorderGroups;
  final void Function(List<int>)? onReorderCategories;
  final void Function(int)? onDeleteCategory;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiListCategoryTree:
        return Future<List<CategoryGroupTreeDto>>.value(tree);
      case #crateApiListCategoryStyles:
        return Future<List<CategoryStyleDto>>.value(<CategoryStyleDto>[]);
      case #crateApiGetConfig:
        return Future<String>.value('');
      case #crateApiSetConfig:
        return Future<void>.value();
      case #crateApiReorderGroups:
        final ids = invocation.namedArguments[#groupIds]! as Int64List;
        onReorderGroups?.call(ids.map((e) => e.toInt()).toList());
        return Future<void>.value();
      case #crateApiReorderCategories:
        final ids = invocation.namedArguments[#categoryIds]! as Int64List;
        onReorderCategories?.call(ids.map((e) => e.toInt()).toList());
        return Future<void>.value();
      case #crateApiSoftDeleteCategory:
        final id = invocation.namedArguments[#id]! as int;
        onDeleteCategory?.call(id.toInt());
        return Future<void>.value();
      default:
        return Future<void>.value();
    }
  }
}

List<CategoryGroupTreeDto> _tree() => <CategoryGroupTreeDto>[
  CategoryGroupTreeDto(
    id: 10,
    name: 'Food',
    detailType: 0,
    categories: <CategoryDto>[
      CategoryDto(id: 100, groupId: 10, name: 'Lunch'),
      CategoryDto(id: 101, groupId: 10, name: 'Dinner'),
    ],
  ),
  CategoryGroupTreeDto(
    id: 11,
    name: 'Transport',
    detailType: 0,
    categories: <CategoryDto>[CategoryDto(id: 200, groupId: 11, name: 'Metro')],
  ),
];

void main() {
  tearDown(RustLib.dispose);

  Future<void> pumpPage(WidgetTester tester, _FakeApi api) async {
    RustLib.initMock(api: api);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: CategoriesPage(
          // 直接注入合成树，避免 ensureDb 的真实文件 IO 在 fake async 区挂起。
          load: (_) async => (
            info: const AppInfo(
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
            ),
            tree: api.tree,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('一级组双击打开改名表单', (tester) async {
    await pumpPage(tester, _FakeApi(tree: _tree()));

    await tester.tap(find.text('Food'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.text('Food'));
    await tester.pumpAndSettle();

    expect(find.text('Edit group'), findsOneWidget);
  });

  testWidgets('二级分类单击打开编辑表单（B11-1）', (tester) async {
    await pumpPage(tester, _FakeApi(tree: _tree()));

    await tester.tap(find.text('Lunch'));
    await tester.pumpAndSettle();

    expect(find.text('Edit category'), findsOneWidget);
  });

  testWidgets('二级分类编辑/新建表单不抢键盘焦点，图标盘保持可见', (tester) async {
    tester.view.physicalSize = const Size(393, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final tree = <CategoryGroupTreeDto>[
      ..._tree(),
      CategoryGroupTreeDto(
        id: 12,
        name: 'Empty',
        detailType: 0,
        categories: const <CategoryDto>[],
      ),
    ];
    await pumpPage(tester, _FakeApi(tree: tree));

    Future<void> expectOpenFormDoesNotStealFocus(String title) async {
      final sheet = find.byType(PickerSheet);
      expect(
        find.descendant(of: sheet, matching: find.text(title)),
        findsOneWidget,
      );
      final field = tester.widget<TextField>(
        find.descendant(of: sheet, matching: find.byType(TextField)),
      );
      expect(field.autofocus, isFalse);
      final editable = tester.widget<EditableText>(
        find.descendant(of: sheet, matching: find.byType(EditableText)),
      );
      expect(editable.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
      // 图标盘在首屏可见（未被键盘遮住）。
      final iconAuto = find.byIcon(Icons.auto_awesome_outlined);
      expect(iconAuto, findsOneWidget);
      final rect = tester.getRect(iconAuto);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(900));
    }

    // 编辑二级分类：打开表单后焦点不落在名称输入框。
    await tester.tap(find.text('Lunch'));
    await tester.pumpAndSettle();
    await expectOpenFormDoesNotStealFocus('Edit category');
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    // 新建二级分类：与编辑统一，不自动聚焦。
    await tester.tap(find.text('Empty'));
    // 一级组行同时识别双击，单击要等双击超时后才落到 onTap。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categories.emptyCreate')),
    );
    await tester.pumpAndSettle();
    await expectOpenFormDoesNotStealFocus('New subcategory');
  });

  testWidgets('二级分类 ⋮ 菜单只有属性与删除', (tester) async {
    await pumpPage(tester, _FakeApi(tree: _tree()));

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.itemMenu-100')),
    );
    await tester.pumpAndSettle();

    expect(find.text('Properties'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Up'), findsNothing);
    expect(find.text('Down'), findsNothing);
    expect(find.text('Rename'), findsNothing);
  });

  testWidgets('删除二级分类先弹确认，确认后才软删', (tester) async {
    final deleted = <int>[];
    await pumpPage(
      tester,
      _FakeApi(tree: _tree(), onDeleteCategory: deleted.add),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('categories.itemMenu-100')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    // 弹窗标题与确认按钮都是「Delete」。
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Delete'), findsNWidgets(2));
    expect(deleted, isEmpty, reason: '弹窗未确认前不得删除');

    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(deleted, <int>[100]);
  });

  testWidgets('二级分类长按拖动只调用一次 reorderCategories', (tester) async {
    final orderCalls = <List<int>>[];
    await pumpPage(
      tester,
      _FakeApi(tree: _tree(), onReorderCategories: orderCalls.add),
    );

    final item = find.byKey(const ValueKey<String>('categories.item-100'));
    final gesture = await tester.startGesture(tester.getCenter(item));
    await tester.pump(const Duration(milliseconds: 400));
    await gesture.moveBy(const Offset(0, 30));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(orderCalls, hasLength(1));
    expect(orderCalls.single, <int>[101, 100]);
  });

  testWidgets('一级组长按拖动只调用一次 reorderGroups', (tester) async {
    final orderCalls = <List<int>>[];
    await pumpPage(
      tester,
      _FakeApi(tree: _tree(), onReorderGroups: orderCalls.add),
    );

    final group = find.byKey(const ValueKey<String>('categories.group-10'));
    final gesture = await tester.startGesture(tester.getCenter(group));
    await tester.pump(const Duration(milliseconds: 400));
    await gesture.moveBy(const Offset(0, 30));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(orderCalls, hasLength(1));
    expect(orderCalls.single, <int>[11, 10]);
  });

  testWidgets('左列与右列都用 300ms 延迟拖动监听', (tester) async {
    await pumpPage(tester, _FakeApi(tree: _tree()));

    final listeners = tester
        .widgetList<DelayedReorderableDragStartListener>(
          find.byType(DelayedReorderableDragStartListener),
        )
        .toList();
    expect(listeners, hasLength(4)); // 两个一级组 + 当前组两个二级分类
    for (final listener in listeners) {
      expect(listener.delay, const Duration(milliseconds: 300));
    }
  });

  testWidgets('一级组共用直角分组行，三处无横线且保留两列竖向分隔', (tester) async {
    await pumpPage(tester, _FakeApi(tree: _tree()));
    final context = tester.element(find.byType(CategoriesPage));
    final scheme = Theme.of(context).colorScheme;
    final hairline = Tokens.hairlineOf(context);
    final hairlineFinder = find.byWidgetPredicate(
      (Widget widget) =>
          widget is Container &&
          (widget.color == hairline ||
              (widget.decoration is BoxDecoration &&
                  (widget.decoration! as BoxDecoration).color == hairline)),
    );

    expect(find.byType(CategoryGroupTile), findsNWidgets(2));
    // 仅剩两列之间那条竖向发丝线；左列、右列与数量组头下方均无横线。
    expect(hairlineFinder, findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('categories.groupList')),
        matching: hairlineFinder,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('categories.itemList')),
        matching: hairlineFinder,
      ),
      findsNothing,
    );

    final foodFinder = find.widgetWithText(CategoryGroupTile, 'Food');
    expect(tester.widget<CategoryGroupTile>(foodFinder).selected, isTrue);
    final containers = tester
        .widgetList<Container>(
          find.descendant(of: foodFinder, matching: find.byType(Container)),
        )
        .toList();
    final bg =
        containers
                .firstWhere((Container c) => c.decoration is BoxDecoration)
                .decoration!
            as BoxDecoration;
    expect(bg.color, Tokens.fillOf(context));
    expect(bg.borderRadius, isNull);
    final bar = containers.firstWhere((Container c) {
      final cs = c.constraints;
      return cs != null &&
          cs.minWidth == Tokens.selectionBarWidth &&
          cs.maxWidth == Tokens.selectionBarWidth &&
          cs.minHeight == Tokens.selectionBarHeight &&
          cs.maxHeight == Tokens.selectionBarHeight;
    });
    expect(bar.color, scheme.primary);
    expect(bar.decoration, isNull);
    final foodText = tester.widget<Text>(
      find.descendant(of: foodFinder, matching: find.text('Food')),
    );
    expect(foodText.maxLines, 1);
    expect(foodText.overflow, TextOverflow.ellipsis);
    expect(foodText.style?.fontSize, Tokens.fontBody);
    expect(foodText.style?.fontWeight, FontWeight.w600);
    expect(foodText.style?.color, scheme.primary);

    // 右列二级分类降为 13sp，与一级 15sp 形成层级。
    final lunchText = tester.widget<Text>(find.text('Lunch'));
    expect(lunchText.style?.fontSize, Tokens.fontLabel);

    final transportFinder = find.widgetWithText(CategoryGroupTile, 'Transport');
    expect(tester.widget<CategoryGroupTile>(transportFinder).selected, isFalse);
    final transportContainers = tester
        .widgetList<Container>(
          find.descendant(
            of: transportFinder,
            matching: find.byType(Container),
          ),
        )
        .toList();
    final transportBg =
        transportContainers
                .firstWhere((Container c) => c.decoration is BoxDecoration)
                .decoration!
            as BoxDecoration;
    expect(transportBg.color, Tokens.transparent);
    expect(transportBg.borderRadius, isNull);
    final transportBar = transportContainers.firstWhere((Container c) {
      final cs = c.constraints;
      return cs != null &&
          cs.minWidth == Tokens.selectionBarWidth &&
          cs.maxWidth == Tokens.selectionBarWidth &&
          cs.minHeight == Tokens.selectionBarHeight &&
          cs.maxHeight == Tokens.selectionBarHeight;
    });
    expect(transportBar.color, Tokens.transparent);
    final transportText = tester.widget<Text>(
      find.descendant(of: transportFinder, matching: find.text('Transport')),
    );
    expect(transportText.style?.color, scheme.onSurface);
    expect(transportText.style?.fontWeight, FontWeight.w400);

    final ink = find
        .ancestor(of: find.text('Food'), matching: find.byType(InkWell))
        .first;
    expect(
      tester.getSize(ink).height,
      greaterThanOrEqualTo(Tokens.touchTarget),
    );
  });

  testWidgets('搜索结果「大类 / 小类」路径行为 13sp', (tester) async {
    await pumpPage(tester, _FakeApi(tree: _tree()));
    await tester.enterText(
      find.byKey(const ValueKey<String>('categories.search')),
      'Lunch',
    );
    await tester.pumpAndSettle();

    final pathText = tester.widget<Text>(
      find.byWidgetPredicate(
        (Widget widget) =>
            widget is Text &&
            (widget.textSpan?.toPlainText() ?? '').contains('Lunch'),
      ),
    );
    expect(pathText.style?.fontSize, Tokens.fontLabel);
  });
}
