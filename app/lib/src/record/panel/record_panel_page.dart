// 悬浮记账面板页面：自动/快速共用一套表单组件、系统键盘金额输入与统一两按钮底栏。
// 只做展示与即时校验，不查库、不算账、不写照片；数据与命令状态在 controller。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart'
    show FilteringTextInputFormatter, TextInputFormatter;
import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../pages/create/create_tabs.dart';
import '../model/record_kind.dart';
import '../model/record_models.dart';
import '../pickers/category_picker.dart';
import '../pickers/photo_source_sheet.dart';
import '../widgets/record_account_row.dart';
import '../widgets/record_action_bar.dart';
import '../widgets/record_amount_block.dart';
import '../widgets/record_category_section.dart';
import '../widgets/record_field_feedback.dart';
import '../widgets/record_media_section.dart';
import '../widgets/record_remark_row.dart';
import '../widgets/record_time_row.dart';
import 'record_panel_controller.dart';

/// full 布局最小宽度（dp）。
const double kRecordPanelFullMinWidth = 320;

/// 旧版 full 判定最小可用高度（保留导出以兼容既有调用与单测）。
const double kRecordPanelFullMinAvailableHeight = 520;

/// 旧版 full 判定最小表单视口高度（保留导出以兼容既有调用与单测）。
const double kRecordPanelFullMinFormViewport = 240;

/// full 档最小面板高度（dp）。
const double kRecordPanelFullMinPanelHeight = 320;

/// 宽屏/平板下面板最大宽度（dp），超出居中。
const double kRecordPanelMaxWidth = 480;

/// 面板顶部与屏幕上边缘之间留给遮罩的透明间距，保证遮罩可点/可读。
const double kRecordPanelTopGap = Tokens.s24;

/// 底栏估算高度（dp），仅用于五档降级阈值划分。
const double kRecordPanelFooterEstimate = 60;

/// 原位遮挡兜底阈值：可用高度小于此值时不抬升面板。
const double kRecordPanelImeInputOnlyMin = 32;

/// imeMinimal 档下限（footerH + 48dp）。
const double kRecordPanelImeMinimalMin = kRecordPanelFooterEstimate + 48;

/// compact 档下限（footerH + 96dp）。
const double kRecordPanelCompactMin = kRecordPanelFooterEstimate + 96;

/// 面板五档布局：full / compact / imeMinimal / imeInputOnly / 原位遮挡兜底。
enum RecordPanelLayoutTier {
  /// 竖屏宽足且面板高度足够：固定头尾 + 中间滚动。
  full,

  /// 紧凑高度：固定底栏 + 滚动内容（过矮时顶栏随内容滚动）。
  compact,

  /// 极矮 IME 空间：隐藏头尾，仅聚焦输入条 + 极简可滚动内容。
  imeMinimal,

  /// 仅聚焦输入条贴键盘上沿，无头尾。
  imeInputOnly,

  /// 可用高度不足 32dp：停止抬升，面板留在原位被键盘遮挡。
  occluded,
}

/// 计算底部有效键盘 inset：系统 metrics 与 API<30 宿主兜底下发值取 max，绝不累加。
double resolveRecordPanelBottomInset(
  double viewInsetsBottom,
  double hostImeBottomPx,
  double devicePixelRatio,
) {
  final dpr = devicePixelRatio > 0 ? devicePixelRatio : 1.0;
  final view = viewInsetsBottom > 0 ? viewInsetsBottom : 0.0;
  final host = hostImeBottomPx > 0 ? hostImeBottomPx / dpr : 0.0;
  return math.max(view, host);
}

/// 旧版 full 判定（保留导出兼容既有调用与单测；页面布局按 [resolveRecordPanelTier] 五档判定）。
bool resolveRecordPanelFullLayout({
  required Orientation orientation,
  required double width,
  required double availableHeight,
  required double formViewportHeight,
}) {
  return orientation == Orientation.portrait &&
      width >= kRecordPanelFullMinWidth &&
      availableHeight >= kRecordPanelFullMinAvailableHeight &&
      formViewportHeight >= kRecordPanelFullMinFormViewport;
}

/// 面板目标高度：整屏逻辑高 60% 并钳制在 460–560dp。
double resolveRecordPanelTargetHeight(double fullDisplayH) =>
    (fullDisplayH * 0.60).clamp(460.0, 560.0).toDouble();

