// 共享记账组件（record/）回归：中立模型 pickers、语义、焦点回流、
// 共享表单控件、共享键盘与操作栏；以及面板形态不渲染首页专有字段。
//
// 数据全部为合成数据；不触碰 Rust / bridge。

import 'dart:async';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/amount.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/model/record_kind.dart';
import 'package:rstar_flutter/src/record/model/record_models.dart';
import 'package:rstar_flutter/src/record/pickers/account_picker.dart';
import 'package:rstar_flutter/src/record/pickers/category_picker.dart';
import 'package:rstar_flutter/src/record/widgets/record_account_row.dart';
import 'package:rstar_flutter/src/record/widgets/record_action_bar.dart';
import 'package:rstar_flutter/src/record/widgets/record_amount_block.dart';
import 'package:rstar_flutter/src/record/widgets/record_category_section.dart';
import 'package:rstar_flutter/src/record/widgets/record_field_feedback.dart';
import 'package:rstar_flutter/src/record/widgets/record_focus.dart';
import 'package:rstar_flutter/src/record/widgets/record_keypad.dart';
import 'package:rstar_flutter/src/record/widgets/record_media_section.dart';
import 'package:rstar_flutter/src/record/widgets/record_remark_row.dart';
import 'package:rstar_flutter/src/record/widgets/record_time_row.dart';

const RstarStringsZh _zh = RstarStringsZh();
const RstarStringsEn _en = RstarStringsEn();

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => MaterialApp(
  theme: buildLightTheme(),
  locale: locale,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  home: home,
);

List<RecordCategoryGroup> _sampleTree() => const <RecordCategoryGroup>[
  RecordCategoryGroup(
    id: 1,
    name: '餐饮',
    categories: <RecordCategory>[
      RecordCategory(id: 11, groupId: 1, name: '早餐'),
      RecordCategory(id: 12, groupId: 1, name: '午餐'),
    ],
  ),
  RecordCategoryGroup(
    id: 2,
    name: '交通',
    categories: <RecordCategory>[
      RecordCategory(id: 21, groupId: 2, name: '地铁'),
    ],
  ),
];

/// 带触发按钮与焦点节点的弹层宿主（模拟面板/表单独立入口）。
class _FocusHost extends StatefulWidget {
  const _FocusHost({super.key, required this.open});

  final Future<Object?> Function(BuildContext context, FocusNode focusNode)
  open;

  @override
  State<_FocusHost> createState() => _FocusHostState();
}

class _FocusHostState extends State<_FocusHost> {
  final FocusNode focusNode = FocusNode(debugLabel: 'record.trigger');
  Object? result;

  @override
  void dispose() {
    focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(
        key: const ValueKey<String>('record.focusHost.open'),
        focusNode: focusNode,
        onPressed: () async {
          focusNode.requestFocus();
          final next = await widget.open(context, focusNode);
          if (mounted) setState(() => result = next);
        },
        child: const Text('open'),
      ),
    ),
  );
}

class _PanelLikeBody extends StatelessWidget {
  const _PanelLikeBody();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Column(
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                children: <Widget>[
                  RecordAmountBlock(
                    kind: EntryKind.expense,
                    amount: AmountInput(),
                  ),
                  const RecordAccountRow(
                    label: '账户',
                    account: RecordAccount(
                      id: 1,
                      name: '现金',
                      kind: 0,
                      balanceCents: 100,
                    ),
                    unselectedLabel: '未选择',
                  ),
                  const RecordRemarkRow(
                    remark: '',
                    placeholder: '备注…',
                    onTap: _noop,
                  ),
                ],
              ),
            ),
          ),
          RecordKeypad(onDigit: (_) {}, onBackspace: () {}, onCollapse: () {}),
          RecordActionBar(
            mode: RecordActionBarMode.quick,
            onCancel: () {},
            onSave: () {},
          ),
        ],
      ),
    ),
  );
}

void _noop() {}

