// 悬浮记账面板页面：自动/快速共用一套表单组件与独立操作栏。
// 只做展示与即时校验，不查库、不算账、不写照片；数据与命令状态在 controller。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../pages/create/calculator_sheet.dart';
import '../../pages/create/create_tabs.dart';
import '../model/record_kind.dart';
import '../model/record_models.dart';
import '../pickers/account_picker.dart';
import '../pickers/category_picker.dart';
import '../pickers/photo_source_sheet.dart';
import '../pickers/remark_sheet.dart';
import '../widgets/record_account_row.dart';
import '../widgets/record_action_bar.dart';
import '../widgets/record_amount_block.dart';
import '../widgets/record_category_section.dart';
import '../widgets/record_field_feedback.dart';
import '../widgets/record_keypad.dart';
import '../widgets/record_media_section.dart';
import '../widgets/record_remark_row.dart';
import '../widgets/record_time_row.dart';
import 'record_panel_controller.dart';

/// full 布局最小宽度（dp）。
const double kRecordPanelFullMinWidth = 320;

/// full 布局最小可用高度（dp）。
const double kRecordPanelFullMinAvailableHeight = 520;

/// full 布局表单区最小视口高度（dp）。
const double kRecordPanelFullMinFormViewport = 240;

/// 面板顶部与屏幕上边缘之间留给遮罩的透明间距，保证遮罩可点/可读。
const double kRecordPanelTopGap = Tokens.s24;

const double _tabsHeight = Tokens.actionMin;
const double _keypadHeight =
    Tokens.keyHeight * 4 + Tokens.s4 * 3 + Tokens.s4 * 2;
const double _actionBarHeight = Tokens.touchTarget + Tokens.s8 + Tokens.s16;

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

