// 账户 Tab（WP-20 重做）：净资产卡（眼睛隐藏全部金额）+ 按 kind 归并的分组卡 + 账户新建/编辑 Sheet。
//
// 规格：`docs/ui-spec/06-spec-account-report.md` §1；对照 `build-cache/orig-ui/23-tab-account.*`
// （bounds 以 .txt 为准，密度 2.75px/dp）。
//
// 数据口径（金额一律 i64 分，无浮点）：
// - 账户列表与净资产合计来自 bridge `list_accounts_full`：Rust 只合计 `include_in_net` 账户；
// - 总资产 / 总负债由 Dart 把 `include_in_net` 账户按余额正负拆分：资产 = 正余额之和、
//   负债 = |负余额| 之和，二者之差恒等于 `netTotalCents`（不重算业务口径，只做拆分展示）；
// - 组内合计 = 该组全部账户余额之和（含「不计入净资产」账户），故各组之和可能 ≠ 净资产；
// - 信用卡行副标题显示「已用 / 额度」（额度为 0 视为未设置；还款日 bridge 未提供 → 见报告）。
//
// 交互（外壳契约不变）：
// - [AccountsPageState.openCreate] 供外壳顶栏 ⊕ 调用（弹新建账户 Sheet）；
// - [AccountsPageState.reload] 供外壳切 Tab / 子页返回后刷新；
// - 眼睛状态持久化到 configs 键 `hide_amount`（"1" = 隐藏），折叠状态持久化到
//   `account_collapsed_kinds`（逗号分隔分组下标）。
library;

import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/key_pad.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 账户分组数（现金 / 储蓄 / 信用 / 投资 / 借贷 / 其他，规格 §1）。
const int _groupCount = 6;

/// 分组卡之间的块间距（规格：卡片间距 12dp）。
const double _groupGap = Tokens.s12;

/// 隐藏金额的占位文本（眼睛开启后所有金额统一显示）。
const String _maskedAmount = '****';

/// 账户 kind → 分组下标（0现金/1储蓄卡/2信用卡/3净资产/4投资/5储值卡/6虚拟/7借款负债）。
///
/// 归并口径见规格 §1：净资产账户 / 储值卡 / 虚拟账户统一进「其他」。
int _groupOfKind(int kind) => switch (kind) {
  0 => 0,
  1 => 1,
  2 => 2,
  4 => 3,
  7 => 4,
  _ => 5,
};

/// 账户 kind → 账户行图标（圆标底色取 [Tokens.categoryColor]）。
IconData _kindIcon(int kind) => switch (kind) {
  0 => Icons.payments_outlined,
  1 => Icons.account_balance_outlined,
  2 => Icons.credit_card,
  3 => Icons.savings,
  4 => Icons.trending_up,
  5 => Icons.card_giftcard,
  6 => Icons.smartphone,
  _ => Icons.money_off,
};

/// 账户 Tab 页面。
///
/// [embedded] 为 true 时（外壳「账户」Tab）不自带 Scaffold / AppBar：
/// 顶栏（☰ / 账户▾ / ⊕ / ◔）与 FAB 归外壳所有，本页只渲染内容。
class AccountsPage extends StatefulWidget {
  /// 创建账户页。
  const AccountsPage({super.key, this.embedded = false});

  /// 是否嵌入外壳（无 Scaffold / AppBar / 自带 FAB）。
  final bool embedded;

  @override
  State<AccountsPage> createState() => AccountsPageState();
}

/// 账户页状态（公开：外壳经 GlobalKey 调用 [reload] / [openCreate]）。
class AccountsPageState extends State<AccountsPage> {
  /// 隐藏金额开关的 configs 键（原版同名字段 `hide_amount`）。
  static const String _hideAmountKey = 'hide_amount';

  /// 折叠分组集合的 configs 键（逗号分隔分组下标）。
  static const String _collapsedKey = 'account_collapsed_kinds';

