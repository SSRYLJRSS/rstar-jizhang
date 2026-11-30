// 账本管理页（WP-21b 重写）：2 列账本卡网格（封面色块 + 「当前账本」角标 + 共 N 笔明细 + 编辑）
// + 币种区（汇率可改，人民币基准币只读）。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §2；对照 `build-cache/orig-ui/50-book-dropdown.*`
// 与 `29-set-book.*`（bounds 以 .txt 为准，密度 2.75px/dp）。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 切换账本写 `configs.current_book_id`（`switch_book`），月起算日参与账单月窗口；
// - 新建走 `insert_book`（新建后自动切为当前账本），编辑走 `update_book`（币种保持原值）；
// - 当前账本禁删（UI 不显示删除入口 + bridge 双保险）；
// - 币种区：`list_currencies` + `set_currency_rate`（×1000 整数，禁浮点）。
//
// 新视觉：
// - 卡片按原版 2 列网格，封面用令牌色块渐变（`Tokens.categoryColor(id)` → 深蓝），
//   当前账本在封面左上挂「● 当前账本」角标；
// - 卡身 = 名称 + 「共 N 笔明细」+「编辑」文字按钮；
// - 编辑/新建表单改为 `PickerSheet`（28dp 顶圆角 + IME 避让 + 单子滚动），
//   字段顺序同原版：名称 → 币种 → 月起算日 → 封面。
//
// 已知 bridge 缺口（TODO WP-22b）：
// - 账本明细数：`BookDto` 不带计数，用 `search_details` 探测上限 [_countProbeLimit] 条
//   （未达上限即精确值，达到上限显示「N+」）；
// - 封面图：`books.icon` 未在 `BookDto`/`insert_book`/`update_book` 暴露 → 封面先用
//   8 档令牌色块，选择结果存 configs 键 [bookCoverKey]（WP-22b 迁移到 books.icon）；
// - 编辑态币种不可改（`update_book` 无 currency 参数）→ 表单里以禁用态展示当前币种。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 账本明细数探测上限（达到即显示「N+」，见文件头 bridge 缺口）。
const int _countProbeLimit = 1000;

/// 账本封面配色（令牌调色板下标）的存放键：`id:colorIndex,id:colorIndex`。
///
/// 原版封面是图片（`books.icon`）；bridge 尚未暴露该字段（TODO WP-22b），
/// 因此封面先按「令牌色块」可选，选择结果存 configs（与分类样式同一过渡口径）。
const String bookCoverKey = 'book_covers';

