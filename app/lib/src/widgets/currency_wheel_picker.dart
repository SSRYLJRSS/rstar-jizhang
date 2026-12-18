// 币种轮盘（多国货币 Stage 1 / C7；ADR-0083 起仅用于新建账本选币）：锚定紧凑弹层，
// 滚动仅预览，点确定提交。
//
// 交互口径（ADR-0077 §7 第 1/10 条）：
// - 选项只含可新选择的币种（[isSelectableCurrency]）；停用/3 位/未知小数位不出现；
// - 分组「常用 / 最近 / 全部（可搜索）」；最近列表由调用方从 configs 读取并持久化；
// - `ListWheelScrollView.useDelegate`，行高 48dp，竖屏 4 行、横屏或高度不足 3 行；
// - 滚动只更新预览，点确定才回传；取消/遮罩/返回都返回 null，由调用方保持原币种；
// - 弹层锚定触发控件（新建账本币种行）附近，不复用全高 PickerSheet。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../rust/api.dart';

enum _WheelGroup { common, recent, all }

/// 币种轮盘弹层。
class CurrencyWheelPicker extends StatefulWidget {
  /// 创建币种轮盘。
  const CurrencyWheelPicker({
    super.key,
    required this.currencies,
    required this.selectedId,
    this.mainCurrencyId = 0,
    this.recentIds = const <int>[],
    this.anchorRect,
    this.avoidBottom = 0,
    this.notice,
  });

  /// 全部币种（内部按 [isSelectableCurrency] 过滤）。
  final List<CurrencyDto> currencies;

  /// 当前选中币种 id（用于初始预览与分组定位）。
  final int selectedId;

  /// 账本主币 id；非 CNY 主币账本可能没有基准币行，需计入「常用」以保证可确认。
  final int mainCurrencyId;

  /// 最近使用币种 id（新到旧）。
  final List<int> recentIds;

  /// 锚点（触发控件）全局矩形；null 时居中定位。
  final Rect? anchorRect;

  /// 需要让开的底部高度（如键盘/底部栏）；与系统 IME 高度取较大值。
  final double avoidBottom;

  /// 可选轻提示（如非 CNY 主币账本暂不可选 CNY 的已知限制）。
  final String? notice;

  /// 以锚定弹层打开轮盘；返回确认的币种 id，取消/遮罩/返回为 null。
  static Future<int?> show({
    required BuildContext context,
    required List<CurrencyDto> currencies,
    required int selectedId,
    int mainCurrencyId = 0,
    List<int> recentIds = const <int>[],
    GlobalKey? anchorKey,
    double avoidBottom = 0,
    String? notice,
  }) {
    Rect? anchorRect;
    final box = anchorKey?.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      final origin = box.localToGlobal(Offset.zero);
      anchorRect = origin & box.size;
    }
    return showGeneralDialog<int>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Tokens.transparent,
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (BuildContext dialogContext, _, _) => CurrencyWheelPicker(
        currencies: currencies,
        selectedId: selectedId,
        mainCurrencyId: mainCurrencyId,
        recentIds: recentIds,
        anchorRect: anchorRect,
        avoidBottom: avoidBottom,
        notice: notice,
      ),
      transitionBuilder:
          (
            BuildContext context,
            Animation<double> animation,
            _,
            Widget? child,
          ) => FadeTransition(
            opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
            child: child,
          ),
    );
  }

  @override
  State<CurrencyWheelPicker> createState() => _CurrencyWheelPickerState();
}

class _CurrencyWheelPickerState extends State<CurrencyWheelPicker> {
  static const double _rowHeight = Tokens.touchTarget;

