// 悬浮记账面板：布局五档矩阵、高度/IME 公式、外观、insets、无障碍与焦点。
// 合成 payload + fake gateway；不依赖 Rust/Android。

import 'dart:convert';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/pickers/photo_source_sheet.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_controller.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_model.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_page.dart';
import 'package:rstar_flutter/src/record/widgets/record_keypad.dart';

import 'panel_harness.dart';

const RstarStringsZh _zh = RstarStringsZh();
const RstarStringsEn _en = RstarStringsEn();

Finder _key(String key) => find.byKey(ValueKey<String>(key));

String _fieldText(WidgetTester tester, Finder field) => tester
    .widget<EditableText>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    )
    .controller
    .text;

bool _fieldFocused(WidgetTester tester, Finder field) => tester
    .widget<EditableText>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    )
    .focusNode
    .hasFocus;

String _titleText(WidgetTester tester) =>
    tester.widget<Text>(_key('record.panel.title')).data!;

/// 检查关键控件在当前逻辑窗口内且无渲染异常（full/compact 固定头尾）。
void _expectCoreReachable(WidgetTester tester, Size size, {double ime = 0}) {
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
  expect(closeRect.bottom, lessThanOrEqualTo(size.height - ime + 0.1));
  for (final key in <String>['record.action.cancel', 'record.action.save']) {
    final finder = _key(key);
    expect(finder, findsOneWidget, reason: key);
    final rect = tester.getRect(finder);
    expect(rect.left, greaterThanOrEqualTo(-0.1), reason: key);
    expect(rect.right, lessThanOrEqualTo(size.width + 0.1), reason: key);
    expect(rect.top, greaterThanOrEqualTo(-0.1), reason: key);
    expect(rect.bottom, lessThanOrEqualTo(size.height - ime + 0.1));
    expect(rect.height, greaterThanOrEqualTo(48), reason: key);
  }
}

void _collectSemanticsLabels(SemanticsNode node, List<String> out) {
  final label = node.getSemanticsData().label;
  if (label.isNotEmpty) out.add(label);
  node.visitChildren((SemanticsNode child) {
    _collectSemanticsLabels(child, out);
    return true;
  });
}

int _firstLabelIndex(List<String> labels, bool Function(String) test) {
  for (var i = 0; i < labels.length; i++) {
    if (test(labels[i])) return i;
  }
  return -1;
}

class _MatrixCase {
  const _MatrixCase({
    required this.name,
    required this.size,
    required this.top,
    required this.ime,
    required this.expectedKey,
    this.occluded = false,
  });

  final String name;
  final Size size;
  final double top;
  final double ime;
  final String expectedKey;
  final bool occluded;
}

