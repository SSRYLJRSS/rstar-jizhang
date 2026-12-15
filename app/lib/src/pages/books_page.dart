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
// 已知实现边界：
// - 账本明细数：`BookDto` 不带计数，用 `searchDetailsPage(limit: 1).totalCount` 取精确值；
// - 封面：`books.icon` 已由 bridge 暴露并渲染（`updateBookIcon` 写入），另存 8 档令牌底色
//   于 configs 键 [bookCoverKey]；
// - 编辑态币种不可改（`update_book` 无 currency 参数）→ 表单里以禁用态展示当前币种。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'books/book_form_sheet.dart';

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
  Map<int, int> _counts = <int, int>{};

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
      final counts = <int, int>{};
      for (final b in books) {
        final count = await _probeDetailCount(b.id);
        if (count != null) counts[b.id.toInt()] = count;
      }
      final covers = parseBookCovers(await getConfig(key: bookCoverKey));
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
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _books = <BookDto>[];
        _currencies = <CurrencyDto>[];
        _counts = <int, int>{};
        _covers = <int, int>{};
      });
    }
  }

  /// 账本明细数（`search_details_page` 的全量 `total_count`）。
  ///
  /// 旧实现用 `search_details` 探测并把返回行数当精确值，但存储层把 limit 静默压到 500，
  /// 于是任何超过 500 条的账本都显示「共 500 笔」。这里只取 1 行、读全量计数，不受上限影响。
  /// 计数失败返回 null（卡片不显示计数，避免误报「共 0 笔」）。
  Future<int?> _probeDetailCount(int bookId) async {
    try {
      final page = await searchDetailsPage(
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
        limit: 1,
        offset: 0,
      );
      return page.totalCount.toInt();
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
      _toast(userError(e, s, fallback: s.msgSaveFailed));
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
      _toast(userError(e, s, fallback: s.msgSaveFailed));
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
      builder: (_) => BookFormSheet(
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

  /// 汇率/币种编辑对话框（代码、名称、rate_x1000 手填整数；人民币不可改）。
  Future<void> _editRate(CurrencyDto c) async {
    final s = stringsOf(context);
    final codeCtrl = TextEditingController(text: c.code);
    final nameCtrl = TextEditingController(text: c.name);
    final rateCtrl = TextEditingController(text: c.rateX1000.toString());
    final result = await showDialog<(String, String, String)>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.editRate),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: codeCtrl,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(labelText: s.currencyCode),
            ),
            const SizedBox(height: Tokens.s8),
            TextField(
              controller: nameCtrl,
              decoration: InputDecoration(labelText: s.name),
            ),
            const SizedBox(height: Tokens.s8),
            TextField(
              controller: rateCtrl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: s.rate,
                suffixText: '×1000',
              ),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(ctx)
                    .pop((codeCtrl.text, nameCtrl.text, rateCtrl.text)),
            child: Text(s.save),
          ),
        ],
      ),
    );
    codeCtrl.dispose();
    nameCtrl.dispose();
    rateCtrl.dispose();
    if (!mounted || result == null) return;
    final rate = int.tryParse(result.$3.trim());
    if (rate == null || rate <= 0) {
      _toast(s.enterName);
      return;
    }
    await _run(
      () => saveCurrency(
        input: CurrencySaveInput(
          id: c.id,
          code: result.$1,
          name: result.$2,
          rateX1000: rate,
          // 0 = 保留现有排序（后端 sort==0 且现有非 0 时沿用原值）。
          sort: 0,
          symbol: c.symbol,
          decimals: c.decimals,
          enabled: c.enabled,
          auto: c.auto,
        ),
      ),
    );
  }

  /// 新增币种（id=0；汇率 ×1000 整数）。
  Future<void> _addCurrency() async {
    final s = stringsOf(context);
    final codeCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final rateCtrl = TextEditingController(text: '1000');
    final result = await showDialog<(String, String, String)>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.addCurrency),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: codeCtrl,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(labelText: s.currencyCode),
            ),
            const SizedBox(height: Tokens.s8),
            TextField(
              controller: nameCtrl,
              decoration: InputDecoration(labelText: s.name),
            ),
            const SizedBox(height: Tokens.s8),
            TextField(
              controller: rateCtrl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: s.rate,
                suffixText: '×1000',
              ),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(ctx)
                    .pop((codeCtrl.text, nameCtrl.text, rateCtrl.text)),
            child: Text(s.save),
          ),
        ],
      ),
    );
    codeCtrl.dispose();
    nameCtrl.dispose();
    rateCtrl.dispose();
    if (!mounted || result == null) return;
    final rate = int.tryParse(result.$3.trim());
    if (rate == null || rate <= 0) {
      _toast(s.enterName);
      return;
    }
    final sort = _currencies.isEmpty ? 0 : _currencies.length + 1;
    await _run(
      () => saveCurrency(
        input: CurrencySaveInput(
          id: 0,
          code: result.$1,
          name: result.$2,
          rateX1000: rate,
          sort: sort,
          symbol: '',
          decimals: 2,
          enabled: true,
          auto: false,
        ),
      ),
    );
  }

  /// 删除币种（人民币无入口；仍被引用时由 bridge 拒绝并提示）。
  Future<void> _deleteCurrency(CurrencyDto c) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${s.delete} ${c.code}'),
        content: Text(s.currencyDeleteHint),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run(() => deleteCurrency(id: c.id));
  }

  /// 把来源账本的模板复制到当前账本（模板快照原样复制，不复制明细）。
  Future<void> _copyTemplates() async {
    final s = stringsOf(context);
    BookDto? current;
    for (final b in _books) {
      if (b.isCurrent) current = b;
    }
    if (current == null) return;
    final sources = <BookDto>[
      for (final b in _books)
        if (!b.isCurrent) b,
    ];
    if (sources.isEmpty) {
      _toast(s.copyTemplatesHint);
      return;
    }
    final source = await showModalBottomSheet<BookDto>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                s.copyTemplates,
                style: Theme.of(sheetContext).textTheme.titleMedium,
              ),
            ),
            for (final b in sources)
              ListTile(
                leading: const Icon(Icons.menu_book_outlined),
                title: Text(b.name),
                subtitle: Text(s.copyTemplatesHint),
                onTap: () => Navigator.of(sheetContext).pop(b),
              ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    try {
      final count = await copyTemplatesToBook(
        sourceBookId: source.id,
        targetBookId: current.id,
      );
      if (!mounted) return;
      _toast(s.templatesCopied(count.toInt()));
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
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
        title: Text(s.manageBooks),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.copy_all_outlined),
            tooltip: s.copyTemplates,
            onPressed: _copyTemplates,
          ),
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
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                        ),
                      ),
                    )
                  else
                    _bookGrid(s),
                  SectionHeader(
                    s.currency,
                    trailing: IconButton(
                      tooltip: s.addCurrency,
                      icon: const Icon(Icons.add_circle_outline),
                      onPressed: _addCurrency,
                    ),
                  ),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        for (
                          var i = 0;
                          i < _currencies.length;
                          i++
                        ) ...<Widget>[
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
    final countText = count == null ? '' : s.bookDetailCount(count);
    return AppCard(
      padding: EdgeInsets.zero,
      onTap: () => _switch(b),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 封面：令牌色块渐变；`books.icon` 有值时叠加图标（见文件头）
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
                child: Center(
                  child: b.icon.isEmpty
                      ? const Icon(Icons.menu_book, color: Tokens.onCover)
                      : Text(
                          b.icon,
                          style: const TextStyle(fontSize: Tokens.s24),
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

  /// 币种行：代码 + 名称 + 汇率；人民币基准币不可编辑/删除。
  Widget _currencyTile(CurrencyDto c, RstarStrings s) => GroupedListTile(
    icon: c.isBase ? Icons.payments_outlined : Icons.currency_exchange,
    title: '${c.code}  ${c.name}',
    subtitle: '${s.rate} ${c.rateX1000}',
    onTap: c.isBase ? null : () => _editRate(c),
    trailing: c.isBase
        // 基准币：对自身汇率恒 1000（×1000），无编辑意义
        ? Text(
            '×1000',
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              IconButton(
                tooltip: s.editRate,
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => _editRate(c),
              ),
              IconButton(
                tooltip: s.delete,
                icon: const Icon(Icons.delete_outline),
                onPressed: () => _deleteCurrency(c),
              ),
            ],
          ),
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