/// `id:colorIndex,...` → 映射（非法项忽略）。
Map<int, int> _parseCovers(String raw) {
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
    final map = _parseCovers(await getConfig(key: bookCoverKey));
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

/// 账本管理页。
class BooksPage extends StatefulWidget {
  /// 创建账本管理页。
  const BooksPage({super.key});

  @override
  State<BooksPage> createState() => _BooksPageState();
}

class _BooksPageState extends State<BooksPage> {
  /// 账本列表（含当前标记）。
  List<BookDto> _books = <BookDto>[];

  /// 币种列表（含人民币基准币）。
  List<CurrencyDto> _currencies = <CurrencyDto>[];

  /// 账本 id → (明细数, 是否被探测上限截断)。
  Map<int, (int, bool)> _counts = <int, (int, bool)>{};

  /// 账本 id → 封面色下标（configs [bookCoverKey]）。
  Map<int, int> _covers = <int, int>{};

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 拉账本 + 币种 + 各账本明细数（进入页面 / 增删改后）。
  Future<void> _reload() async {
    try {
      // ensureDb 同时保证连接已建立（list_books 依赖全局连接）
      await ensureDb();
      final books = await listBooks();
      final currencies = await listCurrencies();
      final counts = <int, (int, bool)>{};
      for (final b in books) {
        final count = await _probeDetailCount(b.id);
        if (count != null) counts[b.id.toInt()] = count;
      }
      final covers = _parseCovers(await getConfig(key: bookCoverKey));
      if (!mounted) return;
      setState(() {
        _books = books;
        _currencies = currencies;
        _counts = counts;
        _covers = covers;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _books = <BookDto>[];
        _currencies = <CurrencyDto>[];
        _counts = <int, (int, bool)>{};
        _covers = <int, int>{};
      });
    }
  }

  /// 账本明细数（`search_details` 探测：未达上限即精确值）。
  ///
  /// TODO(WP-22b)：改调 bridge 的按账本计数函数（当前 bridge 无 count 接口）。
  /// 探测失败返回 null（卡片不显示计数，避免误报「共 0 笔」）。
  Future<(int, bool)?> _probeDetailCount(int bookId) async {
    try {
      final rows = await searchDetails(
        bookId: bookId,
        keyword: '',
        filter: SearchFilterDto(
          minCents: 0,
          maxCents: 0,
          startMs: 0,
          endMs: 0,
          groupId: 0,
          categoryId: 0,
          accountId: 0,
          tagIds: Int64List(0),
          memberIds: Int64List(0),
          shopId: 0,
          currencyId: -1,
          bxState: -1,
          hasPhoto: false,
          hasRefund: false,
          hasPreferential: false,
          notIncludeOnly: false,
          sortByAmount: 0,
        ),
        limit: _countProbeLimit,
        offset: 0,
      );
      return (rows.length, rows.length >= _countProbeLimit);
    } catch (_) {
      // 计数失败不影响账本列表本身：该卡不显示计数文案
      return null;
    }
  }

  /// 统一执行改动并重载（失败弹提示）。
  Future<void> _run(Future<void> Function() action) async {
    final s = stringsOf(context);
    try {
      await action();
      await _reload();
    } catch (e) {
      if (!mounted) return;
      _toast('${s.msgSaveFailed}: $e');
    }
  }

  /// 切换当前账本：切完返回上一页 —— 外壳 `_push` 的 await 之后会 `_refreshAll()`，
  /// 顶栏账本名、首页汇总、账户余额、报表区间随之整体换到新账本。
  Future<void> _switch(BookDto b) async {
    if (b.isCurrent) return;
    final s = stringsOf(context);
    try {
      await switchBook(bookId: b.id);
    } catch (e) {
      if (!mounted) return;
      _toast('${s.msgSaveFailed}: $e');
      return;
    }
    if (!mounted) return;
    _toast(s.msgBookSwitched);
    Navigator.of(context).maybePop();
  }

  /// 新建 / 编辑账本 Sheet；保存或删除后返回 true 时重载。
  Future<void> _openForm([BookDto? edit]) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      showDragHandle: false,
      sheetAnimationStyle: const AnimationStyle(
        duration: Tokens.sheetDuration,
        curve: Tokens.pageCurve,
      ),
      builder: (_) => _BookFormSheet(
        edit: edit,
        currencies: _currencies,
        initialCover: edit == null ? 0 : _coverIndexOf(edit),
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  /// 账本封面配色下标（未选过时按账本 id 轮转令牌调色板）。
  int _coverIndexOf(BookDto b) {
    final id = b.id.toInt();
    return (_covers[id] ?? id) % Tokens.categoryPalette.length;
  }

  /// 汇率编辑对话框（rate_x1000 手填整数；人民币不可改）。
  Future<void> _editRate(CurrencyDto c) async {
    final s = stringsOf(context);
    final ctrl = TextEditingController(text: c.rateX1000.toString());
    final input = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${s.editRate} · ${c.code}'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: s.rate,
            suffixText: '×1000',
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: Text(s.save),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (!mounted || input == null) return;
    // 解析为 i64（×1000 整数，禁浮点）；非法输入弹提示
    final rate = int.tryParse(input.trim());
    if (rate == null || rate <= 0) {
      _toast(s.enterName);
      return;
    }
    await _run(() => setCurrencyRate(id: c.id, rateX1000: rate));
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(s.selectBook),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            tooltip: s.newBook,
            onPressed: () => _openForm(),
          ),
        ],
      ),
      body: _error != null
          ? _errorBody(s)
          : RefreshIndicator(
              onRefresh: _reload,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s8,
                  vertical: Tokens.s8,
                ),
                children: <Widget>[
                  if (_books.isEmpty)
                    AppCard(
                      child: Center(
                        child: Text(
                          s.emptyList,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ),
                    )
                  else
                    _bookGrid(s),
                  SectionHeader(s.currency),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        for (var i = 0; i < _currencies.length; i++) ...<Widget>[
                          if (i > 0) _divider(),
                          _currencyTile(_currencies[i], s),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: Tokens.s32),
                ],
              ),
            ),
    );
  }

  /// 加载失败态（错误 + 重试）。
  Widget _errorBody(RstarStrings s) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Tokens.s24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
          const SizedBox(height: Tokens.s12),
          FilledButton(onPressed: _reload, child: Text(s.retry)),
        ],
      ),
    ),
  );

  /// 2 列账本卡网格（原版 50-book-dropdown：卡宽约 178dp）。
  Widget _bookGrid(RstarStrings s) => LayoutBuilder(
    builder: (context, constraints) {
      const gap = Tokens.s8;
      final cardWidth = (constraints.maxWidth - gap) / 2;
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: <Widget>[
          for (final b in _books)
            SizedBox(width: cardWidth, child: _bookCard(b, s)),
        ],
      );
    },
  );

  /// 账本卡：封面色块（当前账本角标）+ 名称 + 共 N 笔明细 + 编辑。
  Widget _bookCard(BookDto b, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final count = _counts[b.id.toInt()];
    final countText = count == null
        ? ''
        : count.$2
        ? s.bookDetailCountMore(count.$1)
        : s.bookDetailCount(count.$1);
    return AppCard(
      padding: EdgeInsets.zero,
      onTap: () => _switch(b),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 封面：令牌色块渐变（图片封面待 bridge，见文件头）
          Stack(
            children: <Widget>[
              Container(
                height: _coverHeight,
                decoration: BoxDecoration(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(Tokens.r16),
                  ),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: <Color>[
                      Tokens.categoryPalette[_coverIndexOf(b)],
                      Tokens.coverGradientEnd,
                    ],
                  ),
                ),
              ),
              if (b.isCurrent)
                Positioned(
                  left: Tokens.s8,
                  top: Tokens.s8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.s8,
                      vertical: Tokens.s4,
                    ),
                    decoration: const BoxDecoration(
                      color: Tokens.scrim,
                      borderRadius: Tokens.brFull,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          width: Tokens.s4,
                          height: Tokens.s4,
                          decoration: const BoxDecoration(
                            color: Tokens.onCover,
                            borderRadius: Tokens.brFull,
                          ),
                        ),
                        const SizedBox(width: Tokens.s4),
                        Text(
                          s.currentBook,
                          style: const TextStyle(
                            fontSize: Tokens.fontCaption,
                            color: Tokens.onCover,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s12,
              Tokens.s8,
              Tokens.s8,
              Tokens.s4,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  b.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: b.isCurrent ? scheme.primary : scheme.onSurface,
                  ),
                ),
                // RP-04 止血：非人民币账本只读，卡片上明确警告。
                if (b.currencyId != 0)
                  Padding(
                    padding: const EdgeInsets.only(top: Tokens.s4),
                    child: Text(
                      s.currencyNonRmbReadOnly,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontCaption,
                        color: scheme.error,
                      ),
                    ),
                  ),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        countText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Tokens.s8,
                        ),
                        minimumSize: const Size(0, Tokens.touchMin),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => _openForm(b),
                      child: Text(
                        s.edit,
                        style: const TextStyle(fontSize: Tokens.fontLabel),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 币种行：代码 + 名称 + 汇率；人民币基准币不可编辑。
  Widget _currencyTile(CurrencyDto c, RstarStrings s) => GroupedListTile(
    icon: c.isBase ? Icons.payments_outlined : Icons.currency_exchange,
    title: '${c.code}  ${c.name}',
    subtitle: '${s.rate} ${c.rateX1000}',
    trailing: c.isBase
        // 基准币：对自身汇率恒 1000（×1000），无编辑意义
        ? Text(
            '×1000',
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          )
        : TextButton(onPressed: () => _editRate(c), child: Text(s.editRate)),
  );

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );

  /// 账本卡封面高（原版 89dp；用令牌组合表达，避免页面内裸数值）。
  static const double _coverHeight = Tokens.s32 * 2 + Tokens.s24;
}