  /// 新建/编辑表单里信用卡类型常量（额度字段仅该类型显示）。
  static const int _kindCreditCard = 2;

  /// 账本信息（open_db 幂等返回）。
  AppInfo? _info;

  /// 账户列表 + 净资产合计（bridge 一次取全）。
  AccountsPageDto? _page;

  /// 是否隐藏全部金额（眼睛）。
  bool _hideAmount = false;

  /// 已折叠的分组下标。
  final Set<int> _collapsed = <int>{};

  String? _error;

  @override
  void initState() {
    super.initState();
    reload();
  }

  /// 全量刷新：open_db → list_accounts_full + 读取眼睛/折叠状态。
  Future<void> reload() async {
    try {
      final info = await ensureDb();
      final page = await listAccountsFull(bookId: info.bookId);
      final hide = await getConfig(key: _hideAmountKey);
      final collapsed = await getConfig(key: _collapsedKey);
      if (!mounted) return;
      setState(() {
        _info = info;
        _page = page;
        _hideAmount = hide == '1';
        _collapsed
          ..clear()
          ..addAll(_parseCollapsed(collapsed));
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _page = null;
      });
    }
  }

  /// configs 里的折叠集合（逗号分隔；非法项忽略）。
  Set<int> _parseCollapsed(String raw) {
    final out = <int>{};
    for (final part in raw.split(',')) {
      final v = int.tryParse(part.trim());
      if (v != null && v >= 0 && v < _groupCount) out.add(v);
    }
    return out;
  }

  /// 切换眼睛：本地立即生效 + 持久化（失败不打扰用户，下次进入仍以 configs 为准）。
  Future<void> _toggleHide() async {
    final next = !_hideAmount;
    setState(() => _hideAmount = next);
    try {
      await setConfig(key: _hideAmountKey, value: next ? '1' : '0');
    } catch (_) {
      // 忽略：仅是展示偏好，写失败不影响本页金额隐藏
    }
  }

  /// 折叠 / 展开某分组（状态持久化到 configs）。
  Future<void> _toggleGroup(int index) async {
    setState(() {
      if (!_collapsed.remove(index)) _collapsed.add(index);
    });
    try {
      await setConfig(key: _collapsedKey, value: _collapsed.join(','));
    } catch (_) {
      // 忽略：折叠状态属展示偏好
    }
  }

  /// 顶栏「⊕ 新增账户」入口（外壳调用；等同页内新建）。
  Future<void> openCreate() => _openForm();

