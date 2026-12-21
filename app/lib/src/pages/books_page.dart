// 账本管理页（WP-21b 重写）：2 列账本卡网格（封面色块 + 「当前账本」角标 + 共 N 笔明细 + 编辑）
// + 币种管理区（CNY 只读；其余可编辑元数据、手动汇率十进制与清除手动）
// + 联网汇率设置区（同意引导、自托管地址、源顺序只读、最近同步、刷新、同步目录、离线引导）。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §2；对照 `build-cache/orig-ui/50-book-dropdown.*`
// 与 `29-set-book.*`（bounds 以 .txt 为准，密度 2.75px/dp）。
//
// 保留的原功能：
// - 切换账本写 `configs.current_book_id`（`switch_book`），月起算日参与账单月窗口；
// - 新建走 `insert_book`（新建后自动切为当前账本），编辑走 `update_book`（币种保持原值）；
// - 当前账本禁删（UI 不显示删除入口 + bridge 双保险）；
// - 币种区：`list_currencies` + `save_currency` + `delete_currency`；手动汇率走
//   `fx_set_manual_rate`/`fx_clear_manual_rate` 传十进制原文，避免 ×1000 精度丢失。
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

import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../fx/fx_service.dart';
import '../fx/fx_transport.dart' show FxException;
import '../l10n.dart';
import '../network_gate.dart';
import '../rust/api.dart';
import 'books/book_form_sheet.dart';
import '../design/components/responsive_body.dart';

/// 账本管理页。
class BooksPage extends StatefulWidget {
  /// 创建账本管理页。
  const BooksPage({super.key, this.fxService, this.ready});

  /// 汇率服务（测试可注入假传输/时钟；null = 生产实现）。
  final FxService? fxService;

  /// 准备账本连接（测试可注入；null = [ensureDb]）。
  final Future<AppInfo> Function()? ready;

  @override
  State<BooksPage> createState() => _BooksPageState();
}

class _BooksPageState extends State<BooksPage> {
  /// 账本列表（含当前标记）。
  List<BookDto> _books = <BookDto>[];

  /// 币种列表（含人民币基准币）。
  List<CurrencyDto> _currencies = <CurrencyDto>[];

  /// 账本 id → 明细数。
  Map<int, int> _counts = <int, int>{};

  /// 账本 id → 封面色下标（configs [bookCoverKey]）。
  Map<int, int> _covers = <int, int>{};

  String? _error;

  /// 联网汇率设置（加载失败时为 null）。
  FxSettingsDto? _fxSettings;

  /// 联网汇率设置区错误文案（已通过 `fxErrorText` 映射）。
  String? _fxError;

  /// 自托管地址输入框就地错误文案。
  String? _selfHostError;

  final TextEditingController _selfHostCtrl = TextEditingController();

  late final FxService _fx;

  bool _fxBusy = false;
  bool _fxSaving = false;
  bool _fxAutoRunning = false;

  @override
  void initState() {
    super.initState();
    _fx = widget.fxService ?? FxService();
    NetworkGate.instance.addListener(_onGateChanged);
    _reload();
  }

  void _onGateChanged() {
    // 总开关翻转只刷新汇率卡禁用态/说明，不触发自动同步（Q3 等自然触发）。
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    NetworkGate.instance.removeListener(_onGateChanged);
    _selfHostCtrl.dispose();
    super.dispose();
  }

