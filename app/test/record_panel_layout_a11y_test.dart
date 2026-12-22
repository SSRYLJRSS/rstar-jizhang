// 悬浮记账面板：布局阈值/尺寸矩阵、外观、insets 双路径、无障碍与焦点。
// 合成 payload + fake gateway；不依赖 Rust/Android。

import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/pickers/photo_source_sheet.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_page.dart';
import 'package:rstar_flutter/src/record/widgets/record_keypad.dart';

import 'panel_harness.dart';

const RstarStringsZh _zh = RstarStringsZh();
const RstarStringsEn _en = RstarStringsEn();

Finder _key(String key) => find.byKey(ValueKey<String>(key));

/// 检查关键控件在当前逻辑窗口内且无渲染异常。
void _expectCoreReachable(WidgetTester tester, Size size) {
  expect(tester.takeException(), isNull);
  expect(_key('recordPanel.root'), findsOne);
  final close = _key('record.panel.close');
  expect(close, findsOneWidget);
  final closeRect = tester.getRect(close);
  expect(closeRect.width, greaterThanOrEqualTo(48));
  expect(closeRect.height, greaterThanOrEqualTo(48));
  expect(closeRect.left, greaterThanOrEqualTo(-0.1));
  expect(closeRect.top, greaterThanOrEqualTo(-0.1));
  expect(closeRect.right, lessThanOrEqualTo(size.width + 0.1));
  expect(closeRect.bottom, lessThanOrEqualTo(size.height + 0.1));
  final save = _key('record.action.save');
  expect(save, findsOneWidget);
  final saveRect = tester.getRect(save);
  expect(saveRect.left, greaterThanOrEqualTo(-0.1));
  expect(saveRect.right, lessThanOrEqualTo(size.width + 0.1));
  expect(saveRect.top, greaterThanOrEqualTo(-0.1));
  expect(saveRect.bottom, lessThanOrEqualTo(size.height + 0.1));
}