/// 新建/编辑账本表单（PickerSheet 内容；IME 避让由 PickerSheet 统一提供）。
class _BookFormSheet extends StatefulWidget {
  const _BookFormSheet({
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
  State<_BookFormSheet> createState() => _BookFormSheetState();
}

class _BookFormSheetState extends State<_BookFormSheet> {
  final TextEditingController _name = TextEditingController();

  /// 账单月起算日 1..31（新建默认 1 = 自然月）。
  int _monthStart = 1;

  bool _saving = false;

  bool get _isEdit => widget.edit != null;

  /// 编辑目标（可空，便于删除入口判断是否当前账本）。
  BookDto? get _book => widget.edit;

  /// 封面色下标（令牌调色板；默认取自卡片当前配色）。
  late int _cover = widget.initialCover % Tokens.categoryPalette.length;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    if (e != null) {
      _name.text = e.name;
      _monthStart = e.monthStart.clamp(1, 31);
    }
    _name.addListener(_onNameChanged);
  }

  @override
  void dispose() {
    _name.removeListener(_onNameChanged);
    _name.dispose();
    super.dispose();
  }

  void _onNameChanged() => setState(() {});

  /// 新建账本的币种：RP-04 止血期固定人民币（0）；编辑态不使用该值。
  int get _currencyId => 0;

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 保存：新建走 insert_book（自动切换），编辑走 update_book（币种保持原值）。
  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      _toast(s.enterName);
      return;
    }
    setState(() => _saving = true);
    try {
      final e = widget.edit;
      final int bookId;
      if (e != null) {
        await updateBook(
          bookId: e.id,
          name: name,
          monthStart: _monthStart,
        );
        bookId = e.id.toInt();
      } else {
        final info = await insertBook(
          name: name,
          monthStart: _monthStart,
          currencyId: _currencyId,
        );
        bookId = info.bookId.toInt();
      }
      // 封面色（令牌色块）存 configs；bridge 的 books.icon 待 WP-22b
      await _saveBookCover(bookId, _cover);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('${s.msgSaveFailed}: $err');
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
    try {
      await softDeleteBook(bookId: e.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      _toast('${s.msgDeleteFailed}: $err');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canSave = _name.text.trim().isNotEmpty && !_saving;
    return PickerSheet(
      title: _isEdit ? s.editBook : s.newBook,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s8,
          0,
          Tokens.s8,
          Tokens.s24,
        ),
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
                decoration: InputDecoration(
                  hintText: s.nameHint,
                  border: InputBorder.none,
                ),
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
              // RP-04 止血：多币种语义未落地前，新建账本固定人民币。
              AppCard(
                padding: EdgeInsets.zero,
                child: GroupedListTile(
                  icon: Icons.payments_outlined,
                  title: _currencyCodeOf(0),
                  subtitle: s.currencyRmbOnly,
                ),
              ),
            // 已有非人民币账本：明确警告只读（写入路径由 bridge 统一拒绝）。
            if (_isEdit && _book!.currencyId != 0)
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
                    color: Theme.of(context).colorScheme.error,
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
                    onChanged: (v) =>
                        setState(() => _monthStart = v.round()),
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
                      for (
                        var i = 0;
                        i < Tokens.categoryPalette.length;
                        i++
                      )
                        _coverChoice(i),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: Tokens.s16),
            FilledButton(onPressed: canSave ? _save : null, child: Text(s.save)),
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
      child: InkWell(
        borderRadius: Tokens.brFull,
        onTap: () => setState(() => _cover = index),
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