  /// 拉账本 + 币种 + 各账本明细数 + 汇率设置（进入页面 / 增删改后）。
  Future<void> _reload() async {
    try {
      // ensureDb 同时保证连接已建立（list_books 依赖全局连接）
      await (widget.ready ?? ensureDb)();
      final books = await listBooks();
      final currencies = await listCurrencies();
      final counts = <int, int>{};
      for (final b in books) {
        final count = await _probeDetailCount(b.id);
        if (count != null) counts[b.id.toInt()] = count;
      }
      final covers = parseBookCovers(await getConfig(key: bookCoverKey));
      FxSettingsDto? settings;
      String? fxError;
      try {
        settings = await _fx.loadSettings();
      } catch (e) {
        if (!mounted) return;
        fxError = fxErrorText(e, stringsOf(context));
      }
      if (!mounted) return;
      setState(() {
        _books = books;
        _currencies = currencies;
        _counts = counts;
        _covers = covers;
        _error = null;
        _fxSettings = settings;
        if (settings != null) {
          _selfHostCtrl.text = settings.selfHostUrl;
        }
        _fxError = fxError;
      });
      if (settings != null && settings.enabled) {
        unawaited(_maybeAutoSync());
      }
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _books = <BookDto>[];
        _currencies = <CurrencyDto>[];
        _counts = <int, int>{};
        _covers = <int, int>{};
        _fxSettings = null;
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
      final info = await switchBook(bookId: b.id);
      syncCurrencySession(info);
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

  bool _isBaseCurrency(CurrencyDto c) =>
      c.isBase ||
      c.id.toInt() == 0 ||
      c.code.trim().toUpperCase() == 'CNY'; // currency-display-allow: CNY 基准判断

  /// 打开币种新增/编辑对话框；保存/清手动返回 true，或对话框内已落库后
  /// 以任何方式关闭（取消/遮罩/返回）时都重载列表，避免已保存数据不可见。
  Future<void> _openCurrencyForm([CurrencyDto? edit]) async {
    var persisted = false;
    final changed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _CurrencyFormDialog(
        edit: edit,
        suggestedSort: _currencies.length + 1,
        fx: _fx,
        onPersisted: () => persisted = true,
      ),
    );
    if (mounted && (persisted || changed == true)) await _reload();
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

  /// 自动同步：关闭/非前台/未到 TTL 时服务端零请求，这里直接返回。
  Future<void> _maybeAutoSync() async {
    final settings = _fxSettings;
    if (!NetworkGate.instance.enabled ||
        settings == null ||
        !settings.enabled ||
        _fxBusy ||
        _fxSaving ||
        _fxAutoRunning) {
      return;
    }
    _fxAutoRunning = true;
    try {
      final outcome = await _fx.autoSync(
        settings: settings,
        currencies: _currencies,
      );
      if (!mounted) return;
      switch (outcome.status) {
        case FxSyncStatus.skippedDisabled:
        case FxSyncStatus.masterDisabled:
        case FxSyncStatus.skippedNotDue:
        case FxSyncStatus.skippedBackground:
        case FxSyncStatus.skippedNoQuotes:
          return;
        default:
          break;
      }
      final s = stringsOf(context);
      try {
        final currencies = await listCurrencies();
        final refreshed = await _fx.loadSettings();
        if (!mounted) return;
        setState(() {
          _currencies = currencies;
          _fxSettings = refreshed;
          _selfHostCtrl.text = refreshed.selfHostUrl;
          _fxError = _syncErrorText(outcome, refreshed, s);
        });
        if (outcome.status == FxSyncStatus.success) _toast(s.fxSyncSuccess);
      } catch (e) {
        if (!mounted) return;
        setState(() => _fxError = fxErrorText(e, s));
      }
    } finally {
      _fxAutoRunning = false;
    }
  }

  /// 开关联网汇率：首次开启先走隐私同意对话框；同意后按设置页路径
  /// `fx_accept_consent` + `fx_set_settings(enabled=true, 保留当前地址/顺序)`。
  Future<void> _onToggleFxEnabled(bool value) async {
    final current = _fxSettings;
    if (current == null) return;
    final s = stringsOf(context);
    if (value && !NetworkGate.instance.enabled) {
      _toast(s.networkDisabledGeneric);
      return;
    }
    if (value && current.consentVersion.toInt() != kFxConsentVersion) {
      FxSettingsDto? updated;
      try {
        setState(() {
          _fxSaving = true;
          _fxError = null;
        });
        updated = await showFxConsentIfNeeded(
          context: context,
          acceptOnly: false,
          readConfig: (String key) => getConfig(key: key),
          loadSettings: _fx.loadSettings,
          acceptConsent: _fx.acceptConsent,
          updateSettings: _fx.updateSettings,
          currentSettings: current,
        );
      } catch (e) {
        if (!mounted) return;
        // 同意可能已由 Rust 落盘但保存设置失败：同步本地 consent，避免重复弹框。
        var latest = current;
        try {
          latest = await _fx.loadSettings();
        } catch (_) {
          // 读取失败保持旧值。
        }
        if (!mounted) return;
        setState(() {
          _fxSaving = false;
          _fxSettings = latest;
          _fxError = fxErrorText(e, s);
        });
        return;
      }
      if (!mounted) return;
      setState(() {
        _fxSaving = false;
        if (updated != null) _fxSettings = updated;
      });
      if (updated != null) unawaited(_maybeAutoSync());
      return;
    }
    if (!mounted) return;
    try {
      setState(() {
        _fxSaving = true;
        _fxError = null;
      });
      final updated = await _fx.updateSettings(
        enabled: value,
        // 开关只提交已保存地址；输入框里的草稿由 Save 按钮单独校验保存，
        // 未保存的非法 URL 不应拦住关闭/开启联网开关。
        selfHostUrl: current.selfHostUrl,
        sourceOrder: current.sourceOrder,
      );
      if (!mounted) return;
      setState(() {
        _fxSettings = updated;
        _fxSaving = false;
      });
      if (value) unawaited(_maybeAutoSync());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fxSaving = false;
        _fxError = fxErrorText(e, s);
      });
    }
  }