/// 判定是否使用 full 布局：竖屏 + 宽 ≥320 + 可用高 ≥520 + 表单视口 ≥240。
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
  final FocusNode _accountFocus = FocusNode(debugLabel: 'record.panel.account');
  final FocusNode _transferFromFocus = FocusNode(
    debugLabel: 'record.panel.transferFrom',
  );
  final FocusNode _transferToFocus = FocusNode(
    debugLabel: 'record.panel.transferTo',
  );
  final FocusNode _timeFocus = FocusNode(debugLabel: 'record.panel.time');
  final FocusNode _remarkFocus = FocusNode(debugLabel: 'record.panel.remark');
  final FocusNode _photoAddFocus = FocusNode(
    debugLabel: 'record.panel.photoAdd',
  );

  bool _sheetOpen = false;
  bool _compactKeypadCollapsed = false;

  RecordPanelController get _controller => widget.controller;

  @override
  void dispose() {
    _categoryFocus.dispose();
    _accountFocus.dispose();
    _transferFromFocus.dispose();
    _transferToFocus.dispose();
    _timeFocus.dispose();
    _remarkFocus.dispose();
    _photoAddFocus.dispose();
    super.dispose();
  }

  Future<T?> _withSheet<T>(Future<T?> Function() open) async {
    if (!mounted) return null;
    setState(() => _sheetOpen = true);
    try {
      return await open();
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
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
    final bottomInset = media.viewInsets.bottom;
    final banners = _bannerWidgets(context, c, s);
    final fullChrome = _fullChromeEstimate(
      context,
      amountError: c.amountErrorText(s) != null,
    );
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
                padding: EdgeInsets.only(bottom: bottomInset),
                child: SafeArea(
                  top: true,
                  bottom: false,
                  child: LayoutBuilder(
                    builder:
                        (BuildContext context, BoxConstraints constraints) {
                          final available = math.max(
                            0.0,
                            constraints.maxHeight - kRecordPanelTopGap,
                          );
                          final formViewport = available - fullChrome;
                          final full = resolveRecordPanelFullLayout(
                            orientation: media.orientation,
                            width: constraints.maxWidth,
                            availableHeight: available,
                            formViewportHeight: formViewport,
                          );
                          return Align(
                            alignment: Alignment.bottomCenter,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(maxHeight: available),
                              child: SizedBox(
                                width: double.infinity,
                                child: full
                                    ? _buildFull(
                                        context,
                                        c,
                                        s,
                                        available,
                                        banners,
                                      )
                                    : _buildCompact(
                                        context,
                                        c,
                                        s,
                                        available,
                                        banners,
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

  // ---- 布局骨架 ----

  Widget _buildFull(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
    double height,
    List<Widget> banners,
  ) {
    final showKeypad = !_sheetOpen;
    return SizedBox(
      height: height,
      child: Material(
        key: const ValueKey<String>('record.panel.full'),
        color: Theme.of(context).colorScheme.surface,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
        child: SafeArea(
          top: false,
          bottom: true,
          left: false,
          right: false,
          child: Column(
            children: <Widget>[
              _header(context, c, s, compact: false),
              _amountBlock(context, c, s, compact: false),
              _tabs(context, c, s),
              Expanded(
                child: SingleChildScrollView(
                  key: const ValueKey<String>('record.panel.formScroll'),
                  child: _fields(context, c, s),
                ),
              ),
              if (showKeypad) _keypad(context, c, s, compact: false),
              ...banners,
              _actionBar(c),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompact(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
    double available,
    List<Widget> banners,
  ) {
    final showKeypad = !_sheetOpen && !_compactKeypadCollapsed;
    final headerHeight = _compactHeaderHeight(context);
    final bannerEstimate = _bannerHeightEstimate(context, c, s);
    final fixedNeeded =
        headerHeight +
        (showKeypad ? _keypadHeight : 0) +
        _actionBarHeight +
        bannerEstimate;
    if (available < fixedNeeded) {
      // 极矮窗口（横屏/分屏/大字体）：头部与键盘跟随内容滚动，操作栏固定，
      // 避免固定区高度总和超过视口导致溢出。
      return Material(
        key: const ValueKey<String>('record.panel.compact'),
        color: Theme.of(context).colorScheme.surface,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
        child: SafeArea(
          top: false,
          bottom: true,
          left: false,
          right: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                fit: FlexFit.loose,
                child: SingleChildScrollView(
                  key: const ValueKey<String>('record.panel.formScroll'),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _header(context, c, s, compact: true),
                      _amountBlock(context, c, s, compact: true),
                      _tabs(context, c, s),
                      _fields(context, c, s),
                      if (showKeypad) _keypad(context, c, s, compact: true),
                    ],
                  ),
                ),
              ),
              ...banners,
              _actionBar(c),
            ],
          ),
        ),
      );
    }
    return Material(
      key: const ValueKey<String>('record.panel.compact'),
      color: Theme.of(context).colorScheme.surface,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
      child: SafeArea(
        top: false,
        bottom: true,
        left: false,
        right: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _header(context, c, s, compact: true),
            Flexible(
              fit: FlexFit.loose,
              child: SingleChildScrollView(
                key: const ValueKey<String>('record.panel.formScroll'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _amountBlock(context, c, s, compact: true),
                    _tabs(context, c, s),
                    _fields(context, c, s),
                  ],
                ),
              ),
            ),
            if (showKeypad) _keypad(context, c, s, compact: true),
            ...banners,
            _actionBar(c),
          ],
        ),
      ),
    );
  }

  double _fullHeaderHeight(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final content =
        scaler.scale(Tokens.fontTitle) * Tokens.lineTight +
        Tokens.s4 +
        scaler.scale(Tokens.fontLabel) * Tokens.lineNormal;
    return math.max(Tokens.touchTarget, content) + Tokens.s12 + Tokens.s8;
  }

  double _compactHeaderHeight(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return math.max(
      Tokens.touchTarget,
      scaler.scale(Tokens.fontTitle) * Tokens.lineTight,
    );
  }

  double _fullChromeEstimate(
    BuildContext context, {
    required bool amountError,
  }) {
    final scaler = MediaQuery.textScalerOf(context);
    final amount =
        Tokens.s16 +
        Tokens.fontAmount * Tokens.lineTight +
        Tokens.s8 +
        (amountError
            ? Tokens.s4 + scaler.scale(Tokens.fontCaption) * Tokens.lineNormal
            : 0.0);
    return _fullHeaderHeight(context) +
        amount +
        _tabsHeight +
        _keypadHeight +
        _actionBarHeight;
  }

  double _bannerHeightEstimate(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final scaler = MediaQuery.textScalerOf(context);
    final line = scaler.scale(Tokens.fontCaption) * Tokens.lineNormal;
    final banner = 4 * line + Tokens.s16;
    var height = 0.0;
    if (c.saveErrorText(s) != null) height += banner;
    if (c.noticeText(s) != null) height += banner;
    if (c.saving) height += line + Tokens.s12;
    return height;
  }

  // ---- 头部 ----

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
    final titleText = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: Tokens.fontTitle,
        fontWeight: FontWeight.w600,
        height: Tokens.lineTight,
        color: scheme.onSurface,
      ),
    );
    final bookText = Text(
      c.payload.bookName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: Tokens.fontLabel,
        height: Tokens.lineNormal,
        color: scheme.onSurfaceVariant,
      ),
    );
    final close = _closeButton(context, c, s);
    if (compact) {
      return Padding(
        padding: const EdgeInsets.only(left: Tokens.s16, right: Tokens.s4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
          child: Row(
            children: <Widget>[
              Flexible(flex: 2, child: titleText),
              const SizedBox(width: Tokens.s8),
              Expanded(flex: 3, child: bookText),
              const SizedBox(width: Tokens.s4),
              close,
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s4,
        Tokens.s8,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                titleText,
                const SizedBox(height: Tokens.s4),
                bookText,
              ],
            ),
          ),
          close,
        ],
      ),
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

  // ---- 金额 / 页签 / 键盘 / 操作栏 ----

  Widget _amountBlock(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required bool compact,
  }) {
    final block = RecordAmountBlock(
      key: const ValueKey<String>('record.panel.amount'),
      kind: c.kind,
      amount: c.amountInput,
      error: c.amountErrorText(s),
    );
    if (!compact || !_compactKeypadCollapsed) return block;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _compactKeypadCollapsed = false),
      child: block,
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
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      child: IgnorePointer(
        ignoring: c.inputLocked,
        child: CreateTabs(
          labels: <String>[s.kindExpense, s.kindIncome, s.kindTransfer],
          selectedIndex: selected < 0 ? 0 : selected,
          onChanged: (int index) => c.selectKind(kinds[index]),
        ),
      ),
    );
  }

  Widget _keypad(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s, {
    required bool compact,
  }) {
    return RecordKeypad(
      key: const ValueKey<String>('record.panel.keypad'),
      onDigit: c.pushDigit,
      onDot: c.pushDot,
      onCalculator: () => unawaited(_openCalculator()),
      onBackspace: c.pushBackspace,
      onCollapse: compact
          ? () => setState(() => _compactKeypadCollapsed = true)
          : null,
      enabled: !c.inputLocked,
      allowDecimal: true,
      backspaceLabel: s.keypadBackspace,
      collapseLabel: s.keypadCollapse,
    );
  }

  Widget _actionBar(RecordPanelController c) {
    return RecordActionBar(
      mode: c.payload.quick
          ? RecordActionBarMode.quick
          : RecordActionBarMode.auto,
      onCancel: () => unawaited(_handleCancel(c)),
      onSave: () => unawaited(c.submitSave()),
      onSaveDraft: c.payload.quick
          ? null
          : () => unawaited(_handleSaveDraft(c)),
      enabled: !c.locked,
      saving: c.saving,
    );
  }

  // ---- 字段区 ----

  Widget _fields(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final showCategory = c.kind != EntryKind.transfer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (showCategory) _categorySection(context, c, s),
        _accountSection(context, c, s),
        _timeRow(c),
        _remarkRow(c, s),
        _photosSection(context, c, s),
        const SizedBox(height: Tokens.s8),
      ],
    );
  }

  Widget _categorySection(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final selected = c.selectedCategory;
    final placeholderName = c.payload.quick
        ? s.recordPanelQuickChooseCategory
        : s.recordPanelAutoChooseCategory;
    final category =
        selected ?? RecordCategory(id: 0, groupId: 0, name: placeholderName);
    final common = c.commonCategoriesFor(c.kind);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Semantics(
          button: true,
          selected: selected != null,
          label: category.name,
          onTap: () => unawaited(_openCategoryPicker()),
          excludeSemantics: true,
          child: RecordCategoryRow(
            rowKey: const ValueKey<String>('record.panel.categoryRow'),
            valueKey: const ValueKey<String>('record.panel.categoryRowValue'),
            category: category,
            focusNode: _categoryFocus,
            onTap: () => unawaited(_openCategoryPicker()),
          ),
        ),
        if (common.isNotEmpty)
          RecordCommonCategoryGrid(
            categories: common,
            selectedId: selected?.id,
            title: s.commonCategories,
            allCategoriesLabel: s.allCategories,
            allCategoriesKey: const ValueKey<String>(
              'record.panel.allCategories',
            ),
            onSelect: (RecordCategory item) {
              if (!c.locked) c.selectCategory(item);
            },
            onAllCategories: () => unawaited(_openCategoryPicker()),
          ),
      ],
    );
  }

  Widget _accountSection(
    BuildContext context,
    RecordPanelController c,
    RstarStrings s,
  ) {
    final error = c.accountErrorText(s);
    if (c.kind == EntryKind.transfer) {
      final from = c.accountById(c.accountId);
      final to = c.accountById(c.targetAccountId);
      return RecordFieldSection(
        error: error,
        child: RecordTransferAccountRow(
          rowKey: const ValueKey<String>('record.panel.transferRow'),
          fromAccount: from,
          toAccount: to,
          unselectedLabel: s.unselected,
          fromKey: const ValueKey<String>('record.panel.transferFrom'),
          toKey: const ValueKey<String>('record.panel.transferTo'),
          onPickFrom: () => unawaited(_openAccountPicker(target: false)),
          onPickTo: () => unawaited(_openAccountPicker(target: true)),
          fromFocusNode: _transferFromFocus,
          toFocusNode: _transferToFocus,
          fromSemanticLabel: '${s.fromAccount} ${from?.name ?? s.unselected}',
          toSemanticLabel: '${s.toAccount} ${to?.name ?? s.unselected}',
          fromSelected: from != null,
          toSelected: to != null,
        ),
      );
    }
    final account = c.accountById(c.accountId);
    final label = '${s.accountLabel} ${account?.name ?? s.unselected}';
    return RecordFieldSection(
      error: error,
      child: Semantics(
        button: true,
        selected: account != null,
        label: label,
        onTap: () => unawaited(_openAccountPicker(target: false)),
        excludeSemantics: true,
        child: RecordAccountRow(
          rowKey: const ValueKey<String>('record.panel.accountRow'),
          label: s.accountLabel,
          account: account,
          unselectedLabel: s.unselected,
          valueKey: const ValueKey<String>('record.panel.accountValue'),
          showChevron: true,
          onTap: () => unawaited(_openAccountPicker(target: false)),
          focusNode: _accountFocus,
        ),
      ),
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

  Widget _remarkRow(RecordPanelController c, RstarStrings s) {
    final display = c.remark.isEmpty ? s.remarkHint : c.remark;
    return Semantics(
      button: true,
      label: '${s.remarkTitle} $display',
      onTap: () => unawaited(_openRemark()),
      excludeSemantics: true,
      child: RecordRemarkRow(
        rowKey: const ValueKey<String>('record.panel.remarkRow'),
        valueKey: const ValueKey<String>('record.panel.remarkValue'),
        remark: c.remark,
        placeholder: s.remarkHint,
        focusNode: _remarkFocus,
        onTap: () => unawaited(_openRemark()),
      ),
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

  // ---- 动作与弹层 ----

  Future<void> _handleCancel(RecordPanelController c) async {
    if (c.locked) return;
    if (c.payload.quick) {
      await c.requestDismiss();
    } else {
      await c.requestDiscardAndClose();
    }
  }

  Future<void> _handleSaveDraft(RecordPanelController c) async {
    if (!c.beginSaveDraftAction()) return;
    if (!mounted) return;
    final s = stringsOf(context);
    final barrierLabel = MaterialLocalizations.of(context)
        .modalBarrierDismissLabel;
    final confirmed = await _withSheet(
      () => showDialog<bool>(
        context: context,
        barrierDismissible: true,
        barrierLabel: barrierLabel,
        builder: (BuildContext dialogContext) => AlertDialog(
          key: const ValueKey<String>('record.panel.draftDialog'),
          title: Text(s.saveDraft),
          content: Text(s.recordPanelSaveDraftConfirm),
          actions: <Widget>[
            TextButton(
              key: const ValueKey<String>('record.panel.draftCancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              key: const ValueKey<String>('record.panel.draftConfirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.saveDraft),
            ),
          ],
        ),
      ),
    );
    if (confirmed == true && mounted) {
      await c.commitSaveDraftClose();
    }
  }

  Future<void> _openCategoryPicker() async {
    final c = _controller;
    if (c.locked || c.kind == EntryKind.transfer) return;
    final s = stringsOf(context);
    final selected = c.selectedCategory;
    final choice = await _withSheet(
      () => CategoryPickerSheet.show(
        context: context,
        tree: c.treeForKind(c.kind),
        groupId: selected?.groupId ?? 0,
        categoryId: selected?.id ?? 0,
        title: c.kind == EntryKind.income ? s.kindIncome : s.kindExpense,
        canCreate: true,
        loadTree: null,
        onCreateGroup: c.createGroup,
        onCreateCategory: c.createCategory,
        returnFocus: _categoryFocus,
      ),
    );
    if (!mounted || choice == null) return;
    c.selectCategory(choice.category);
  }

  Future<void> _openAccountPicker({required bool target}) async {
    final c = _controller;
    if (c.locked) return;
    final s = stringsOf(context);
    final isTransfer = c.kind == EntryKind.transfer;
    final title = target
        ? s.toAccount
        : (isTransfer ? s.fromAccount : s.accountLabel);
    final returnFocus = target
        ? _transferToFocus
        : (isTransfer ? _transferFromFocus : _accountFocus);
    final picked = await _withSheet(
      () => AccountPickerSheet.show(
        context: context,
        accounts: c.payload.accounts,
        selectedId: target ? c.targetAccountId : c.accountId,
        title: title,
        allowCombo: false,
        returnFocus: returnFocus,
      ),
    );
    if (!mounted || picked == null || picked.combo) return;
    final account = picked.account;
    if (account == null) return;
    if (target) {
      c.selectTargetAccount(account.id);
    } else {
      c.selectAccount(account.id);
    }
  }

  Future<void> _openRemark() async {
    final c = _controller;
    if (c.locked) return;
    final text = await _withSheet(
      () => RemarkSheet.show(
        context: context,
        initial: c.remark,
        recent: c.payload.recentRemarks,
        returnFocus: _remarkFocus,
      ),
    );
    if (!mounted || text == null) return;
    c.setRemark(text);
  }

  Future<void> _openCalculator() async {
    final c = _controller;
    if (c.locked) return;
    final cents = await _withSheet(
      () => CalculatorSheet.show(
        context: context,
        initialCents: c.amountInput.cents,
      ),
    );
    if (!mounted || cents == null || cents <= 0) return;
    c.prefillAmount(cents);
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
