// 共享记账组件（record/）回归：中立模型 pickers、语义、焦点回流、
// 共享表单控件、共享键盘与操作栏；以及面板形态不渲染首页专有字段。
//
// 数据全部为合成数据；不触碰 Rust / bridge。

import 'dart:async';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/services.dart'
    show LengthLimitingTextInputFormatter, TextInputFormatter;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/amount.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/create/create_tabs.dart';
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

  testWidgets('RecordAmountBlock 新可选参数：填充卡/对齐/焦点/格式化/提交/语义与错误兼容', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final controller = TextEditingController(text: '12.34');
    addTearDown(controller.dispose);
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    final submitted = <String>[];
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: RecordAmountBlock(
            kind: EntryKind.expense,
            controller: controller,
            inputKey: const ValueKey<String>('test.amountFilled'),
            hintText: '0.00',
            error: '金额错误',
            filledCard: true,
            textAlign: TextAlign.end,
            focusNode: focusNode,
            inputFormatters: <TextInputFormatter>[
              LengthLimitingTextInputFormatter(4),
            ],
            textInputAction: TextInputAction.done,
            onSubmitted: submitted.add,
            semanticLabel: '金额输入',
          ),
        ),
      ),
    );
    final fieldFinder = find.byKey(const ValueKey<String>('test.amountFilled'));
    final textField = tester.widget<TextField>(fieldFinder);
    expect(textField.textAlign, TextAlign.end);
    expect(textField.focusNode, focusNode);
    expect(textField.textInputAction, TextInputAction.done);
    expect(textField.inputFormatters, isNotNull);
    expect(textField.decoration?.hintText, '0.00');
    final scheme = Theme.of(tester.element(fieldFinder)).colorScheme;
    final filled = tester.widget<Container>(
      find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).borderRadius == Tokens.br12,
      ),
    );
    final decoration = filled.decoration! as BoxDecoration;
    expect(decoration.color, scheme.surfaceContainerHighest);
    expect(find.bySemanticsLabel('金额输入'), findsOneWidget);
    await tester.enterText(fieldFinder, '12345');
    expect(controller.text, '1234');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(submitted, <String>['1234']);
    final errorNode = tester.getSemantics(find.bySemanticsLabel('金额错误'));
    expect(errorNode.getSemanticsData().flagsCollection.isLiveRegion, isTrue);
    handle.dispose();
  });

  testWidgets('CreateTabs segmented 选中柔底主色与默认下划线并存', (tester) async {
    final handle = tester.ensureSemantics();
    var changed = -1;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SizedBox(
            width: 360,
            child: CreateTabs(
              labels: const <String>['支出', '收入', '转账'],
              selectedIndex: 1,
              style: CreateTabsStyle.segmented,
              onChanged: (i) => changed = i,
            ),
          ),
        ),
      ),
    );
    final scheme = Theme.of(tester.element(find.byType(CreateTabs)))
        .colorScheme;
    final selectedBox = tester.widget<AnimatedContainer>(
      find.ancestor(
        of: find.text('收入'),
        matching: find.byType(AnimatedContainer),
      ),
    );
    expect(
      (selectedBox.decoration! as BoxDecoration).color,
      scheme.primary.withValues(alpha: Tokens.alphaMedium),
    );
    expect(tester.widget<Text>(find.text('收入')).style?.color, scheme.primary);
    expect(
      tester.widget<Text>(find.text('支出')).style?.color,
      scheme.onSurfaceVariant,
    );
    expect(
      tester
          .getSemantics(find.text('收入'))
          .getSemanticsData()
          .flagsCollection
          .isSelected,
      Tristate.isTrue,
    );
    await tester.tap(find.text('转账'));
    await tester.pump();
    expect(changed, 2);
    handle.dispose();
  });

  testWidgets('RecordCategoryChip tonalSelection 柔底与默认实底均保持', (tester) async {
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Row(
            children: <Widget>[
              Expanded(
                child: RecordCategoryChip(
                  label: '柔底',
                  selected: true,
                  tonalSelection: true,
                  onTap: _noop,
                ),
              ),
              Expanded(
                child: RecordCategoryChip(
                  label: '实底',
                  selected: true,
                  onTap: _noop,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final scheme = Theme.of(
      tester.element(find.byType(RecordCategoryChip).first),
    ).colorScheme;
    BoxDecoration decorationOf(String label) =>
        tester
                .widget<AnimatedContainer>(
                  find.ancestor(
                    of: find.text(label),
                    matching: find.byType(AnimatedContainer),
                  ),
                )
                .decoration!
            as BoxDecoration;
    expect(
      decorationOf('柔底').color,
      scheme.primary.withValues(alpha: Tokens.alphaMedium),
    );
    expect(tester.widget<Text>(find.text('柔底')).style?.color, scheme.primary);
    expect(decorationOf('实底').color, scheme.primary);
    expect(tester.widget<Text>(find.text('实底')).style?.color, scheme.onPrimary);
  });

  testWidgets('RecordGroupedCategoryGrid 组切换、空态占位与长名不溢出', (tester) async {
    final handle = tester.ensureSemantics();
    var selectedGroup = 1;
    final tapped = <int>[];
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SizedBox(
              width: 393,
              child: RecordGroupedCategoryGrid(
                groups: _sampleTree(),
                selectedGroupId: selectedGroup,
                selectedCategoryId: 12,
                emptyLabel: '暂无分类',
                onSelectGroup: (g) => setState(() => selectedGroup = g.id),
                onSelectCategory: (c) => tapped.add(c.id),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('早餐'), findsOneWidget);
    expect(find.text('地铁'), findsNothing);
    await tester.tap(find.text('交通'));
    await tester.pumpAndSettle();
    expect(find.text('地铁'), findsOneWidget);
    expect(find.text('早餐'), findsNothing);
    await tester.tap(find.text('地铁'));
    expect(tapped, <int>[21]);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SizedBox(
            width: 393,
            child: RecordGroupedCategoryGrid(
              groups: const <RecordCategoryGroup>[],
              emptyLabel: '暂无分类',
              onSelectGroup: (_) {},
              onSelectCategory: (_) {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('暂无分类'), findsOneWidget);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SizedBox(
            width: 393,
            child: RecordGroupedCategoryGrid(
              groups: const <RecordCategoryGroup>[
                RecordCategoryGroup(id: 1, name: '空组', categories: []),
              ],
              emptyLabel: '暂无分类',
              onSelectGroup: (_) {},
              onSelectCategory: (_) {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('暂无分类'), findsOneWidget);
    const longName = '这是一个非常非常非常长的分类名称用来验证截断不会溢出';
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: RecordGroupedCategoryGrid(
                groups: const <RecordCategoryGroup>[
                  RecordCategoryGroup(
                    id: 1,
                    name: longName,
                    categories: <RecordCategory>[
                      RecordCategory(id: 11, groupId: 1, name: longName),
                    ],
                  ),
                ],
                selectedGroupId: 1,
                onSelectGroup: (_) {},
                onSelectCategory: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text(longName), findsWidgets);
    handle.dispose();
  });

  testWidgets('RecordGroupedCategoryGrid 宽度与单格阈值在 4 列/3 列间退化', (tester) async {
    final categories = List<RecordCategory>.generate(
      5,
      (i) => RecordCategory(id: 10 + i, groupId: 1, name: '分类$i'),
    );
    final groups = <RecordCategoryGroup>[
      RecordCategoryGroup(id: 1, name: '组', categories: categories),
    ];
    Future<void> pumpAt(double width) => tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: RecordGroupedCategoryGrid(
                groups: groups,
                selectedGroupId: 1,
                onSelectGroup: (_) {},
                onSelectCategory: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    double yOf(int id) => tester
        .getTopLeft(
          find.byKey(ValueKey<String>('record.groupedCategoryChip.$id')),
        )
        .dy;
    await pumpAt(360);
    final y360 = yOf(10);
    expect(yOf(11), y360);
    expect(yOf(12), y360);
    expect(yOf(13), y360);
    expect(yOf(14), greaterThan(y360));
    for (final width in <double>[340, 350]) {
      await pumpAt(width);
      final firstY = yOf(10);
      expect(yOf(11), firstY, reason: 'width=$width 应退 3 列');
      expect(yOf(12), firstY, reason: 'width=$width 应退 3 列');
      expect(yOf(13), greaterThan(firstY), reason: 'width=$width 应退 3 列');
    }
  });

  testWidgets('RecordAccountChipStrip 单选/转账双端、48dp 语义与长名横滑', (tester) async {
    final handle = tester.ensureSemantics();
    const accounts = <RecordAccount>[
      RecordAccount(id: 1, name: '现金', kind: 0, balanceCents: 0),
      RecordAccount(id: 2, name: '储蓄卡', kind: 1, balanceCents: 0),
    ];
    final single = <int>[];
    final from = <int>[];
    final to = <int>[];
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Column(
            children: <Widget>[
              RecordAccountChipStrip(
                accounts: accounts,
                selectedId: 1,
                onSelect: (a) => single.add(a.id),
              ),
              RecordAccountChipStrip(
                accounts: accounts,
                selectedId: 1,
                onSelect: (a) => from.add(a.id),
              ),
              RecordAccountChipStrip(
                accounts: accounts,
                selectedId: 2,
                onSelect: (a) => to.add(a.id),
              ),
            ],
          ),
        ),
      ),
    );
    final strips = find.byType(RecordAccountChipStrip);
    expect(strips, findsNWidgets(3));
    final firstStrip = strips.at(0);
    final cashChip = find.descendant(
      of: firstStrip,
      matching: find.byKey(const ValueKey<String>('record.accountChip.1')),
    );
    final cashSize = tester.getSize(cashChip);
    expect(cashSize.width, greaterThanOrEqualTo(Tokens.touchTarget));
    expect(cashSize.height, greaterThanOrEqualTo(Tokens.touchTarget));
    final cashData = tester.getSemantics(cashChip).getSemanticsData();
    expect(cashData.flagsCollection.isButton, isTrue);
    expect(cashData.flagsCollection.isSelected, Tristate.isTrue);
    expect(cashData.hasAction(SemanticsAction.tap), isTrue);
    await tester.tap(
      find.descendant(of: firstStrip, matching: find.text('储蓄卡')),
    );
    await tester.tap(
      find.descendant(of: strips.at(1), matching: find.text('储蓄卡')),
    );
    await tester.tap(
      find.descendant(of: strips.at(2), matching: find.text('现金')),
    );
    expect(single, <int>[2]);
    expect(from, <int>[2]);
    expect(to, <int>[1]);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SizedBox(
            width: 180,
            child: RecordAccountChipStrip(
              accounts: const <RecordAccount>[
                RecordAccount(
                  id: 1,
                  name: '这是一个非常非常非常长的账户名称',
                  kind: 0,
                  balanceCents: 0,
                ),
                RecordAccount(id: 2, name: '账户二', kind: 1, balanceCents: 0),
                RecordAccount(id: 3, name: '账户三', kind: 2, balanceCents: 0),
              ],
              selectedId: 1,
              onSelect: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final scroll = find.byType(SingleChildScrollView);
    expect(scroll, findsOneWidget);
    expect(
      tester.widget<SingleChildScrollView>(scroll).scrollDirection,
      Axis.horizontal,
    );
    await tester.drag(scroll, const Offset(-200, 0));
    await tester.pump();
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('PickerSheet.show 支持自定义高度占比且 min>max 时收敛到 max', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> open({
      required double minHeightRatio,
      required double maxHeightRatio,
    }) async {
      await tester.pumpWidget(
        _app(
          _FocusHost(
            open: (context, focusNode) => PickerSheet.show<void>(
              context: context,
              title: '选择',
              minHeightRatio: minHeightRatio,
              maxHeightRatio: maxHeightRatio,
              child: const SizedBox(height: 100, child: Text('内容')),
            ),
          ),
        ),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('record.focusHost.open')),
      );
      await tester.pumpAndSettle();
    }

    await open(minHeightRatio: 0.5, maxHeightRatio: 0.62);
    var sheet = find.byType(PickerSheet<void>);
    final mediaHeight = MediaQuery.sizeOf(tester.element(sheet)).height;
    var size = tester.getSize(sheet);
    expect(size.height, lessThanOrEqualTo(mediaHeight * 0.62 + 0.5));
    expect(size.height, greaterThanOrEqualTo(mediaHeight * 0.5 - 0.5));
    Navigator.of(tester.element(sheet)).pop();
    await tester.pumpAndSettle();
    await open(minHeightRatio: 0.8, maxHeightRatio: 0.62);
    sheet = find.byType(PickerSheet<void>);
    size = tester.getSize(sheet);
    expect(size.height, lessThanOrEqualTo(mediaHeight * 0.62 + 0.5));
    expect(size.height, greaterThanOrEqualTo(mediaHeight * 0.62 - 0.5));
  });

  testWidgets('RecordActionBar showSaveDraft 与 pillStyle 新可选参数', (
    tester,
  ) async {
    var cancels = 0;
    var drafts = 0;
    var saves = 0;
    Widget bar({
      required RecordActionBarMode mode,
      bool? showSaveDraft,
      bool pillStyle = false,
    }) => _app(
      Scaffold(
        body: SizedBox(
          width: 393,
          child: RecordActionBar(
            mode: mode,
            showSaveDraft: showSaveDraft,
            pillStyle: pillStyle,
            onCancel: () => cancels++,
            onSaveDraft: () => drafts++,
            onSave: () => saves++,
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      bar(mode: RecordActionBarMode.auto, showSaveDraft: false),
    );
    expect(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
      findsNothing,
    );
    expect(find.text(_zh.cancel), findsOneWidget);
    expect(find.text(_zh.save), findsOneWidget);
    await tester.pumpWidget(
      bar(mode: RecordActionBarMode.quick, showSaveDraft: true),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
      findsOneWidget,
    );
    await tester.pumpWidget(
      bar(
        mode: RecordActionBarMode.auto,
        showSaveDraft: false,
        pillStyle: true,
      ),
    );
    await tester.pump();
    final cancelBtn = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('record.action.cancel')),
    );
    final saveBtn = tester.widget<FilledButton>(
      find.byKey(const ValueKey<String>('record.action.save')),
    );
    final scheme = Theme.of(tester.element(find.byType(RecordActionBar)))
        .colorScheme;
    expect(
      cancelBtn.style?.backgroundColor?.resolve(<WidgetState>{}),
      scheme.surfaceContainerHighest,
    );
    expect(
      cancelBtn.style?.shape?.resolve(<WidgetState>{}),
      isA<StadiumBorder>(),
    );
    expect(
      saveBtn.style?.shape?.resolve(<WidgetState>{}),
      isA<StadiumBorder>(),
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey<String>('record.action.cancel')))
          .width,
      closeTo(
        tester
            .getSize(find.byKey(const ValueKey<String>('record.action.save')))
            .width,
        0.5,
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.cancel')),
    );
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(cancels, 1);
    expect(saves, 1);
    expect(drafts, 0);
  });
}
