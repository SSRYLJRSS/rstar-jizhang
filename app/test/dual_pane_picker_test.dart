// UI-02 通用双列选择器与 PickerSheet 扩展的回归测试。
//
// 依据 docs/ui-migration-v5/04-work-packages.md UI-02 与
// 05-test-acceptance.md §2.2「双列选择器」：
// - 切组、两列独立滚动、跨组搜索结果、无结果 + 清除、状态回调；
// - 48dp 点击目标、320dp 长名称省略不溢出、选中态（对勾/加粗/语义 selected）；
// - PickerSheet 扩展 scrollable 后：默认单子滚动行为不变、50%～90% 限高、
//   返回关闭；scrollable:false 时内容填满剩余高度供双列自行滚动。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/category_group_tile.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';

DualPaneGroup<String> _group(int id, String title, List<String> items) =>
    DualPaneGroup<String>(id: id, title: title, items: items);

Widget _host(Widget child, {bool dark = false, double textScale = 1.0}) {
  return MaterialApp(
    theme: dark ? buildDarkTheme() : buildLightTheme(),
    builder: (BuildContext context, Widget? appChild) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: appChild!,
    ),
    home: Scaffold(body: SizedBox.expand(child: child)),
  );
}

/// 测试用 harness：模拟调用方按关键字过滤并回填跨组命中。
class _PickerHarness extends StatefulWidget {
  const _PickerHarness({
    required this.groups,
    this.initialGroupId,
    this.selectedId,
    this.onSelectedEvent,
    this.onQueryEvent,
  });

  final List<DualPaneGroup<String>> groups;
  final Object? initialGroupId;
  final Object? selectedId;
  final void Function(DualPaneGroup<String> group, String item)?
  onSelectedEvent;
  final ValueChanged<String>? onQueryEvent;

  @override
  State<_PickerHarness> createState() => _PickerHarnessState();
}

class _PickerHarnessState extends State<_PickerHarness> {
  List<DualPaneSearchHit<String>> _hits = const <DualPaneSearchHit<String>>[];

  List<DualPaneSearchHit<String>> _filter(String query) {
    final hits = <DualPaneSearchHit<String>>[];
    for (final group in widget.groups) {
      for (final item in group.items) {
        if (item.contains(query)) {
          hits.add(DualPaneSearchHit<String>(group: group, item: item));
        }
      }
    }
    return hits;
  }

  @override
  Widget build(BuildContext context) {
    return DualPanePicker<String>(
      groups: widget.groups,
      titleOf: (String item) => item,
      idOf: (String item) => item,
      selectedId: widget.selectedId,
      initialGroupId: widget.initialGroupId,
      onSelected: (DualPaneGroup<String> group, String item) =>
          widget.onSelectedEvent?.call(group, item),
      onSearchChanged: (String query) {
        widget.onQueryEvent?.call(query);
        setState(() {
          _hits = query.trim().isEmpty
              ? const <DualPaneSearchHit<String>>[]
              : _filter(query);
        });
      },
      searchResults: _hits,
      searchHint: '搜索分类',
      emptyResultText: '没有匹配分类',
      clearSearchText: '清除搜索',
    );
  }
}

List<DualPaneGroup<String>> _smallGroups() => <DualPaneGroup<String>>[
  _group(1, '餐饮', <String>['早餐', '牛肉面', '咖啡']),
  _group(2, '交通', <String>['地铁', '打车']),
  _group(3, '购物', <String>['超市']),
];

