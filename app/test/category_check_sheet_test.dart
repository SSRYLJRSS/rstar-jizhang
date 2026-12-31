// 分类检查结果 Sheet 回归（Item 74）：加载/空/错误重试、类型筛选与计数、
// 多问题单节点、跨账本不可选、只读 scope、智能保留三策略/设为保留/全选待删/0 保留警告、
// 关联账单与子类预览展示、懒加载、确认文案与级联去重、删除后关闭才通知父页、
// 失败保留选择与只读错误映射、320dp 英文字号放大。

import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/categories/category_check_sheet.dart';
import 'package:rstar_flutter/src/rust/api.dart';

CategoryCheckNodeDto _node({
  required int id,
  required String name,
  int kind = 1,
  int type = 0,
  int parentGroupId = 0,
  String parentGroupName = '',
  bool parentExists = true,
  bool parentDeleted = false,
  List<int> issues = const <int>[],
  String? duplicateGroupKey,
  int descendantLiveCount = 0,
  int usedDetailCount = 0,
  List<String> sampleChildren = const <String>[],
  bool deletable = true,
  int storedBookId = 1,
  int storedDetailType = 0,
}) {
  return CategoryCheckNodeDto(
    nodeKind: kind,
    id: id,
    name: name,
    storedBookId: storedBookId,
    storedDetailType: storedDetailType,
    scopeBookId: 1,
    effectiveDetailType: type,
    parentGroupId: parentGroupId,
    parentGroupName: parentGroupName,
    parentExists: parentExists,
    parentDeleted: parentDeleted,
    issues: Int64List.fromList(issues),
    duplicateGroupKey: duplicateGroupKey,
    descendantLiveCount: descendantLiveCount,
    usedDetailCount: usedDetailCount,
    sampleChildren: sampleChildren,
    deletable: deletable,
  );
}

CategoryCheckReportDto _report(
  List<CategoryCheckNodeDto> nodes, {
  bool writable = true,
}) {
  return CategoryCheckReportDto(
    scopeBookId: 1,
    scopeWritable: writable,
    nodes: nodes,
  );
}

CategoryCleanupResultDto _result({
  List<int> groupIds = const <int>[],
  List<int> categoryIds = const <int>[],
}) {
  return CategoryCleanupResultDto(
    affectedGroupIds: Int64List.fromList(groupIds),
    affectedCategoryIds: Int64List.fromList(categoryIds),
    affectedGroups: groupIds.length,
    affectedCategories: categoryIds.length,
  );
}

Widget _host(
  Widget child, {
  Locale locale = const Locale('zh'),
  Size size = const Size(400, 800),
  TextScaler textScaler = TextScaler.noScaling,
}) {
  final media = MediaQueryData(size: size, textScaler: textScaler);
  return MaterialApp(
    locale: locale,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    builder: (BuildContext context, Widget? child) =>
        MediaQuery(data: media, child: child!),
    home: Scaffold(
      body: Align(alignment: Alignment.bottomCenter, child: child),
    ),
  );
}