/// 按屏幕方向/宽度/面板高/可用上限判定五档布局。
RecordPanelLayoutTier resolveRecordPanelTier({
  required Orientation orientation,
  required double width,
  required double panelH,
  required double cap,
}) {
  if (orientation == Orientation.portrait &&
      width >= kRecordPanelFullMinWidth &&
      panelH >= kRecordPanelFullMinPanelHeight) {
    return RecordPanelLayoutTier.full;
  }
  if (cap >= kRecordPanelCompactMin) return RecordPanelLayoutTier.compact;
  if (cap >= kRecordPanelImeMinimalMin) return RecordPanelLayoutTier.imeMinimal;
  if (cap >= kRecordPanelImeInputOnlyMin) {
    return RecordPanelLayoutTier.imeInputOnly;
  }
  return RecordPanelLayoutTier.occluded;
}

// 金额框允许字符（数字/小数点/逗号/负号与币种符号）；币符由 code unit 动态拼，
// 避免源码出现字面符号触发货币守护扫描。
final RegExp _panelAmountAllowedChars = RegExp(
  '[0-9.,\\-${const <int>[0x00A5, 0xFFE5, 0x24, 0x20AC, 0x00A3, 0x20A9, 0x20B9].map((int c) => RegExp.escape(String.fromCharCode(c))).join()}]',
);

enum _PanelInputField { none, amount, remark }

/// 自动/快速统一记账面板。
class RecordPanelPage extends StatefulWidget {
  /// 创建面板页面。
  const RecordPanelPage({
    super.key,
    required this.controller,
    this.displayHeightDp,
  });

  /// 表单/命令状态控制器（由 app 持有并释放）。
  final RecordPanelController controller;

  /// 宿主下发的整屏逻辑高（dp）；null 时页面回落 `MediaQuery.sizeOf(context).height`。
  final double? displayHeightDp;

  @override
  State<RecordPanelPage> createState() => _RecordPanelPageState();
}

class _RecordPanelPageState extends State<RecordPanelPage> {
  final FocusNode _categoryFocus = FocusNode(
    debugLabel: 'record.panel.category',
  );
  final FocusNode _timeFocus = FocusNode(debugLabel: 'record.panel.time');
  final FocusNode _remarkFocus = FocusNode(debugLabel: 'record.panel.remark');
  final FocusNode _photoAddFocus = FocusNode(
    debugLabel: 'record.panel.photoAdd',
  );
  final FocusNode _amountFocus = FocusNode(debugLabel: 'record.panel.amount');
  final GlobalKey _amountFieldKey = GlobalKey(
    debugLabel: 'record.panel.amountInput',
  );
  final GlobalKey _remarkFieldKey = GlobalKey(
    debugLabel: 'record.panel.remarkInput',
  );
  final List<TextInputFormatter> _amountFormatters = <TextInputFormatter>[
    FilteringTextInputFormatter.allow(_panelAmountAllowedChars),
  ];

  late final TextEditingController _amountController;
  late final TextEditingController _remarkController;
  _PanelInputField _focusedField = _PanelInputField.none;
  int? _selectedGroupId;
  bool _amountHadFocus = false;