void main() {
  test('旧 full 判定兼容纯函数：竖屏+宽320+高520+表单视口240', () {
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

  test('高度公式与五档边界纯函数', () {
    expect(resolveRecordPanelTargetHeight(400), 460);
    expect(resolveRecordPanelTargetHeight(800), 480);
    expect(resolveRecordPanelTargetHeight(844), closeTo(506.4, 0.001));
    expect(resolveRecordPanelTargetHeight(915), closeTo(549.0, 0.001));
    expect(resolveRecordPanelTargetHeight(1000), 560);
    expect(resolveRecordPanelTargetHeight(1500), 560);

    RecordPanelLayoutTier tier({
      Orientation orientation = Orientation.portrait,
      double width = 400,
      double panelH = 480,
      double cap = 480,
    }) => resolveRecordPanelTier(
      orientation: orientation,
      width: width,
      panelH: panelH,
      cap: cap,
    );

    // full：竖屏 + 宽>=320 + panelH>=320。
    expect(tier(panelH: 320, cap: 320), RecordPanelLayoutTier.full);
    expect(
      tier(width: 319.9, panelH: 320, cap: 320),
      RecordPanelLayoutTier.compact,
    );
    expect(
      tier(orientation: Orientation.landscape, panelH: 400, cap: 400),
      RecordPanelLayoutTier.compact,
    );
    expect(tier(panelH: 319.9, cap: 400), RecordPanelLayoutTier.compact);

    // compact / imeMinimal / imeInputOnly / occluded 边界。
    expect(tier(panelH: 156, cap: 156), RecordPanelLayoutTier.compact);
    expect(tier(panelH: 155.9, cap: 155.9), RecordPanelLayoutTier.imeMinimal);
    expect(tier(panelH: 108, cap: 108), RecordPanelLayoutTier.imeMinimal);
    expect(tier(panelH: 107.9, cap: 107.9), RecordPanelLayoutTier.imeInputOnly);
    expect(tier(panelH: 32, cap: 32), RecordPanelLayoutTier.imeInputOnly);
    expect(tier(panelH: 31.9, cap: 31.9), RecordPanelLayoutTier.occluded);
    expect(tier(panelH: 0, cap: 0), RecordPanelLayoutTier.occluded);
  });

  test('底部 inset 纯函数：系统与宿主兜底取 max，绝不累加', () {
    expect(resolveRecordPanelBottomInset(60, 200, 2.0), 100);
    expect(resolveRecordPanelBottomInset(200, 80, 2.0), 200);
    expect(resolveRecordPanelBottomInset(0, 0, 1.0), 0);
    expect(resolveRecordPanelBottomInset(-4, -8, 0), 0);
    expect(resolveRecordPanelBottomInset(40, 0, 3.0), 40);
  });

  testWidgets('五档布局矩阵：尺寸×顶安全区×IME 0/280/320 键位/底边/可达均正确', (tester) async {
    const cases = <_MatrixCase>[
      _MatrixCase(
        name: '320x480 top24 ime0',
        size: Size(320, 480),
        top: 24,
        ime: 0,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '320x480 top24 ime280',
        size: Size(320, 480),
        top: 24,
        ime: 280,
        expectedKey: 'record.panel.imeMinimal',
      ),
      _MatrixCase(
        name: '320x480 top24 ime320',
        size: Size(320, 480),
        top: 24,
        ime: 320,
        expectedKey: 'record.panel.imeMinimal',
      ),
      _MatrixCase(
        name: '360x640 top24 ime0',
        size: Size(360, 640),
        top: 24,
        ime: 0,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '360x640 top24 ime280',
        size: Size(360, 640),
        top: 24,
        ime: 280,
        expectedKey: 'record.panel.compact',
      ),
      _MatrixCase(
        name: '360x640 top24 ime320',
        size: Size(360, 640),
        top: 24,
        ime: 320,
        expectedKey: 'record.panel.compact',
      ),
      _MatrixCase(
        name: '390x844 top44 ime0',
        size: Size(390, 844),
        top: 44,
        ime: 0,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '390x844 top44 ime280',
        size: Size(390, 844),
        top: 44,
        ime: 280,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '390x844 top44 ime320',
        size: Size(390, 844),
        top: 44,
        ime: 320,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '412x915 top44 ime0',
        size: Size(412, 915),
        top: 44,
        ime: 0,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '412x915 top44 ime280',
        size: Size(412, 915),
        top: 44,
        ime: 280,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '412x915 top44 ime320',
        size: Size(412, 915),
        top: 44,
        ime: 320,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '844x390 top24 ime0',
        size: Size(844, 390),
        top: 24,
        ime: 0,
        expectedKey: 'record.panel.compact',
      ),
      _MatrixCase(
        name: '844x390 top24 ime280',
        size: Size(844, 390),
        top: 24,
        ime: 280,
        expectedKey: 'record.panel.imeInputOnly',
      ),
      _MatrixCase(
        name: '844x390 top24 ime320',
        size: Size(844, 390),
        top: 24,
        ime: 320,
        expectedKey: 'record.panel.occluded',
        occluded: true,
      ),
      // 390x420 分屏：按 ADR-0111 公式 full = 竖屏 && 宽>=320 && panelH>=320，
      // panelH=min(460, 420-24)=396 满足 full（方案矩阵表的 compact 备注以公式为准）。
      _MatrixCase(
        name: '390x420 top0 ime0',
        size: Size(390, 420),
        top: 0,
        ime: 0,
        expectedKey: 'record.panel.full',
      ),
      _MatrixCase(
        name: '390x420 top0 ime280',
        size: Size(390, 420),
        top: 0,
        ime: 280,
        expectedKey: 'record.panel.imeMinimal',
      ),
      _MatrixCase(
        name: '390x420 top0 ime320',
        size: Size(390, 420),
        top: 0,
        ime: 320,
        expectedKey: 'record.panel.imeInputOnly',
      ),
    ];

    for (final c in cases) {
      await openDefaultPanel(
        tester,
        size: c.size,
        topPadding: c.top,
        payload: panelPayload(
          appearance: panelAppearance(fontScaleMode: 'fixed_m', lang: 'zh'),
        ),
      );
      if (c.ime > 0) await setPanelIme(tester, c.ime);
      expect(tester.takeException(), isNull, reason: c.name);
      expect(_key(c.expectedKey), findsOneWidget, reason: c.name);

      final panelFinder = _key(c.expectedKey);
      final rect = tester.getRect(panelFinder);
      if (c.occluded) {
        // 原位遮挡兜底：停止抬升（外层 bottom 退 0），面板留在原位。
        expect(rect.bottom, closeTo(c.size.height, 0.5), reason: c.name);
        expect(_key('record.panel.imeInputBar'), findsNothing, reason: c.name);
        expect(_key('record.action.save'), findsOneWidget, reason: c.name);
      } else {
        expect(
          rect.bottom,
          closeTo(c.size.height - c.ime, 0.5),
          reason: c.name,
        );
        expect(rect.top, greaterThanOrEqualTo(c.top - 0.1), reason: c.name);
        final cap = c.size.height - c.top - c.ime - 24;
        expect(rect.height, lessThanOrEqualTo(cap + 0.5), reason: c.name);
        expect(rect.width, lessThanOrEqualTo(480.5), reason: c.name);
        final isImeTier =
            c.expectedKey == 'record.panel.imeMinimal' ||
            c.expectedKey == 'record.panel.imeInputOnly';
        if (isImeTier) {
          // 隐藏头尾：仅聚焦输入条 +（imeMinimal 时）极简滚动内容。
          expect(_key('record.action.save'), findsNothing, reason: c.name);
          expect(_key('record.panel.close'), findsNothing, reason: c.name);
          expect(
            _key('record.panel.imeInputBar'),
            findsOneWidget,
            reason: c.name,
          );
          expect(
            tester.getSize(_key('record.panel.imeInputBar')).height,
            closeTo(48, 0.5),
            reason: c.name,
          );
          if (c.expectedKey == 'record.panel.imeMinimal') {
            expect(
              _key('record.panel.formScroll'),
              findsOneWidget,
              reason: c.name,
            );
          } else {
            expect(
              _key('record.panel.formScroll'),
              findsNothing,
              reason: c.name,
            );
          }
        } else {
          expect(_key('record.action.save'), findsOneWidget, reason: c.name);
          expect(_key('record.panel.close'), findsOneWidget, reason: c.name);
          expect(
            _key('record.panel.imeInputBar'),
            findsNothing,
            reason: c.name,
          );
        }
      }
      expect(tester.takeException(), isNull, reason: c.name);
    }
  });

  testWidgets('2.0x 大字矩阵：390×844 顶 44 × IME 0/280/320 全档无溢出且底栏可达', (
    tester,
  ) async {
    for (final ime in <double>[0, 280, 320]) {
      await openDefaultPanel(
        tester,
        size: const Size(390, 844),
        topPadding: 44,
        textScale: 2.0,
        payload: panelPayload(
          appearance: panelAppearance(fontScaleMode: 'system', lang: 'zh'),
        ),
      );
      if (ime > 0) await setPanelIme(tester, ime);
      expect(tester.takeException(), isNull, reason: 'ime=$ime');
      expect(_key('record.panel.full'), findsOneWidget, reason: 'ime=$ime');
      _expectCoreReachable(tester, const Size(390, 844), ime: ime);
      expect(
        MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
            .scale(10),
        closeTo(20.0, 0.01),
      );
    }
  });

  testWidgets('fixed 字号档 0.8–1.2、深/浅主题、中/英均生效且无溢出', (tester) async {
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
    expect(_titleText(tester), '${_en.recordPanelAutoTitle} · 日常账本');
    expect(find.text(_en.recordPanelPhotos), findsOneWidget);
    expect(find.text(_zh.recordPanelAutoTitle), findsNothing);
    await openDefaultPanel(tester);
    expect(_titleText(tester), '${_zh.recordPanelAutoTitle} · 日常账本');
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

  testWidgets('尺寸矩阵：320 大字/窄屏/横屏/超矮 compact 均无溢出且操作可达', (tester) async {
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

    // 超矮竖屏（panelH 不足 320）→ compact 且无溢出。
    await openDefaultPanel(tester, size: const Size(400, 300));
    _expectCoreReachable(tester, const Size(400, 300));
    expect(_key('record.panel.compact'), findsOneWidget);
  });

  testWidgets('长账本/分类/账户名省略且不溢出；compact 无自绘键盘，点金额框才聚焦', (tester) async {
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
    final title = tester.widget<Text>(_key('record.panel.title'));
    expect(title.maxLines, 1);
    expect(title.overflow, TextOverflow.ellipsis);
    final catText = tester.widget<Text>(
      find.descendant(
        of: _key('record.groupedCategoryChip.11'),
        matching: find.byType(Text),
      ),
    );
    expect(catText.maxLines, 1);
    expect(catText.overflow, TextOverflow.ellipsis);
    final accountText = tester.widget<Text>(
      find.descendant(
        of: _key('record.accountChip.1'),
        matching: find.byType(Text),
      ),
    );
    expect(accountText.maxLines, 1);
    expect(accountText.overflow, TextOverflow.ellipsis);

    // compact：无自绘键盘；打开不自动聚焦，点金额框才聚焦系统输入。
    await openDefaultPanel(tester, size: const Size(300, 800));
    _expectCoreReachable(tester, const Size(300, 800));
    expect(_key('record.panel.compact'), findsOneWidget);
    expect(find.byType(RecordKeypad), findsNothing);
    expect(_fieldFocused(tester, panelAmountField()), isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.tap(panelAmountField());
    await tester.pump();
    expect(_fieldFocused(tester, panelAmountField()), isTrue);
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(_fieldFocused(tester, panelAmountField()), isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    expect(tester.takeException(), isNull);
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

  testWidgets('A11y：根 route/关闭 48dp/遮罩 label/分组分类 chip/账户 chip/48dp 热区/主色柔底', (
    tester,
  ) async {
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
    // 遮罩 semanticsLabel 与可关闭语义。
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
    expect(_key('record.action.saveDraft'), findsNothing);
    expect(_key('record.panel.draftDialog'), findsNothing);

    // 分组网格分类 chip：selected+button+label+tap；主色柔底选中。
    final chipFinder = _key('record.groupedCategoryChip.11');
    final chipData = tester.getSemantics(chipFinder).getSemanticsData();
    expect(chipData.label, contains('早餐'));
    expect(chipData.flagsCollection.isButton, isTrue);
    expect(chipData.flagsCollection.isSelected, Tristate.isTrue);
    expect(chipData.hasAction(SemanticsAction.tap), isTrue);
    expect(tester.getSize(chipFinder).height, greaterThanOrEqualTo(48));
    final chipBox = tester.widget<AnimatedContainer>(
      find.descendant(of: chipFinder, matching: find.byType(AnimatedContainer)),
    );
    final scheme = Theme.of(tester.element(_key('recordPanel.root')))
        .colorScheme;
    expect(
      (chipBox.decoration as BoxDecoration).color,
      scheme.primary.withValues(alpha: Tokens.alphaMedium),
    );
    // 切组后另一组分类可见且未选中。
    await tester.tap(_key('record.groupedCategoryGroupChip.2'));
    await tester.pump();
    final otherChip = _key('record.groupedCategoryChip.21');
    expect(otherChip, findsOneWidget);
    final otherData = tester.getSemantics(otherChip).getSemanticsData();
    expect(otherData.label, contains('地铁'));
    expect(otherData.flagsCollection.isSelected, isNot(Tristate.isTrue));
    await tester.tap(_key('record.groupedCategoryGroupChip.1'));
    await tester.pump();

    // 全部分类入口 48dp 热区 + 标签。
    final allCategories = _key('record.panel.allCategories');
    expect(tester.getSize(allCategories).height, greaterThanOrEqualTo(48));
    expect(find.text(_zh.allCategories), findsOneWidget);

    // 账户 chip：selected+button+label+tap + 48dp。
    final accountChip = _key('record.accountChip.1');
    final accountData = tester.getSemantics(accountChip).getSemanticsData();
    expect(accountData.label, contains('现金'));
    expect(accountData.flagsCollection.isButton, isTrue);
    expect(accountData.flagsCollection.isSelected, Tristate.isTrue);
    expect(accountData.hasAction(SemanticsAction.tap), isTrue);
    final accountRect = tester.getRect(accountChip);
    expect(accountRect.width, greaterThanOrEqualTo(48));
    expect(accountRect.height, greaterThanOrEqualTo(48));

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
    expect(find.byType(RecordKeypad), findsNothing);
    handle.dispose();
  });

  testWidgets('A11y：转账双端 chip 独立 button+selected+label；字段错误 liveRegion', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await openDefaultPanel(tester);
    await tester.tap(find.text(_zh.kindTransfer));
    await tester.pump();
    expect(_key('record.panel.categorySection'), findsNothing);

    final fromChip = find.descendant(
      of: _key('record.panel.transferFrom'),
      matching: _key('record.accountChip.1'),
    );
    final toChip = find.descendant(
      of: _key('record.panel.transferTo'),
      matching: _key('record.accountChip.1'),
    );
    final fromData = tester.getSemantics(fromChip).getSemanticsData();
    expect(fromData.label, contains('现金'));
    expect(fromData.flagsCollection.isButton, isTrue);
    expect(fromData.flagsCollection.isSelected, Tristate.isTrue);
    final toData = tester.getSemantics(toChip).getSemanticsData();
    expect(toData.label, contains('现金'));
    expect(toData.flagsCollection.isButton, isTrue);
    expect(toData.flagsCollection.isSelected, isNot(Tristate.isTrue));

    // 选转入=储蓄卡（id 2）后该端选中、转出端保持独立。
    await tester.tap(
      find.descendant(
        of: _key('record.panel.transferTo'),
        matching: _key('record.accountChip.2'),
      ),
    );
    await tester.pump();
    final to2 = tester.getSemantics(
      find.descendant(
        of: _key('record.panel.transferTo'),
        matching: _key('record.accountChip.2'),
      ),
    );
    expect(to2.getSemanticsData().flagsCollection.isSelected, Tristate.isTrue);
    // 改选与转出相同的账户（现金 id 1）触发同账户本地错误。
    await tester.tap(
      find.descendant(
        of: _key('record.panel.transferTo'),
        matching: _key('record.accountChip.1'),
      ),
    );
    await tester.pump();

    // 本地字段校验错误 liveRegion（金额/转账同账户）。
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final errorData = tester
        .getSemantics(find.bySemanticsLabel(_zh.msgEnterAmount))
        .getSemanticsData();
    expect(errorData.flagsCollection.isLiveRegion, isTrue);
    final accountError = tester
        .getSemantics(find.bySemanticsLabel(_zh.msgSameAccounts))
        .getSemanticsData();
    expect(accountError.flagsCollection.isLiveRegion, isTrue);
    handle.dispose();
  });

  testWidgets('A11y：保存失败/提示条 liveRegion；保存中状态非 liveRegion', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);
    gateway.onCommand = (_) => false;
    await enterPanelAmount(tester, '5');
    await tester.tap(_key('record.action.save'));
    await tester.pumpAndSettle();
    final saveError = _key('record.panel.saveError');
    expect(saveError, findsOneWidget);
    expect(
      tester
          .getSemantics(saveError)
          .getSemanticsData()
          .flagsCollection
          .isLiveRegion,
      isTrue,
    );

    // 提示条 liveRegion（照片在途时点保存触发 photoBusy）。
    final noticeGateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '5');
    await tapVisible(tester, find.byIcon(Icons.add_a_photo_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();
    final pick = noticeGateway.lastCommandOfType('pickPhoto')!;
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final notice = _key('record.panel.notice');
    expect(notice, findsOneWidget);
    expect(
      tester
          .getSemantics(notice)
          .getSemanticsData()
          .flagsCollection
          .isLiveRegion,
      isTrue,
    );
    await emitPhotoResult(
      tester,
      noticeGateway,
      requestId: pick.requestId,
      code: 1,
    );
    await tester.pumpAndSettle();
    expect(_key('record.panel.notice'), findsNothing);

    // 保存中状态可读但不 liveRegion。
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final saving = _key('record.panel.saving');
    expect(saving, findsOneWidget);
    final savingData = tester.getSemantics(saving).getSemanticsData();
    expect(savingData.flagsCollection.isLiveRegion, isFalse);
    handle.dispose();
  });

  testWidgets('A11y：打开不自动聚焦；点金额才聚焦并弹系统数字键盘；全部分类先收键盘/限高/回焦；内联备注与时间回焦', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await openDefaultPanel(tester);
    // 打开时已有内联 TextField，但无焦点、未弹 IME。
    expect(find.byType(EditableText), findsWidgets);
    expect(_fieldFocused(tester, panelAmountField()), isFalse);
    expect(_fieldFocused(tester, panelRemarkField()), isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    expect(
      FocusManager.instance.primaryFocus?.context?.widget,
      isNot(isA<EditableText>()),
    );
    expect(find.byType(RecordKeypad), findsNothing);
    final amountWidget = tester.widget<TextField>(panelAmountField());
    expect(
      amountWidget.keyboardType,
      const TextInputType.numberWithOptions(decimal: true, signed: false),
    );
    expect(amountWidget.textInputAction, TextInputAction.done);

    // 点金额框才聚焦并弹系统键盘。
    await tester.tap(panelAmountField());
    await tester.pump();
    expect(_fieldFocused(tester, panelAmountField()), isTrue);
    expect(tester.testTextInput.isVisible, isTrue);

    // 全部分类：打开前先收键盘；限高 0.50–0.62；关闭后焦点回全部分类入口。
    await tapVisible(tester, _key('record.panel.allCategories'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(_fieldFocused(tester, panelAmountField()), isFalse);
    expect(_key('categoryPicker.add'), findsOneWidget);
    final sheetSize = tester.getSize(
      find.byWidgetPredicate((Widget w) => w is PickerSheet),
    );
    expect(sheetSize.height, greaterThanOrEqualTo(800 * 0.50 - 0.5));
    expect(sheetSize.height, lessThanOrEqualTo(800 * 0.62 + 0.5));
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    await tester.pump();
    expect(_key('categoryPicker.add'), findsNothing);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'record.panel.category',
    );

    // 备注内联输入：点备注框弹系统键盘，打开时间滚轮前先收键盘；关闭回时间行焦点。
    await tapVisible(tester, panelRemarkField());
    await tester.pumpAndSettle();
    expect(_fieldFocused(tester, panelRemarkField()), isTrue);
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.enterText(panelRemarkField(), '改了备注');
    await tester.pump();
    await tapVisible(tester, _key('record.panel.timeRow'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(find.byKey(const ValueKey<String>('dateTimeWheel.sheet')), findsOne);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'record.panel.time');
    expect(_fieldText(tester, panelRemarkField()), '改了备注');
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('TalkBack 语义遍历顺序：金额→类型→分类→账户→时间→照片→取消→保存', (tester) async {
    final handle = tester.ensureSemantics();
    await openDefaultPanel(tester);
    final labels = <String>[];
    _collectSemanticsLabels(
      tester.getSemantics(_key('recordPanel.root')),
      labels,
    );
    final amountIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.recordPanelAmountLabel),
    );
    final kindIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.kindExpense),
    );
    final categoryIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.allCategories),
    );
    final accountIdx = _firstLabelIndex(labels, (String l) => l.contains('现金'));
    final timeIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.timeLabel),
    );
    final photosIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.recordPanelPhotos),
    );
    final cancelIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.cancel),
    );
    final saveIdx = _firstLabelIndex(
      labels,
      (String l) => l.contains(_zh.save),
    );
    expect(amountIdx, greaterThanOrEqualTo(0));
    expect(kindIdx, greaterThan(amountIdx));
    expect(categoryIdx, greaterThan(kindIdx));
    expect(accountIdx, greaterThan(categoryIdx));
    expect(timeIdx, greaterThan(accountIdx));
    expect(photosIdx, greaterThan(timeIdx));
    expect(cancelIdx, greaterThan(photosIdx));
    expect(saveIdx, greaterThan(cancelIdx));
    handle.dispose();
  });

  testWidgets('RTL：面板不溢出、关闭在左、底栏按钮镜像、金额 end 对齐', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = FakeViewPadding.zero;
    tester.view.viewPadding = FakeViewPadding.zero;
    tester.view.viewInsets = FakeViewPadding.zero;
    addTearDown(tester.view.reset);
    final gateway = FakeRecordPanelGateway();
    final payload = RecordPanelPayload.parseJson(jsonEncode(panelPayload()));
    final controller = RecordPanelController(
      gateway: gateway,
      sessionId: 1,
      payload: payload,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: Directionality(
          textDirection: TextDirection.rtl,
          child: RecordPanelPage(controller: controller),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(_key('record.panel.full'), findsOneWidget);
    final closeRect = tester.getRect(_key('record.panel.close'));
    expect(closeRect.left, lessThan(200));
    final cancelRect = tester.getRect(_key('record.action.cancel'));
    final saveRect = tester.getRect(_key('record.action.save'));
    expect(cancelRect.center.dx, greaterThan(saveRect.center.dx));
    expect(
      tester.widget<TextField>(panelAmountField()).textAlign,
      TextAlign.end,
    );
    expect(tester.takeException(), isNull);
  });
}
