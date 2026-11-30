// 首页（WP-17 重做 / docs/ui-spec/03-spec-shell-home.md §2）：
// ① 封面卡 ② 条件提示卡 ③ 今日卡 ④ 流水区 ⑤ 预算卡组 ⑥ 快捷入口条。
//
// 口径：
// - 数据全部来自 bridge；日历窗口由 Dart `calendar.dart` 按设备本地时区算好
//   （RP-02），Rust 只按显式 [start, end) 聚合；
// - 金额一律 int 分；结余 = 本月收入 − 本月支出（允许在 Dart 侧计算）；
// - 视觉只用 design/ 的令牌与组件（页面内无颜色/圆角/字号字面量）。
library;

import 'package:material_ui/material_ui.dart';

import '../calendar.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/budget_progress.dart';
import '../design/components/category_avatar.dart';
import '../design/components/cover_card.dart';
import '../design/components/day_group_card.dart';
import '../design/components/detail_row.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 今日卡高 60dp（规格 §2 ③）。
const double _todayCardHeight = 60;

/// 流水空态高 298dp（规格 §2 ④ / 原版实测 819px）。
const double _emptyFlowHeight = 298;

/// 快捷入口项高 56dp（规格 §2 ⑥）。
const double _quickEntryHeight = 56;

/// 封面提示胶囊的配置键（关闭后不再显示；`1` = 已关闭）。
const String _coverHintKey = 'home_cover_hint_hidden';

/// 自动备份开关的配置键（WP-23 实装读写；空 = 未开启 → 首页提示条）。
const String _autoBackupKey = 'auto_backup';

/// 明细圆标图标池（分类图标字段在 WP-22 接入；此处按分类 id 轮转占位）。
const List<IconData> _detailIcons = <IconData>[
  Icons.restaurant_outlined,
  Icons.local_cafe_outlined,
  Icons.shopping_bag_outlined,
  Icons.directions_bus_outlined,
  Icons.home_outlined,
  Icons.phone_iphone_outlined,
  Icons.medical_services_outlined,
  Icons.sports_esports_outlined,
  Icons.payments_outlined,
  Icons.card_giftcard_outlined,
];

/// 首页。
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => HomePageState();
}

/// 首页状态（公开：外壳经 GlobalKey 调用 [reload] 刷新）。
class HomePageState extends State<HomePage> {
  /// 流水区最多展示的日分组数（原版滚动到底即「更多明细」，首页不做无限加载）。
  static const int _maxDayGroups = 3;

  HomeSummary? _summary;
  MonthDetailDto? _month;
  BudgetsPageDto? _budgets;

  /// 回收站条目数（> 0 显示条件提示卡）。
  int _recycleCount = 0;

  /// 自动备份是否开启（未开启显示条件提示卡）。
  bool _autoBackup = false;

  /// 封面提示胶囊是否已关闭（持久化）。
  bool _coverHintHidden = false;