void main() {
  testWidgets('withRecordFocusReturn 在 Future 完成后把焦点还给触发控件', (tester) async {
    final node = FocusNode(debugLabel: 'record.unitTrigger');
    addTearDown(node.dispose);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: TextButton(
            focusNode: node,
            onPressed: () {},
            child: const Text('trigger'),
          ),
        ),
      ),
    );
    final completer = Completer<void>();
    final pending = withRecordFocusReturn(completer.future, node);
    completer.complete();
    await pending;
    await tester.pumpAndSettle();
    expect(node.hasFocus, isTrue);
  });

  testWidgets('分类 chip 语义为 button/selected/label 且点击回调有效', (tester) async {
    final handle = tester.ensureSemantics();
    var tapped = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Row(
            children: <Widget>[
              Expanded(
                child: RecordCategoryChip(
                  label: '早餐',
                  selected: true,
                  onTap: () => tapped++,
                ),
              ),
              Expanded(
                child: RecordCategoryChip(
                  label: '午餐',
                  selected: false,
                  onTap: () => tapped++,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    final selectedNode = tester.getSemantics(find.bySemanticsLabel('早餐'));
    expect(selectedNode.label, '早餐');
    final selectedData = selectedNode.getSemanticsData();
    final selectedFlags = selectedData.flagsCollection;
    expect(selectedFlags.isButton, isTrue);
    expect(selectedFlags.isSelected, Tristate.isTrue);
    expect(selectedData.hasAction(SemanticsAction.tap), isTrue);

    final normalNode = tester.getSemantics(find.bySemanticsLabel('午餐'));
    expect(normalNode.label, '午餐');
    final normalData = normalNode.getSemanticsData();
    final normalFlags = normalData.flagsCollection;
    expect(normalFlags.isButton, isTrue);
    expect(normalFlags.isSelected, isNot(Tristate.isTrue));
    expect(normalData.hasAction(SemanticsAction.tap), isTrue);

    await tester.tap(find.text('午餐'));
    expect(tapped, 1);
    handle.dispose();
  });

  testWidgets('字段错误与保存失败条语义为 liveRegion', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Column(
            children: <Widget>[
              RecordAmountBlock(
                kind: EntryKind.expense,
                amount: AmountInput(),
                error: '请输入金额',
              ),
              RecordSaveErrorBanner(message: '保存失败'),
            ],
          ),
        ),
      ),
    );

    for (final message in const <String>['请输入金额', '保存失败']) {
      final node = tester.getSemantics(find.bySemanticsLabel(message));
      expect(node.label, message, reason: message);
      expect(
        node.getSemanticsData().flagsCollection.isLiveRegion,
        isTrue,
        reason: '$message 应为 liveRegion',
      );
    }
    handle.dispose();
  });

  testWidgets('照片区添加/删除按钮为 48dp 且语义为 button', (tester) async {
    final handle = tester.ensureSemantics();
    final deleted = <int>[];
    var added = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: RecordMediaSection(
            photos: const <String>['synthetic/missing.jpg'],
            onDelete: deleted.add,
            onAddPhoto: () => added++,
            syncPathOf: (_) => null,
            resolvePath: (_) => Completer<String>().future,
          ),
        ),
      ),
    );
    await tester.pump();

    final addFinder = find.bySemanticsLabel(_zh.addPhoto);
    final deleteFinder = find.bySemanticsLabel(_zh.delete);
    expect(addFinder, findsOneWidget);
    expect(deleteFinder, findsOneWidget);
    for (final finder in <Finder>[addFinder, deleteFinder]) {
      final size = tester.getSize(finder);
      expect(size.width, greaterThanOrEqualTo(Tokens.touchTarget));
      expect(size.height, greaterThanOrEqualTo(Tokens.touchTarget));
      final data = tester.getSemantics(finder).getSemanticsData();
      expect(data.flagsCollection.isButton, isTrue);
      expect(data.hasAction(SemanticsAction.tap), isTrue);
    }

    await tester.tap(addFinder);
    expect(added, 1);
    await tester.tap(deleteFinder);
    expect(deleted, <int>[0]);
    handle.dispose();
  });

  testWidgets('照片区缩略图按逻辑尺寸与 DPR 限制解码宽度', (tester) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: RecordMediaSection(
            photos: const <String>['synthetic/photo.jpg'],
            onDelete: (_) {},
            syncPathOf: (_) => 'C:/synthetic/photo.jpg',
            resolvePath: (_) async => 'C:/synthetic/photo.jpg',
          ),
        ),
      ),
    );
    await tester.pump();

    final image = tester.widget<Image>(find.byType(Image));
    final resized = image.image as ResizeImage;
    expect(resized.width, (72 * 2).round());
    expect(resized.height, isNull);
  });

  testWidgets('分类选择器：无 loadTree 时本地插入一级组与二级分类并返回选择', (tester) async {
    final hostKey = GlobalKey<_FocusHostState>();
    final createdGroups = <String>[];
    final createdCategories = <(int, String)>[];
    await tester.pumpWidget(
      _app(
        _FocusHost(
          key: hostKey,
          open: (context, focusNode) => CategoryPickerSheet.show(
            context: context,
            tree: _sampleTree(),
            groupId: 1,
            categoryId: 11,
            title: '分类',
            onCreateGroup: (name) async {
              createdGroups.add(name);
              return 3;
            },
            onCreateCategory: (groupId, name) async {
              createdCategories.add((groupId, name));
              return 31;
            },
            returnFocus: focusNode,
          ),
        ),
      ),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DualPanePicker<RecordCategory>), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('categoryPicker.add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_zh.newGroup));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('categoryPicker.nameField')),
      '夜宵组',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
    );
    await tester.pumpAndSettle();
    expect(createdGroups, <String>['夜宵组']);
    expect(find.text('夜宵组'), findsWidgets);
    // 本地插入后切到新组空态，可直接在其下新建二级分类。
    expect(find.text(_zh.noCategoriesInGroup), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, _zh.newCategory));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('categoryPicker.nameField')),
      '夜宵',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
    );
    await tester.pumpAndSettle();

    expect(createdCategories, <(int, String)>[(3, '夜宵')]);
    expect(find.byType(DualPanePicker<RecordCategory>), findsNothing);
    final choice = hostKey.currentState!.result! as CategoryChoice;
    expect(choice.groupId, 3);
    expect(choice.category.id, 31);
    expect(choice.category.groupId, 3);
    expect(choice.category.name, '夜宵');
    expect(hostKey.currentState!.focusNode.hasFocus, isTrue);
  });

  testWidgets('分类选择器：提供 loadTree 时新建成功后走重载路径', (tester) async {
    final hostKey = GlobalKey<_FocusHostState>();
    var loads = 0;
    final reloadedTree = <RecordCategoryGroup>[
      ..._sampleTree().take(1),
      const RecordCategoryGroup(
        id: 2,
        name: '交通',
        categories: <RecordCategory>[
          RecordCategory(id: 21, groupId: 2, name: '地铁'),
        ],
      ),
    ];
    final withCreated = <RecordCategoryGroup>[
      RecordCategoryGroup(
        id: 1,
        name: '餐饮',
        categories: <RecordCategory>[
          ..._sampleTree().first.categories,
          const RecordCategory(id: 88, groupId: 1, name: '夜宵'),
        ],
      ),
      reloadedTree.last,
    ];
    await tester.pumpWidget(
      _app(
        _FocusHost(
          key: hostKey,
          open: (context, focusNode) => CategoryPickerSheet.show(
            context: context,
            tree: _sampleTree(),
            groupId: 1,
            categoryId: 11,
            title: '分类',
            loadTree: () async {
              loads += 1;
              return withCreated;
            },
            onCreateCategory: (groupId, name) async => 88,
            returnFocus: focusNode,
          ),
        ),
      ),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('categoryPicker.add')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('下新建二级分类'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('categoryPicker.nameField')),
      '夜宵',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
    );
    await tester.pumpAndSettle();

    expect(loads, 1);
    final choice = hostKey.currentState!.result! as CategoryChoice;
    expect(choice.groupId, 1);
    expect(choice.category.id, 88);
    expect(choice.category.name, '夜宵');
    expect(hostKey.currentState!.focusNode.hasFocus, isTrue);
  });

  testWidgets('分类选择器：canCreate 与 loadTree 解耦，显式关闭时隐藏新建入口', (tester) async {
    // loadTree 存在但无新建回调：旧逻辑会据此显示「+」，现在不显示。
    await tester.pumpWidget(
      _app(
        _FocusHost(
          open: (context, focusNode) => CategoryPickerSheet.show(
            context: context,
            tree: _sampleTree(),
            groupId: 1,
            categoryId: 11,
            title: '分类',
            loadTree: () async => _sampleTree(),
            returnFocus: focusNode,
          ),
        ),
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('categoryPicker.add')),
      findsNothing,
    );

    // 显式 canCreate=false 时，即使有回调与 loadTree 也隐藏。
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      _app(
        _FocusHost(
          open: (context, focusNode) => CategoryPickerSheet.show(
            context: context,
            tree: _sampleTree(),
            groupId: 1,
            categoryId: 11,
            title: '分类',
            canCreate: false,
            loadTree: () async => _sampleTree(),
            onCreateGroup: (name) async => 3,
            onCreateCategory: (groupId, name) async => 31,
            returnFocus: focusNode,
          ),
        ),
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('categoryPicker.add')),
      findsNothing,
    );
  });

  testWidgets('分类选择器：新建返回负错误码转为可读文案并留在命名窗', (tester) async {
    var code = -2;
    await tester.pumpWidget(
      _app(
        _FocusHost(
          open: (context, focusNode) => CategoryPickerSheet.show(
            context: context,
            tree: _sampleTree(),
            groupId: 1,
            categoryId: 11,
            title: '分类',
            onCreateGroup: (name) async => code,
            returnFocus: focusNode,
          ),
        ),
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('categoryPicker.add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_zh.newGroup));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('categoryPicker.nameField')),
      '重复组',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
    );
    await tester.pumpAndSettle();
    expect(find.text(_zh.duplicateCategoryName), findsOneWidget);
    expect(find.text('重复组'), findsOneWidget);

    code = -1;
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
    );
    await tester.pumpAndSettle();
    expect(find.text(_zh.enterName), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('categoryPicker.nameField')),
      findsOneWidget,
    );
  });

  testWidgets('账户选择器：行语义含名称/类型/余额与 selected/button，关闭后焦点返回', (tester) async {
    final handle = tester.ensureSemantics();
    final hostKey = GlobalKey<_FocusHostState>();
    const accounts = <RecordAccount>[
      RecordAccount(id: 1, name: 'Wallet', kind: 0, balanceCents: 10000),
      RecordAccount(id: 2, name: 'Savings', kind: 1, balanceCents: 2050),
    ];
    await tester.pumpWidget(
      _app(
        _FocusHost(
          key: hostKey,
          open: (context, focusNode) => AccountPickerSheet.show(
            context: context,
            accounts: accounts,
            selectedId: 1,
            title: 'Accounts',
            returnFocus: focusNode,
          ),
        ),
        locale: const Locale('en'),
      ),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();

    final selectedLabel = 'Wallet ${_en.accountKindName(0)} 100.00';
    final otherLabel = 'Savings ${_en.accountKindName(1)} 20.50';
    final selectedNode = tester.getSemantics(
      find.bySemanticsLabel(selectedLabel),
    );
    expect(selectedNode.label, selectedLabel);
    final selectedData = selectedNode.getSemanticsData();
    final selectedFlags = selectedData.flagsCollection;
    expect(selectedFlags.isButton, isTrue);
    expect(selectedFlags.isSelected, Tristate.isTrue);
    expect(selectedData.hasAction(SemanticsAction.tap), isTrue);

    final otherNode = tester.getSemantics(find.bySemanticsLabel(otherLabel));
    expect(otherNode.label, otherLabel);
    final otherData = otherNode.getSemanticsData();
    final otherFlags = otherData.flagsCollection;
    expect(otherFlags.isButton, isTrue);
    expect(otherFlags.isSelected, isNot(Tristate.isTrue));
    expect(otherData.hasAction(SemanticsAction.tap), isTrue);

    final headerLabel = '${_en.accountKindName(0)} 100.00';
    expect(find.bySemanticsLabel(headerLabel), findsOneWidget);
    final headerNode = tester.getSemantics(find.bySemanticsLabel(headerLabel));
    expect(headerNode.label, headerLabel);
    final headerData = headerNode.getSemanticsData();
    expect(headerData.flagsCollection.isButton, isTrue);
    expect(headerData.hasAction(SemanticsAction.tap), isTrue);

    await tester.tap(find.text('Savings'));
    await tester.pumpAndSettle();
    final pick = hostKey.currentState!.result! as AccountPick;
    expect(pick.combo, isFalse);
    expect(pick.account?.id, 2);
    expect(hostKey.currentState!.focusNode.hasFocus, isTrue);
    handle.dispose();
  });

  testWidgets('RecordKeypad 复用 AmountKeyPad，不提供保存/再记，支持退格与可选收起', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final digits = <int>[];
    var backspaces = 0;
    var collapses = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 393,
              child: RecordKeypad(
                onDigit: digits.add,
                onBackspace: () => backspaces++,
                onCollapse: () => collapses++,
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(AmountKeyPad), findsOneWidget);
    expect(find.byType(KeyPad), findsNothing);
    expect(find.text(_zh.save), findsNothing);
    expect(find.text(_zh.keyAgain), findsNothing);

    await tester.tap(find.text('7'));
    await tester.pump();
    expect(digits, <int>[7]);

    final backFinder = find.bySemanticsLabel(_zh.keypadBackspace);
    final collapseFinder = find.bySemanticsLabel(_zh.keypadCollapse);
    expect(backFinder, findsOneWidget);
    expect(collapseFinder, findsOneWidget);
    final backData = tester.getSemantics(backFinder).getSemanticsData();
    final collapseData = tester.getSemantics(collapseFinder).getSemanticsData();
    expect(backData.flagsCollection.isButton, isTrue);
    expect(backData.hasAction(SemanticsAction.tap), isTrue);
    expect(collapseData.flagsCollection.isButton, isTrue);
    expect(collapseData.hasAction(SemanticsAction.tap), isTrue);
    await tester.tap(backFinder);
    await tester.pump();
    expect(backspaces, 1);
    await tester.tap(collapseFinder);
    await tester.pump();
    expect(collapses, 1);

    // 不传 onCollapse 时只保留退格键。
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 393,
              child: RecordKeypad(onDigit: (_) {}, onBackspace: () {}),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.bySemanticsLabel(_zh.keypadBackspace), findsOneWidget);
    expect(find.bySemanticsLabel(_zh.keypadCollapse), findsNothing);
    expect(find.text(_zh.save), findsNothing);
    expect(find.text(_zh.keyAgain), findsNothing);
    handle.dispose();
  });

  testWidgets('RecordActionBar 自动/快速模式每个动作恰好一个入口', (tester) async {
    var cancels = 0;
    var drafts = 0;
    var saves = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 393,
              child: RecordActionBar(
                mode: RecordActionBarMode.auto,
                onCancel: () => cancels++,
                onSaveDraft: () => drafts++,
                onSave: () => saves++,
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text(_zh.cancel), findsOneWidget);
    expect(find.text(_zh.saveDraft), findsOneWidget);
    expect(find.text(_zh.save), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('record.action.cancel')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('record.action.save')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.cancel')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
    );
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(cancels, 1);
    expect(drafts, 1);
    expect(saves, 1);

    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 393,
              child: RecordActionBar(
                mode: RecordActionBarMode.quick,
                onCancel: () => cancels++,
                onSaveDraft: () => drafts++,
                onSave: () => saves++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text(_zh.saveDraft), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
      findsNothing,
    );
    expect(find.text(_zh.cancel), findsOneWidget);
    expect(find.text(_zh.save), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(drafts, 1);
    expect(saves, 2);
  });

  testWidgets('面板形态共享组件不渲染首页专有字段，键盘不含保存/再记', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_app(_PanelLikeBody()));
    await tester.pumpAndSettle();

    expect(find.byType(AmountKeyPad), findsOneWidget);
    expect(find.byType(KeyPad), findsNothing);
    expect(find.text(_zh.save), findsOneWidget);
    expect(find.text(_zh.keyAgain), findsNothing);
    for (final label in <String>[
      _zh.paid,
      _zh.unpaid,
      _zh.received,
      _zh.notReceived,
      _zh.bxPending,
      _zh.bxDone,
      _zh.includeInBudgetLabel,
      _zh.templates,
      _zh.refundTitle,
      _zh.noRefund,
    ]) {
      expect(find.text(label), findsNothing, reason: '面板不应出现首页字段 $label');
    }
    expect(find.textContaining('CNY'), findsNothing);
    for (final key in const <String>[
      'create.categoryRow',
      'create.counterpartyRow',
      'create.dueDateRow',
      'create.refundRow',
      'create.moreActions',
      'create.allCategories',
      'create.remarkRow',
      'create.timeRow',
    ]) {
      expect(
        find.byKey(ValueKey<String>(key)),
        findsNothing,
        reason: '面板不应出现首页键 $key',
      );
    }
  });

  testWidgets('RecordAmountBlock 默认展示，传入 controller 时内联输入并保留错误 liveRegion', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final controller = TextEditingController(text: '12.34');
    addTearDown(controller.dispose);
    final changes = <String>[];
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Column(
            children: <Widget>[
              RecordAmountBlock(kind: EntryKind.expense, amount: AmountInput()),
              RecordAmountBlock(
                kind: EntryKind.income,
                controller: controller,
                inputKey: const ValueKey<String>('test.amountInput'),
                onChanged: changes.add,
                error: '请输入金额',
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(TextField), findsOneWidget);
    final field = find.byKey(const ValueKey<String>('test.amountInput'));
    expect(controller.text, '12.34');
    await tester.enterText(field, '56.78');
    expect(changes, <String>['56.78']);
    expect(controller.text, '56.78');

    final errorNode = tester.getSemantics(find.bySemanticsLabel('请输入金额'));
    expect(errorNode.label, '请输入金额');
    expect(errorNode.getSemanticsData().flagsCollection.isLiveRegion, isTrue);
    handle.dispose();
  });

  testWidgets('RecordRemarkRow 内联输入走系统文本输入，默认点击入口保持', (tester) async {
    final controller = TextEditingController(text: '原备注');
    addTearDown(controller.dispose);
    final changes = <String>[];
    var tapped = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Column(
            children: <Widget>[
              RecordRemarkRow(
                remark: controller.text,
                placeholder: _zh.remarkHint,
                inputKey: const ValueKey<String>('test.remarkInput'),
                controller: controller,
                onChanged: changes.add,
              ),
              RecordRemarkRow(
                remark: '',
                placeholder: _zh.remarkEllipsis,
                onTap: () => tapped++,
              ),
            ],
          ),
        ),
      ),
    );

    final input = find.byKey(const ValueKey<String>('test.remarkInput'));
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(input, '新备注');
    expect(changes, <String>['新备注']);
    expect(controller.text, '新备注');
    final editable = tester.widget<EditableText>(
      find.descendant(of: input, matching: find.byType(EditableText)),
    );
    expect(editable.focusNode.hasFocus, isTrue);

    await tester.tap(find.text(_zh.remarkEllipsis));
    expect(tapped, 1);
  });

  testWidgets('RecordTimeRow 默认共享文案与自定义 labelBuilder 均可用', (tester) async {
    final fixed = DateTime(2026, 12, 1, 12, 30, 45, 678).millisecondsSinceEpoch;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Column(
            children: <Widget>[
              RecordTimeRow(
                occurredMs: fixed,
                onChanged: (_) {},
                valueKey: const ValueKey<String>('test.timeDefault'),
              ),
              RecordTimeRow(
                occurredMs: fixed,
                onChanged: (_) {},
                valueKey: const ValueKey<String>('test.timeCustom'),
                labelBuilder: (ms, _) => '自定义 $ms',
              ),
            ],
          ),
        ),
      ),
    );

    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey<String>('test.timeDefault')))
          .data,
      recordOccurredLabel(fixed, _zh),
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey<String>('test.timeCustom')))
          .data,
      '自定义 $fixed',
    );
  });

  testWidgets('AccountPickerSheet noneLabel 展示可选占位并回传空账户，默认不显示', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final hostKey = GlobalKey<_FocusHostState>();
    String? noneLabel = _zh.autoAccountNone;
    const accounts = <RecordAccount>[
      RecordAccount(id: 1, name: 'Wallet', kind: 0, balanceCents: 10000),
    ];
    await tester.pumpWidget(
      _app(
        _FocusHost(
          key: hostKey,
          open: (context, focusNode) => AccountPickerSheet.show(
            context: context,
            accounts: accounts,
            selectedId: 1,
            title: '账户',
            noneLabel: noneLabel,
            returnFocus: focusNode,
          ),
        ),
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    final noneFinder = find.byKey(const ValueKey<String>('accountPicker.none'));
    expect(noneFinder, findsOneWidget);
    final noneNode = tester.getSemantics(noneFinder);
    expect(noneNode.label, _zh.autoAccountNone);
    final noneData = noneNode.getSemanticsData();
    expect(noneData.flagsCollection.isButton, isTrue);
    expect(noneData.flagsCollection.isSelected, Tristate.isFalse);
    expect(noneData.hasAction(SemanticsAction.tap), isTrue);
    await tester.tap(noneFinder);
    await tester.pumpAndSettle();
    final pick = hostKey.currentState!.result! as AccountPick;
    expect(pick.combo, isFalse);
    expect(pick.account, isNull);
    expect(hostKey.currentState!.focusNode.hasFocus, isTrue);

    noneLabel = null;
    await tester.tap(
      find.byKey(const ValueKey<String>('record.focusHost.open')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('accountPicker.none')),
      findsNothing,
    );
    handle.dispose();
  });
}