void main() {
  group('DualPanePicker · 双列', () {
    testWidgets('初始展开指定分组，点左列切换右列条目', (WidgetTester tester) async {
      final events = <String>[];
      await tester.pumpWidget(
        _host(
          _PickerHarness(
            groups: _smallGroups(),
            initialGroupId: 1,
            onSelectedEvent: (DualPaneGroup<String> group, String item) =>
                events.add('${group.id}:$item'),
          ),
        ),
      );

      expect(find.text('早餐'), findsOneWidget);
      expect(find.text('地铁'), findsNothing);

      await tester.tap(find.text('交通'));
      await tester.pump();

      expect(find.text('地铁'), findsOneWidget);
      expect(find.text('打车'), findsOneWidget);
      expect(find.text('早餐'), findsNothing);
    });

    testWidgets('左右两列使用独立滚动控制器，右列滚动不影响左列', (WidgetTester tester) async {
      final groups = List<DualPaneGroup<String>>.generate(
        12,
        (int gi) => _group(
          gi,
          '分组$gi',
          List<String>.generate(30, (int i) => '条目$gi-$i'),
        ),
      );
      await tester.pumpWidget(_host(_PickerHarness(groups: groups)));

      final left = tester.widget<ListView>(
        find.byKey(DualPanePicker.groupListKey),
      );
      final right = tester.widget<ListView>(
        find.byKey(DualPanePicker.itemListKey),
      );
      expect(left.controller, isNotNull);
      expect(right.controller, isNotNull);
      expect(identical(left.controller, right.controller), isFalse);
      expect(right.controller!.offset, 0);

      await tester.drag(
        find.byKey(DualPanePicker.itemListKey),
        const Offset(0, -400),
      );
      await tester.pump();

      expect(right.controller!.offset, greaterThan(0));
      expect(left.controller!.offset, 0);
    });

    testWidgets('搜索跨全部一级分组，结果行显示「分组 / 条目」路径', (WidgetTester tester) async {
      final queries = <String>[];
      await tester.pumpWidget(
        _host(
          _PickerHarness(groups: _smallGroups(), onQueryEvent: queries.add),
        ),
      );

      await tester.enterText(find.byKey(DualPanePicker.searchFieldKey), '肉');
      await tester.pumpAndSettle();

      expect(queries.last, '肉');
      // 双列隐藏，改为跨组结果
      expect(find.byKey(DualPanePicker.groupListKey), findsNothing);
      expect(find.byKey(DualPanePicker.searchResultListKey), findsOneWidget);
      expect(find.textContaining('牛肉面'), findsOneWidget);
      expect(find.textContaining('餐饮'), findsOneWidget);
      final pathText = tester.widget<Text>(
        find.byWidgetPredicate(
          (Widget widget) =>
              widget is Text &&
              (widget.textSpan?.toPlainText() ?? '').contains('牛肉面'),
        ),
      );
      expect(pathText.style?.fontSize, Tokens.fontLabel);

      // 清除搜索 → 恢复双列（保持当前分组）
      await tester.tap(find.byKey(DualPanePicker.clearSearchKey));
      await tester.pumpAndSettle();
      expect(queries.last, '');
      expect(find.byKey(DualPanePicker.groupListKey), findsOneWidget);
      expect(find.text('早餐'), findsOneWidget);
    });

    testWidgets('搜索结果可来自不同分组，顺序与调用方一致', (WidgetTester tester) async {
      final groups = <DualPaneGroup<String>>[
        _group(1, '餐饮', <String>['牛肉面']),
        _group(2, '小吃', <String>['肉夹馍', '凉皮']),
      ];
      await tester.pumpWidget(_host(_PickerHarness(groups: groups)));

      await tester.enterText(find.byKey(DualPanePicker.searchFieldKey), '肉');
      await tester.pumpAndSettle();

      expect(find.textContaining('餐饮'), findsOneWidget);
      expect(find.textContaining('小吃'), findsOneWidget);
      expect(find.textContaining('牛肉面'), findsOneWidget);
      expect(find.textContaining('肉夹馍'), findsOneWidget);
      expect(find.textContaining('凉皮'), findsNothing);
    });

    testWidgets('无结果展示提示与清除动作；清除后恢复双列并清空输入', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_PickerHarness(groups: _smallGroups())));

      await tester.enterText(find.byKey(DualPanePicker.searchFieldKey), '不存在');
      await tester.pumpAndSettle();

      expect(find.text('没有匹配分类'), findsOneWidget);
      expect(find.byKey(DualPanePicker.emptyClearButtonKey), findsOneWidget);

      await tester.tap(find.byKey(DualPanePicker.emptyClearButtonKey));
      await tester.pumpAndSettle();

      expect(find.text('没有匹配分类'), findsNothing);
      expect(find.byKey(DualPanePicker.groupListKey), findsOneWidget);
      expect(find.text('早餐'), findsOneWidget);
      final field = tester.widget<TextField>(
        find.byKey(DualPanePicker.searchFieldKey),
      );
      expect(field.controller!.text, isEmpty);
    });

    testWidgets('选中项带对勾与加粗，初始分组按选中项反查；点条目回调分组与条目', (WidgetTester tester) async {
      final events = <String>[];
      await tester.pumpWidget(
        _host(
          _PickerHarness(
            groups: _smallGroups(),
            selectedId: '地铁',
            onSelectedEvent: (DualPaneGroup<String> group, String item) =>
                events.add('${group.id}:$item'),
          ),
        ),
      );

      // 选中项在地铁分组 → 初始展开交通
      expect(find.text('地铁'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
      final label = tester.widget<Text>(find.text('地铁'));
      expect(label.style?.fontWeight, FontWeight.w600);
      // 右列二级条目与一级分组形成层级：15sp / 13sp。
      expect(label.style?.fontSize, Tokens.fontLabel);

      await tester.tap(find.text('地铁'));
      await tester.pump();
      expect(events, <String>['2:地铁']);
    });

    testWidgets('可点行与搜索框满足 48dp 触控目标', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(_PickerHarness(groups: _smallGroups(), selectedId: '早餐')),
      );

      final groupRow = tester.getSize(
        find
            .ancestor(of: find.text('餐饮'), matching: find.byType(InkWell))
            .first,
      );
      final itemRow = tester.getSize(
        find
            .ancestor(of: find.text('早餐'), matching: find.byType(InkWell))
            .first,
      );
      final searchField = tester.getSize(
        find.byKey(DualPanePicker.searchFieldKey),
      );
      expect(groupRow.height, greaterThanOrEqualTo(48));
      expect(itemRow.height, greaterThanOrEqualTo(48));
      expect(searchField.height, greaterThanOrEqualTo(48));

      await tester.enterText(find.byKey(DualPanePicker.searchFieldKey), '不存在');
      await tester.pumpAndSettle();
      final clearButton = tester.getSize(
        find.byKey(DualPanePicker.emptyClearButtonKey),
      );
      expect(clearButton.height, greaterThanOrEqualTo(48));
      expect(clearButton.width, greaterThanOrEqualTo(48));
    });

    testWidgets('320dp 宽 + 长名称单行省略，不产生横向溢出', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      const longGroup = '这是一个非常非常长的一级分组名称用于验证省略';
      const longItem = '这是一个非常非常长的二级分类名称用于验证省略显示';
      await tester.pumpWidget(
        _host(
          _PickerHarness(
            groups: <DualPaneGroup<String>>[
              _group(1, longGroup, <String>[longItem]),
            ],
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      final groupText = tester.widget<Text>(find.text(longGroup));
      final itemText = tester.widget<Text>(find.text(longItem));
      expect(groupText.overflow, TextOverflow.ellipsis);
      expect(groupText.maxLines, 1);
      expect(itemText.overflow, TextOverflow.ellipsis);
      expect(itemText.maxLines, 1);
      expect(
        tester.getSize(find.byKey(DualPanePicker.itemListKey)).width,
        lessThan(320),
      );
    });

    testWidgets('1.5 倍字体缩放不溢出（393dp）', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _host(_PickerHarness(groups: _smallGroups()), textScale: 1.5),
      );

      expect(tester.takeException(), isNull);
      expect(find.text('早餐'), findsOneWidget);
    });

    testWidgets('深色主题下渲染无异常', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(_PickerHarness(groups: _smallGroups()), dark: true),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('早餐'), findsOneWidget);
    });

    testWidgets('一级组行为直角浅底 + 直角竖条 + 单行 15sp，左右两列无行间横线', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _host(_PickerHarness(groups: _smallGroups(), selectedId: '早餐')),
      );
      final context = tester.element(find.byType(DualPanePicker<String>));
      final scheme = Theme.of(context).colorScheme;
      final hairline = Tokens.hairlineOf(context);
      final hairlineFinder = find.byWidgetPredicate(
        (Widget widget) =>
            widget is Container &&
            (widget.color == hairline ||
                (widget.decoration is BoxDecoration &&
                    (widget.decoration! as BoxDecoration).color == hairline)),
      );

      // 只保留两列之间那条竖向发丝线，行间无横线。
      expect(hairlineFinder, findsOneWidget);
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

      final selectedFinder = find.widgetWithText(CategoryGroupTile, '餐饮');
      expect(tester.widget<CategoryGroupTile>(selectedFinder).selected, isTrue);
      final containers = tester
          .widgetList<Container>(
            find.descendant(
              of: selectedFinder,
              matching: find.byType(Container),
            ),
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
      final text = tester.widget<Text>(
        find.descendant(of: selectedFinder, matching: find.text('餐饮')),
      );
      expect(text.maxLines, 1);
      expect(text.overflow, TextOverflow.ellipsis);
      expect(text.style?.fontSize, Tokens.fontBody);
      expect(text.style?.fontWeight, FontWeight.w600);
      expect(text.style?.color, scheme.primary);

      final otherFinder = find.widgetWithText(CategoryGroupTile, '交通');
      expect(tester.widget<CategoryGroupTile>(otherFinder).selected, isFalse);
      final otherText = tester.widget<Text>(
        find.descendant(of: otherFinder, matching: find.text('交通')),
      );
      expect(otherText.style?.color, scheme.onSurface);
      expect(otherText.style?.fontWeight, FontWeight.w400);
    });

    testWidgets('条目选中底色为 accentSoft，保留 8dp 圆角与对勾', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(_PickerHarness(groups: _smallGroups(), selectedId: '早餐')),
      );
      final context = tester.element(find.byType(DualPanePicker<String>));
      expect(find.byIcon(Icons.check), findsOneWidget);

      final ink = find
          .ancestor(of: find.text('早餐'), matching: find.byType(InkWell))
          .first;
      final rowContainer = tester.widget<Container>(
        find.descendant(of: ink, matching: find.byType(Container)).first,
      );
      final decoration = rowContainer.decoration! as BoxDecoration;
      expect(
        decoration.color,
        Tokens.accentOf(context).withValues(alpha: Tokens.alphaMedium),
      );
      expect(decoration.borderRadius, Tokens.br8);
    });
  });

  group('PickerSheet · scrollable 扩展', () {
    testWidgets('默认单子滚动，旧调用方行为不变', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(
            body: PickerSheet<void>(
              title: '测试',
              child: Column(
                children: <Widget>[
                  for (var i = 0; i < 50; i++)
                    SizedBox(height: 56, child: Text('行$i')),
                ],
              ),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byType(PickerSheet<void>),
          matching: find.byType(SingleChildScrollView),
        ),
        findsOneWidget,
      );
      final sheetSize = tester.getSize(
        find
            .descendant(
              of: find.byType(PickerSheet<void>),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(sheetSize.height, lessThanOrEqualTo(800 * 0.9 + 0.5));
      expect(sheetSize.height, greaterThanOrEqualTo(800 * 0.5 - 0.5));
    });

    testWidgets('返回按钮关闭 Sheet', (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => TextButton(
                onPressed: () {
                  PickerSheet.show<void>(
                    context: context,
                    title: '标题',
                    child: const Text('内容'),
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.byType(PickerSheet<void>), findsOneWidget);

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      expect(find.byType(PickerSheet<void>), findsNothing);
    });

    testWidgets('scrollable:false 时双列填满剩余高度自行滚动', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _host(
          PickerSheet<void>(
            title: '分类',
            scrollable: false,
            child: _PickerHarness(groups: _smallGroups()),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byType(PickerSheet<void>),
          matching: find.byType(SingleChildScrollView),
        ),
        findsNothing,
      );
      final itemList = tester.getSize(find.byKey(DualPanePicker.itemListKey));
      expect(itemList.height, greaterThan(300));
    });
  });
}