  /// 保存自托管地址；Dart 侧先校验，非法地址就地显示错误。
  Future<void> _saveSelfHostUrl() async {
    final current = _fxSettings;
    if (current == null) return;
    final s = stringsOf(context);
    setState(() {
      _fxSaving = true;
      _selfHostError = null;
    });
    try {
      final updated = await _fx.updateSettings(
        enabled: current.enabled,
        selfHostUrl: _selfHostCtrl.text,
        sourceOrder: current.sourceOrder,
      );
      if (!mounted) return;
      setState(() {
        _fxSettings = updated;
        _selfHostCtrl.text = updated.selfHostUrl;
        _fxSaving = false;
        _selfHostError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fxSaving = false;
        _selfHostError = fxErrorText(e, s);
      });
    }
  }

  /// 手动刷新：忽略 TTL；失败时把错误映射成文案展示并刷新设置状态。
  Future<void> _refreshNow() async {
    final settings = _fxSettings;
    if (settings == null) return;
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      setState(() => _fxError = s.fxErrorNetworkDisabled);
      return;
    }
    setState(() {
      _fxBusy = true;
      _fxError = null;
    });
    try {
      final outcome = await _fx.syncNow(
        settings: settings,
        currencies: _currencies,
      );
      if (!mounted) return;
      final currencies = await listCurrencies();
      final refreshed = await _fx.loadSettings();
      if (!mounted) return;
      setState(() {
        _currencies = currencies;
        _fxSettings = refreshed;
        _selfHostCtrl.text = refreshed.selfHostUrl;
        _fxBusy = false;
        _fxError = _syncErrorText(outcome, refreshed, s);
      });
      switch (outcome.status) {
        case FxSyncStatus.success:
          _toast(s.fxSyncSuccess);
          break;
        case FxSyncStatus.skippedNoQuotes:
          _toast(s.fxNoRateCurrencies);
          break;
        case FxSyncStatus.skippedDisabled:
          _toast(s.fxDisabled);
          break;
        case FxSyncStatus.masterDisabled:
          _toast(s.fxErrorNetworkDisabled);
          break;
        default:
          break;
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fxBusy = false;
        _fxError = fxErrorText(e, s);
      });
    }
  }

  /// 同步外部币种目录：只送 code/name/symbol，合并规则与白名单在 Rust。
  Future<void> _syncCatalog() async {
    final settings = _fxSettings;
    if (settings == null) return;
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      setState(() => _fxError = s.fxErrorNetworkDisabled);
      return;
    }
    setState(() {
      _fxBusy = true;
      _fxError = null;
    });
    try {
      final merged = await _fx.syncCatalog(settings: settings);
      if (!mounted) return;
      if (merged == null) {
        setState(() => _fxBusy = false);
        _toast(s.fxDisabled);
        return;
      }
      final currencies = await listCurrencies();
      final refreshed = await _fx.loadSettings();
      if (!mounted) return;
      setState(() {
        _currencies = currencies;
        _fxSettings = refreshed;
        _selfHostCtrl.text = refreshed.selfHostUrl;
        _fxBusy = false;
      });
      _toast(
        s.fxCatalogMerged(
          merged.inserted.toInt(),
          merged.updated.toInt(),
          merged.skipped.toInt(),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fxBusy = false;
        _fxError = fxErrorText(e, s);
      });
    }
  }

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
      body: ResponsiveBody(
        child: _error != null
            ? _errorBody(s)
            : RefreshIndicator(
                onRefresh: _reload,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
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
                        onPressed: () => _openCurrencyForm(),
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
                    SectionHeader(s.fxSettingsTitle),
                    _fxSettingsCard(s),
                    const SizedBox(height: Tokens.s32),
                  ],
                ),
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
                // 旧非人民币待审计账本只读并按 CNY 显示：卡片上明确提示。
                if (b.legacyAuditReadOnly)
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

  /// 币种行：代码 + 名称 + 元信息/汇率；人民币基准币只读无编辑入口。
  Widget _currencyTile(CurrencyDto c, RstarStrings s) {
    final base = _isBaseCurrency(c);
    final theme = Theme.of(context);
    final metaParts = <String>[
      s.fxCurrencyMeta(c.symbol, c.code, c.decimals.toInt()),
      if (!c.enabled) s.fxCurrencyDisabledBadge,
      if (c.decimalsUnknown) s.fxCurrencyDecimalsUnknownBadge,
    ];
    final onlineRateStale =
        c.rateE8.toInt() > 0 &&
        c.rateSource != 'manual' &&
        c.rateSource != 'base' &&
        (c.rateDate.isEmpty || isFxRateStale(c.rateDate, now: _fx.now()));
    final rateParts = c.rateE8.toInt() > 0
        ? <String>[
            s.fxRateLine(c.code, formatFxRateE8(c.rateE8.toInt())),
            if (c.rateSource.isNotEmpty) s.fxSourceLabel(c.rateSource),
            if (c.rateDate.isNotEmpty) c.rateDate,
            if (onlineRateStale) s.fxRateExpired,
          ]
        : <String>[s.fxCurrencyNoRate];
    return Column(
      key: ValueKey<String>('currency.tile-${c.id.toInt()}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        GroupedListTile(
          icon: base ? Icons.payments_outlined : Icons.currency_exchange,
          title: '${c.code}  ${c.name}',
          // 多币种行在窄屏 / 2.0x 下允许副标题完整换行，不再被固定两行裁掉。
          subtitle: '${metaParts.join(' · ')}\n${rateParts.join(' · ')}',
          subtitleMaxLines: 6,
          trailingMaxWidthFactor: 0.4,
          onTap: base ? null : () => _openCurrencyForm(c),
          trailing: base
              ? Text(
                  s.fxCurrencyReadOnly,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                )
              : null,
        ),
        if (!base)
          // 编辑 / 删除移出 trailing，换到行下独立一行（≥48dp 热区、可换行）。
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              0,
              Tokens.s8,
              Tokens.s4,
            ),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: Tokens.s4,
              runSpacing: Tokens.s4,
              children: <Widget>[
                TextButton.icon(
                  onPressed: () => _openCurrencyForm(c),
                  icon: const Icon(Icons.edit_outlined, size: Tokens.iconSm),
                  label: Text(s.edit),
                ),
                TextButton.icon(
                  onPressed: () => _deleteCurrency(c),
                  icon: const Icon(Icons.delete_outline, size: Tokens.iconSm),
                  label: Text(s.delete),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 联网汇率设置卡：开关/同意、自托管地址、源顺序、最近同步、刷新与目录同步。
  Widget _fxSettingsCard(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final settings = _fxSettings;
    final enabled = settings?.enabled ?? false;
    final networkEnabled = NetworkGate.instance.enabled;
    final busy = _fxBusy || _fxSaving;
    final lastSyncText = settings == null ? '' : _lastSyncText(settings, s);
    final sourceOrderText = settings == null
        ? ''
        : normalizeFxSourceOrder(settings.sourceOrder)
              .map(s.fxSourceLabel)
              .join(' → ');
    final outdated = settings != null && _isLastSyncOutdated(settings);
    final lastError =
        settings != null &&
            !settings.lastSyncOk &&
            settings.lastError.isNotEmpty
        ? fxErrorText(settings.lastError, s)
        : null;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s8,
              Tokens.s4,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(s.fxEnabled, style: theme.textTheme.bodyMedium),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        networkEnabled ? s.fxOfflineGuide : s.fxMasterDisabled,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  key: const ValueKey<String>('fx.enabledSwitch'),
                  value: enabled,
                  onChanged: settings == null || busy || !networkEnabled
                      ? null
                      : _onToggleFxEnabled,
                ),
              ],
            ),
          ),
          if (!networkEnabled)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                s.fxNetworkDisabledBanner,
                key: const ValueKey<String>('fx.networkDisabledBanner'),
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: TextField(
              key: const ValueKey<String>('fx.selfHostField'),
              controller: _selfHostCtrl,
              enabled: settings != null && !busy,
              decoration: InputDecoration(
                labelText: s.fxSelfHostUrl,
                helperText: s.fxSelfHostHint,
                helperMaxLines: 2,
                errorText: _selfHostError,
                errorMaxLines: 3,
              ),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.only(right: Tokens.s8),
              child: TextButton(
                key: const ValueKey<String>('fx.saveUrl'),
                onPressed: settings == null || busy ? null : _saveSelfHostUrl,
                child: Text(s.save),
              ),
            ),
          ),
          _divider(),
          GroupedListTile(
            icon: Icons.swap_horiz,
            title: s.fxSourceOrder,
            subtitle: sourceOrderText,
          ),
          _divider(),
          GroupedListTile(
            icon: Icons.schedule,
            title: s.fxLastSync,
            subtitle: lastSyncText,
            trailingMaxWidthFactor: 0.4,
            trailing: outdated
                ? Text(
                    s.fxRateExpired,
                    key: const ValueKey<String>('fx.expiredBadge'),
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.error,
                    ),
                  )
                : null,
          ),
          if (lastError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                lastError,
                key: const ValueKey<String>('fx.lastError'),
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.error,
                ),
              ),
            ),
          if (_fxError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                _fxError!,
                key: const ValueKey<String>('fx.error'),
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.error,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s8,
              Tokens.s16,
              Tokens.s12,
            ),
            child: Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s8,
              children: <Widget>[
                OutlinedButton(
                  key: const ValueKey<String>('fx.refreshNow'),
                  onPressed:
                      settings == null || busy || !enabled || !networkEnabled
                      ? null
                      : _refreshNow,
                  child: Text(s.fxRefreshNow),
                ),
                OutlinedButton(
                  key: const ValueKey<String>('fx.syncCatalog'),
                  onPressed:
                      settings == null || busy || !enabled || !networkEnabled
                      ? null
                      : _syncCatalog,
                  child: Text(s.fxSyncCatalog),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 同步失败文案：若 Rust 已把错误持久化到设置里，就只由最近同步区展示一次。
  String? _syncErrorText(
    FxSyncOutcome outcome,
    FxSettingsDto refreshed,
    RstarStrings s,
  ) {
    if (outcome.status != FxSyncStatus.failed) return null;
    final mapped = fxErrorText(
      outcome.error ?? const FxException('fx_network'),
      s,
    );
    final persistedShown =
        !refreshed.lastSyncOk && refreshed.lastError.isNotEmpty;
    return persistedShown ? null : mapped;
  }

  String _lastSyncText(FxSettingsDto st, RstarStrings s) {
    final ms = st.lastSyncMs.toInt();
    if (ms <= 0) return s.fxNeverSynced;
    final parts = <String>[
      localMmddHhmm(ms),
      if (st.lastSource.isNotEmpty) s.fxSourceLabel(st.lastSource),
      if (st.lastRateDate.isNotEmpty) st.lastRateDate,
    ];
    return parts.join(' · ');
  }

  bool _isLastSyncOutdated(FxSettingsDto st) {
    if (st.lastSyncMs.toInt() <= 0) return false;
    if (!st.lastSyncOk) return true;
    return isFxRateStale(st.lastRateDate, now: _fx.now());
  }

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

/// 币种新增/编辑对话框：元数据 + 0/2 位小数 + 启停/自动 + 排序 + 手动汇率/清除。
///
/// 保存与清手动直接调用 bridge，并把错误经 `fxErrorText` 就地展示；成功后
/// `Navigator.pop(true)` 交由调用方重载列表。
class _CurrencyFormDialog extends StatefulWidget {
  const _CurrencyFormDialog({
    required this.edit,
    required this.suggestedSort,
    required this.fx,
    this.onPersisted,
  });

  final CurrencyDto? edit;
  final int suggestedSort;
  final FxService fx;
  final VoidCallback? onPersisted;

  @override
  State<_CurrencyFormDialog> createState() => _CurrencyFormDialogState();
}

class _CurrencyFormDialogState extends State<_CurrencyFormDialog> {
  late final TextEditingController _codeCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _symbolCtrl;
  late final TextEditingController _sortCtrl;
  late final TextEditingController _rateCtrl;
  late int _decimals;
  late bool _enabled;
  late bool _auto;
  bool _saving = false;

  /// 新增流程中若元数据已落库但后续手动汇率写入失败，重试时复用该 id 走更新。
  int? _persistedId;
  String? _codeError;
  String? _nameError;
  String? _symbolError;
  String? _sortError;
  String? _rateError;
  String? _submitError;

  CurrencyDto? get _edit => widget.edit;
  bool get _isEdit => _edit != null;
  bool get _decimalsUnknown => _edit?.decimalsUnknown ?? false;
  bool get _decimalsLocked =>
      _isEdit || _decimalsUnknown || _persistedId != null;
  bool get _canClearManual => _isEdit && _edit!.rateSource == 'manual';

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    _codeCtrl = TextEditingController(text: e?.code ?? '');
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _symbolCtrl = TextEditingController(text: e?.symbol ?? '');
    // 编辑时传 0 让 Rust 保留现有排序（DTO 不带 sort）；新增按当前数量顺延。
    _sortCtrl = TextEditingController(
      text: e == null ? '${widget.suggestedSort}' : '0',
    );
    _rateCtrl = TextEditingController();
    _decimals = e?.decimals.toInt() ?? 2;
    _enabled = e?.enabled ?? true;
    _auto = e?.auto ?? false;
  }

  @override
  void dispose() {
    _codeCtrl.dispose();
    _nameCtrl.dispose();
    _symbolCtrl.dispose();
    _sortCtrl.dispose();
    _rateCtrl.dispose();
    super.dispose();
  }

  bool _validate(RstarStrings s) {
    var ok = true;
    final code = _codeCtrl.text.trim().toUpperCase();
    if (!RegExp(r'^[A-Z]{3}$').hasMatch(code)) {
      _codeError = s.fxCurrencyInvalidCode;
      ok = false;
    } else {
      _codeError = null;
    }
    final name = _nameCtrl.text.trim();
    if (name.isEmpty || name.runes.length > 32) {
      _nameError = s.fxCurrencyInvalidName;
      ok = false;
    } else {
      _nameError = null;
    }
    if (_symbolCtrl.text.trim().runes.length > 4) {
      _symbolError = s.fxCurrencyInvalidSymbol;
      ok = false;
    } else {
      _symbolError = null;
    }
    final sort = int.tryParse(_sortCtrl.text.trim());
    if (sort == null || sort < 0) {
      _sortError = s.fxCurrencyInvalidSort;
      ok = false;
    } else {
      _sortError = null;
    }
    final rate = _rateCtrl.text.trim();
    final rateInvalid =
        rate.isNotEmpty &&
        (!RegExp(r'^\d+(\.\d+)?$').hasMatch(rate) ||
            RegExp(r'^0+(\.0+)?$').hasMatch(rate));
    if (rateInvalid) {
      _rateError = s.fxCurrencyInvalidRate;
      ok = false;
    } else {
      _rateError = null;
    }
    return ok;
  }

  Future<void> _save() async {
    if (_saving) return;
    final s = stringsOf(context);
    var valid = false;
    setState(() {
      valid = _validate(s);
      _submitError = null;
    });
    if (!valid) return;
    setState(() => _saving = true);
    try {
      final e = _edit;
      final sort = int.parse(_sortCtrl.text.trim());
      final rateText = _rateCtrl.text.trim();
      final targetId = _persistedId ?? e?.id.toInt() ?? 0;
      final savedId = (await saveCurrency(
        input: CurrencySaveInput(
          id: targetId,
          code: _codeCtrl.text.trim().toUpperCase(),
          name: _nameCtrl.text.trim(),
          // 十进制手动汇率走 fxSetManualRate，避免 ×1000 精度丢失。
          rateX1000: 0,
          sort: sort,
          symbol: _symbolCtrl.text.trim(),
          decimals: _decimals,
          enabled: _enabled,
          auto: _auto,
        ),
      )).toInt();
      _persistedId = savedId;
      widget.onPersisted?.call();
      if (rateText.isNotEmpty) {
        await widget.fx.setManualRate(
          currencyId: savedId,
          rateDecimal: rateText,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      final text = fxErrorText(err, stringsOf(context));
      setState(() {
        _saving = false;
        _submitError = text;
      });
    }
  }

  Future<void> _clearManual() async {
    final e = _edit;
    if (e == null || _saving) return;
    setState(() {
      _saving = true;
      _submitError = null;
    });
    try {
      await widget.fx.clearManualRate(e.id.toInt());
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      final text = fxErrorText(err, stringsOf(context));
      setState(() {
        _saving = false;
        _submitError = text;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final e = _edit;
    final decimalsHint = _isEdit
        ? s.fxCurrencyDecimalsImmutable
        : _persistedId != null
        ? s.fxCurrencySavedDecimalsLocked
        : s.fxCurrencyDecimalsHint;
    final rateInfoParts = <String>[
      if (e != null && e.rateE8.toInt() > 0)
        s.fxRateLine(e.code, formatFxRateE8(e.rateE8.toInt())),
      if (e != null && e.rateSource.isNotEmpty) s.fxSourceLabel(e.rateSource),
      if (e != null && e.rateDate.isNotEmpty) e.rateDate,
    ];
    return AlertDialog(
      title: Text(
        e == null && _persistedId == null
            ? s.addCurrency
            : s.fxCurrencyEditTitle,
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                key: const ValueKey<String>('currency.codeField'),
                controller: _codeCtrl,
                autofocus: true,
                textCapitalization: TextCapitalization.characters,
                decoration: InputDecoration(
                  labelText: s.currencyCode,
                  errorText: _codeError,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('currency.nameField'),
                controller: _nameCtrl,
                decoration: InputDecoration(
                  labelText: s.name,
                  errorText: _nameError,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('currency.symbolField'),
                controller: _symbolCtrl,
                decoration: InputDecoration(
                  labelText: s.fxCurrencySymbol,
                  errorText: _symbolError,
                ),
              ),
              const SizedBox(height: Tokens.s12),
              Text(s.fxCurrencyDecimals, style: theme.textTheme.labelMedium),
              const SizedBox(height: Tokens.s4),
              if (_decimals == 0 || _decimals == 2)
                SegmentedButton<int>(
                  key: const ValueKey<String>('currency.decimals'),
                  segments: const <ButtonSegment<int>>[
                    ButtonSegment<int>(value: 0, label: Text('0')),
                    ButtonSegment<int>(value: 2, label: Text('2')),
                  ],
                  selected: <int>{_decimals},
                  onSelectionChanged: _decimalsLocked
                      ? null
                      : (selection) =>
                            setState(() => _decimals = selection.first),
                )
              else
                Text('$_decimals'),
              const SizedBox(height: Tokens.s4),
              Text(
                decimalsHint,
                key: const ValueKey<String>('currency.decimalsHint'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (_decimalsUnknown)
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s4),
                  child: Text(
                    s.fxCurrencyDecimalsUnknownHint,
                    key: const ValueKey<String>('currency.decimalsUnknownHint'),
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: Tokens.s8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      s.fxCurrencyEnabled,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  Switch(
                    key: const ValueKey<String>('currency.enabledSwitch'),
                    value: _enabled,
                    onChanged: _saving
                        ? null
                        : (v) => setState(() => _enabled = v),
                  ),
                ],
              ),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      s.fxCurrencyAuto,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  Switch(
                    key: const ValueKey<String>('currency.autoSwitch'),
                    value: _auto,
                    onChanged: _saving
                        ? null
                        : (v) => setState(() => _auto = v),
                  ),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('currency.sortField'),
                controller: _sortCtrl,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: s.fxCurrencySort,
                  errorText: _sortError,
                  helperText: s.fxCurrencySortHint,
                  helperMaxLines: 2,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('currency.rateField'),
                controller: _rateCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: s.fxManualRate,
                  errorText: _rateError,
                  helperText: s.fxManualRateHint,
                  helperMaxLines: 2,
                ),
              ),
              if (rateInfoParts.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s4),
                  child: Text(
                    rateInfoParts.join(' · '),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              if (_canClearManual)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    key: const ValueKey<String>('currency.clearManual'),
                    onPressed: _saving ? null : _clearManual,
                    child: Text(s.fxClearManualRate),
                  ),
                ),
              if (_submitError != null)
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s8),
                  child: Text(
                    _submitError!,
                    key: const ValueKey<String>('currency.error'),
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('currency.save'),
          onPressed: _saving ? null : _save,
          child: Text(s.save),
        ),
      ],
    );
  }
}
