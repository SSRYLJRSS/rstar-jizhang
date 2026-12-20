// 新建 / 编辑账本表单（从 books_page.dart 提取的公共 widget）。
//
// 口径（与提取前完全一致）：
// - 新建走 `insertBook`（新建后自动切为当前账本），编辑走 `updateBook`（币种保持原值）；
// - 删除仅编辑态且非当前账本：确认后 `softDeleteBook`；
// - 表单字段顺序：名称 → 币种 → 月起算日 → 封面；
// - 封面 = 8 档令牌底色（存 configs 键 [bookCoverKey]）+ 可选 `books.icon` 图标
//   （`updateBookIcon` 写入）；
// - 保存失败保留输入并显示错误。
//
// 首页账名下拉与账本管理页共用本表单，避免两套创建/编辑逻辑。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/app_card.dart';
import '../../design/components/card_input.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';
import '../../widgets/currency_wheel_picker.dart';

/// 账本封面配色（令牌调色板下标）的存放键：`id:colorIndex,id:colorIndex`。
///
/// 原版封面可用图片；当前 `books.icon` 存 emoji/短文本图标（已由 bridge 暴露），
/// 底色按「令牌色块」存 configs（与分类样式同一过渡口径）。
const String bookCoverKey = 'book_covers';

/// 账本图标候选（emoji/短文本，落 `books.icon`；空串 = 默认书本图标）。
const List<String> bookIconChoices = <String>[
  '',
  '💰',
  '🏠',
  '✈️',
  '🍜',
  '🛒',
  '📚',
  '🎁',
  '💼',
  '🐱',
  '🚗',
  '🎮',
];

/// `id:colorIndex,...` → 映射（非法项忽略）。
Map<int, int> parseBookCovers(String raw) {
  final out = <int, int>{};
  for (final part in raw.split(',')) {
    final fields = part.split(':');
    if (fields.length != 2) continue;
    final id = int.tryParse(fields[0].trim());
    final color = int.tryParse(fields[1].trim());
    if (id == null || color == null || id <= 0) continue;
    out[id] = color;
  }
  return out;
}

/// 写入某账本的封面色下标（读-改-写整个映射；失败忽略，仅影响观感）。
Future<void> _saveBookCover(int bookId, int colorIndex) async {
  try {
    final map = parseBookCovers(await getConfig(key: bookCoverKey));
    map[bookId] = colorIndex;
    final entries = map.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    await setConfig(
      key: bookCoverKey,
      value: entries.map((e) => '${e.key}:${e.value}').join(','),
    );
  } catch (_) {
    // 忽略：封面配色属展示偏好
  }
}

/// 新建/编辑账本表单（PickerSheet 内容；IME 避让由 PickerSheet 统一提供）。
///
/// 保存成功时 `Navigator.pop(true)`；调用方据此重载账本列表与外壳数据。
class BookFormSheet extends StatefulWidget {
  /// 创建账本表单。
  const BookFormSheet({
    super.key,
    this.edit,
    required this.currencies,
    this.initialCover = 0,
  });

  /// 编辑目标（null = 新建）。
  final BookDto? edit;

  /// 币种列表（新建可选；编辑态币种不可改，同 bridge `update_book`）。
  final List<CurrencyDto> currencies;

  /// 初始封面色下标（令牌调色板；新建默认第一档）。
  final int initialCover;

  @override
  State<BookFormSheet> createState() => _BookFormSheetState();
}

class _BookFormSheetState extends State<BookFormSheet> {
  final TextEditingController _name = TextEditingController();

  /// 账单月起算日 1..31（新建默认 1 = 自然月）。
  int _monthStart = 1;

  bool _saving = false;
  String? _error;

  bool get _isEdit => widget.edit != null;

  /// 编辑目标（可空，便于删除入口判断是否当前账本）。
  BookDto? get _book => widget.edit;

  /// 封面色下标（令牌调色板；默认取自卡片当前配色）。
  late int _cover = widget.initialCover % Tokens.categoryPalette.length;

  /// 封面图标（emoji/短文本；空 = 默认）。
  late String _icon = widget.edit?.icon ?? '';

  /// 新建账本选择的币种 id（0 = CNY；编辑态不适用）。
  int _currencyId = 0;

