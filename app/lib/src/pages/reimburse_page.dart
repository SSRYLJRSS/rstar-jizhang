// 报销页（WP-21b 视觉重排）：待报销 / 已报销 下划线双页签 + 合计头卡 + 明细行 + 状态切换。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §6；对照 `build-cache/orig-ui/42-bx.*`
// （顶栏「账本名」+ 待报销/已报销 等宽下划线页签 + 空态「当前账本没有待报销的数据」）。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 待报销口径在 Rust 侧（仅支出 + bx_state=1 + 未删，`list_wait_reimburse`），合计也由
//   Rust 求和，Dart 只渲染；
// - 行内状态切换：下一状态由 bridge `next_bx_state` 计算（0→1→2→0），写入走 `set_bx_state`
//   （只改状态，不动余额）；
// - 行副标题：时间 · 账户 · 备注 · 原币小字（全部来自 `DetailDto`）。
//
// 已知 bridge 缺口（TODO WP-22b）：
// - 已报销列表：bridge 只提供待报销列表；本页用 `search_details`（`bx_state = 2`）取已报销行，
//   最多 [_doneLimit] 条；已报销合计在 Dart 侧按行求和（bridge 无 done 合计函数）；
// - 「确认报销（bx_confirm）」「报销单」：bridge 未实现（07-spec §9 报销需补确认报销）→
//   本页只做状态标记，不生成报销单。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/detail_row.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'create/category_icon.dart';

/// 已报销页签取数上限（`search_details` 分页未接入 UI，见文件头 TODO）。
const int _doneLimit = 300;

/// 报销页。
class ReimbursePage extends StatefulWidget {
  /// 创建报销页。
  const ReimbursePage({super.key});

  @override
  State<ReimbursePage> createState() => _ReimbursePageState();
}

class _ReimbursePageState extends State<ReimbursePage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);

  /// 待报销数据（行 + Rust 侧合计）。
  ReimbursePageDto? _pending;

  /// 已报销行（`search_details` + `bx_state = 2`）。
  List<DetailDto>? _done;

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final pending = await listWaitReimburse(bookId: info.bookId);
      final done = await searchDetails(
        bookId: info.bookId,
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
          bxState: 2,
          hasPhoto: false,
          hasRefund: false,
          hasPreferential: false,
          notIncludeOnly: false,
          sortByAmount: 0,
        ),
        limit: _doneLimit,
        offset: 0,
      );
      if (!mounted) return;
      setState(() {
        _pending = pending;
        _done = done;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _pending = null;
        _done = null;
      });
    }
  }

  /// 状态变更（状态机推进在 Rust 侧，Dart 不重复实现；失败弹提示）。
  Future<void> _setState(int id, int state) async {
    final s = stringsOf(context);
    try {
      await setBxState(id: id, state: state);
      await _reload();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('${s.msgSaveFailed}: $e')));
    }
  }

  /// 待报销 → 已报销：下一状态交给 bridge `next_bx_state`（1 → 2）。
  Future<void> _markDone(DetailDto d) async {
    final next = await nextBxState(state: d.bxState);
    await _setState(d.id.toInt(), next.toInt());
  }

  /// 已报销 → 未标记：状态机 2 → 0（同 `next_bx_state`）。
  Future<void> _cancelDone(DetailDto d) async {
    final next = await nextBxState(state: d.bxState);
    await _setState(d.id.toInt(), next.toInt());
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final pending = _pending;
    final done = _done;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.reimburseTitle),
        bottom: TabBar(
          controller: _tabs,
          tabs: <Widget>[
            Tab(text: s.bxPending),
            Tab(text: s.bxDone),
          ],
        ),
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${s.loadFailed}: $_error',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: Tokens.s12),
                    FilledButton(onPressed: _reload, child: Text(s.retry)),
                  ],
                ),
              ),
            )
          : pending == null || done == null
          ? const Center(child: CircularProgressIndicator())
          : TabBarView(
              controller: _tabs,
              children: <Widget>[
                _pendingTab(pending, s),
                _doneTab(done, s),
              ],
            ),
    );
  }

  /// 待报销页签：顶上「待报销合计」卡 + 行（行尾「已报销」）。
  Widget _pendingTab(ReimbursePageDto page, RstarStrings s) {
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(Tokens.s8),
        children: <Widget>[
          _totalCard(s.bxTotal, page.totalCents),
          const SizedBox(height: Tokens.s12),
          if (page.rows.isEmpty)
            EmptyState(
              message: s.noReimburse,
              illustration: Icon(
                Icons.receipt_long_outlined,
                size: Tokens.iconEmpty,
                color: Theme.of(context).colorScheme.outline,
              ),
            )
          else
            for (final d in page.rows) _row(d, s, doneTab: false),
        ],
      ),
    );
  }

  /// 已报销页签：顶上「已报销合计」卡 + 行（行尾「取消报销」）。
  Widget _doneTab(List<DetailDto> rows, RstarStrings s) {
    // 合计在 Dart 侧按行求和（bridge 无 done 合计，见文件头 TODO）
    final total = rows.fold<int>(0, (sum, d) => sum + d.amountCents);
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(Tokens.s8),
        children: <Widget>[
          _totalCard(s.bxDoneTotal, total),
          const SizedBox(height: Tokens.s12),
          if (rows.isEmpty)
            EmptyState(
              message: s.noDoneReimburse,
              illustration: Icon(
                Icons.task_alt,
                size: Tokens.iconEmpty,
                color: Theme.of(context).colorScheme.outline,
              ),
            )
          else
            for (final d in rows) _row(d, s, doneTab: true),
        ],
      ),
    );
  }

  /// 合计头卡：标签 + 金额大字。
  Widget _totalCard(String label, int cents) {
    final theme = Theme.of(context);
    return AppCard(
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          MoneyText(cents, size: MoneySize.headline),
        ],
      ),
    );
  }

  /// 单行：分类圆标 + 分类名 + 时间/账户/备注 + 金额 + 状态按钮。
  Widget _row(DetailDto d, RstarStrings s, {required bool doneTab}) {
    final sub = <String>[
      localMmddHhmm(d.timeMs),
      if (d.accountName.isNotEmpty) d.accountName,
      if (d.remark.isNotEmpty) d.remark,
      if (d.currencyNote.isNotEmpty) d.currencyNote,
    ];
    return AppCard(
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      padding: EdgeInsets.zero,
      child: DetailRow(
        avatar: CategoryAvatar(
          icon: categoryIconFor(d.categoryName),
          color: Tokens.categoryColor(d.groupId.toInt()),
        ),
        title: d.categoryName.isEmpty ? s.uncategorized : d.categoryName,
        subtitle: sub.join(' · '),
        amountCents: d.amountCents,
        amountKind: MoneyKind.expense,
        trailing: Tooltip(
          message: doneTab ? s.bxCancel : s.bxMarkDone,
          child: TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
              minimumSize: const Size(0, Tokens.touchMin),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => doneTab ? _cancelDone(d) : _markDone(d),
            child: Text(
              doneTab ? s.bxCancel : s.bxDone,
              style: const TextStyle(fontSize: Tokens.fontLabel),
            ),
          ),
        ),
      ),
    );
  }
}