  /// 条件提示卡本次会话内是否被手动关闭（不持久化：提示消失后仍应提醒）。
  bool _backupHintDismissed = false;
  bool _recycleHintDismissed = false;

  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    reload();
  }

  /// 全量刷新：账本 → 汇总 → 本月日分组 → 预算 → 回收站计数 → 两个开关。
  ///
  /// 记一笔保存/编辑/删除后由调用方（外壳 FAB 或本页 push）重新调用，保证
  /// 今日/本月/结余/流水/预算同时刷新（WP-12 已修的缺陷，保持）。
  Future<void> reload() async {
    try {
      final info = await ensureDb();
      final now = DateTime.now();
      final windows = LocalWindows(now, info.monthStart);
      final summary = await homeSummaryWindow(
        bookId: info.bookId,
        dayStartMs: windows.day.startMs,
        dayEndMs: windows.day.endMs,
        monthStartMs: windows.month.startMs,
        monthEndMs: windows.month.endMs,
      );
      final monthLocal = windows.month.startLocal;
      final month = await dayGroupsWindow(
        bookId: info.bookId,
        startMs: windows.month.startMs,
        endMs: windows.month.endMs,
        year: monthLocal.year,
        month: monthLocal.month,
        utcOffsetMs: now.timeZoneOffset.inMilliseconds,
      );
      final budgets = await listBudgetsWindow(
        bookId: info.bookId,
        monthStartMs: windows.month.startMs,
        monthEndMs: windows.month.endMs,
        monthText: CalendarWindows.monthLabel(windows.month),
      );
      final recycle = await listRecycle(bookId: info.bookId);
      final backup = await getConfig(key: _autoBackupKey);
      final coverHint = await getConfig(key: _coverHintKey);
      if (!mounted) return;
      setState(() {
        _summary = summary;
        _month = month;
        _budgets = budgets;
        _recycleCount = recycle.details.length;
        _autoBackup = backup == '1';
        _coverHintHidden = coverHint == '1';
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _summary = null;
        _month = null;
        _budgets = null;
        _loading = false;
      });
    }
  }

  /// 进记一笔（新建 / 编辑）：返回 true（保存或删除过）则刷新本页。
  Future<void> _openCreate([int? editId]) async {
    final saved = await Navigator.of(context)
        .pushNamed('/create', arguments: editId);
    if (saved == true && mounted) await reload();
  }

  /// push 子页；返回后刷新（子页可能改了明细/账户/预算）。
  Future<void> _open(String route) async {
    await Navigator.of(context).pushNamed(route);
    if (mounted) await reload();
  }

  /// 关闭封面提示胶囊（持久化：`home_cover_hint_hidden=1`）。
  Future<void> _hideCoverHint() async {
    setState(() => _coverHintHidden = true);
    try {
      await setConfig(key: _coverHintKey, value: '1');
    } catch (_) {
      // 配置写入失败不影响交互（下次启动会再提示一次）。
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final summary = _summary;
    if (_error != null) return _errorView(s);
    if (_loading || summary == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return RefreshIndicator(
      onRefresh: reload,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s8,
          Tokens.s8,
          Tokens.s8,
          Tokens.s32,
        ),
        children: <Widget>[
          // ① 封面卡
          _coverBlock(s, summary),
          const SizedBox(height: Tokens.s12),
          // ② 条件提示卡
          ..._hintBlocks(s),
          // ③ 今日卡
          //    原版只有一个「今天」日期头：今天有流水时它由日分组卡承担，
          //    今天没流水时才单独显示一条 0/0 的日期头（否则会出现两个 11-29 周日，实测踩坑）。
          if (!_hasTodayGroup) _todayCard(s, summary),
          const SizedBox(height: Tokens.s12),
          // ④ 流水区（日分组卡 / 空态 + 更多明细）
          ..._flowBlocks(s),
          // ⑤ 预算卡组
          ..._budgetBlocks(s, summary),
          // ⑥ 快捷入口条
          _quickEntryBar(s),
          // 底部留白：避免「记一笔」FAB 压住快捷入口（56 + 16）
          const SizedBox(height: Tokens.fabSize + Tokens.s16),
        ],
      ),
    );
  }

  /// 加载失败 / 数据库异常视图。
  Widget _errorView(RstarStrings s) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
        const SizedBox(height: Tokens.s12),
        FilledButton(onPressed: reload, child: Text(s.retry)),
      ],
    ),
  );

  // ==========================================================================
  // ① 封面卡
  // ==========================================================================

  Widget _coverBlock(RstarStrings s, HomeSummary summary) {
    // 本月结余 = 收入 − 支出（bridge 未提供该字段，Dart 侧整型相减）
    final balance = summary.monthIncomeCents - summary.monthExpenseCents;
    return SizedBox(
      height: Tokens.coverHeight,
      child: Stack(
        children: <Widget>[
          CoverCard(
            balanceCents: balance,
            incomeCents: summary.monthIncomeCents,
            expenseCents: summary.monthExpenseCents,
            balanceLabel: s.monthBalance,
            incomeLabel: s.monthIncome,
            expenseLabel: s.monthExpense,
            onTap: kShowUnfinishedEntries
                ? () => _open('/home-settings')
                : null,
          ),
          if (!_coverHintHidden && kShowUnfinishedEntries)
            Positioned.fill(
              child: Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(
                    left: Tokens.s16,
                    right: Tokens.s12,
                  ),
                  child: _CoverHintChip(
                    label: s.coverHint,
                    closeTooltip: s.close,
                    onOpen: () => _open('/home-settings'),
                    onClose: _hideCoverHint,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ==========================================================================
  // ② 条件提示卡（回收站有内容 / 未开启自动备份；出现即整宽一行）
  //
  // 「按需出现」：空账本不提示备份（原版 02-home-empty 截图即无此卡，空态位置
  // 必须与其一致），有流水后才提醒；回收站非空才提示。
  // ==========================================================================

  List<Widget> _hintBlocks(RstarStrings s) {
    final hasBills = _month?.days.isNotEmpty ?? false;
    final blocks = <Widget>[];
    if (_recycleCount > 0 && !_recycleHintDismissed) {
      blocks
        ..add(
          _HintCard(
            icon: Icons.delete_outline,
            message: s.recycleHasItems(_recycleCount),
            onTap: () => _open('/recycle'),
            onClose: () => setState(() => _recycleHintDismissed = true),
          ),
        )
        ..add(const SizedBox(height: Tokens.s12));
    }
    if (hasBills && !_autoBackup && !_backupHintDismissed) {
      blocks
        ..add(
          _HintCard(
            icon: Icons.cloud_off_outlined,
            message: s.backupNotEnabled,
            onTap: () => _open('/backup'),
            onClose: () => setState(() => _backupHintDismissed = true),
          ),
        )
        ..add(const SizedBox(height: Tokens.s12));
    }
    return blocks;
  }

  // ==========================================================================
  // ③ 今日卡
  // ==========================================================================

  Widget _todayCard(RstarStrings s, HomeSummary summary) {
    final now = DateTime.now();
    final theme = Theme.of(context);
    final dateLabel =
        '${dayHeaderText(now.month, now.day)} ${s.weekday(now.weekday - 1)}';
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      onTap: () => _open('/list'),
      child: SizedBox(
        height: _todayCardHeight,
        child: Row(
          children: <Widget>[
            Icon(
              Icons.calendar_month_outlined,
              size: Tokens.iconMd,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: Tokens.s8),
            Expanded(
              child: Text(
                dateLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium,
              ),
            ),
            _TodayTotal(
              label: s.incomeShort,
              cents: summary.todayIncomeCents,
              kind: MoneyKind.income,
            ),
            const SizedBox(width: Tokens.s12),
            _TodayTotal(
              label: s.expenseShort,
              cents: summary.todayExpenseCents,
              kind: MoneyKind.expense,
            ),
          ],
        ),
      ),
    );
  }

  // ==========================================================================
  // ④ 流水区
  // ==========================================================================

  /// 今天是否已有日分组：有则今日日期头由该分组卡承担（原版只有一个「今天」头）。
  bool get _hasTodayGroup {
    final days = _month?.days;
    if (days == null || days.isEmpty) return false;
    final first = days.first;
    final now = DateTime.now();
    return first.year.toInt() == now.year &&
        first.month.toInt() == now.month &&
        first.day.toInt() == now.day;
  }

  List<Widget> _flowBlocks(RstarStrings s) {
    final days = _month?.days ?? const <DayGroupDto>[];
    if (days.isEmpty) {
      return <Widget>[
        AppCard(
          padding: EdgeInsets.zero,
          child: SizedBox(
            height: _emptyFlowHeight,
            child: EmptyState(message: s.emptyHome),
          ),
        ),
        const SizedBox(height: Tokens.s12),
      ];
    }
    final shown = days.take(_maxDayGroups).toList();
    return <Widget>[
      for (final group in shown) ...<Widget>[
        _dayCard(group, s),
        const SizedBox(height: Tokens.s12),
      ],
      _footerLink(s.moreDetails, () => _open('/list')),
      const SizedBox(height: Tokens.s12),
    ];
  }

  /// 单个日分组卡（日期头 + 明细行；日期头点击进本月明细）。
  Widget _dayCard(DayGroupDto group, RstarStrings s) {
    return DayGroupCard(
      dateLabel:
          '${dayHeaderText(group.month, group.day)} '
          '${s.weekday(group.weekdayIndex)}',
      incomeCents: group.incomeCents,
      expenseCents: group.expenseCents,
      onHeaderTap: () => _open('/list'),
      children: <Widget>[
        for (final detail in group.rows) _detailRow(detail, s),
      ],
    );
  }

  /// 明细行：圆标 + 分类名 + 金额；副行「时间 · 商家 · 备注 · 账户」。
  Widget _detailRow(DetailDto detail, RstarStrings s) {
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };
    final meta = <String>[localHhmm(detail.timeMs)];
    if (detail.shopName.isNotEmpty) meta.add(detail.shopName);
    if (detail.remark.isNotEmpty) meta.add(detail.remark);
    if (detail.accountName.isNotEmpty) meta.add(accountText(detail));
    final marks = <String>[
      if (detail.bxState == 1) s.bxPending,
      if (detail.detailType != 0 && detail.detailType != 1)
        detailTypeName(detail.detailType, s),
    ];
    final colorId = detail.categoryId != 0 ? detail.categoryId : detail.groupId;
    return DetailRow(
      avatar: CategoryAvatar(
        icon: _detailIcons[colorId.abs() % _detailIcons.length],
        color: Tokens.categoryColor(colorId),
        size: Tokens.avatarMd,
      ),
      title: detail.categoryName.isEmpty
          ? s.uncategorized
          : detail.categoryName,
      subtitle: meta.join(' · '),
      marks: marks,
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      onTap: detailEditable(detail.detailType)
          ? () => _openCreate(detail.id)
          : null,
    );
  }

  // ==========================================================================
  // ⑤ 预算卡组
  // ==========================================================================

  List<Widget> _budgetBlocks(RstarStrings s, HomeSummary summary) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rows = _budgets?.rows ?? const <BudgetRowDto>[];
    // RP-32：已支出由 Rust 对明细聚合一次；无总预算时不把分类预算相加。
    final page = _budgets;
    final total = page?.totalLimitCents.toInt() ?? 0;
    final spent = page?.monthSpentCents.toInt() ?? 0;
    final hasTotal = page?.hasTotalBudget ?? false;
    final remaining = total - spent;

    if (rows.isEmpty) {
      return <Widget>[
        AppCard(
          onTap: () => _open('/budgets'),
          child: Row(
            children: <Widget>[
              CategoryAvatar(
                icon: Icons.savings_outlined,
                color: scheme.primary,
                size: Tokens.avatarMd,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Text(s.monthBudget, style: theme.textTheme.titleMedium),
              ),
              Text(
                s.noBudget,
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s12),
        _footerLink(s.moreBudgets, () => _open('/budgets')),
        const SizedBox(height: Tokens.s12),
      ];
    }

    if (!hasTotal) {
      return <Widget>[
        AppCard(
          onTap: () => _open('/budgets'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  CategoryAvatar(
                    icon: Icons.savings_outlined,
                    color: scheme.primary,
                    size: Tokens.avatarMd,
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Text(
                      s.monthBudget,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  MoneyText(spent, size: MoneySize.title),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              Text(
                s.noTotalBudgetHint,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s12),
        _footerLink(s.moreBudgets, () => _open('/budgets')),
        const SizedBox(height: Tokens.s12),
      ];
    }

    // 「今天」刻度位置 = 本月已过时间占比（仅展示用浮点，金额仍是 int 分）
    final span = summary.monthEndMs - summary.monthStartMs;
    final elapsed = span <= 0
        ? 0.0
        : ((DateTime.now().millisecondsSinceEpoch - summary.monthStartMs) /
                  span)
              .clamp(0.0, 1.0);
    // 剩余日均 = 剩余 / 本账单月剩余天数（含今天；至少 1 天，整数除法）
    final endLocal = DateTime.fromMillisecondsSinceEpoch(summary.monthEndMs);
    final now = DateTime.now();
    var daysLeft = endLocal
        .difference(DateTime(now.year, now.month, now.day))
        .inDays;
    if (daysLeft <= 0) daysLeft = 1;
    final perDay = remaining ~/ daysLeft;

    return <Widget>[
      AppCard(
        onTap: () => _open('/budgets'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                CategoryAvatar(
                  icon: Icons.savings_outlined,
                  color: scheme.primary,
                  size: Tokens.avatarMd,
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Text(
                    s.monthBudget,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                Text(
                  s.budgetRemaining,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: Tokens.s4),
                MoneyText(
                  remaining,
                  size: MoneySize.title,
                  kind: remaining < 0 ? MoneyKind.expense : MoneyKind.neutral,
                ),
              ],
            ),
            const SizedBox(height: Tokens.s12),
            BudgetProgressBar(
              usedCents: spent,
              totalCents: total,
              markerLabel: s.todayMarker,
              markerRatio: elapsed,
            ),
            const SizedBox(height: Tokens.s4),
            Row(
              children: <Widget>[
                // 已用 / 总额（与旧 UI `0.00 / 2,000.00` 同格式）
                MoneyText(spent, size: MoneySize.label),
                Text(
                  ' / ',
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                MoneyText(total, size: MoneySize.label),
                const Spacer(),
                Text(
                  '${s.budgetRemainingPerDay} ',
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                MoneyText(perDay, size: MoneySize.label),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: Tokens.s12),
      _footerLink(s.moreBudgets, () => _open('/budgets')),
      const SizedBox(height: Tokens.s12),
    ];
  }

  // ==========================================================================
  // ⑥ 快捷入口条
  // ==========================================================================

  Widget _quickEntryBar(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final entries = <(IconData, String, String)>[
      (Icons.receipt_long_outlined, s.entryDetails, '/list'),
      (Icons.pie_chart_outline, s.entryCharts, '/charts'),
      (Icons.account_balance_wallet_outlined, s.entryAccounts, '/accounts'),
      (Icons.category_outlined, s.entryCategories, '/categories'),
      (Icons.menu_book_outlined, s.entryBooks, '/books'),
    ];
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      child: Row(
        children: <Widget>[
          for (final (icon, label, route) in entries)
            Expanded(
              child: InkWell(
                onTap: () => _open(route),
                borderRadius: Tokens.br12,
                child: SizedBox(
                  height: _quickEntryHeight,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      Icon(icon, size: Tokens.iconMd, color: scheme.primary),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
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

  // ==========================================================================
  // 公共小件
  // ==========================================================================

  /// 区块末尾的「更多 xxx ›」整宽行（原版为独立小卡）。
  Widget _footerLink(String label, VoidCallback onTap) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
      onTap: onTap,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: Tokens.s4),
          Icon(
            Icons.chevron_right,
            size: Tokens.iconSm,
            color: scheme.onSurfaceVariant,
          ),
        ],
      ),
    );
  }
}

/// 封面右下方的提示胶囊（可点击进首页设置、可关闭）。
class _CoverHintChip extends StatelessWidget {
  const _CoverHintChip({
    required this.label,
    required this.closeTooltip,
    required this.onOpen,
    required this.onClose,
  });

  final String label;
  final String closeTooltip;
  final VoidCallback onOpen;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHighest,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.only(left: Tokens.s12, right: Tokens.s4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              IconButton(
                onPressed: onClose,
                icon: const Icon(Icons.close),
                iconSize: Tokens.iconSm,
                tooltip: closeTooltip,
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 条件提示卡（图标 + 文案 + 关闭 ✕；整行可点进入对应页）。
class _HintCard extends StatelessWidget {
  const _HintCard({
    required this.icon,
    required this.message,
    required this.onTap,
    required this.onClose,
  });

  final IconData icon;
  final String message;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      variant: AppCardVariant.outlined,
      padding: const EdgeInsets.only(left: Tokens.s16, top: Tokens.s4),
      onTap: onTap,
      child: Row(
        children: <Widget>[
          Icon(icon, size: Tokens.iconMd, color: scheme.primary),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          IconButton(
            onPressed: onClose,
            icon: const Icon(Icons.close),
            iconSize: Tokens.iconSm,
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}

/// 今日卡内的「收 / 支」合计小件（标签与金额同语义色）。
class _TodayTotal extends StatelessWidget {
  const _TodayTotal({
    required this.label,
    required this.cents,
    required this.kind,
  });

  final String label;
  final int cents;
  final MoneyKind kind;

  @override
  Widget build(BuildContext context) {
    final color = kind == MoneyKind.income
        ? Tokens.incomeOf(context)
        : Tokens.expenseOf(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: color,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: Tokens.s4),
        MoneyText(cents, kind: kind, size: MoneySize.label),
      ],
    );
  }
}