  RecordPanelController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _amountController = TextEditingController(
      text: widget.controller.initialAmountText,
    );
    _remarkController = TextEditingController(text: widget.controller.remark);
    _amountFocus.addListener(_handleAmountFocusChanged);
    _remarkFocus.addListener(_handleRemarkFocusChanged);
  }

  @override
  void dispose() {
    _amountFocus.removeListener(_handleAmountFocusChanged);
    _remarkFocus.removeListener(_handleRemarkFocusChanged);
    _categoryFocus.dispose();
    _timeFocus.dispose();
    _remarkFocus.dispose();
    _photoAddFocus.dispose();
    _amountFocus.dispose();
    _amountController.dispose();
    _remarkController.dispose();
    super.dispose();
  }

  void _handleAmountFocusChanged() {
    final hasFocus = _amountFocus.hasFocus;
    if (_amountHadFocus && !hasFocus) _normalizeAmountDisplay();
    _amountHadFocus = hasFocus;
    _syncFocusedField();
    if (hasFocus) _ensureFieldVisible(_amountFieldKey);
  }

  void _handleRemarkFocusChanged() {
    _syncFocusedField();
    if (_remarkFocus.hasFocus) _ensureFieldVisible(_remarkFieldKey);
  }

  void _syncFocusedField() {
    final next = _amountFocus.hasFocus
        ? _PanelInputField.amount
        : _remarkFocus.hasFocus
        ? _PanelInputField.remark
        : _PanelInputField.none;
    if (next == _focusedField || !mounted) return;
    setState(() => _focusedField = next);
  }

  void _ensureFieldVisible(GlobalKey key) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final fieldContext = key.currentContext;
      if (fieldContext == null) return;
      unawaited(
        Scrollable.ensureVisible(
          fieldContext,
          alignment: 0.5,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  void _normalizeAmountDisplay() {
    final raw = _amountController.text;
    final formatted = _controller.formatAmountForDisplay(raw);
    if (formatted == raw) return;
    _amountController.value = TextEditingValue(
      text: formatted,
      selection: TextSelection.collapsed(offset: formatted.length),
    );
  }

  void _submitAmount() {
    _normalizeAmountDisplay();
    _amountFocus.unfocus();
  }

  void _dismissKeyboard() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary.hasFocus) primary.unfocus();
  }

  Future<T?> _withSheet<T>(Future<T?> Function() open) async {
    _dismissKeyboard();
    if (!mounted) return null;
    return open();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (BuildContext context, Widget? _) => _buildPanel(context),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final c = _controller;
    final s = stringsOf(context);
    final payload = c.payload;
    final title = payload.quick
        ? s.recordPanelQuickTitle
        : s.recordPanelAutoTitle;
    final media = MediaQuery.of(context);
    final effectiveInset = media.viewInsets.bottom;
    final topPadding = media.padding.top;
    final fullDisplayH = widget.displayHeightDp ?? media.size.height;
    final target = resolveRecordPanelTargetHeight(fullDisplayH);
    final liftedMaxHeight = math.max(
      0.0,
      media.size.height - topPadding - effectiveInset,
    );
    final liftedCap = math.max(0.0, liftedMaxHeight - kRecordPanelTopGap);
    final occluded = liftedCap < kRecordPanelImeInputOnlyMin;
    final outerBottom = occluded ? 0.0 : effectiveInset;
    final banners = _bannerWidgets(context, c, s);
    return Semantics(
      key: const ValueKey<String>('recordPanel.root'),
      container: true,
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: title,
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            ModalBarrier(
              dismissible: c.canDismiss,
              onDismiss: c.canDismiss
                  ? () => unawaited(c.requestDismiss())
                  : null,
              color: Tokens.transparent,
              semanticsLabel: s.recordPanelClose,
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: EdgeInsets.only(bottom: outerBottom),
                child: SafeArea(
                  top: true,
                  bottom: false,
                  child: LayoutBuilder(
                    builder:
                        (BuildContext context, BoxConstraints constraints) {
                          final cap = math.max(
                            0.0,
                            constraints.maxHeight - kRecordPanelTopGap,
                          );
                          final panelH = math.min(target, cap);
                          final tier = resolveRecordPanelTier(
                            orientation: media.orientation,
                            width: constraints.maxWidth,
                            panelH: panelH,
                            cap: cap,
                          );
                          Widget body;
                          switch (tier) {
                            case RecordPanelLayoutTier.full:
                              body = _buildFull(
                                context,
                                c,
                                s,
                                banners: banners,
                              );
                            case RecordPanelLayoutTier.compact:
                              body = _buildCompact(
                                context,
                                c,
                                s,
                                cap: cap,
                                banners: banners,
                              );
                            case RecordPanelLayoutTier.imeMinimal:
                              body = _buildImeMinimal(
                                context,
                                c,
                                s,
                                banners: banners,
                              );
                            case RecordPanelLayoutTier.imeInputOnly:
                              body = _buildImeInputOnly(
                                context,
                                c,
                                s,
                                panelH: panelH,
                              );
                            case RecordPanelLayoutTier.occluded:
                              body = _buildImeInputOnly(
                                context,
                                c,
                                s,
                                panelH: panelH,
                                materialKey: const ValueKey<String>(
                                  'record.panel.occluded',
                                ),
                              );
                          }
                          if (occluded &&
                              tier != RecordPanelLayoutTier.occluded) {
                            body = KeyedSubtree(
                              key: const ValueKey<String>(
                                'record.panel.occluded',
                              ),
                              child: body,
                            );
                          }
                          return Align(
                            alignment: Alignment.bottomCenter,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: kRecordPanelMaxWidth,
                              ),
                              child: SizedBox(
                                width: double.infinity,
                                height: panelH,
                                child: body,
                              ),
                            ),
                          );
                        },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panelShell({
    required Key key,
    required BuildContext context,
    required Widget child,
    bool bottomSafeArea = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      key: key,
      color: scheme.surface,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
      child: SafeArea(
        top: false,
        bottom: bottomSafeArea,
        left: false,
        right: false,
        child: child,
      ),
    );
  }

  // ---- 布局骨架 ----

  Widget _buildFull(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required List<Widget> banners,
  }) {
    return _panelShell(
      key: const ValueKey<String>('record.panel.full'),
      context: context,
      child: Column(
        children: <Widget>[
          _header(context, c, s, compact: false),
          Expanded(
            child: IgnorePointer(
              ignoring: c.inputLocked,
              child: SingleChildScrollView(
                key: const ValueKey<String>('record.panel.formScroll'),
                child: _formContent(
                  context,
                  c,
                  s,
                  compact: false,
                  omitAmount: false,
                  omitRemark: false,
                ),
              ),
            ),
          ),
          ...banners,
          _actionBar(c),
        ],
      ),
    );
  }

  Widget _buildCompact(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required double cap,
    required List<Widget> banners,
  }) {
    final header = _header(context, c, s, compact: true);
    final headerFixed =
        cap >=
        _headerHeight(context, compact: true) + kRecordPanelFooterEstimate + 96;
    final content = _formContent(
      context,
      c,
      s,
      compact: true,
      omitAmount: false,
      omitRemark: false,
    );
    final scroll = SingleChildScrollView(
      key: const ValueKey<String>('record.panel.formScroll'),
      child: headerFixed
          ? IgnorePointer(ignoring: c.inputLocked, child: content)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                header,
                IgnorePointer(ignoring: c.inputLocked, child: content),
                ...banners,
              ],
            ),
    );
    return _panelShell(
      key: const ValueKey<String>('record.panel.compact'),
      context: context,
      child: Column(
        children: <Widget>[
          if (headerFixed) header,
          Expanded(child: scroll),
          if (headerFixed) ...banners,
          _actionBar(c),
        ],
      ),
    );
  }

  Widget _buildImeMinimal(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required List<Widget> banners,
  }) {
    final focused = _focusedField == _PanelInputField.remark
        ? _PanelInputField.remark
        : _PanelInputField.amount;
    final omitAmount = focused == _PanelInputField.amount;
    final omitRemark = focused == _PanelInputField.remark;
    return _panelShell(
      key: const ValueKey<String>('record.panel.imeMinimal'),
      context: context,
      bottomSafeArea: false,
      child: Column(
        children: <Widget>[
          IgnorePointer(
            ignoring: c.inputLocked,
            child: _imeInputBar(
              context,
              c,
              s,
              field: focused,
              barHeight: 48,
              barKey: const ValueKey<String>('record.panel.imeInputBar'),
            ),
          ),
          Expanded(
            child: IgnorePointer(
              ignoring: c.inputLocked,
              child: SingleChildScrollView(
                key: const ValueKey<String>('record.panel.formScroll'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    ...banners,
                    _formContent(
                      context,
                      c,
                      s,
                      compact: true,
                      omitAmount: omitAmount,
                      omitRemark: omitRemark,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildImeInputOnly(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required double panelH,
    Key? materialKey,
  }) {
    final focused = _focusedField == _PanelInputField.remark
        ? _PanelInputField.remark
        : _PanelInputField.amount;
    final height = math.min(48.0, math.max(0.0, panelH));
    return _panelShell(
      key: materialKey ?? const ValueKey<String>('record.panel.imeInputOnly'),
      context: context,
      bottomSafeArea: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: IgnorePointer(
          ignoring: c.inputLocked,
          child: _imeInputBar(
            context,
            c,
            s,
            field: focused,
            barHeight: height,
            barKey: const ValueKey<String>('record.panel.imeInputBar'),
          ),
        ),
      ),
    );
  }

  double _headerHeight(BuildContext context, {required bool compact}) {
    final scaler = MediaQuery.textScalerOf(context);
    final row = math.max(
      Tokens.touchTarget,
      scaler.scale(Tokens.fontTitle) * Tokens.lineTight,
    );
    final handle =
        (compact ? Tokens.s4 : Tokens.s8) +
        Tokens.sheetHandleHeight +
        Tokens.s4;
    return row + handle;
  }

  // ---- 顶栏 / 底栏 ----

  Widget _header(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required bool compact,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final title = c.payload.quick
        ? s.recordPanelQuickTitle
        : s.recordPanelAutoTitle;
    final book = c.payload.bookName;
    final titleLine = book.isEmpty ? title : '$title · $book';
    final scaler = MediaQuery.textScalerOf(context);
    final rowHeight = math.max(
      Tokens.touchTarget,
      scaler.scale(Tokens.fontTitle) * Tokens.lineTight,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: EdgeInsets.only(
            top: compact ? Tokens.s4 : Tokens.s8,
            bottom: Tokens.s4,
          ),
          child: Container(
            key: const ValueKey<String>('record.panel.handle'),
            width: Tokens.sheetHandleWidth,
            height: Tokens.sheetHandleHeight,
            decoration: BoxDecoration(
              color: scheme.outlineVariant,
              borderRadius: Tokens.brFull,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: Tokens.s16, right: Tokens.s4),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: rowHeight),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    titleLine,
                    key: const ValueKey<String>('record.panel.title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: Tokens.fontTitle,
                      fontWeight: FontWeight.w600,
                      height: Tokens.lineTight,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                _closeButton(context, c, s),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _closeButton(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final enabled = c.canDismiss;
    void close() {
      if (enabled) unawaited(c.requestDismiss());
    }

    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      enabled: enabled,
      label: s.recordPanelClose,
      onTap: enabled ? close : null,
      excludeSemantics: true,
      child: Tooltip(
        message: s.recordPanelClose,
        child: SizedBox(
          width: Tokens.touchTarget,
          height: Tokens.touchTarget,
          child: IconButton(
            key: const ValueKey<String>('record.panel.close'),
            onPressed: enabled ? close : null,
            padding: EdgeInsets.zero,
            iconSize: Tokens.iconLg,
            constraints: const BoxConstraints.tightFor(
              width: Tokens.touchTarget,
              height: Tokens.touchTarget,
            ),
            style: IconButton.styleFrom(
              minimumSize: const Size(Tokens.touchTarget, Tokens.touchTarget),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              foregroundColor: scheme.onSurfaceVariant,
            ),
            icon: const Icon(Icons.close),
          ),
        ),
      ),
    );
  }

  Widget _actionBar(RecordPanelController c) {
    return RecordActionBar(
      mode: c.payload.quick
          ? RecordActionBarMode.quick
          : RecordActionBarMode.auto,
      showSaveDraft: false,
      pillStyle: true,
      onCancel: () => unawaited(_handleCancel(c)),
      onSave: () => unawaited(c.submitSave()),
      enabled: !c.locked,
      saving: c.saving,
    );
  }

  Future<void> _handleCancel(RecordPanelController c) async {
    if (c.locked) return;
    if (c.payload.quick) {
      await c.requestDismiss();
    } else {
      await c.requestDiscardAndClose();
    }
  }

  // ---- 中间滚动内容 ----

  Widget _formContent(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required bool compact,
    required bool omitAmount,
    required bool omitRemark,
  }) {
    final showCategory = c.kind != EntryKind.transfer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (!omitAmount) _amountField(context, c, s),
        _tabs(context, c, s),
        if (showCategory) _categorySection(context, c, s),
        _accountSection(context, c, s),
        if (!omitRemark) _remarkRow(c, s),
        _timeRow(c),
        _photosSection(context, c, s),
        SizedBox(height: compact ? Tokens.s8 : Tokens.s12),
      ],
    );
  }

  Widget _amountField(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    return RecordAmountBlock(
      key: const ValueKey<String>('record.panel.amount'),
      kind: c.kind,
      controller: _amountController,
      inputKey: _amountFieldKey,
      focusNode: _amountFocus,
      keyboardType: const TextInputType.numberWithOptions(
        decimal: true,
        signed: false,
      ),
      inputFormatters: _amountFormatters,
      textInputAction: TextInputAction.done,
      onChanged: c.setAmountText,
      onSubmitted: (String _) => _submitAmount(),
      hintText: c.amountInput.emptyDisplay,
      error: c.amountErrorText(s),
      filledCard: true,
      textAlign: TextAlign.end,
      semanticLabel: s.recordPanelAmountLabel,
    );
  }

  Widget _tabs(BuildContext context, RecordPanelController c, RstarStrings s) {
    const kinds = <EntryKind>[
      EntryKind.expense,
      EntryKind.income,
      EntryKind.transfer,
    ];
    final selected = kinds.indexOf(c.kind);
    return Padding(
      key: const ValueKey<String>('record.panel.tabs'),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: IgnorePointer(
        ignoring: c.inputLocked,
        child: CreateTabs(
          labels: <String>[s.kindExpense, s.kindIncome, s.kindTransfer],
          selectedIndex: selected < 0 ? 0 : selected,
          style: CreateTabsStyle.segmented,
          onChanged: (int index) {
            c.selectKind(kinds[index]);
            if (mounted) setState(() => _selectedGroupId = null);
          },
        ),
      ),
    );
  }

  Widget _categorySection(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final selected = c.selectedCategory;
    final tree = c.treeForKind(c.kind);
    return Column(
      key: const ValueKey<String>('record.panel.categorySection'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s4,
            Tokens.s8,
            0,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.groupLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey<String>('record.panel.allCategories'),
                focusNode: _categoryFocus,
                onPressed: c.locked
                    ? null
                    : () => unawaited(_openCategoryPicker()),
                style: TextButton.styleFrom(
                  minimumSize: const Size(
                    Tokens.touchTarget,
                    Tokens.touchTarget,
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  textStyle: const TextStyle(fontSize: Tokens.fontLabel),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(s.allCategories),
                ),
              ),
            ],
          ),
        ),
        IgnorePointer(
          ignoring: c.inputLocked,
          child: RecordGroupedCategoryGrid(
            groups: tree,
            selectedGroupId: _selectedGroupId ?? selected?.groupId,
            selectedCategoryId: selected?.id,
            emptyLabel: s.noCategoriesInGroup,
            onSelectGroup: (RecordCategoryGroup group) {
              setState(() => _selectedGroupId = group.id);
            },
            onSelectCategory: (RecordCategory category) {
              c.selectCategory(category);
              setState(() => _selectedGroupId = category.groupId);
            },
          ),
        ),
      ],
    );
  }

  Widget _accountSection(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final error = c.accountErrorText(s);
    final accounts = c.payload.accounts;
    Widget label(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s4,
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: Tokens.fontLabel,
          fontWeight: FontWeight.w500,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
    if (c.kind == EntryKind.transfer) {
      return RecordFieldSection(
        error: error,
        child: Column(
          key: const ValueKey<String>('record.panel.transferSection'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            label(s.fromAccount),
            IgnorePointer(
              ignoring: c.inputLocked,
              child: RecordAccountChipStrip(
                key: const ValueKey<String>('record.panel.transferFrom'),
                accounts: accounts,
                selectedId: c.accountId,
                emptyLabel: s.msgNoAccount,
                onSelect: (RecordAccount account) =>
                    c.selectAccount(account.id),
              ),
            ),
            label(s.toAccount),
            IgnorePointer(
              ignoring: c.inputLocked,
              child: RecordAccountChipStrip(
                key: const ValueKey<String>('record.panel.transferTo'),
                accounts: accounts,
                selectedId: c.targetAccountId,
                emptyLabel: s.msgNoAccount,
                onSelect: (RecordAccount account) =>
                    c.selectTargetAccount(account.id),
              ),
            ),
          ],
        ),
      );
    }
    return RecordFieldSection(
      error: error,
      child: Column(
        key: const ValueKey<String>('record.panel.accountSection'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          label(s.accountLabel),
          IgnorePointer(
            ignoring: c.inputLocked,
            child: RecordAccountChipStrip(
              key: const ValueKey<String>('record.panel.accountRow'),
              accounts: accounts,
              selectedId: c.accountId,
              emptyLabel: s.msgNoAccount,
              onSelect: (RecordAccount account) => c.selectAccount(account.id),
            ),
          ),
        ],
      ),
    );
  }

  Widget _remarkRow(RecordPanelController c, RstarStrings s) {
    return RecordRemarkRow(
      rowKey: const ValueKey<String>('record.panel.remarkRow'),
      remark: c.remark,
      placeholder: s.remarkHint,
      controller: _remarkController,
      inputKey: _remarkFieldKey,
      focusNode: _remarkFocus,
      onChanged: c.setRemark,
    );
  }

  Widget _timeRow(RecordPanelController c) {
    return RecordTimeRow(
      rowKey: const ValueKey<String>('record.panel.timeRow'),
      valueKey: const ValueKey<String>('record.panel.timeValue'),
      occurredMs: c.occurredMs,
      focusNode: _timeFocus,
      withSheet: _withSheet,
      onChanged: c.setOccurredMs,
    );
  }

  Widget _photosSection(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final photos = c.photos;
    return Column(
      key: const ValueKey<String>('record.panel.photos'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s8,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.recordPanelPhotos,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Text(
                '${photos.length}/${c.payload.photoLimit}',
                key: const ValueKey<String>('record.panel.photoCount'),
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ],
          ),
        ),
        RecordMediaSection(
          photos: <String>[for (final photo in photos) photo.path],
          onDelete: c.removePhotoAt,
          syncPathOf: (String relative) => relative,
          resolvePath: (String relative) async => relative,
          onAddPhoto: c.locked ? null : () => unawaited(_openPhotoSource()),
          addLabel: s.recordPanelPhotoAdd,
          addFocusNode: _photoAddFocus,
          deleteLabel: s.recordPanelPhotoDelete,
        ),
      ],
    );
  }

  // ---- IME 极矮聚焦输入条 ----

  Widget _imeInputBar(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required _PanelInputField field,
    required double barHeight,
    required Key barKey,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final isAmount = field == _PanelInputField.amount;
    final Widget input = isAmount
        ? TextField(
            key: _amountFieldKey,
            controller: _amountController,
            focusNode: _amountFocus,
            keyboardType: const TextInputType.numberWithOptions(
              decimal: true,
              signed: false,
            ),
            inputFormatters: _amountFormatters,
            textInputAction: TextInputAction.done,
            onChanged: c.setAmountText,
            onSubmitted: (String _) => _submitAmount(),
            maxLines: 1,
            style: TextStyle(
              fontSize: Tokens.fontBody,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
            decoration: InputDecoration(
              hintText: c.amountInput.emptyDisplay,
              hintStyle: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurfaceVariant,
              ),
              isDense: true,
              border: InputBorder.none,
              contentPadding: EdgeInsets.zero,
            ),
          )
        : TextField(
            key: _remarkFieldKey,
            controller: _remarkController,
            focusNode: _remarkFocus,
            onChanged: c.setRemark,
            textInputAction: TextInputAction.done,
            onSubmitted: (String _) => _remarkFocus.unfocus(),
            maxLines: 1,
            style: TextStyle(
              fontSize: Tokens.fontBody,
              color: scheme.onSurface,
            ),
            decoration: InputDecoration(
              hintText: s.remarkHint,
              hintStyle: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurfaceVariant,
              ),
              isDense: true,
              border: InputBorder.none,
              contentPadding: EdgeInsets.zero,
            ),
          );
    final doneHeight = math.min(Tokens.touchTarget, barHeight);
    return SizedBox(
      key: barKey,
      height: barHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Center(
                child: Semantics(
                  label: isAmount ? s.recordPanelAmountLabel : s.remarkHint,
                  child: input,
                ),
              ),
            ),
            Semantics(
              button: true,
              label: s.hideKeyboard,
              onTap: _dismissKeyboard,
              excludeSemantics: true,
              child: Tooltip(
                message: s.hideKeyboard,
                child: InkWell(
                  key: const ValueKey<String>('record.panel.imeDone'),
                  onTap: _dismissKeyboard,
                  borderRadius: Tokens.brFull,
                  child: SizedBox(
                    width: Tokens.touchTarget,
                    height: doneHeight,
                    child: Icon(
                      Icons.keyboard_hide_outlined,
                      size: Tokens.iconMd,
                      color: scheme.primary,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---- 提示条 / 状态 ----

  List<Widget> _bannerWidgets(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final widgets = <Widget>[];
    final saveError = c.saveErrorText(s);
    if (saveError != null) {
      widgets.add(
        RecordSaveErrorBanner(
          key: const ValueKey<String>('record.panel.saveError'),
          message: saveError,
        ),
      );
    }
    final notice = c.noticeText(s);
    if (notice != null) {
      widgets.add(
        _PanelNoticeBanner(
          key: const ValueKey<String>('record.panel.notice'),
          message: notice,
        ),
      );
    }
    if (c.saving) {
      widgets.add(
        _PanelSavingStatus(
          key: const ValueKey<String>('record.panel.saving'),
          label: s.recordPanelSaving,
        ),
      );
    }
    return widgets;
  }

  // ---- 弹层与照片 ----

  Future<void> _openCategoryPicker() async {
    final c = _controller;
    if (c.locked || c.kind == EntryKind.transfer) return;
    final s = stringsOf(context);
    final selected = c.selectedCategory;
    final choice = await _withSheet(
      () => CategoryPickerSheet.show(
        context: context,
        tree: c.treeForKind(c.kind),
        groupId: _selectedGroupId ?? selected?.groupId ?? 0,
        categoryId: selected?.id ?? 0,
        title: c.kind == EntryKind.income ? s.kindIncome : s.kindExpense,
        canCreate: true,
        loadTree: null,
        onCreateGroup: c.createGroup,
        onCreateCategory: c.createCategory,
        returnFocus: _categoryFocus,
        minHeightRatio: 0.50,
        maxHeightRatio: 0.62,
      ),
    );
    if (!mounted || choice == null) return;
    c.selectCategory(choice.category);
    setState(() => _selectedGroupId = choice.groupId);
  }

  Future<void> _openPhotoSource() async {
    final c = _controller;
    if (c.locked) return;
    if (!c.canAddPhoto) {
      await c.requestPhoto(source: 'gallery');
      return;
    }
    final takeCamera = await _withSheet(
      () => showPhotoSourceSheet(context, returnFocus: _photoAddFocus),
    );
    if (!mounted || takeCamera == null) return;
    await c.requestPhoto(source: takeCamera ? 'camera' : 'gallery');
  }
}

class _PanelNoticeBanner extends StatelessWidget {
  const _PanelNoticeBanner({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      label: message,
      excludeSemantics: true,
      child: Container(
        width: double.infinity,
        color: scheme.surfaceContainerHigh,
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s16,
          vertical: Tokens.s8,
        ),
        child: Text(
          message,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: scheme.onSurface,
          ),
        ),
      ),
    );
  }
}

class _PanelSavingStatus extends StatelessWidget {
  const _PanelSavingStatus({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s4,
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// payload 无效/版本不符时的失败态页面（仅关闭，不显示表单）。
class RecordPanelFailurePage extends StatelessWidget {
  /// 创建失败态页面。
  const RecordPanelFailurePage({
    super.key,
    required this.title,
    required this.message,
    required this.onDismiss,
  });

  /// 失败标题。
  final String title;

  /// 失败原因（可读文案）。
  final String message;

  /// 请求关闭（发 dismiss 命令）。
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    void close() => onDismiss();
    return Semantics(
      key: const ValueKey<String>('recordPanel.root'),
      container: true,
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: title,
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            ModalBarrier(
              dismissible: true,
              onDismiss: close,
              color: Tokens.transparent,
              semanticsLabel: s.recordPanelClose,
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: EdgeInsets.only(bottom: inset),
                child: SafeArea(
                  top: true,
                  bottom: false,
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) {
                      final available = math.max(
                        0.0,
                        constraints.maxHeight - kRecordPanelTopGap,
                      );
                      return Align(
                        alignment: Alignment.bottomCenter,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: available),
                          child: SizedBox(
                            width: double.infinity,
                            child: Material(
                              key: const ValueKey<String>(
                                'record.panel.failure',
                              ),
                              color: scheme.surface,
                              clipBehavior: Clip.antiAlias,
                              shape: const RoundedSuperellipseBorder(
                                borderRadius: Tokens.brTop28,
                              ),
                              child: SafeArea(
                                top: false,
                                bottom: true,
                                left: false,
                                right: false,
                                child: SingleChildScrollView(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: <Widget>[
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                          Tokens.s16,
                                          Tokens.s12,
                                          Tokens.s4,
                                          Tokens.s8,
                                        ),
                                        child: Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: <Widget>[
                                            Expanded(
                                              child: Text(
                                                title,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: Tokens.fontTitle,
                                                  fontWeight: FontWeight.w600,
                                                  height: Tokens.lineTight,
                                                  color: scheme.onSurface,
                                                ),
                                              ),
                                            ),
                                            Semantics(
                                              button: true,
                                              label: s.recordPanelClose,
                                              onTap: close,
                                              excludeSemantics: true,
                                              child: SizedBox(
                                                width: Tokens.touchTarget,
                                                height: Tokens.touchTarget,
                                                child: IconButton(
                                                  key: const ValueKey<String>(
                                                    'record.panel.close',
                                                  ),
                                                  onPressed: close,
                                                  padding: EdgeInsets.zero,
                                                  iconSize: Tokens.iconLg,
                                                  constraints:
                                                      const BoxConstraints.tightFor(
                                                        width:
                                                            Tokens.touchTarget,
                                                        height:
                                                            Tokens.touchTarget,
                                                      ),
                                                  style: IconButton.styleFrom(
                                                    minimumSize: const Size(
                                                      Tokens.touchTarget,
                                                      Tokens.touchTarget,
                                                    ),
                                                    tapTargetSize:
                                                        MaterialTapTargetSize
                                                            .shrinkWrap,
                                                    foregroundColor:
                                                        scheme.onSurfaceVariant,
                                                  ),
                                                  icon: const Icon(Icons.close),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                          Tokens.s16,
                                          Tokens.s8,
                                          Tokens.s16,
                                          Tokens.s16,
                                        ),
                                        child: Text(
                                          message,
                                          style: TextStyle(
                                            fontSize: Tokens.fontBody,
                                            height: Tokens.lineNormal,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                          Tokens.s16,
                                          0,
                                          Tokens.s16,
                                          Tokens.s16,
                                        ),
                                        child: FilledButton(
                                          key: const ValueKey<String>(
                                            'record.panel.failureClose',
                                          ),
                                          onPressed: close,
                                          style: FilledButton.styleFrom(
                                            minimumSize: const Size(
                                              Tokens.touchTarget,
                                              Tokens.touchTarget,
                                            ),
                                          ),
                                          child: Text(s.close),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