void main() {
  testWidgets('打开先加载，完成后空报告显示分类状态良好', (tester) async {
    final completer = Completer<CategoryCheckReportDto>();
    await tester.pumpWidget(
      _host(CategoryCheckSheet(scopeBookId: 1, load: (_) => completer.future)),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
      findsNothing,
    );

    completer.complete(_report(const <CategoryCheckNodeDto>[]));
    await tester.pumpAndSettle();
    expect(find.text('分类状态良好，未发现问题'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
      findsNothing,
    );
  });

  testWidgets('加载失败内联错误并支持重试', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async {
            calls += 1;
            if (calls == 1) throw StateError('boom');
            return _report(<CategoryCheckNodeDto>[
              _node(id: 1, name: '异常项', issues: <int>[4], parentExists: false),
            ]);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('检查失败'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.retry')),
      findsOneWidget,
    );
    expect(find.text('异常项'), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('categoryCheck.retry')));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('异常项'), findsOneWidget);
  });

  testWidgets('类型筛选计数、全选待删跳过保留项与不可删、清空与切换筛选保留选择', (tester) async {
    const String groupKey = 'group:1:0:G';
    const String catKey = 'cat:1:0:C';
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 10,
        kind: 0,
        name: '重复组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        descendantLiveCount: 2,
        deletable: true,
      ),
      _node(
        id: 11,
        kind: 0,
        name: '重复组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        deletable: true,
      ),
      _node(
        id: 101,
        name: '午餐',
        parentGroupId: 10,
        parentGroupName: '重复组',
        issues: <int>[2],
        duplicateGroupKey: catKey,
        deletable: true,
      ),
      _node(
        id: 102,
        name: '午餐',
        parentGroupId: 10,
        parentGroupName: '重复组',
        issues: <int>[2, 6],
        duplicateGroupKey: catKey,
        deletable: false,
      ),
      _node(
        id: 201,
        type: 1,
        name: '收入异常',
        parentGroupId: 20,
        parentGroupName: '收入组',
        issues: <int>[4],
        parentExists: false,
        deletable: true,
      ),
    ]);
    await tester.pumpWidget(
      _host(CategoryCheckSheet(scopeBookId: 1, load: (_) async => report)),
    );
    await tester.pumpAndSettle();

    expect(find.text('全部 5'), findsOneWidget);
    expect(find.text('支出 4'), findsOneWidget);
    expect(find.text('收入 1'), findsOneWidget);
    expect(find.text('转账'), findsOneWidget);
    expect(find.text('借贷'), findsOneWidget);
    expect(find.text('系统'), findsOneWidget);
    expect(find.text('涉及 5 个节点，共 6 项问题'), findsOneWidget);
    expect(find.textContaining('重复一级组「重复组」'), findsOneWidget);
    expect(find.text('保留内容最多'), findsOneWidget);
    // 默认智能保留：组 10（内容多）、分类 101（id 较小）；只有可删的
    // 非保留项 11 默认勾选，异常项 201 不默认勾选。
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-10')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.pendingBadge-0-11')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-0-10')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-0-11')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-101')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('categoryCheck.delete')),
          )
          .onPressed,
      isNotNull,
    );

    // 切到支出筛选：只看支出节点，汇总按筛选后节点/问题计数。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.filter-0')),
    );
    await tester.pumpAndSettle();
    expect(find.text('收入异常'), findsNothing);
    expect(find.text('涉及 4 个节点，共 5 项问题'), findsOneWidget);

    // 全选待删：跳过保留项 10/101 与不可删除的 102，只勾非保留可删项 11。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.selectAll')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-102')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-102')),
          )
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-0-10')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-101')),
          )
          .value,
      isFalse,
    );

    // 切换筛选保留已选，全局计数不丢。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.filter-1')),
    );
    await tester.pumpAndSettle();
    expect(find.text('收入异常'), findsOneWidget);
    expect(find.text('重复组'), findsNothing);
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    expect(find.text('涉及 1 个节点，共 1 项问题'), findsOneWidget);

    // 收入筛选全选只增加当前筛选下的可删节点。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.selectAll')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项（按节点去重）'), findsOneWidget);

    // 清空清掉所有筛选下选择。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.clearSelection')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项（按节点去重）'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('categoryCheck.delete')),
          )
          .onPressed,
      isNull,
    );
  });

  testWidgets('多问题节点只出现一次并展示全部问题标签，异常项不进重复聚类', (tester) async {
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 301,
        name: '   ',
        parentGroupId: 999,
        parentGroupName: '',
        parentExists: false,
        issues: <int>[3, 4],
        deletable: true,
      ),
    ]);
    await tester.pumpWidget(
      _host(CategoryCheckSheet(scopeBookId: 1, load: (_) async => report)),
    );
    await tester.pumpAndSettle();

    expect(find.text('涉及 1 个节点，共 2 项问题'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.node-1-301')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-301')),
      findsOneWidget,
    );
    expect(find.text('（空名称）'), findsOneWidget);
    expect(find.text('空白名称'), findsOneWidget);
    expect(find.text('父组不存在'), findsOneWidget);
    expect(find.textContaining('异常项'), findsOneWidget);
    final clusterCards = find.byWidgetPredicate((Widget widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('categoryCheck.cluster-');
    });
    expect(clusterCards, findsNothing, reason: 'key=null 的空白/孤儿不得进入重复聚类卡');
  });

  testWidgets('跨账本归属异常只展示不可勾选，组含跨账本子分类不可删', (tester) async {
    const String catKey = 'cat:1:0:C';
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 401,
        name: '跨本类',
        parentGroupId: 10,
        parentGroupName: '父组',
        issues: <int>[2, 6],
        duplicateGroupKey: catKey,
        deletable: false,
      ),
      _node(
        id: 402,
        name: '同本类',
        parentGroupId: 10,
        parentGroupName: '父组',
        issues: <int>[2],
        duplicateGroupKey: catKey,
        deletable: true,
      ),
      _node(
        id: 501,
        kind: 0,
        name: '   ',
        issues: <int>[3],
        descendantLiveCount: 1,
        deletable: false,
      ),
    ]);
    await tester.pumpWidget(
      _host(CategoryCheckSheet(scopeBookId: 1, load: (_) async => report)),
    );
    await tester.pumpAndSettle();
    final scrollable = find
        .descendant(
          of: find.byKey(const ValueKey<String>('categoryCheck.list')),
          matching: find.byType(Scrollable),
        )
        .first;

    // 聚类卡默认智能保留：401（id 较小）建议保留，402 默认勾选；401/501 不可删。
    expect(find.text('跨账本归属异常：需手工/专项迁移修复，不在本卡删除'), findsOneWidget);
    final check401 = tester.widget<Checkbox>(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-401')),
    );
    final check402 = tester.widget<Checkbox>(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-402')),
    );
    expect(check401.onChanged, isNull);
    expect(check402.onChanged, isNotNull);
    // 默认智能保留：401（id 较小）为建议保留项，402 默认勾选。
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    expect(check402.value, isTrue);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-1-401')),
      findsOneWidget,
    );

    // 懒加载下滚动到异常项卡：组含跨账本子分类不可删并展示原因。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-501')),
      100,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(find.text('含其它存储账本子分类，不可删除'), findsOneWidget);
    expect(find.text('连带 1 个二级分类'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-0-501')),
          )
          .onChanged,
      isNull,
    );

    // 回到顶部清空后，点不可勾选行不改变选择。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('categoryCheck.clearSelection')),
      -100,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.clearSelection')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项（按节点去重）'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('categoryCheck.node-1-401')),
      100,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.node-1-401')),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项（按节点去重）'), findsOneWidget);

    // 全选待删跳过书签不匹配/含跨账本子分类的不可删节点与保留项。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('categoryCheck.selectAll')),
      -100,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.selectAll')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-402')),
      100,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-402')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-401')),
          )
          .value,
      isFalse,
    );
  });

  testWidgets('只读 scope 显示横幅且全部禁用，不调用删除 API', (tester) async {
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 601,
        name: '只读重复',
        parentGroupId: 10,
        parentGroupName: '组',
        issues: <int>[2],
        duplicateGroupKey: 'cat:1:0:A',
        deletable: false,
      ),
      _node(
        id: 602,
        name: '只读异常',
        issues: <int>[4],
        parentExists: false,
        deletable: false,
      ),
    ], writable: false);
    var cleanupCalls = 0;
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async => report,
          cleanup: (CategoryCleanupRequestDto request) async {
            cleanupCalls += 1;
            return _result();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('存储账本只读/已删除'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-601')),
          )
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-602')),
          )
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey<String>('categoryCheck.selectAll')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey<String>('categoryCheck.clearSelection')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('categoryCheck.delete')),
          )
          .onPressed,
      isNull,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.node-1-601')),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项（按节点去重）'), findsOneWidget);
    expect(cleanupCalls, 0);
  });

  testWidgets('取消二次确认不调用 API 且保留选择', (tester) async {
    var cleanupCalls = 0;
    final report = _report(<CategoryCheckNodeDto>[
      _node(id: 701, name: '待删异常', issues: <int>[4], parentExists: false),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async => report,
          cleanup: (CategoryCleanupRequestDto request) async {
            cleanupCalls += 1;
            return _result();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-701')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
    );
    await tester.pumpAndSettle();
    expect(find.text('删除所选分类？'), findsOneWidget);
    expect(
      find.textContaining('将删除 0 个一级组、1 个二级分类（其中 0 个为组级联子分类）'),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.confirmCancel')),
    );
    await tester.pumpAndSettle();
    expect(cleanupCalls, 0);
    expect(find.text('待删异常'), findsOneWidget);
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-701')),
          )
          .value,
      isTrue,
    );
  });

  testWidgets('确认文案含级联/分别恢复说明，确认后去重计数并刷新报告', (tester) async {
    const String groupKey = 'group:1:0:G';
    final firstReport = _report(<CategoryCheckNodeDto>[
      _node(
        id: 801,
        kind: 0,
        name: '组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        descendantLiveCount: 2,
        deletable: true,
      ),
      _node(
        id: 802,
        kind: 0,
        name: '组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        deletable: true,
      ),
      _node(
        id: 811,
        name: '子一',
        parentGroupId: 801,
        parentGroupName: '组',
        issues: <int>[3],
        deletable: true,
      ),
      _node(
        id: 812,
        name: '外一',
        parentGroupId: 999,
        parentGroupName: '别组',
        issues: <int>[3],
        deletable: true,
      ),
    ]);
    final secondReport = _report(<CategoryCheckNodeDto>[
      _node(
        id: 901,
        name: '剩余项',
        issues: <int>[3, 4],
        parentExists: false,
        deletable: true,
      ),
    ]);
    var loadCalls = 0;
    var cleanupCalls = 0;
    var onDeletedCalls = 0;
    CategoryCleanupRequestDto? captured;
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async {
            loadCalls += 1;
            return loadCalls == 1 ? firstReport : secondReport;
          },
          cleanup: (CategoryCleanupRequestDto request) async {
            cleanupCalls += 1;
            captured = request;
            // 组级联：811 + 一个健康子分类 813；另有显式外组分类 812。
            return _result(
              groupIds: <int>[801],
              categoryIds: <int>[811, 812, 813],
            );
          },
          onDeleted: () => onDeletedCalls += 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 先清掉默认勾选的 802，保留 801/811/812 的级联计数场景。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.clearSelection')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项（按节点去重）'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-801')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-801')),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-811')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-811')),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-812')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-812')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 3 项（按节点去重）'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('将删除 1 个一级组、3 个二级分类（其中 2 个为组级联子分类）'),
      findsOneWidget,
    );
    final bodyText = tester
        .widgetList<Text>(find.byType(Text))
        .map((Text t) => t.data ?? '')
        .join('\n');
    expect(bodyText, contains('一级组会连带软删名下子分类'));
    expect(bodyText, contains('回收站中组与其子分类需分别恢复'));
    expect(bodyText, contains('孤儿分类恢复后若父组仍已删除或不存在'));
    expect(bodyText, contains('归属异常且存储于其它账本的项不支持在此删除，不参与本批操作'));
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.confirmRetention')),
      findsOneWidget,
    );
    expect(bodyText, contains('将保留 1 个、软删 4 个重复项（含级联子类 2 个）、历史账单不受影响'));

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.confirmDelete')),
    );
    await tester.pumpAndSettle();

    expect(cleanupCalls, 1);
    expect(captured, isNotNull);
    expect(captured!.scopeBookId.toInt(), 1);
    expect(captured!.groupIds.map((e) => e.toInt()).toList(), <int>[801]);
    expect(captured!.categoryIds.map((e) => e.toInt()).toList(), <int>[
      811,
      812,
    ]);
    expect(onDeletedCalls, 0, reason: '删除成功只刷新 Sheet，不立即通知父页');
    expect(loadCalls, 2);
    expect(find.text('已删除 4 个分类，剩余 2 项问题'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.node-1-901')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.node-0-801')),
      findsNothing,
    );
    expect(find.text('已选 0 项（按节点去重）'), findsOneWidget);

    // 关闭 Sheet 时才向父页通知一次。
    await tester.pumpWidget(_host(const SizedBox()));
    await tester.pumpAndSettle();
    expect(onDeletedCalls, 1);
  });

  testWidgets('删除失败保留选择与列表，并映射只读/通用错误', (tester) async {
    var cleanupCalls = 0;
    final report = _report(<CategoryCheckNodeDto>[
      _node(id: 951, name: '待删异常', issues: <int>[4], parentExists: false),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async => report,
          cleanup: (CategoryCleanupRequestDto request) async {
            cleanupCalls += 1;
            if (cleanupCalls == 1) throw StateError('boom');
            throw const BridgeError(message: 'FX_ERR:book_deleted: 账本已删除');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-951')),
    );
    await tester.pumpAndSettle();

    // 第一次：通用失败 → 内联错误，选择与列表保留。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.confirmDelete')),
    );
    await tester.pumpAndSettle();
    expect(cleanupCalls, 1);
    expect(find.text('检查失败'), findsOneWidget);
    expect(find.text('待删异常'), findsOneWidget);
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey<String>('categoryCheck.check-1-951')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('categoryCheck.delete')),
          )
          .onPressed,
      isNotNull,
    );

    // 第二次：只读账本拒绝 → 映射存储账本只读/已删除，仍保留选择。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.delete')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.confirmDelete')),
    );
    await tester.pumpAndSettle();
    expect(cleanupCalls, 2);
    expect(find.text('存储账本只读/已删除'), findsOneWidget);
    expect(find.text('待删异常'), findsOneWidget);
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
  });

  testWidgets('重新检查按钮重新加载报告', (tester) async {
    var calls = 0;
    final report = _report(<CategoryCheckNodeDto>[
      _node(id: 971, name: '待复查', issues: <int>[4], parentExists: false),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async {
            calls += 1;
            return calls == 1
                ? report
                : _report(const <CategoryCheckNodeDto>[]);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('待复查'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.recheck')),
    );
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('待复查'), findsNothing);
    expect(find.text('分类状态良好，未发现问题'), findsOneWidget);
  });

  testWidgets('可重检稳定错误码映射为本地化重试提示且不展示内部码', (tester) async {
    var cleanupCalls = 0;
    final report = _report(<CategoryCheckNodeDto>[
      _node(id: 961, name: '待复查项', issues: <int>[4], parentExists: false),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async => report,
          cleanup: (CategoryCleanupRequestDto request) async {
            cleanupCalls += 1;
            throw const BridgeError(
              message:
                  '非法数据: CATEGORY_CHECK_ERR:stale: 分类检查结果已变更，请重新检查后重试: 改名后已健康',
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-1-961')),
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
    expect(find.text('检查结果已变化，请重新检查后重试'), findsOneWidget);
    expect(find.textContaining('CATEGORY_CHECK_ERR'), findsNothing);
    expect(find.textContaining('分类检查结果已变更'), findsNothing);
    expect(find.text('待复查项'), findsOneWidget);
    expect(find.text('已选 1 项（按节点去重）'), findsOneWidget);
  });

  testWidgets('勾选行整行合并 Semantics：节点名/问题/选中状态/不可删原因', (tester) async {
    final handle = tester.ensureSemantics();
    const String groupKey = 'group:1:0:G';
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 1001,
        kind: 0,
        name: '重复组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        descendantLiveCount: 2,
        deletable: true,
      ),
      _node(
        id: 1002,
        name: '跨本重复类',
        parentGroupId: 1001,
        parentGroupName: '重复组',
        issues: <int>[2, 6],
        duplicateGroupKey: 'cat:1:0:C',
        deletable: false,
      ),
    ]);
    await tester.pumpWidget(
      _host(CategoryCheckSheet(scopeBookId: 1, load: (_) async => report)),
    );
    await tester.pumpAndSettle();

    Semantics rowSemantics(int kind, int id) {
      final row = find.byKey(ValueKey<String>('categoryCheck.node-$kind-$id'));
      return tester.widget<Semantics>(
        find.ancestor(of: row, matching: find.byType(Semantics)).first,
      );
    }

    final groupRow = rowSemantics(0, 1001);
    final groupLabel = groupRow.properties.label ?? '';
    expect(groupLabel, contains('重复组'));
    expect(groupLabel, contains('建议保留'));
    expect(groupLabel, contains('一级组重名'));
    expect(groupLabel, contains('未选中'));
    expect(groupLabel, isNot(contains('跨账本归属异常')));
    expect(groupRow.properties.checked, isFalse);
    expect(groupRow.properties.enabled, isTrue);
    expect(groupRow.properties.onTap, isNotNull);
    expect(groupRow.excludeSemantics, isTrue);

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.node-0-1001')),
    );
    await tester.pumpAndSettle();
    final selectedRow = rowSemantics(0, 1001);
    expect(selectedRow.properties.checked, isTrue);
    expect(selectedRow.properties.label, contains('已选中'));
    expect(selectedRow.properties.label, isNot(contains('建议保留')));

    final mismatchRow = rowSemantics(1, 1002);
    final mismatchLabel = mismatchRow.properties.label ?? '';
    expect(mismatchLabel, contains('跨本重复类'));
    expect(mismatchLabel, contains('建议保留'));
    expect(mismatchLabel, contains('分类重名'));
    expect(mismatchLabel, contains('未选中'));
    expect(mismatchLabel, contains('跨账本归属异常：需手工/专项迁移修复，不在本卡删除'));
    expect(mismatchRow.properties.checked, isFalse);
    expect(mismatchRow.properties.enabled, isFalse);
    expect(mismatchRow.properties.onTap, isNull);

    // 整行只有一个带标签的语义节点（复选框不再拆出无标签焦点）。
    expect(
      find.bySemanticsLabel('重复组 连带 2 个二级分类 关联 0 笔账单 一级组重名 已选中'),
      findsOneWidget,
    );
    handle.dispose();
  });

  testWidgets('智能保留三策略：内容最多（默认）/最早/最新，切换策略重置默认勾选', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 1600);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const String groupKey = 'group:1:0:G1';
    const String catKey = 'cat:1:0:C1';
    const String catKey2 = 'cat:1:0:C2';
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 10,
        kind: 0,
        name: '组A',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        descendantLiveCount: 5,
        deletable: true,
      ),
      _node(
        id: 20,
        kind: 0,
        name: '组A',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        descendantLiveCount: 1,
        usedDetailCount: 3,
        deletable: true,
      ),
      _node(
        id: 30,
        kind: 0,
        name: '组A',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        deletable: true,
      ),
      _node(
        id: 101,
        name: '类X',
        parentGroupId: 10,
        parentGroupName: '组A',
        issues: <int>[2],
        duplicateGroupKey: catKey,
        deletable: true,
      ),
      _node(
        id: 102,
        name: '类X',
        parentGroupId: 10,
        parentGroupName: '组A',
        issues: <int>[2],
        duplicateGroupKey: catKey,
        deletable: true,
      ),
      _node(
        id: 201,
        name: '类Y',
        parentGroupId: 10,
        parentGroupName: '组A',
        issues: <int>[2],
        duplicateGroupKey: catKey2,
        descendantLiveCount: 2,
        deletable: true,
      ),
      _node(
        id: 202,
        name: '类Y',
        parentGroupId: 10,
        parentGroupName: '组A',
        issues: <int>[2],
        duplicateGroupKey: catKey2,
        descendantLiveCount: 7,
        deletable: true,
      ),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(scopeBookId: 1, load: (_) async => report),
        size: const Size(400, 1600),
      ),
    );
    await tester.pumpAndSettle();

    bool checked(int kind, int id) =>
        tester
            .widget<Checkbox>(
              find.byKey(ValueKey<String>('categoryCheck.check-$kind-$id')),
            )
            .value ??
        false;
    bool hasKey(String key) =>
        find.byKey(ValueKey<String>(key)).evaluate().isNotEmpty;

    // 默认内容最多：20 关联账单最多；101 平手取 id 较小；202 子类更多胜出。
    expect(find.text('已选 4 项（按节点去重）'), findsOneWidget);
    expect(hasKey('categoryCheck.keepBadge-0-20'), isTrue);
    expect(checked(0, 10), isTrue);
    expect(checked(0, 20), isFalse);
    expect(checked(0, 30), isTrue);
    expect(hasKey('categoryCheck.keepBadge-1-101'), isTrue);
    expect(checked(1, 101), isFalse);
    expect(checked(1, 102), isTrue);
    expect(hasKey('categoryCheck.keepBadge-1-202'), isTrue);
    expect(checked(1, 201), isTrue);
    expect(checked(1, 202), isFalse);
    expect(find.text('创建较早'), findsNWidgets(3));
    expect(find.text('创建较新'), findsNWidgets(3));

    // 手动改动选择后切策略：按新策略重算保留项并重置默认勾选。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-10')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 3 项（按节点去重）'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.strategy-oldest')),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey<String>('categoryCheck.strategy-oldest')),
          )
          .selected,
      isTrue,
    );
    expect(checked(0, 10), isFalse);
    expect(checked(0, 20), isTrue);
    expect(checked(0, 30), isTrue);
    expect(hasKey('categoryCheck.keepBadge-0-10'), isTrue);
    expect(hasKey('categoryCheck.keepBadge-0-20'), isFalse);
    expect(checked(1, 101), isFalse);
    expect(checked(1, 102), isTrue);
    expect(checked(1, 201), isFalse);
    expect(checked(1, 202), isTrue);
    expect(find.text('已选 4 项（按节点去重）'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.strategy-newest')),
    );
    await tester.pumpAndSettle();
    expect(checked(0, 30), isFalse);
    expect(checked(0, 10), isTrue);
    expect(checked(0, 20), isTrue);
    expect(checked(1, 102), isFalse);
    expect(checked(1, 101), isTrue);
    expect(checked(1, 202), isFalse);
    expect(checked(1, 201), isTrue);
    expect(hasKey('categoryCheck.keepBadge-0-30'), isTrue);
    expect(hasKey('categoryCheck.keepBadge-1-102'), isTrue);
    expect(hasKey('categoryCheck.keepBadge-1-202'), isTrue);
    expect(find.text('已选 4 项（按节点去重）'), findsOneWidget);
  });

  testWidgets('设为保留互换、全选待删跳过保留项与 0 保留警告', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 1200);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const String groupKey = 'group:1:0:G';
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 10,
        kind: 0,
        name: '组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        usedDetailCount: 5,
        deletable: true,
      ),
      _node(
        id: 20,
        kind: 0,
        name: '组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        deletable: true,
      ),
      _node(
        id: 30,
        kind: 0,
        name: '组',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        deletable: true,
      ),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(scopeBookId: 1, load: (_) async => report),
        size: const Size(400, 1200),
      ),
    );
    await tester.pumpAndSettle();

    bool checked(int id) =>
        tester
            .widget<Checkbox>(
              find.byKey(ValueKey<String>('categoryCheck.check-0-$id')),
            )
            .value ??
        false;
    expect(checked(10), isFalse);
    expect(checked(20), isTrue);
    expect(checked(30), isTrue);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.setKeep-0-10')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.setKeep-0-20')),
      findsOneWidget,
    );
    expect(find.text('已选 2 项（按节点去重）'), findsOneWidget);

    // 设为保留：20 取消勾选，旧保留 10 可删而加入选择。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.setKeep-0-20')),
    );
    await tester.pumpAndSettle();
    expect(checked(10), isTrue);
    expect(checked(20), isFalse);
    expect(checked(30), isTrue);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-20')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-10')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.pendingBadge-0-10')),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey<String>('categoryCheck.noKeepWarning-$groupKey'),
      ),
      findsNothing,
    );
    expect(find.text('已选 2 项（按节点去重）'), findsOneWidget);

    // 再手动勾选保留项 → 整组全勾，组顶部橙色警告。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-20')),
    );
    await tester.pumpAndSettle();
    expect(checked(20), isTrue);
    expect(
      find.byKey(
        const ValueKey<String>('categoryCheck.noKeepWarning-$groupKey'),
      ),
      findsOneWidget,
    );
    expect(find.text('该组无保留项，将全部软删'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-20')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.pendingBadge-0-20')),
      findsOneWidget,
    );
    expect(find.text('已选 3 项（按节点去重）'), findsOneWidget);

    // 对已勾选的保留项点设为保留：恢复保留并取消勾选，警告消失。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.setKeep-0-20')),
    );
    await tester.pumpAndSettle();
    expect(checked(20), isFalse);
    expect(
      find.byKey(
        const ValueKey<String>('categoryCheck.noKeepWarning-$groupKey'),
      ),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-20')),
      findsOneWidget,
    );
    expect(find.text('已选 2 项（按节点去重）'), findsOneWidget);

    // 0 保留时点全选待删：只勾非保留可删项并跳过保留项。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-20')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(
        const ValueKey<String>('categoryCheck.noKeepWarning-$groupKey'),
      ),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.selectAll')),
    );
    await tester.pumpAndSettle();
    expect(checked(20), isFalse);
    expect(checked(10), isTrue);
    expect(checked(30), isTrue);
    expect(
      find.byKey(
        const ValueKey<String>('categoryCheck.noKeepWarning-$groupKey'),
      ),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-20')),
      findsOneWidget,
    );
    expect(find.text('已选 2 项（按节点去重）'), findsOneWidget);
  });

  testWidgets('卡片展示关联账单、子类预览、所属大类与相对创建时间，移除冗余重名芯片', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 1400);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const String groupKey = 'group:1:0:G1';
    const String catKey = 'cat:1:0:C1';
    final report = _report(<CategoryCheckNodeDto>[
      _node(
        id: 10,
        kind: 0,
        name: '餐饮',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        usedDetailCount: 7,
        sampleChildren: <String>['早餐', '午餐', '晚餐'],
        descendantLiveCount: 5,
        deletable: true,
      ),
      _node(
        id: 20,
        kind: 0,
        name: '餐饮',
        issues: <int>[1],
        duplicateGroupKey: groupKey,
        usedDetailCount: 2,
        sampleChildren: <String>['早餐', '午餐'],
        descendantLiveCount: 2,
        deletable: true,
      ),
      _node(
        id: 101,
        name: '火锅',
        parentGroupId: 10,
        parentGroupName: '餐饮',
        issues: <int>[2],
        duplicateGroupKey: catKey,
        usedDetailCount: 1,
        deletable: true,
      ),
      _node(
        id: 102,
        name: '火锅',
        parentGroupId: 10,
        parentGroupName: '餐饮',
        issues: <int>[2],
        duplicateGroupKey: catKey,
        deletable: true,
      ),
    ]);
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(scopeBookId: 1, load: (_) async => report),
        size: const Size(400, 1400),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('关联 7 笔账单'), findsOneWidget);
    expect(find.text('关联 2 笔账单'), findsOneWidget);
    expect(find.text('关联 1 笔账单'), findsOneWidget);
    expect(find.text('关联 0 笔账单'), findsOneWidget);
    expect(find.text('含：早餐、午餐、晚餐 等'), findsOneWidget);
    expect(find.text('含：早餐、午餐'), findsOneWidget);
    expect(find.text('连带 5 个二级分类'), findsOneWidget);
    expect(find.text('连带 2 个二级分类'), findsOneWidget);
    expect(find.text('所属大类：餐饮'), findsNWidgets(2));
    expect(find.text('创建较早'), findsNWidgets(2));
    expect(find.text('创建较新'), findsNWidgets(2));
    expect(find.textContaining('与另'), findsNothing);
    expect(find.text('一级组重名'), findsNothing);
    expect(find.text('分类重名'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-0-10')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.keepBadge-1-101')),
      findsOneWidget,
    );
  });

  testWidgets('大列表懒加载：93 个重复节点只构建可视项，滚动后可操作末项', (tester) async {
    final nodes = <CategoryCheckNodeDto>[
      for (var cluster = 0; cluster < 31; cluster++)
        for (var member = 0; member < 3; member++)
          _node(
            id: 1000 + cluster * 10 + member,
            kind: 0,
            name: '重名$cluster',
            issues: <int>[1],
            duplicateGroupKey: 'group:1:0:G$cluster',
            usedDetailCount: member,
            deletable: true,
          ),
    ];
    final report = _report(nodes);
    await tester.pumpWidget(
      _host(CategoryCheckSheet(scopeBookId: 1, load: (_) async => report)),
    );
    await tester.pumpAndSettle();

    expect(find.text('全部 93'), findsOneWidget);
    expect(find.text('涉及 93 个节点，共 93 项问题'), findsOneWidget);
    expect(find.text('已选 62 项（按节点去重）'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.node-0-1302')),
      findsNothing,
    );
    expect(find.byType(Checkbox).evaluate().length, lessThan(93));
    expect(tester.takeException(), isNull);

    // 勾掉首项不触发全量重建/异常。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryCheck.check-0-1000')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 61 项（按节点去重）'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 滚动到末尾才构建最后一个聚类/节点。
    final scrollable = find
        .descendant(
          of: find.byKey(const ValueKey<String>('categoryCheck.list')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('categoryCheck.node-0-1302')),
      600,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('categoryCheck.node-0-1302')),
      findsOneWidget,
    );
    expect(find.textContaining('重复一级组「重名30」'), findsOneWidget);
    expect(find.text('已选 61 项（按节点去重）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('连续两次删除只刷新 Sheet，关闭时 onDeleted 仅触发一次', (tester) async {
    final first = _report(<CategoryCheckNodeDto>[
      _node(
        id: 10,
        kind: 0,
        name: '组一',
        issues: <int>[1],
        duplicateGroupKey: 'group:1:0:G1',
        usedDetailCount: 1,
        deletable: true,
      ),
      _node(
        id: 11,
        kind: 0,
        name: '组一',
        issues: <int>[1],
        duplicateGroupKey: 'group:1:0:G1',
        deletable: true,
      ),
    ]);
    final second = _report(<CategoryCheckNodeDto>[
      _node(
        id: 20,
        kind: 0,
        name: '组二',
        issues: <int>[1],
        duplicateGroupKey: 'group:1:0:G2',
        usedDetailCount: 1,
        deletable: true,
      ),
      _node(
        id: 21,
        kind: 0,
        name: '组二',
        issues: <int>[1],
        duplicateGroupKey: 'group:1:0:G2',
        deletable: true,
      ),
    ]);
    final third = _report(<CategoryCheckNodeDto>[]);
    var loadCalls = 0;
    var cleanupCalls = 0;
    var onDeletedCalls = 0;
    await tester.pumpWidget(
      _host(
        CategoryCheckSheet(
          scopeBookId: 1,
          load: (_) async {
            loadCalls += 1;
            return switch (loadCalls) {
              1 => first,
              2 => second,
              _ => third,
            };
          },
          cleanup: (CategoryCleanupRequestDto request) async {
            cleanupCalls += 1;
            return _result(
              groupIds: request.groupIds.map((e) => e.toInt()).toList(),
            );
          },
          onDeleted: () => onDeletedCalls += 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loadCalls, 1);
    expect(onDeletedCalls, 0);

    for (var i = 0; i < 2; i++) {
      await tester.tap(
        find.byKey(const ValueKey<String>('categoryCheck.delete')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('categoryCheck.confirmDelete')),
      );
      await tester.pumpAndSettle();
      expect(cleanupCalls, i + 1);
      expect(loadCalls, i + 2);
      expect(onDeletedCalls, 0, reason: '删除后只刷新 Sheet，通知父页延后到关闭');
    }
    expect(find.text('分类状态良好，未发现问题'), findsOneWidget);

    await tester.pumpWidget(_host(const SizedBox()));
    await tester.pumpAndSettle();
    expect(onDeletedCalls, 1);
    await tester.pumpWidget(_host(const SizedBox()));
    await tester.pumpAndSettle();
    expect(onDeletedCalls, 1, reason: 'onDeleted 只触发一次');
  });

  for (final scenario
      in <
        ({
          Locale locale,
          String title,
          String scope,
          String delete0,
          String delete2,
          String confirmTitle,
        })
      >[
        (
          locale: const Locale('zh'),
          title: '检查分类',
          scope: '当前账本 · 全部类型',
          delete0: '删除所选（0）',
          delete2: '删除所选（2）',
          confirmTitle: '删除所选分类？',
        ),
        (
          locale: const Locale('en'),
          title: 'Check categories',
          scope: 'Current book · All types',
          delete0: 'Delete selected (0)',
          delete2: 'Delete selected (2)',
          confirmTitle: 'Delete selected categories?',
        ),
      ]) {
    testWidgets(
      '320dp 真实视口 ${scenario.locale.languageCode} 2.0x 字体下 Sheet 与确认弹窗不溢出',
      (tester) async {
        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(640, 1280);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        expect(
          tester.view.physicalSize / tester.view.devicePixelRatio,
          const Size(320, 640),
          reason: '测试视图必须真实为 320dp 逻辑宽',
        );
        final report = _report(<CategoryCheckNodeDto>[
          _node(
            id: 1001,
            kind: 0,
            name: 'Duplicate group with a very long display name for wrapping',
            issues: <int>[1],
            duplicateGroupKey: 'group:1:0:long',
            descendantLiveCount: 12,
            deletable: true,
          ),
          _node(
            id: 1002,
            name: 'Cross book duplicate category with a very long display name',
            parentGroupId: 1001,
            parentGroupName: 'Parent group with a very long display name',
            issues: <int>[2, 6],
            duplicateGroupKey: 'cat:1:0:long',
            deletable: false,
          ),
          _node(
            id: 1003,
            name: '   ',
            parentGroupId: 999,
            issues: <int>[3, 4],
            parentExists: false,
            deletable: true,
          ),
          _node(
            id: 1004,
            name: 'Orphan deleted type mismatch',
            parentGroupId: 888,
            parentGroupName: 'Deleted parent group',
            parentDeleted: true,
            issues: <int>[5, 7],
            deletable: true,
          ),
        ]);
        await tester.pumpWidget(
          _host(
            CategoryCheckSheet(scopeBookId: 1, load: (_) async => report),
            locale: scenario.locale,
            size: const Size(320, 640),
            textScaler: const TextScaler.linear(2.0),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text(scenario.title), findsOneWidget);
        expect(find.text(scenario.scope), findsOneWidget);
        expect(find.text(scenario.delete0), findsOneWidget);

        final selectAll = find.byKey(
          const ValueKey<String>('categoryCheck.selectAll'),
        );
        await tester.scrollUntilVisible(
          selectAll,
          150,
          scrollable: find
              .descendant(
                of: find.byKey(const ValueKey<String>('categoryCheck.list')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.pumpAndSettle();
        await tester.tap(selectAll);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text(scenario.delete2), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('categoryCheck.delete')),
        );
        await tester.pumpAndSettle();
        expect(find.text(scenario.confirmTitle), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(
          find.byKey(const ValueKey<String>('categoryCheck.confirmCancel')),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }
}