void main() {
  test('full 布局阈值纯函数：竖屏+宽320+高520+表单视口240', () {
    expect(
      resolveRecordPanelFullLayout(
        orientation: Orientation.portrait,
        width: 320,
        availableHeight: 520,
        formViewportHeight: 240,
      ),
      isTrue,
    );
    expect(
      resolveRecordPanelFullLayout(
        orientation: Orientation.portrait,
        width: 319.9,
        availableHeight: 520,
        formViewportHeight: 240,
      ),
      isFalse,
    );
    expect(
      resolveRecordPanelFullLayout(
        orientation: Orientation.portrait,
        width: 320,
        availableHeight: 519.9,
        formViewportHeight: 240,
      ),
      isFalse,
    );
    expect(
      resolveRecordPanelFullLayout(
        orientation: Orientation.portrait,
        width: 320,
        availableHeight: 520,
        formViewportHeight: 239.9,
      ),
      isFalse,
    );
    expect(
      resolveRecordPanelFullLayout(
        orientation: Orientation.landscape,
        width: 800,
        availableHeight: 800,
        formViewportHeight: 800,
      ),
      isFalse,
    );
  });

  test('底部 inset 纯函数：系统与宿主兜底取 max，绝不累加', () {
    expect(resolveRecordPanelBottomInset(60, 200, 2.0), 100);
    expect(resolveRecordPanelBottomInset(200, 80, 2.0), 200);
    expect(resolveRecordPanelBottomInset(0, 0, 1.0), 0);
    expect(resolveRecordPanelBottomInset(-4, -8, 0), 0);
    expect(resolveRecordPanelBottomInset(40, 0, 3.0), 40);
  });

  testWidgets('full 与 compact 尺寸矩阵：320dp 大字/横屏/窄屏/超矮均无溢出且操作可达', (tester) async {
    // 320dp + 系统 2.0x 大字（system 档钳制到 2.0）。
    await openDefaultPanel(
      tester,
      size: const Size(320, 800),
      devicePixelRatio: 2.0,
      textScale: 2.0,
      payload: panelPayload(
        appearance: panelAppearance(fontScaleMode: 'system', lang: 'zh'),
      ),
    );
    _expectCoreReachable(tester, const Size(320, 800));
    expect(
      MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
          .scale(10),
      closeTo(20.0, 0.01),
    );
    // 系统字号超过 2.0 也被钳制。
    await openDefaultPanel(
      tester,
      size: const Size(360, 800),
      textScale: 3.0,
      payload: panelPayload(
        appearance: panelAppearance(fontScaleMode: 'system'),
      ),
    );
    _expectCoreReachable(tester, const Size(360, 800));
    expect(
      MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
          .scale(10),
      closeTo(20.0, 0.01),
    );

    // 320dp 宽 full 布局。
    await openDefaultPanel(tester, size: const Size(320, 800));
    _expectCoreReachable(tester, const Size(320, 800));
    expect(_key('record.panel.full'), findsOneWidget);
    expect(_key('record.panel.compact'), findsNothing);

    // 窄屏 → compact。
    await openDefaultPanel(tester, size: const Size(300, 800));
    _expectCoreReachable(tester, const Size(300, 800));
    expect(_key('record.panel.compact'), findsOneWidget);
    expect(_key('record.panel.full'), findsNothing);

    // 横屏 → compact。
    await openDefaultPanel(tester, size: const Size(800, 400));
    _expectCoreReachable(tester, const Size(800, 400));
    expect(_key('record.panel.compact'), findsOneWidget);

    // 超矮竖屏（固定区高度不足走滚动兜底）→ compact 且无溢出。
    await openDefaultPanel(tester, size: const Size(400, 360));
    _expectCoreReachable(tester, const Size(400, 360));
    expect(_key('record.panel.compact'), findsOneWidget);
  });

  testWidgets('固定字号档 0.8–1.2、深/浅主题、中/英均生效且无溢出', (tester) async {
    final fixedModes = <String, double>{
      'fixed_xs': 0.80,
      'fixed_s': 0.90,
      'fixed_m': 1.00,
      'fixed_l': 1.10,
      'fixed_xl': 1.20,
    };
    for (final entry in fixedModes.entries) {
      // 平台字号故意给 2.0，固定档必须独立替换。
      await openDefaultPanel(
        tester,
        textScale: 2.0,
        payload: panelPayload(
          appearance: panelAppearance(fontScaleMode: entry.key),
        ),
      );
      _expectCoreReachable(tester, const Size(400, 800));
      expect(
        MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
            .scale(10),
        closeTo(entry.value * 10, 0.01),
        reason: entry.key,
      );
    }

    await openDefaultPanel(
      tester,
      payload: panelPayload(appearance: panelAppearance(themeMode: 'dark')),
    );
    expect(
      Theme.of(tester.element(_key('recordPanel.root'))).brightness,
      Brightness.dark,
    );
    await openDefaultPanel(
      tester,
      payload: panelPayload(appearance: panelAppearance(themeMode: 'light')),
    );
    expect(
      Theme.of(tester.element(_key('recordPanel.root'))).brightness,
      Brightness.light,
    );

    await openDefaultPanel(
      tester,
      payload: panelPayload(appearance: panelAppearance(lang: 'en')),
    );
    expect(find.text(_en.recordPanelAutoTitle), findsOneWidget);
    expect(find.text(_en.recordPanelPhotos), findsOneWidget);
    expect(find.text(_zh.recordPanelAutoTitle), findsNothing);
    await openDefaultPanel(tester);
    expect(find.text(_zh.recordPanelAutoTitle), findsOneWidget);
    expect(find.text(_zh.recordPanelPhotos), findsOneWidget);
  });

  testWidgets('系统外观宿主字段仅在 system 模式生效，显式模式保持', (tester) async {
    await openDefaultPanel(
      tester,
      payload: panelPayload(
        appearance: panelAppearance(
          themeMode: 'system',
          fontScaleMode: 'system',
          systemDark: true,
          systemFontScale: 1.5,
        ),
      ),
    );
    _expectCoreReachable(tester, const Size(400, 800));
    expect(
      Theme.of(tester.element(_key('recordPanel.root'))).brightness,
      Brightness.dark,
    );
    expect(
      MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
          .scale(10),
      closeTo(15.0, 0.01),
    );

    await openDefaultPanel(
      tester,
      payload: panelPayload(
        appearance: panelAppearance(
          themeMode: 'light',
          fontScaleMode: 'fixed_xl',
          systemDark: true,
          systemFontScale: 1.8,
        ),
      ),
    );
    _expectCoreReachable(tester, const Size(400, 800));
    expect(
      Theme.of(tester.element(_key('recordPanel.root'))).brightness,
      Brightness.light,
    );
    expect(
      MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
          .scale(10),
      closeTo(12.0, 0.01),
    );
  });

  testWidgets('长账本/分类/账户名省略且不溢出；compact 键盘收起与金额区点击恢复', (tester) async {
    const longBook = '这是一个非常非常长用于验证省略的合成账本名称超过一行也应正常省略显示';
    const longAccount = '这是一个非常非常长用于验证省略的合成账户名称超过一行也应正常省略显示';
    const longCategory = '这是一个非常非常长用于验证省略的合成分类名称超过一行也应正常省略显示';
    await openDefaultPanel(
      tester,
      size: const Size(320, 800),
      payload: panelPayload(
        bookName: longBook,
        accounts: <Map<String, Object?>>[
          panelAccount(1, longAccount, kind: 0, balanceCents: 123456),
        ],
        expenseCategories: <Map<String, Object?>>[
          panelCategory(
            11,
            longCategory,
            groupId: 1,
            groupName: '用于验证省略的合成分组名称非常非常长',
          ),
        ],
        commonCategories: <String, List<Map<String, Object?>>>{
          '0': <Map<String, Object?>>[
            panelCategory(
              11,
              longCategory,
              groupId: 1,
              groupName: '用于验证省略的合成分组名称非常非常长',
            ),
          ],
        },
        suggestedCategoryId: 11,
        suggestedCategoryName: longCategory,
      ),
    );
    _expectCoreReachable(tester, const Size(320, 800));
    final bookText = tester.widget<Text>(find.text(longBook));
    expect(bookText.maxLines, 1);
    expect(bookText.overflow, TextOverflow.ellipsis);
    final catText = tester.widget<Text>(
      find.byKey(const ValueKey<String>('record.panel.categoryRowValue')),
    );
    expect(catText.maxLines, 1);
    expect(catText.overflow, TextOverflow.ellipsis);
    final accountValue = find.byKey(
      const ValueKey<String>('record.panel.accountValue'),
    );
    final accountTexts = tester.widgetList<Text>(
      find.descendant(of: accountValue, matching: find.byType(Text)),
    );
    expect(accountTexts, isNotEmpty);
    expect(accountTexts.first.maxLines, 1);
    expect(accountTexts.first.overflow, TextOverflow.ellipsis);

    // compact：键盘可收起并点击金额区恢复，全程无溢出。
    await openDefaultPanel(tester, size: const Size(300, 800));
    _expectCoreReachable(tester, const Size(300, 800));
    final handle = tester.ensureSemantics();
    expect(_key('record.panel.compact'), findsOneWidget);
    expect(find.byType(RecordKeypad), findsOneWidget);
    await tapVisible(tester, find.bySemanticsLabel(_zh.keypadCollapse));
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(_key('record.panel.amount'));
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOneWidget);
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('insets：系统 viewInsets 与宿主 imeBottomPx/dpr 单路取 max 不双扣', (
    tester,
  ) async {
    final gateway = await openDefaultPanel(
      tester,
      size: const Size(400, 1000),
      devicePixelRatio: 2.0,
    );
    const fullHeight = 1000.0;
    double panelBottom() => tester.getRect(_key('record.panel.full')).bottom;

    expect(panelBottom(), closeTo(fullHeight, 0.5));

    // 系统路径：viewInsets 物理像素 120 / dpr 2 = 60dp。
    tester.view.viewInsets = const FakeViewPadding(bottom: 120);
    await tester.pumpAndSettle();
    expect(panelBottom(), closeTo(fullHeight - 60, 0.5));

    // 宿主兜底路径（API<30）：imeBottomPx=200px / dpr2 = 100dp；取 max=100 而非 160。
    await gateway.emit('insets', <Object?, Object?>{
      'sessionId': 1,
      'imeBottomPx': 200,
    });
    await tester.pumpAndSettle();
    expect(panelBottom(), closeTo(fullHeight - 100, 0.5));

    // 系统抬高到 200dp：仍取 max=200。
    tester.view.viewInsets = const FakeViewPadding(bottom: 400);
    await tester.pumpAndSettle();
    expect(panelBottom(), closeTo(fullHeight - 200, 0.5));

    // 宿主回落 0 不清掉系统 inset。
    await gateway.emit('insets', <Object?, Object?>{
      'sessionId': 1,
      'imeBottomPx': 0,
    });
    await tester.pumpAndSettle();
    expect(panelBottom(), closeTo(fullHeight - 200, 0.5));

    // 负值/非数字被安全归零/忽略。
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    await gateway.emit('insets', <Object?, Object?>{
      'sessionId': 1,
      'imeBottomPx': -50,
    });
    await tester.pumpAndSettle();
    await gateway.emit('insets', <Object?, Object?>{
      'sessionId': 1,
      'imeBottomPx': 'bad',
    });
    await tester.pumpAndSettle();
    expect(panelBottom(), closeTo(fullHeight, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('无效 payload 失败态也遵守 insets 与 48dp 关闭语义', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      size: const Size(400, 800),
      devicePixelRatio: 2.0,
    );
    await emitOpen(
      tester,
      gateway,
      sessionId: 2,
      payloadJson: '{bad',
      pump: false,
    );
    await tester.pumpAndSettle();
    expect(_key('record.panel.failure'), findsOneWidget);
    final close = _key('record.panel.close');
    final size = tester.getSize(close);
    expect(size.width, greaterThanOrEqualTo(48));
    expect(size.height, greaterThanOrEqualTo(48));
    tester.view.viewInsets = const FakeViewPadding(bottom: 100);
    await tester.pumpAndSettle();
    expect(
      tester.getRect(_key('record.panel.failure')).bottom,
      closeTo(800 - 50, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'A11y：根 route/关闭 48dp/遮罩 label/chip 与账户 selected+button+label/照片 48dp',
    (tester) async {
      final handle = tester.ensureSemantics();
      final gateway = await openDefaultPanel(tester);
      final root = tester.widget<Semantics>(_key('recordPanel.root'));
      expect(root.properties.scopesRoute, isTrue);
      expect(root.properties.namesRoute, isTrue);
      expect(root.explicitChildNodes, isTrue);
      expect(root.properties.label, _zh.recordPanelAutoTitle);

      // 关闭按钮：48dp + 语义 button/label/enabled。
      final closeKey = _key('record.panel.close');
      final closeRect = tester.getRect(closeKey);
      expect(closeRect.width, greaterThanOrEqualTo(48));
      expect(closeRect.height, greaterThanOrEqualTo(48));
      final closeSemantics = tester.widget<Semantics>(
        find.ancestor(
          of: closeKey,
          matching: find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                w.properties.label == _zh.recordPanelClose &&
                w.properties.button == true,
          ),
        ),
      );
      expect(closeSemantics.properties.enabled, isTrue);
      // 遮罩 semanticsLabel。
      final barriers = tester
          .widgetList<ModalBarrier>(find.byType(ModalBarrier))
          .toList();
      expect(
        barriers.any(
          (ModalBarrier b) =>
              b.dismissible && b.semanticsLabel == _zh.recordPanelClose,
        ),
        isTrue,
      );

      // 常用分类 chip：selected+button+label，tap 动作存在。
      final chipNode = tester.getSemantics(
        find.byKey(const ValueKey<String>('record.categoryChip.11')),
      );
      final chipData = chipNode.getSemanticsData();
      expect(chipData.label, contains('早餐'));
      expect(chipData.flagsCollection.isButton, isTrue);
      expect(chipData.flagsCollection.isSelected, Tristate.isTrue);
      expect(chipData.hasAction(SemanticsAction.tap), isTrue);
      final otherChip = tester
          .getSemantics(
            find.byKey(const ValueKey<String>('record.categoryChip.21')),
          )
          .getSemanticsData();
      expect(otherChip.label, contains('地铁'));
      expect(otherChip.flagsCollection.isSelected, isNot(Tristate.isTrue));

      // 分类行：button+selected+label。
      final categoryRowSemantics = tester.widget<Semantics>(
        find.ancestor(
          of: _key('record.panel.categoryRow'),
          matching: find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                w.properties.button == true &&
                w.properties.label == '早餐',
          ),
        ),
      );
      expect(categoryRowSemantics.properties.selected, isTrue);

      // 账户行：selected+button+label。
      final accountLabel = '${_zh.accountLabel} 现金';
      final accountSemantics = tester.widget<Semantics>(
        find.ancestor(
          of: _key('record.panel.accountRow'),
          matching: find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                w.properties.button == true &&
                w.properties.label == accountLabel,
          ),
        ),
      );
      expect(accountSemantics.properties.selected, isTrue);
      expect(accountSemantics.properties.onTap, isNotNull);

      // 照片添加按钮 48dp + label；来源按钮 48dp；删除按钮 48dp + label。
      final addFinder = find.bySemanticsLabel(_zh.recordPanelPhotoAdd);
      expect(addFinder, findsOneWidget);
      final addSize = tester.getSize(addFinder);
      expect(addSize.width, greaterThanOrEqualTo(48));
      expect(addSize.height, greaterThanOrEqualTo(48));
      await tapVisible(tester, addFinder);
      await tester.pumpAndSettle();
      final cameraSize = tester.getSize(find.byKey(photoSourceCameraKey));
      final gallerySize = tester.getSize(find.byKey(photoSourceGalleryKey));
      expect(cameraSize.height, greaterThanOrEqualTo(48));
      expect(gallerySize.height, greaterThanOrEqualTo(48));
      expect(find.text(_zh.photoSourceCamera), findsOneWidget);
      expect(find.text(_zh.photoSourceGallery), findsOneWidget);
      await tester.tap(find.byKey(photoSourceCameraKey));
      await tester.pumpAndSettle();
      final pick = gateway.lastCommandOfType('pickPhoto')!;
      await emitPhotoResult(
        tester,
        gateway,
        requestId: pick.requestId,
        code: 0,
        photoId: 301,
        path: '/tmp/synthetic-a11y.jpg',
      );
      await tester.pumpAndSettle();
      final deleteFinder = find.bySemanticsLabel(_zh.recordPanelPhotoDelete);
      expect(deleteFinder, findsOneWidget);
      final deleteSize = tester.getSize(deleteFinder);
      expect(deleteSize.width, greaterThanOrEqualTo(48));
      expect(deleteSize.height, greaterThanOrEqualTo(48));
      final deleteData = tester.getSemantics(deleteFinder).getSemanticsData();
      expect(deleteData.flagsCollection.isButton, isTrue);
      expect(deleteData.label, _zh.recordPanelPhotoDelete);
      expect(deleteData.hasAction(SemanticsAction.tap), isTrue);
      handle.dispose();
    },
  );

  testWidgets(
    'A11y：转账双端独立 button+selected+label；错误/提示 liveRegion；保存中非 liveRegion',
    (tester) async {
      final handle = tester.ensureSemantics();
      final gateway = await openDefaultPanel(tester);
      await tester.tap(find.text(_zh.kindTransfer));
      await tester.pumpAndSettle();
      final fromLabel = '${_zh.fromAccount} 现金';
      final toLabel = '${_zh.toAccount} ${_zh.unselected}';
      final fromSemantics = tester.widget<Semantics>(
        find.ancestor(
          of: _key('record.panel.transferFrom'),
          matching: find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                w.properties.button == true &&
                w.properties.label == fromLabel,
          ),
        ),
      );
      expect(fromSemantics.properties.selected, isTrue);
      final toSemantics = tester.widget<Semantics>(
        find.ancestor(
          of: _key('record.panel.transferTo'),
          matching: find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                w.properties.button == true &&
                w.properties.label == toLabel,
          ),
        ),
      );
      expect(toSemantics.properties.selected, isFalse);

      // 本地字段校验错误 liveRegion。
      await tester.tap(_key('record.action.save'));
      await tester.pump();
      final errorData = tester
          .getSemantics(find.bySemanticsLabel(_zh.msgEnterAmount))
          .getSemanticsData();
      expect(errorData.flagsCollection.isLiveRegion, isTrue);

      // 提示条 liveRegion（照片错误）。
      await tester.tap(_key('record.action.saveDraft'));
      await tester.pump();
      // 无改动直接发 saveDraftClose，先让宿主拒绝恢复。
      final rejected = gateway.lastCommandOfType('saveDraftClose')!;
      gateway.onCommand = (_) => false;
      await emitCommandResult(
        tester,
        gateway,
        requestId: rejected.requestId,
        type: 'saveDraftClose',
        code: 1,
      );
      await tester.pumpAndSettle();
      final noticeFinder = _key('record.panel.notice');
      expect(noticeFinder, findsOneWidget);
      final noticeData = tester.getSemantics(noticeFinder).getSemanticsData();
      expect(noticeData.flagsCollection.isLiveRegion, isTrue);

      // 保存中状态可读但不 liveRegion。
      gateway.onCommand = null;
      await tester.tap(find.text(_zh.kindExpense));
      await tester.pumpAndSettle();
      await tapKeypadDigit(tester, 5);
      await tester.tap(_key('record.action.save'));
      await tester.pump();
      final saving = _key('record.panel.saving');
      expect(saving, findsOneWidget);
      final savingData = tester.getSemantics(saving).getSemanticsData();
      expect(savingData.flagsCollection.isLiveRegion, isFalse);
      handle.dispose();
    },
  );

  testWidgets(
    'A11y：面板不自动聚焦文本输入；sheet/dialog barrier label 与标题；sheet 关闭回触发控件焦点',
    (tester) async {
      final handle = tester.ensureSemantics();
      final gateway = await openDefaultPanel(tester);
      // 面板打开时无 TextField / EditableText 且焦点不在文本输入上。
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(EditableText), findsNothing);
      expect(
        FocusManager.instance.primaryFocus?.context?.widget,
        isNot(isA<EditableText>()),
      );

      // 分类选择器：打开时键盘隐藏；关闭后焦点回到分类行。
      await tapVisible(tester, _key('record.panel.categoryRow'));
      await tester.pumpAndSettle();
      expect(find.byType(RecordKeypad), findsNothing);
      // 分类选择器遮罩可关闭。
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(find.byType(RecordKeypad), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'record.panel.category',
      );

      // 备注 sheet：barrier 可关；关闭后焦点回备注行。
      await tapVisible(tester, _key('record.panel.remarkRow'));
      await tester.pumpAndSettle();
      expect(find.byType(RecordKeypad), findsNothing);
      expect(find.byType(BottomSheet), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(find.byType(RecordKeypad), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'record.panel.remark',
      );

      // 草稿确认对话框：标题 + 路由遮罩 label；barrier 关闭不发送命令。
      await tapVisible(tester, _key('record.panel.remarkRow'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '改了备注');
      await tester.tap(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text(_zh.save),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(_key('record.action.saveDraft'));
      await tester.pumpAndSettle();
      expect(_key('record.panel.draftDialog'), findsOneWidget);
      expect(find.byType(RecordKeypad), findsNothing);
      final dialogContext = tester.element(_key('record.panel.draftDialog'));
      final barrierLabel = MaterialLocalizations.of(dialogContext)
          .modalBarrierDismissLabel;
      final dialogBarrier = tester
          .widgetList<ModalBarrier>(find.byType(ModalBarrier))
          .where(
            (ModalBarrier b) =>
                b.dismissible && b.semanticsLabel == barrierLabel,
          );
      expect(dialogBarrier, isNotEmpty);
      final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
      expect((dialog.title as Text).data, _zh.saveDraft);
      expect((dialog.content as Text).data, _zh.recordPanelSaveDraftConfirm);
      final before = gateway.commandsOfType('saveDraftClose').length;
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(_key('record.panel.draftDialog'), findsNothing);
      expect(find.byType(RecordKeypad), findsOneWidget);
      expect(gateway.commandsOfType('saveDraftClose').length, before);
      // 备注未提交改动（barrier 取消对话框后仍保留面板输入）。
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey<String>('record.panel.remarkValue')),
            )
            .data,
        '改了备注',
      );
      handle.dispose();
    },
  );
}