  /// 最近使用币种 id（轮盘分组）。
  /// 由 [_rememberRecent] 持久化到 configs，随备份迁移。
  List<int> _recentCurrencyIds = <int>[];

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    if (e != null) {
      _name.text = e.name;
      _monthStart = e.monthStart.clamp(1, 31);
      _icon = e.icon;
    }
    _name.addListener(_onNameChanged);
    _loadRecents();
  }

  @override
  void dispose() {
    _name.removeListener(_onNameChanged);
    _name.dispose();
    super.dispose();
  }

  void _onNameChanged() => setState(() {
    if (_error != null) _error = null;
  });

  Future<void> _loadRecents() async {
    try {
      final raw = await getConfig(key: kFxRecentCurrencyIdsKey);
      if (!mounted) return;
      setState(() => _recentCurrencyIds = parseRecentCurrencyIds(raw));
    } catch (_) {
      // 最近币种读取失败时保持空列表
    }
  }

  Future<void> _rememberRecent(int id) async {
    final next = bumpRecentCurrencyId(_recentCurrencyIds, id);
    if (mounted) setState(() => _recentCurrencyIds = next);
    try {
      await setConfig(
        key: kFxRecentCurrencyIdsKey,
        value: encodeRecentCurrencyIds(next),
      );
    } catch (_) {
      // 偏好持久化失败不阻断选择
    }
  }

  /// 新建账本币种选择：轮盘只列可新选择币种，确定才提交。
  /// 取消/遮罩/返回得到 null，保持当前选择不变。
  Future<void> _pickCurrency() async {
    final picked = await CurrencyWheelPicker.show(
      context: context,
      currencies: widget.currencies,
      selectedId: _currencyId,
      recentIds: _recentCurrencyIds,
    );
    if (picked == null || !mounted) return;
    await _rememberRecent(picked);
    if (!mounted) return;
    setState(() => _currencyId = picked);
  }

  /// 按 id 查币种；未找到返回 null（调用方按基准币兜底）。
  CurrencyDto? _currencyById(int id) {
    for (final c in widget.currencies) {
      if (c.id.toInt() == id) return c;
    }
    return null;
  }

  CurrencyDto? _selectedNewCurrency() {
    final picked = _currencyById(_currencyId);
    if (picked != null) return picked;
    for (final c in widget.currencies) {
      // dart format off
      if (c.id == 0 || c.isBase || c.code.trim().toUpperCase() == 'CNY') { // currency-display-allow: CNY 基准判断
        return c;
      }
      // dart format on
    }
    return null;
  }

  /// 币种展示串：有符号时「符号 代码」，否则仅代码。
  String _currencyUnit(CurrencyDto c) =>
      c.symbol.isEmpty ? c.code : '${c.symbol} ${c.code}';

  /// 保存：新建走 insert_book（自动切换），编辑走 update_book（币种保持原值）。
  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = s.bookNameRequired);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final e = widget.edit;
      final int bookId;
      if (e != null) {
        final info = await updateBook(
          bookId: e.id,
          name: name,
          monthStart: _monthStart,
        );
        syncCurrencySession(info);
        bookId = e.id.toInt();
      } else {
        final info = await insertBook(
          name: name,
          monthStart: _monthStart,
          currencyId: _currencyId,
        );
        syncCurrencySession(info);
        bookId = info.bookId.toInt();
      }
      // 封面色（令牌色块）存 configs；封面图标落 books.icon
      await _saveBookCover(bookId, _cover);
      await updateBookIcon(bookId: bookId, icon: _icon);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = userError(err, s, fallback: s.msgSaveFailed);
      });
    }
  }

  /// 删除账本（仅编辑态且非当前账本）：确认对话框 → 软删 → 关 Sheet。
  Future<void> _delete() async {
    final s = stringsOf(context);
    final e = widget.edit;
    if (e == null || e.isCurrent) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.deleteBook),
        content: Text(s.msgDeleteBookConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await softDeleteBook(bookId: e.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = userError(err, s, fallback: s.msgDeleteFailed);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canSave = !_saving;
    return PickerSheet(
      title: _isEdit ? s.editBook : s.newBook,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Tokens.s8, 0, Tokens.s8, Tokens.s24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionHeader(
              s.name,
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s12,
                Tokens.s4,
                Tokens.s8,
              ),
            ),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _name,
                textInputAction: TextInputAction.done,
                decoration: cardInputDecoration(hint: s.nameHint),
              ),
            ),
            SectionHeader(s.currency),
            if (_isEdit)
              // 编辑态币种不可改（bridge update_book 无 currency 参数）→ 禁用态展示
              Opacity(
                opacity: Tokens.alphaDisabled,
                child: AppCard(
                  padding: EdgeInsets.zero,
                  child: GroupedListTile(
                    icon: Icons.payments_outlined,
                    title: _currencyCodeOf(_book!.currencyId),
                    subtitle: s.currencyLocked,
                  ),
                ),
              )
            else
              AppCard(
                padding: EdgeInsets.zero,
                child: GroupedListTile(
                  key: const ValueKey<String>('bookForm.currency'),
                  icon: Icons.payments_outlined,
                  title: _selectedNewCurrency() == null
                      ? 'CNY' // currency-display-allow: 新建账本币种元数据
                      : _currencyUnit(_selectedNewCurrency()!),
                  subtitle: _selectedNewCurrency()?.name ?? s.fxWheelTitle,
                  showChevron: true,
                  onTap: _pickCurrency,
                ),
              ),
            // 旧非人民币待审计账本：明确警告只读并按 CNY 显示（写入路径由 bridge 统一拒绝）。
            if (_isEdit && legacyAuditReadOnlyForBookDto(_book!))
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s8,
                  Tokens.s8,
                  Tokens.s8,
                  0,
                ),
                child: Text(
                  s.currencyNonRmbReadOnly,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.error,
                  ),
                ),
              ),
            SectionHeader(s.monthStartDay),
            AppCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          s.monthStartDay,
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                      Text(
                        '$_monthStart',
                        style: TextStyle(
                          fontSize: Tokens.fontTitle,
                          fontWeight: FontWeight.w600,
                          color: scheme.primary,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    value: _monthStart.toDouble(),
                    min: 1,
                    max: 31,
                    divisions: 30,
                    label: '$_monthStart',
                    onChanged: (v) => setState(() => _monthStart = v.round()),
                  ),
                ],
              ),
            ),
            SectionHeader(s.bookCover),
            AppCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      // 封面预览（与卡片同一渐变）
                      Container(
                        width: Tokens.avatarLg * 2,
                        height: Tokens.avatarLg,
                        decoration: BoxDecoration(
                          borderRadius: Tokens.br12,
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: <Color>[
                              Tokens.categoryPalette[_cover],
                              Tokens.coverGradientEnd,
                            ],
                          ),
                        ),
                        child: Center(
                          child: _icon.isEmpty
                              ? const Icon(
                                  Icons.menu_book,
                                  color: Tokens.onCover,
                                )
                              : Text(
                                  _icon,
                                  style: const TextStyle(fontSize: Tokens.s24),
                                ),
                        ),
                      ),
                      const SizedBox(width: Tokens.s12),
                      Expanded(
                        child: Text(
                          s.bookCoverHint,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Tokens.s12),
                  // 封面色（令牌色块）：8 档调色板，选中态带对勾
                  Wrap(
                    spacing: Tokens.s12,
                    runSpacing: Tokens.s12,
                    children: <Widget>[
                      for (var i = 0; i < Tokens.categoryPalette.length; i++)
                        _coverChoice(i),
                    ],
                  ),
                ],
              ),
            ),
            SectionHeader(s.bookIcon),
            AppCard(
              child: Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s8,
                children: <Widget>[
                  for (final icon in bookIconChoices) _iconChoice(icon),
                ],
              ),
            ),
            if (_error != null) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              Text(
                _error!,
                key: const ValueKey<String>('book-form-error'),
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.error,
                ),
              ),
            ],
            const SizedBox(height: Tokens.s16),
            FilledButton(
              key: const ValueKey<String>('book-form-save'),
              onPressed: canSave ? _save : null,
              child: Text(s.save),
            ),
            if (_isEdit && !_book!.isCurrent) ...<Widget>[
              const SizedBox(height: Tokens.s8),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: _saving ? null : _delete,
                child: Text(s.deleteBook),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 封面色候选球（选中：2dp 描边 + 对勾）。
  Widget _coverChoice(int index) {
    final scheme = Theme.of(context).colorScheme;
    final selected = index == _cover;
    return Semantics(
      selected: selected,
      button: true,
      label: '${stringsOf(context).bookCover} ${index + 1}',
      child: InkWell(
        borderRadius: Tokens.brFull,
        onTap: () => setState(() => _cover = index),
        child: SizedBox(
          width: Tokens.touchTarget,
          height: Tokens.touchTarget,
          child: Center(
            child: Container(
              width: Tokens.avatarMd,
              height: Tokens.avatarMd,
              decoration: BoxDecoration(
                color: Tokens.categoryPalette[index],
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? scheme.onSurface : Tokens.transparent,
                  width: Tokens.borderWidth * 2,
                ),
              ),
              child: selected
                  ? const Icon(
                      Icons.check,
                      size: Tokens.iconSm,
                      color: Tokens.onCover,
                    )
                  : null,
            ),
          ),
        ),
      ),
    );
  }

  /// 图标候选块（空串显示默认书本图标）。
  Widget _iconChoice(String icon) {
    final scheme = Theme.of(context).colorScheme;
    final s = stringsOf(context);
    final selected = icon == _icon;
    return Semantics(
      selected: selected,
      button: true,
      label: icon.isEmpty ? s.bookIcon : '${s.bookIcon} $icon',
      child: InkWell(
        borderRadius: Tokens.br12,
        onTap: () => setState(() => _icon = icon),
        child: SizedBox(
          width: Tokens.touchTarget,
          height: Tokens.touchTarget,
          child: Center(
            child: Container(
              width: Tokens.touchMin,
              height: Tokens.touchMin,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: Tokens.br12,
                border: Border.all(
                  color: selected ? scheme.primary : scheme.outlineVariant,
                  width: selected ? Tokens.borderWidth * 2 : Tokens.borderWidth,
                ),
              ),
              child: icon.isEmpty
                  ? Icon(
                      Icons.menu_book,
                      size: Tokens.iconMd,
                      color: scheme.onSurfaceVariant,
                    )
                  : Text(icon, style: const TextStyle(fontSize: Tokens.s20)),
            ),
          ),
        ),
      ),
    );
  }

  /// 币种 id → 代码（找不到回退 id 文本，同 `BookDto.currency_code` 口径）。
  String _currencyCodeOf(int id) {
    for (final c in widget.currencies) {
      if (c.id == id) return c.code;
    }
    return '$id';
  }
}