  late final List<CurrencyDto> _selectable;
  late final TextEditingController _searchCtrl;
  FixedExtentScrollController? _wheelController;
  int _previewId = 0;
  String _query = '';
  late _WheelGroup _group;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController();
    _selectable = selectableCurrencies(widget.currencies);
    _previewId = _selectable.any((c) => c.id == widget.selectedId)
        ? widget.selectedId
        : (_selectable.isEmpty ? 0 : _selectable.first.id);
    _group = _initialGroup();
    _resetWheelController();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _wheelController?.dispose();
    super.dispose();
  }

  _WheelGroup _initialGroup() {
    if (_listFor(_WheelGroup.recent).any((c) => c.id == widget.selectedId)) {
      return _WheelGroup.recent;
    }
    if (_listFor(_WheelGroup.common).any((c) => c.id == widget.selectedId)) {
      return _WheelGroup.common;
    }
    return _WheelGroup.all;
  }

  List<CurrencyDto> _listFor(_WheelGroup group) {
    switch (group) {
      case _WheelGroup.common:
        return _selectable
            .where((c) => c.id == widget.mainCurrencyId || c.isBase || c.custom)
            .toList(growable: false);
      case _WheelGroup.recent:
        final byId = <int, CurrencyDto>{for (final c in _selectable) c.id: c};
        final seen = <int>{};
        final out = <CurrencyDto>[];
        for (final id in widget.recentIds) {
          if (!seen.add(id)) continue;
          final c = byId[id];
          if (c != null) out.add(c);
        }
        return out;
      case _WheelGroup.all:
        final q = _query.trim().toLowerCase();
        if (q.isEmpty) return _selectable;
        return _selectable
            .where(
              (c) =>
                  c.code.toLowerCase().contains(q) ||
                  c.name.toLowerCase().contains(q) ||
                  c.symbol.toLowerCase().contains(q),
            )
            .toList(growable: false);
    }
  }

  List<CurrencyDto> get _visible => _listFor(_group);

  void _resetWheelController({int? preferredId}) {
    final list = _visible;
    var index = list.indexWhere((c) => c.id == (preferredId ?? _previewId));
    if (index < 0) {
      index = list.indexWhere((c) => c.id == widget.selectedId);
    }
    if (index < 0) index = 0;
    if (list.isNotEmpty) _previewId = list[index].id;
    final old = _wheelController;
    _wheelController = FixedExtentScrollController(initialItem: index);
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  void _setGroup(_WheelGroup group) {
    if (group == _group) return;
    setState(() {
      _group = group;
      _resetWheelController();
    });
  }

  String _unitOf(CurrencyDto c) =>
      c.symbol.isEmpty ? c.code : '${c.symbol} ${c.code}';

  String _previewLabel(RstarStrings s) {
    for (final c in _selectable) {
      if (c.id == _previewId) return '${_unitOf(c)} · ${c.name}';
    }
    return _group == _WheelGroup.recent ? s.fxWheelRecentEmpty : s.fxWheelEmpty;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final s = stringsOf(context);
        final scheme = Theme.of(context).colorScheme;
        final media = MediaQuery.of(context);
        final screenSize =
            constraints.hasBoundedWidth && constraints.hasBoundedHeight
            ? constraints.biggest
            : media.size;
        final screenWidth = screenSize.width;
        final screenHeight = screenSize.height;
        final avoid = math.max(widget.avoidBottom, media.viewInsets.bottom);
        final safeTop = media.padding.top;
        final safeBottom = media.padding.bottom;
        final maxBottom = screenHeight - avoid - safeBottom - 8;
        final landscape = screenWidth > screenHeight;
        final rows = (landscape || screenHeight - avoid < 520) ? 3 : 4;
        final panelWidth = math.min(screenWidth - 24, 320.0);
        final minTop = safeTop + 8;
        final notice = widget.notice ?? '';
        final estimate =
            152.0 +
            (notice.isEmpty ? 0 : 24) +
            rows * _rowHeight +
            (_group == _WheelGroup.all ? 40 : 0);
        final anchor = widget.anchorRect;
        final left =
            (anchor == null
                    ? (screenWidth - panelWidth) / 2
                    : anchor.left.clamp(
                        12.0,
                        math.max(12.0, screenWidth - panelWidth - 12),
                      ))
                .toDouble();
        final maxTop = math.max(minTop, maxBottom - estimate);
        final top = (anchor == null ? minTop + 40 : anchor.bottom + 8)
            .clamp(minTop, maxTop)
            .toDouble();
        final maxHeight = math.max(120.0, maxBottom - top);
        final visible = _visible;
        return Stack(
          children: <Widget>[
            Positioned(
              left: left,
              top: top,
              width: panelWidth,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight),
                child: Material(
                  key: const ValueKey<String>('currencyWheel.panel'),
                  color: scheme.surfaceContainerLow,
                  elevation: 6,
                  borderRadius: Tokens.br16,
                  clipBehavior: Clip.antiAlias,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(Tokens.s8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        SizedBox(
                          height: 36,
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  s.fxWheelTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: Tokens.fontBody,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.onSurface,
                                  ),
                                ),
                              ),
                              IconButton(
                                key: const ValueKey<String>(
                                  'currencyWheel.close',
                                ),
                                tooltip: s.cancel,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 36,
                                  minHeight: 36,
                                ),
                                icon: const Icon(
                                  Icons.close,
                                  size: Tokens.iconMd,
                                ),
                                onPressed: () => Navigator.of(context).pop(),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: Tokens.s4),
                        Row(
                          children: <Widget>[
                            _groupTab(
                              s,
                              _WheelGroup.common,
                              s.fxWheelGroupCommon,
                            ),
                            const SizedBox(width: Tokens.s4),
                            _groupTab(
                              s,
                              _WheelGroup.recent,
                              s.fxWheelGroupRecent,
                            ),
                            const SizedBox(width: Tokens.s4),
                            _groupTab(s, _WheelGroup.all, s.fxWheelGroupAll),
                          ],
                        ),
                        if (_group == _WheelGroup.all) ...<Widget>[
                          const SizedBox(height: Tokens.s4),
                          SizedBox(
                            height: 36,
                            child: TextField(
                              key: const ValueKey<String>(
                                'currencyWheel.search',
                              ),
                              controller: _searchCtrl,
                              onChanged: (String value) {
                                setState(() {
                                  _query = value;
                                  _resetWheelController();
                                });
                              },
                              style: const TextStyle(
                                fontSize: Tokens.fontLabel,
                              ),
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: s.fxWheelSearchHint,
                                prefixIcon: const Icon(
                                  Icons.search,
                                  size: Tokens.iconSm,
                                ),
                                prefixIconConstraints: const BoxConstraints(
                                  minWidth: 32,
                                  minHeight: 32,
                                ),
                                contentPadding: const EdgeInsets.symmetric(
                                  vertical: Tokens.s8,
                                ),
                                border: const OutlineInputBorder(
                                  borderRadius: Tokens.br12,
                                ),
                              ),
                            ),
                          ),
                        ],
                        if (notice.isNotEmpty) ...<Widget>[
                          const SizedBox(height: Tokens.s4),
                          Text(
                            notice,
                            key: const ValueKey<String>('currencyWheel.notice'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                        const SizedBox(height: Tokens.s4),
                        SizedBox(
                          height: rows * _rowHeight,
                          child: visible.isEmpty
                              ? Center(
                                  child: Text(
                                    _group == _WheelGroup.recent
                                        ? s.fxWheelRecentEmpty
                                        : s.fxWheelEmpty,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: Tokens.fontCaption,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                )
                              : ListWheelScrollView.useDelegate(
                                  key: const ValueKey<String>(
                                    'currencyWheel.wheel',
                                  ),
                                  controller: _wheelController,
                                  itemExtent: _rowHeight,
                                  diameterRatio: 2.2,
                                  perspective: 0.002,
                                  physics: const FixedExtentScrollPhysics(),
                                  onSelectedItemChanged: (int index) {
                                    if (index < 0 || index >= visible.length) {
                                      return;
                                    }
                                    final id = visible[index].id;
                                    if (id != _previewId) {
                                      setState(() => _previewId = id);
                                    }
                                  },
                                  childDelegate: ListWheelChildBuilderDelegate(
                                    childCount: visible.length,
                                    builder: (BuildContext context, int index) {
                                      if (index < 0 ||
                                          index >= visible.length) {
                                        return null;
                                      }
                                      return _wheelRow(
                                        visible[index],
                                        index,
                                        scheme,
                                      );
                                    },
                                  ),
                                ),
                        ),
                        const SizedBox(height: Tokens.s4),
                        Text(
                          _previewLabel(s),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: Tokens.fontLabel,
                            fontWeight: FontWeight.w500,
                            color: scheme.primary,
                          ),
                        ),
                        const SizedBox(height: Tokens.s4),
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: TextButton(
                                key: const ValueKey<String>(
                                  'currencyWheel.cancel',
                                ),
                                style: TextButton.styleFrom(
                                  minimumSize: const Size.fromHeight(40),
                                  padding: EdgeInsets.zero,
                                ),
                                onPressed: () => Navigator.of(context).pop(),
                                child: Text(s.cancel),
                              ),
                            ),
                            const SizedBox(width: Tokens.s8),
                            Expanded(
                              child: FilledButton(
                                key: const ValueKey<String>(
                                  'currencyWheel.confirm',
                                ),
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size.fromHeight(40),
                                  padding: EdgeInsets.zero,
                                ),
                                onPressed: visible.isEmpty
                                    ? null
                                    : () =>
                                          Navigator.of(context).pop(_previewId),
                                child: Text(s.fxWheelConfirm),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _groupTab(RstarStrings s, _WheelGroup group, String label) {
    final scheme = Theme.of(context).colorScheme;
    final selected = group == _group;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        child: InkWell(
          key: ValueKey<String>('currencyWheel.group.${group.name}'),
          borderRadius: Tokens.br12,
          onTap: () => _setGroup(group),
          child: Container(
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? scheme.primary : scheme.surfaceContainerHighest,
              borderRadius: Tokens.br12,
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: Tokens.fontLabel,
                fontWeight: FontWeight.w500,
                color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _wheelRow(CurrencyDto c, int index, ColorScheme scheme) {
    final selected = c.id == _previewId;
    return SizedBox(
      key: ValueKey<String>('currencyWheel.item-${c.id}'),
      height: _rowHeight,
      child: Semantics(
        button: true,
        selected: selected,
        label: '${c.code} ${c.name}',
        child: InkWell(
          borderRadius: Tokens.br12,
          onTap: () {
            final controller = _wheelController;
            if (controller != null && controller.hasClients) {
              controller.animateToItem(
                index,
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
              );
            }
            setState(() => _previewId = c.id);
          },
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: selected ? scheme.primaryContainer : Tokens.transparent,
              borderRadius: Tokens.br12,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _unitOf(c),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: Tokens.s8),
                  Flexible(
                    child: Text(
                      c.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