  /// 打开新建/编辑 Sheet（[edit] 为 null = 新建）；保存成功返回 true 后重载。
  Future<void> _openForm([AccountRowDto? edit]) async {
    final info = _info;
    if (info == null) return;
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
      builder: (_) => _AccountFormSheet(bookId: info.bookId, edit: edit),
    );
    if (saved == true && mounted) await reload();
  }

  /// 总资产 / 总负债拆分（只拆 `include_in_net` 账户，二者之差 = 净资产）。
  (int, int) _assetSplit(AccountsPageDto page) {
    var assets = 0;
    var liabilities = 0;
    for (final a in page.accounts) {
      if (!a.includeInNet) continue;
      final balance = a.balanceCents;
      if (balance > 0) {
        assets += balance;
      } else if (balance < 0) {
        liabilities += -balance;
      }
    }
    return (assets, liabilities);
  }

  /// 按分组下标归并账户（空组不产出）。
  List<_AccountGroup> _groups(AccountsPageDto page) {
    final buckets = List<List<AccountRowDto>>.generate(
      _groupCount,
      (_) => <AccountRowDto>[],
    );
    for (final a in page.accounts) {
      buckets[_groupOfKind(a.kind)].add(a);
    }
    return <_AccountGroup>[
      for (var i = 0; i < _groupCount; i++)
        if (buckets[i].isNotEmpty)
          _AccountGroup(
            index: i,
            accounts: buckets[i],
            totalCents: buckets[i].fold<int>(0, (sum, a) => sum + a.balanceCents),
          ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final page = _page;
    final body = _error != null
        ? _errorBody(s)
        : page == null
        ? const Center(child: CircularProgressIndicator())
        : RefreshIndicator(
            onRefresh: reload,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s8,
                vertical: Tokens.s8,
              ),
              children: <Widget>[
                _netCard(page, s),
                SizedBox(height: _groupGap),
                ..._groupCards(page, s),
                if (page.accounts.isEmpty)
                  EmptyState(
                    message: s.emptyAccounts,
                    illustration: Icon(
                      Icons.account_balance_wallet_outlined,
                      size: Tokens.iconEmpty,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ),
                // FAB 抬升，避免遮住最后一行
                const SizedBox(height: Tokens.s32 * 2),
              ],
            ),
          );
    if (widget.embedded) return body;
    return Scaffold(
      appBar: AppBar(title: Text(s.entryAccounts)),
      body: body,
      floatingActionButton: FloatingActionButton(
        onPressed: () => _openForm(),
        tooltip: s.newAccount,
        child: const Icon(Icons.add),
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
          FilledButton(onPressed: reload, child: Text(s.retry)),
        ],
      ),
    ),
  );

  /// 净资产卡（133dp 渐变卡：净资产大字 + 总资产 / 总负债 + 眼睛）。
  Widget _netCard(AccountsPageDto page, RstarStrings s) {
    final split = _assetSplit(page);
    return _NetAssetCard(
      netCents: page.netTotalCents,
      assetsCents: split.$1,
      liabilitiesCents: split.$2,
      hidden: _hideAmount,
      onToggleHide: _toggleHide,
    );
  }

  /// 分组卡列表（每组一张卡：组头 56dp + 账户行 56dp，行间 1dp 分割线）。
  List<Widget> _groupCards(AccountsPageDto page, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final groups = _groups(page);
    final cards = <Widget>[];
    for (var g = 0; g < groups.length; g++) {
      final group = groups[g];
      final collapsed = _collapsed.contains(group.index);
      cards.add(
        AppCard(
          padding: EdgeInsets.zero,
          margin: EdgeInsets.only(bottom: g == groups.length - 1 ? 0 : _groupGap),
          child: Column(
            children: <Widget>[
              _groupHeader(group, collapsed, s),
              if (!collapsed)
                for (var i = 0; i < group.accounts.length; i++) ...<Widget>[
                  if (i > 0)
                    Divider(
                      height: Tokens.dividerThickness,
                      thickness: Tokens.dividerThickness,
                      indent: Tokens.s16,
                      endIndent: Tokens.s16,
                      color: scheme.outlineVariant,
                    ),
                  _accountRow(group.accounts[i], s),
                ],
            ],
          ),
        ),
      );
    }
    return cards;
  }

  /// 组头：组名 + 组内合计 + 折叠箭头（整行可点）。
  Widget _groupHeader(_AccountGroup group, bool collapsed, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => _toggleGroup(group.index),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.accountGroupName(group.index),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                if (_hideAmount)
                  Text(
                    _maskedAmount,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  )
                else
                  MoneyText(
                    group.totalCents,
                    kind: group.totalCents < 0
                        ? MoneyKind.expense
                        : MoneyKind.neutral,
                    size: MoneySize.body,
                  ),
                const SizedBox(width: Tokens.s8),
                AnimatedRotation(
                  turns: collapsed ? -0.25 : 0,
                  duration: Tokens.chipDuration,
                  curve: Tokens.chipCurve,
                  child: Icon(
                    Icons.expand_more,
                    size: Tokens.iconMd,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 账户行：图标 / 名称 + 类型说明 / 余额（信用与借贷为负时红色）。
  Widget _accountRow(AccountRowDto a, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final kind = a.kind;
    final subtitle = kind == _kindCreditCard
        ? _creditSubtitle(a, s)
        : s.accountKindName(kind);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => _openForm(a),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                CategoryAvatar(
                  icon: _kindIcon(kind),
                  color: Tokens.categoryColor(kind),
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        a.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                if (_hideAmount)
                  Text(
                    _maskedAmount,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  )
                else
                  MoneyText(
                    a.balanceCents,
                    kind: a.balanceCents < 0
                        ? MoneyKind.expense
                        : MoneyKind.neutral,
                    size: MoneySize.body,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 信用卡副标题「已用 x / 额度 y」（隐藏金额时数字同样打码）。
  String _creditSubtitle(AccountRowDto a, RstarStrings s) {
    final used = a.balanceCents < 0 ? -a.balanceCents : 0;
    final usedText = _hideAmount ? _maskedAmount : formatMoney(used);
    final limitText = _hideAmount ? _maskedAmount : formatMoney(a.limitCents);
    return '${s.creditUsed} $usedText / ${s.creditLimit} $limitText';
  }
}

/// 一个账户分组（下标 + 账户行 + 组内合计）。
class _AccountGroup {
  const _AccountGroup({
    required this.index,
    required this.accounts,
    required this.totalCents,
  });

  /// 分组下标（0~5，文案经 `s.accountGroupName`）。
  final int index;

  /// 组内账户（bridge 排序：sort, id）。
  final List<AccountRowDto> accounts;

  /// 组内余额合计（分；含「不计入净资产」账户）。
  final int totalCents;
}

/// 净资产卡：133dp 渐变卡 + 44sp 净资产 + 左右分列的总资产 / 总负债 + 右上眼睛。
class _NetAssetCard extends StatelessWidget {
  const _NetAssetCard({
    required this.netCents,
    required this.assetsCents,
    required this.liabilitiesCents,
    required this.hidden,
    required this.onToggleHide,
  });

  /// 净资产（分，bridge 口径）。
  final int netCents;

  /// 总资产（分，正余额之和）。
  final int assetsCents;

  /// 总负债（分，|负余额| 之和）。
  final int liabilitiesCents;

  /// 是否隐藏金额。
  final bool hidden;

  /// 眼睛点击回调。
  final VoidCallback onToggleHide;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final labelStyle = TextStyle(
      fontSize: Tokens.fontLabel,
      color: Tokens.coverLabel,
    );
    final bigStyle = TextStyle(
      fontSize: Tokens.fontDisplay,
      fontWeight: FontWeight.w600,
      height: Tokens.lineTight,
      letterSpacing: Tokens.letterTight,
      color: Tokens.onCover,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    return SizedBox(
      height: Tokens.coverHeight,
      child: AppCard(
        // 上内边距 24dp：原版 23-tab-account 的净资产标签距卡顶约 36dp（实测
        // [66,408] 相对卡顶 [22,309]），这里用 24dp 折中，避免 133dp 卡内溢出。
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s24,
          Tokens.s16,
          Tokens.s16,
        ),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Tokens.coverGradientStart,
            Tokens.coverGradientEnd,
          ],
        ),
        child: Stack(
          children: <Widget>[
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(s.netAssets, style: labelStyle),
                const SizedBox(height: Tokens.s4),
                if (hidden)
                  Text(_maskedAmount, maxLines: 1, style: bigStyle)
                else
                  MoneyText(
                    netCents,
                    size: MoneySize.display,
                    color: Tokens.onCover,
                  ),
                const Spacer(),
                Row(
                  children: <Widget>[
                    _CoverTotal(
                      label: s.totalAssets,
                      cents: assetsCents,
                      hidden: hidden,
                    ),
                    const Spacer(),
                    _CoverTotal(
                      label: s.totalLiabilities,
                      cents: liabilitiesCents,
                      hidden: hidden,
                    ),
                  ],
                ),
              ],
            ),
            // 眼睛叠在右上角（不进 Column，避免 44dp 触控目标把 133dp 卡撑破）
            Positioned(
              right: 0,
              top: 0,
              child: SizedBox(
                width: Tokens.touchMin,
                height: Tokens.touchMin,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  tooltip: hidden ? s.showAmount : s.hideAmount,
                  onPressed: onToggleHide,
                  icon: Icon(
                    hidden
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: Tokens.iconLg,
                    color: Tokens.onCover,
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

/// 封面卡底部的小合计（标签 + 金额，恒白色；隐藏时打码）。
class _CoverTotal extends StatelessWidget {
  const _CoverTotal({
    required this.label,
    required this.cents,
    required this.hidden,
  });

  final String label;
  final int cents;
  final bool hidden;

  @override
  Widget build(BuildContext context) {
    final labelStyle = TextStyle(
      fontSize: Tokens.fontLabel,
      color: Tokens.coverLabel,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(label, style: labelStyle),
        const SizedBox(width: Tokens.s4),
        if (hidden)
          Text(
            _maskedAmount,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              fontWeight: FontWeight.w600,
              color: Tokens.onCover,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          )
        else
          MoneyText(cents, size: MoneySize.label, color: Tokens.onCover),
      ],
    );
  }
}

/// 新建 / 编辑账户表单（底部 Sheet，外观与记一笔页同一套组件：
/// AppCard 分组 + PillTabs 类型选择 + KeyPad 金额键盘 + PickerSheet 外壳）。
class _AccountFormSheet extends StatefulWidget {
  const _AccountFormSheet({required this.bookId, this.edit});

  final int bookId;

  /// 编辑目标（null = 新建）。
  final AccountRowDto? edit;

  @override
  State<_AccountFormSheet> createState() => _AccountFormSheetState();
}

class _AccountFormSheetState extends State<_AccountFormSheet> {
  final TextEditingController _name = TextEditingController();
  final AmountInput _balance = AmountInput();
  final AmountInput _limit = AmountInput();
  int _kind = 0;
  bool _includeInNet = true;
  bool _saving = false;

  /// 键盘当前编辑的金额字段：0 = 初始余额，1 = 信用额度。
  int _activeField = 0;

  bool get _isEdit => widget.edit != null;

  /// 初始余额仅新建可填（编辑时余额由明细驱动）。
  bool get _canEditBalance => !_isEdit;

  /// 信用额度仅信用卡类型可填。
  bool get _canEditLimit => _kind == AccountsPageState._kindCreditCard;

  /// 本表单是否有可编辑金额（决定是否显示键盘）。
  bool get _hasAmountEditor => _canEditBalance || _canEditLimit;

  AmountInput get _activeInput => _activeField == 0 ? _balance : _limit;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    if (e != null) {
      _name.text = e.name;
      _kind = e.kind;
      _includeInNet = e.includeInNet;
      if (e.limitCents > 0) prefillCents(_limit, e.limitCents);
      _activeField = 1;
    }
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// 额度取值：仅信用卡且 > 0 时上传（其余传 0 = 未设置，bridge 侧同样兜底）。
  int get _limitCents => _canEditLimit ? _limit.cents : 0;

  /// 切换账户类型：非信用卡时把键盘焦点收回初始余额。
  void _selectKind(int kind) => setState(() {
    _kind = kind;
    if (!_canEditLimit) _activeField = 0;
  });

  void _pushDigit(int d) {
    if (_activeInput.pushDigit(d)) setState(() {});
  }

  void _pushDot() {
    if (_activeInput.pushDot()) setState(() {});
  }

  void _pushBackspace() {
    if (_activeInput.pushBackspace()) setState(() {});
  }

  /// 保存：新建走 insert_account（含初始余额），编辑走 update_account（不改余额）。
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
      if (e != null) {
        await updateAccount(
          id: e.id,
          name: name,
          kind: _kind,
          limitCents: _limitCents,
          includeInNet: _includeInNet,
        );
      } else {
        await insertAccount(
          bookId: widget.bookId,
          name: name,
          kind: _kind,
          initialBalanceCents: _balance.cents,
          limitCents: _limitCents,
          includeInNet: _includeInNet,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('${s.msgSaveFailed}: $err');
    }
  }

  /// 删除（仅编辑态；确认弹窗 → 软删 → 关 Sheet → 由上层重载）。
  Future<void> _delete() async {
    final s = stringsOf(context);
    final e = widget.edit;
    if (e == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.deleteAccount),
        content: Text(s.msgDeleteAccountConfirm),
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
    if (confirmed != true) return;
    try {
      await softDeleteAccount(id: e.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      _toast('${s.msgDeleteFailed}: $err');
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
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return PickerSheet(
      title: _isEdit ? s.editAccount : s.newAccount,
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
            SectionHeader(
              s.accountKind,
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s16,
                Tokens.s4,
                Tokens.s8,
              ),
            ),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[
                  for (var k = 0; k < 8; k++) s.accountKindName(k),
                ],
                selectedIndex: _kind,
                onChanged: _selectKind,
              ),
            ),
            if (_hasAmountEditor) ...<Widget>[
              // 金额行的标签在行内（初始余额 / 信用额度），不再重复分组标题
              const SizedBox(height: Tokens.s16),
              AppCard(
                padding: EdgeInsets.zero,
                child: Column(
                  children: <Widget>[
                    if (_canEditBalance) _amountRow(0, s.initialBalance, s),
                    if (_canEditBalance && _canEditLimit)
                      Divider(
                        height: Tokens.dividerThickness,
                        thickness: Tokens.dividerThickness,
                        indent: Tokens.s16,
                        endIndent: Tokens.s16,
                        color: scheme.outlineVariant,
                      ),
                    if (_canEditLimit) _amountRow(1, s.creditLimit, s),
                  ],
                ),
              ),
              const SizedBox(height: Tokens.s12),
              KeyPad(
                onDigit: _pushDigit,
                onDot: _pushDot,
                onBackspace: _pushBackspace,
                againLabel: s.keyAgain,
                saveLabel: s.save,
                enabled: !_saving,
                onSave: _saving ? null : _save,
              ),
            ] else ...<Widget>[
              // 编辑态且非信用卡：余额由明细驱动，只提示一句（无金额键盘）
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s4,
                  Tokens.s16,
                  Tokens.s4,
                  0,
                ),
                child: Text(
                  s.balanceByDetails,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
            const SizedBox(height: Tokens.s16),
            AppCard(
              padding: EdgeInsets.zero,
              child: SwitchListTile(
                title: Text(s.includeInNet),
                value: _includeInNet,
                onChanged: (value) => setState(() => _includeInNet = value),
              ),
            ),
            // 有键盘时保存走键盘右列；无键盘时补一个主按钮
            if (!_hasAmountEditor) ...<Widget>[
              const SizedBox(height: Tokens.s16),
              FilledButton(
                onPressed: _saving ? null : _save,
                child: Text(s.save),
              ),
            ],
            if (_isEdit) ...<Widget>[
              const SizedBox(height: Tokens.s16),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: _saving ? null : _delete,
                child: Text(s.deleteAccount),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 金额行（点击成为键盘目标；当前目标用主色强调）。
  Widget _amountRow(int index, String label, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final input = index == 0 ? _balance : _limit;
    final active = _activeField == index;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => setState(() => _activeField = index),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                Text(
                  input.isEmpty ? formatCents(0) : input.display,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: Tokens.fontTitle,
                    fontWeight: FontWeight.w600,
                    color: active ? scheme.primary : scheme.onSurface,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
                const SizedBox(width: Tokens.s4),
                Text(
                  s.yuan,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
