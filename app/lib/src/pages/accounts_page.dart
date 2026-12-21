// 账户 Tab（v5.2 / UI-06）：净资产 Hero（眼睛隐藏全部金额）+ 按 kind 归并的分组卡 + 账户新建/编辑 Sheet。
//
// 规格：`docs/ui-migration-v5/02-page-specs.md` §5；原版行为见
// `docs/ui-spec/06-spec-account-report.md` §1。
//
// 数据口径（金额一律 i64 分，无浮点）：
// - 账户列表与净资产合计来自 bridge `list_accounts_full`：Rust 只合计 `include_in_net` 账户；
// - 总资产 / 总负债由 Dart 把 `include_in_net` 账户按余额正负拆分：资产 = 正余额之和、
//   负债 = |负余额| 之和，二者之差恒等于 `netTotalCents`（不重算业务口径，只做拆分展示）；
// - 组内合计 = 该组全部账户余额之和（含「不计入净资产」账户），故各组之和可能 ≠ 净资产；
// - 信用卡行只在**真实额度 > 0** 时显示「已用 / 额度」；额度为 0 视为未设置，只显示类型，
//   不展示任何示例额度。账单日 / 还款日已由 bridge 提供，仅在 > 0 时追加到副行。
//
// 布局（v5.2 §2.2）：页面左右 16dp、顶部 12dp；摘要卡与首个分组、相邻分组均为
// 实测 12dp；折叠只影响行可见性，不改变净资产与组内合计。
//
// 交互（外壳契约不变）：
// - [AccountsPageState.openCreate] 供外壳顶栏 ⊕ 调用（弹新建账户 Sheet）；
// - [AccountsPageState.reload] 供外壳切 Tab / 子页返回后刷新；
// - 眼睛状态持久化到 configs 键 `hide_amount`（"1" = 隐藏），折叠状态持久化到
//   `account_collapsed_kinds`（逗号分隔分组下标）；
// - 数据加载通过 [AccountsPage.loadSnapshot] 注入点与展示层分离（测试用合成数据）。
//
// 资产报表：报表页的资产构成属于报表卡（本卡不改其文件）；本页只保证不伪造历史趋势。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/card_input.dart';
import '../design/components/category_avatar.dart';
import '../design/components/delayed_drag_start_listener.dart';
import '../design/components/empty_state.dart';
import '../design/components/key_pad.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// 账户分组数（现金 / 储蓄 / 信用 / 投资 / 借贷 / 其他，规格 §1）。
const int _groupCount = 6;

/// 分组卡之间的块间距（规格：卡片间距 12dp）。
const double _groupGap = Tokens.s12;

/// 信用卡类型常量（额度字段与年费规则仅该类型适用）。
const int kCreditCardKind = 2;

/// 新建/编辑表单里信用卡类型常量（内部别名）。
const int _kindCreditCard = kCreditCardKind;

/// 隐藏金额的占位文本（眼睛开启后所有金额统一显示；不改变行高与布局）。
const String _maskedAmount = '••••';

/// 与 [MoneyText] 同字号 / 行高 / 等宽数字的掩码文本。
///
/// 眼睛切换只换文本、不换排版：行高一致，Hero 与分组不会跳动。
Widget _maskText({
  required double fontSize,
  required Color color,
  TextAlign align = TextAlign.start,
}) => Text(
  _maskedAmount,
  maxLines: 1,
  textAlign: align,
  style: TextStyle(
    fontSize: fontSize,
    fontWeight: FontWeight.w600,
    height: Tokens.lineTight,
    color: color,
    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
  ),
);

/// 解析金额文本为分；空串/非法返回 null（允许负数，用于对账实际余额等有符号输入）。
int? _parseCentsText(String raw, {int decimals = 2}) =>
    tryParseAmountText(raw.trim(), decimals: decimals, allowNegative: true);

/// 三态可选字符串转换（A12）：有值传更新值，编辑态清空原非空值传 `clear=true`，否则保持不变。
(String?, bool) _triStateString(
  String currentRaw,
  String? oldRaw,
  bool isEdit,
) {
  final current = currentRaw.trim();
  if (current.isNotEmpty) return (current, false);
  if (isEdit && (oldRaw ?? '').trim().isNotEmpty) return (null, true);
  return (null, false);
}

/// 本地日历计算今天或未来 3 天内（含跨月及短月月末钳位）的信用卡账单日 / 还款日提醒。
///
/// 使用 UTC 纯日期做差值，避免夏令时切换造成 ±1 小时导致天数偏差。
String? creditTipForDate(
  List<AccountRowDto> accounts,
  DateTime now,
  RstarStrings s,
) {
  final today = DateTime.utc(now.year, now.month, now.day);
  final daysInMonth = DateTime.utc(now.year, now.month + 1, 0).day;
  final nextYear = now.month == 12 ? now.year + 1 : now.year;
  final nextMonth = now.month == 12 ? 1 : now.month + 1;
  final daysInNextMonth = DateTime.utc(nextYear, nextMonth + 1, 0).day;

  int clampDay(int dayOfMonth, int maxDays) =>
      dayOfMonth > maxDays ? maxDays : dayOfMonth;

  // 当天还款/账单（按当月天数钳位后的有效日）优先于未来 1..3 天提醒。
  for (final a in accounts) {
    if (a.kind != _kindCreditCard) continue;
    if (a.repayDate > 0 && clampDay(a.repayDate, daysInMonth) == now.day) {
      return s.creditRepayToday(a.name);
    }
    if (a.billingDate > 0 && clampDay(a.billingDate, daysInMonth) == now.day) {
      return s.creditBillToday(a.name);
    }
  }
  for (final a in accounts) {
    if (a.kind != _kindCreditCard || a.repayDate <= 0) continue;
    final repayDayThisMonth = clampDay(a.repayDate, daysInMonth);
    if (repayDayThisMonth > now.day) {
      final delta = DateTime.utc(
        now.year,
        now.month,
        repayDayThisMonth,
      ).difference(today).inDays;
      if (delta >= 1 && delta <= 3) return s.creditRepaySoon(a.name, delta);
    } else if (repayDayThisMonth < now.day) {
      final repayDayNextMonth = clampDay(a.repayDate, daysInNextMonth);
      final delta = DateTime.utc(
        nextYear,
        nextMonth,
        repayDayNextMonth,
      ).difference(today).inDays;
      if (delta >= 1 && delta <= 3) {
        return s.creditRepayNextMonthSoon(a.name, delta);
      }
    }
  }
  return null;
}

/// 打开对账实际余额输入对话框（自持控制器，非法输入保留原文并报红字）。
Future<int?> showAccountReconcileDialog(
  BuildContext context, {
  required AccountRowDto account,
}) {
  return showDialog<int>(
    context: context,
    builder: (_) => _ReconcileAccountDialog(account: account),
  );
}

/// 打开信用卡年费规则 Sheet（保存/删除后返回 true）。
///
/// 接入 [PickerSheet]（UI-22）：由统一弹层外壳负责 `viewInsets.bottom` IME
/// 避让、`ConstrainedBox(maxHeight: 0.9h)` 限高与 `SingleChildScrollView`，
/// 小屏 320dp / 2.0x 字号 / 弹起键盘时不再纵向溢出。
Future<bool> showCreditFeeSheet(
  BuildContext context,
  AccountRowDto account,
) async {
  final s = stringsOf(context);
  final saved = await PickerSheet.show<bool>(
    context: context,
    title: '${s.annualFee} · ${account.name}',
    child: _CreditFeeSheet(account: account),
  );
  return saved == true;
}

/// 对账实际余额对话框：由 State 管理 TextEditingController 生命周期与输入校验。
class _ReconcileAccountDialog extends StatefulWidget {
  const _ReconcileAccountDialog({required this.account});

  final AccountRowDto account;

  @override
  State<_ReconcileAccountDialog> createState() =>
      _ReconcileAccountDialogState();
}

class _ReconcileAccountDialogState extends State<_ReconcileAccountDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _error;
  bool _prefilled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    final currency = CurrencyScope.maybeCurrencyOf(context);
    _controller.text = moneyInputTextOf(
      widget.account.balanceCents,
      currency: currency,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final s = stringsOf(context);
    final decimals = CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;
    final parsed = _parseCentsText(_controller.text, decimals: decimals);
    if (parsed == null) {
      setState(() => _error = s.reconcileBalanceInvalid);
      return;
    }
    Navigator.of(context).pop(parsed);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final decimals = CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;
    return AlertDialog(
      title: Text(s.accountReconcile),
      content: TextField(
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.numberWithOptions(
          signed: true,
          decimal: decimals == 2,
        ),
        decoration: InputDecoration(
          labelText: s.reconcileActualBalance,
          errorText: _error,
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(onPressed: _submit, child: Text(s.save)),
      ],
    );
  }
}

/// 净资产 Hero 的 Key（测试几何断言用）。
const Key accountsNetCardKey = ValueKey<String>('accounts-net-card');

/// 分组卡 Key（[index] 为分组下标，0现金/1储蓄/2信用/3投资/4借贷/5其他）。
Key accountGroupCardKey(int index) =>
    ValueKey<String>('account-group-card-$index');

/// 分组头 Key（点击折叠 / 展开）。
Key accountGroupHeaderKey(int index) =>
    ValueKey<String>('account-group-header-$index');

/// 账户行 Key（[id] 为账户 id）。
Key accountRowKey(int id) => ValueKey<String>('account-row-$id');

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
///
/// 统一用线性图标：旧代码里信用卡 / 净资产 / 投资 / 储值 / 虚拟 / 负债是实心，
/// 与现金 / 储蓄卡的线性图标混用，圆标里视觉重量不一致。
IconData _kindIcon(int kind) => switch (kind) {
  0 => Icons.payments_outlined,
  1 => Icons.account_balance_outlined,
  2 => Icons.credit_card_outlined,
  3 => Icons.savings_outlined,
  4 => Icons.trending_up_outlined,
  5 => Icons.card_giftcard_outlined,
  6 => Icons.smartphone_outlined,
  _ => Icons.money_off_outlined,
};

/// 账户页一次加载的真实快照（展示层与数据加载解耦，测试可注入合成数据）。
///
/// [page] 直接来自 `listAccountsFull`，本页不改写其中的金额与合计；
/// [hideAmount] / [collapsed] 来自 configs 展示偏好；[info] 仅新建账户时需要。
class AccountsSnapshot {
  /// 创建快照。
  const AccountsSnapshot({
    required this.page,
    required this.hideAmount,
    required this.collapsed,
    this.info,
    this.sharedLimits = const <SharedLimitDto>[],
  });

  /// 账户列表 + 净资产合计。
  final AccountsPageDto page;

  /// 共享额度组汇总（空 = 无共享组）。
  final List<SharedLimitDto> sharedLimits;

  /// 是否隐藏全部金额。
  final bool hideAmount;

  /// 已折叠的分组下标。
  final Set<int> collapsed;

  /// 当前账本信息（测试注入时可为 null）。
  final AppInfo? info;
}

/// 账户 Tab 页面。
///
/// [embedded] 为 true 时（外壳「账户」Tab）不自带 Scaffold / AppBar：
/// 顶栏（☰ / 账本名▾ / ⊕）归外壳所有；外壳在该 Tab 不显示全局「记一笔」悬浮球，
/// 本页只渲染内容（非嵌入态才有自己的 `+` FAB）。
class AccountsPage extends StatefulWidget {
  /// 创建账户页。
  const AccountsPage({
    super.key,
    this.embedded = false,
    this.loadSnapshot,
    this.saveConfig,
    this.reorderAccounts,
  });

  /// 是否嵌入外壳（无 Scaffold / AppBar / 自带 FAB）。
  final bool embedded;

  /// 快照加载器（null = 走 bridge；测试注入合成数据）。
  final Future<AccountsSnapshot> Function()? loadSnapshot;

  /// 展示偏好写入（null = 走 bridge；测试注入记录器）。
  final Future<void> Function(String key, String value)? saveConfig;

  /// 账户拖动排序写入（null = 走 bridge `reorderAccounts`；测试注入记录器）。
  final Future<void> Function(List<int> accountIds)? reorderAccounts;

  @override
  State<AccountsPage> createState() => AccountsPageState();
}

/// 账户页状态（公开：外壳经 GlobalKey 调用 [reload] / [openCreate]）。
class AccountsPageState extends State<AccountsPage> {
  /// 隐藏金额开关的 configs 键（原版同名字段 `hide_amount`）。
  static const String _hideAmountKey = 'hide_amount';

  /// 折叠分组集合的 configs 键（逗号分隔分组下标）。
  static const String _collapsedKey = 'account_collapsed_kinds';

  /// 账本信息（open_db 幂等返回；新建账户需要 bookId）。
  AppInfo? _info;

  /// 账户列表 + 净资产合计 + 展示偏好（一次加载的快照）。
  AccountsSnapshot? _snapshot;

  /// 是否隐藏全部金额（眼睛）。
  bool _hideAmount = false;

  /// 已折叠的分组下标。
  final Set<int> _collapsed = <int>{};

  /// 是否显示「余额为零时隐藏」的账户（仅本页展示偏好，不落库）。
  bool _showHidden = false;

  String? _error;

  @override
  void initState() {
    super.initState();
    reload();
  }

  /// 全量刷新：加载快照（生产走 open_db → list_accounts_full + 眼睛/折叠 configs）。
  Future<void> reload() async {
    try {
      final snapshot = await (widget.loadSnapshot ?? _loadFromBridge)();
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _info = snapshot.info;
        _hideAmount = snapshot.hideAmount;
        _collapsed
          ..clear()
          ..addAll(snapshot.collapsed);
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _snapshot = null;
      });
    }
  }

  /// 生产环境加载器：bridge 取数（接口与口径保持原样，不新增调用）。
  Future<AccountsSnapshot> _loadFromBridge() async {
    final info = await ensureDb();
    final page = await listAccountsFull(bookId: info.bookId);
    final shared = await listSharedLimits(bookId: info.bookId);
    final hide = await getConfig(key: _hideAmountKey);
    final collapsed = await getConfig(key: _collapsedKey);
    return AccountsSnapshot(
      page: page,
      sharedLimits: shared,
      hideAmount: hide == '1',
      collapsed: _parseCollapsed(collapsed),
      info: info,
    );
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
      await _saveConfig(_hideAmountKey, next ? '1' : '0');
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
      await _saveConfig(_collapsedKey, _collapsed.join(','));
    } catch (_) {
      // 忽略：折叠状态属展示偏好
    }
  }

  /// 展示偏好写入：生产走 configs，测试可注入记录器。
  Future<void> _saveConfig(String key, String value) async {
    final save = widget.saveConfig;
    if (save != null) {
      await save(key, value);
      return;
    }
    await setConfig(key: key, value: value);
  }

  /// 账户拖动排序（ADR-0071）：先本地更新，再持久化；失败时回到库内顺序。
  ///
  /// 只调整这批 id 在列表中的相对位置（组内拖动），组外账户的位置不动；
  /// 持久化交给桥接函数，成功后按库重载，失败重载并提示。
  Future<void> _reorderAccounts(List<int> accountIds) async {
    final snapshot = _snapshot;
    if (snapshot == null || accountIds.length < 2) return;
    final slotById = <int, int>{
      for (var i = 0; i < accountIds.length; i++) accountIds[i]: i,
    };
    final byId = <int, AccountRowDto>{
      for (final a in snapshot.page.accounts) a.id: a,
    };
    if (accountIds.any((id) => !byId.containsKey(id))) return;
    final slots = <int>[
      for (var i = 0; i < snapshot.page.accounts.length; i++)
        if (slotById.containsKey(snapshot.page.accounts[i].id)) i,
    ];
    // 可见集合与这批 id 不一致（快照已过期）时放弃，避免把隐藏账户挤出顺序。
    if (slots.length != accountIds.length) return;
    final reordered = <AccountRowDto>[...snapshot.page.accounts];
    for (var i = 0; i < slots.length; i++) {
      reordered[slots[i]] = byId[accountIds[i]]!;
    }
    setState(() {
      _snapshot = AccountsSnapshot(
        page: AccountsPageDto(
          accounts: reordered,
          netTotalCents: snapshot.page.netTotalCents,
        ),
        sharedLimits: snapshot.sharedLimits,
        hideAmount: snapshot.hideAmount,
        collapsed: snapshot.collapsed,
        info: snapshot.info,
      );
    });
    final s = stringsOf(context);
    try {
      final reorder = widget.reorderAccounts;
      if (reorder != null) {
        await reorder(accountIds);
      } else {
        await reorderAccounts(accountIds: Int64List.fromList(accountIds));
      }
      await reload();
    } catch (e) {
      if (!mounted) return;
      await reload();
      if (mounted) _snack(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  /// 撤销最近一次对账（成功返回 true；失败提示后返回 false）。
  Future<bool> _undoReconcile(AccountRowDto account) async {
    final s = stringsOf(context);
    try {
      await undoReconcile(accountId: account.id);
      if (!mounted) return true;
      await reload();
      if (mounted) _snack(s.undoReconcileDone);
      return true;
    } catch (e) {
      if (mounted) _snack(userError(e, s));
      return false;
    }
  }

  /// 设置账户核对标记（成功返回 true）。
  Future<bool> _setAccountChecked(AccountRowDto account, bool checked) async {
    final s = stringsOf(context);
    try {
      await setAccountChecked(accountId: account.id, checked: checked);
      if (!mounted) return true;
      await reload();
      return true;
    } catch (e) {
      if (mounted) _snack(userError(e, s));
      return false;
    }
  }

  /// 打开信用卡年费规则 Sheet（保存后重载并返回 true）。
  Future<bool> _openAnnualFee(AccountRowDto account) async {
    final saved = await showCreditFeeSheet(context, account);
    if (saved && mounted) {
      await reload();
      return true;
    }
    return false;
  }

  /// 对账：输入实际余额，保存差额并在页面提示（成功返回 true）。
  Future<bool> _reconcile(AccountRowDto account) async {
    final s = stringsOf(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final actual = await showAccountReconcileDialog(context, account: account);
    if (!mounted || actual == null) return false;
    try {
      final diff = await reconcileAccountV2(
        accountId: account.id,
        actualBalanceCents: actual,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (!mounted) return true;
      await reload();
      if (!mounted) return false;
      final sign = diff >= 0 ? '+' : '-';
      _snack(
        '${s.reconcileDone} · ${s.reconcileDiff} '
        '$sign${moneyTextOf(diff.abs(), currency: currency)}',
      );
      return true;
    } catch (e) {
      if (mounted) _snack(userError(e, s));
      return false;
    }
  }

  /// 点击账户行：按 B01 进入账户专属流水页（返回后重载余额）。
  Future<void> _openAccountLedger(AccountRowDto account) async {
    await Navigator.of(context).pushNamed(
      '/list',
      arguments: <String, Object>{
        'accountId': account.id,
        'title': account.name,
      },
    );
    if (mounted) await reload();
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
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
      builder: (_) => AccountFormSheet(
        bookId: info.bookId,
        edit: edit,
        onReconcile: edit == null ? null : () => _reconcile(edit),
        onUndoReconcile: edit == null ? null : () => _undoReconcile(edit),
        onSetChecked: edit == null
            ? null
            : (checked) => _setAccountChecked(edit, checked),
        onAnnualFee: edit == null ? null : () => _openAnnualFee(edit),
      ),
    );
    if (saved == true && mounted) await reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final snapshot = _snapshot;
    final tip = snapshot == null ? null : _creditTip(snapshot.page.accounts, s);
    final body = _error != null
        ? _errorBody(s)
        : snapshot == null
        ? const Center(child: CircularProgressIndicator())
        : Column(
            children: <Widget>[
              if (tip != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s12,
                    Tokens.s16,
                    0,
                  ),
                  padding: const EdgeInsets.all(Tokens.s12),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primaryContainer,
                    borderRadius: Tokens.br12,
                  ),
                  child: Row(
                    children: <Widget>[
                      const Icon(Icons.credit_score_outlined),
                      const SizedBox(width: Tokens.s8),
                      Expanded(child: Text(tip)),
                    ],
                  ),
                ),
              Expanded(
                child: RefreshIndicator(
                  onRefresh: reload,
                  child: AccountsView(
                    page: snapshot.page,
                    sharedLimits: snapshot.sharedLimits,
                    hideAmount: _hideAmount,
                    collapsed: _collapsed,
                    showHidden: _showHidden,
                    onToggleShowHidden: () =>
                        setState(() => _showHidden = !_showHidden),
                    onToggleHide: _toggleHide,
                    onToggleGroup: _toggleGroup,
                    onEditAccount: (account) => _openForm(account),
                    onOpenAccount: _openAccountLedger,
                    onReorderAccounts: _reorderAccounts,
                  ),
                ),
              ),
            ],
          );
    if (widget.embedded) return ResponsiveBody(child: body);
    return Scaffold(
      appBar: AppBar(title: Text(s.entryAccounts)),
      body: ResponsiveBody(child: body),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _openForm(),
        tooltip: s.newAccount,
        child: const Icon(Icons.add),
      ),
    );
  }

  /// 今天/三天内的信用卡账单日或还款日提示（纯本地日期，支持跨月提醒，无网络）。
  String? _creditTip(List<AccountRowDto> accounts, RstarStrings s) =>
      creditTipForDate(accounts, DateTime.now(), s);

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
}

/// 账户页展示层：净资产 Hero + 分组卡 + 空态。
///
/// 与数据加载分离：生产由 [AccountsPage] 传入 bridge 快照，测试可直接注入合成
/// [page]；本 widget 只读展示，不重算任何金额合计。
class AccountsView extends StatelessWidget {
  /// 创建账户页展示层。
  const AccountsView({
    super.key,
    required this.page,
    required this.hideAmount,
    required this.collapsed,
    required this.onToggleHide,
    required this.onToggleGroup,
    required this.onEditAccount,
    this.onOpenAccount,
    this.onReorderAccounts,
    this.showHidden = false,
    this.onToggleShowHidden,
    this.sharedLimits = const <SharedLimitDto>[],
  });

  /// 账户列表 + 净资产合计（bridge 口径，原样展示）。
  final AccountsPageDto page;

  /// 是否隐藏全部金额。
  final bool hideAmount;

  /// 已折叠的分组下标。
  final Set<int> collapsed;

  /// 眼睛切换。
  final VoidCallback onToggleHide;

  /// 分组折叠切换（参数为分组下标）。
  final ValueChanged<int> onToggleGroup;

  /// 账户行点击（编辑回调，缺省未传 [onOpenAccount] 时作为点击动作）。
  final ValueChanged<AccountRowDto> onEditAccount;

  /// 账户行点击（进入账户流水页，B01；为 null 时回退 [onEditAccount]）。
  final ValueChanged<AccountRowDto>? onOpenAccount;

  /// 组内拖动排序回调（参数为该组账户 id 的新顺序；null = 不提供拖动把手）。
  final ValueChanged<List<int>>? onReorderAccounts;

  /// 是否显示「余额为零时隐藏」的账户（仅展示层过滤，净资产/组合计不变）。
  final bool showHidden;

  /// 切换显示隐藏账户（null 时底部不出现切换行）。
  final VoidCallback? onToggleShowHidden;

  /// 共享额度组汇总。
  final List<SharedLimitDto> sharedLimits;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final groups = _groupAccounts();
    final split = _assetSplit();
    final hiddenCount = page.accounts
        .where((a) => a.hideType == 1 && a.balanceCents == 0)
        .length;
    // 有账户被「余额为零时隐藏」过滤时不可拖动：可见集合不是组内全量，
    // 按可见项重排会与隐藏账户的 sort 撞车（ADR-0071）。
    final canReorder =
        onReorderAccounts != null && (showHidden || hiddenCount == 0);
    // 摘要卡与首个分组、相邻分组之间都用真实 SizedBox(12dp) 分隔，
    // 不用 Stack 固定高度或卡片 margin 近似（v5.2 §2.2 / UI-06 验收）。
    final children = <Widget>[
      _NetAssetCard(
        key: accountsNetCardKey,
        netCents: page.netTotalCents,
        assetsCents: split.$1,
        liabilitiesCents: split.$2,
        hidden: hideAmount,
        onToggleHide: onToggleHide,
      ),
      if (sharedLimits.isNotEmpty) ...<Widget>[
        const SizedBox(height: _groupGap),
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                s.sharedLimits,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: Tokens.s8),
              for (final item in sharedLimits) ...<Widget>[
                // 窄屏 / 2.0x：标题与额度改为可换行的 Wrap，避免固定单行挤压溢出。
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: Tokens.s8,
                  runSpacing: Tokens.s4,
                  children: <Widget>[
                    Text(
                      '${item.groupName} · ${s.sharedLimitCount(item.accountCount.toInt())}',
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      hideAmount
                          ? _maskedAmount
                          : '${moneyTextOf(item.usedCents, currency: CurrencyScope.maybeCurrencyOf(context))} / '
                                '${moneyTextOf(item.limitCents, currency: CurrencyScope.maybeCurrencyOf(context))}',
                      style: const TextStyle(fontSize: Tokens.fontLabel),
                    ),
                  ],
                ),
                const SizedBox(height: Tokens.s4),
                ClipRRect(
                  borderRadius: Tokens.brFull,
                  child: LinearProgressIndicator(
                    minHeight: Tokens.s8,
                    value: item.limitCents <= 0
                        ? 0
                        : (item.usedCents / item.limitCents).clamp(0.0, 1.0),
                  ),
                ),
                const SizedBox(height: Tokens.s12),
              ],
            ],
          ),
        ),
      ],
      if (groups.isEmpty)
        const SizedBox(height: _groupGap)
      else
        for (var i = 0; i < groups.length; i++) ...<Widget>[
          const SizedBox(height: _groupGap),
          _GroupCard(
            key: accountGroupCardKey(groups[i].index),
            group: groups[i],
            collapsed: collapsed.contains(groups[i].index),
            hideAmount: hideAmount,
            onToggle: () => onToggleGroup(groups[i].index),
            onEditAccount: onEditAccount,
            onOpenAccount: onOpenAccount,
            onReorderAccounts: onReorderAccounts,
            reorderEnabled: canReorder,
          ),
        ],
      if (groups.isEmpty)
        EmptyState(
          message: s.emptyAccounts,
          illustration: Icon(
            Icons.account_balance_wallet_outlined,
            size: Tokens.iconEmpty,
            color: Theme.of(context).colorScheme.outline,
          ),
        ),
      if (hiddenCount > 0 && onToggleShowHidden != null)
        Padding(
          padding: const EdgeInsets.only(top: Tokens.s8),
          child: Center(
            child: TextButton.icon(
              onPressed: onToggleShowHidden,
              icon: Icon(
                showHidden
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                size: Tokens.iconSm,
              ),
              label: Text(
                showHidden
                    ? s.hideZeroBalanceAccounts
                    : s.showZeroBalanceAccounts,
              ),
            ),
          ),
        ),
      // FAB 抬升，避免遮住最后一行
      const SizedBox(height: Tokens.s32 * 2),
    ];
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: <Widget>[
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s12,
            Tokens.s16,
            0,
          ),
          sliver: SliverList(delegate: SliverChildListDelegate(children)),
        ),
      ],
    );
  }

  /// 总资产 / 总负债拆分（只拆 `include_in_net` 账户，二者之差 = 净资产）。
  (int, int) _assetSplit() {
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
  List<_AccountGroup> _groupAccounts() {
    final buckets = List<List<AccountRowDto>>.generate(
      _groupCount,
      (_) => <AccountRowDto>[],
    );
    for (final a in page.accounts) {
      if (!showHidden && a.hideType == 1 && a.balanceCents == 0) continue;
      buckets[_groupOfKind(a.kind)].add(a);
    }
    return <_AccountGroup>[
      for (var i = 0; i < _groupCount; i++)
        if (buckets[i].isNotEmpty)
          _AccountGroup(
            index: i,
            accounts: buckets[i],
            totalCents: buckets[i].fold<int>(
              0,
              (sum, a) => sum + a.balanceCents,
            ),
          ),
    ];
  }
}

/// 分组卡（组头 56dp + 账户行 56dp，行间 1dp 发丝线）。
class _GroupCard extends StatelessWidget {
  const _GroupCard({
    super.key,
    required this.group,
    required this.collapsed,
    required this.hideAmount,
    required this.onToggle,
    required this.onEditAccount,
    this.onOpenAccount,
    this.onReorderAccounts,
    this.reorderEnabled = false,
  });

  /// 分组数据。
  final _AccountGroup group;

  /// 是否折叠。
  final bool collapsed;

  /// 是否隐藏金额。
  final bool hideAmount;

  /// 折叠 / 展开。
  final VoidCallback onToggle;

  /// 账户行点击（编辑）。
  final ValueChanged<AccountRowDto> onEditAccount;

  /// 账户行点击（进入账户流水，B01）。
  final ValueChanged<AccountRowDto>? onOpenAccount;

  /// 组内拖动排序回调（null = 不提供把手，保持旧布局）。
  final ValueChanged<List<int>>? onReorderAccounts;

  /// 当前是否允许拖动（筛选态下为 false，把手只展示不可拖）。
  final bool reorderEnabled;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final currency = CurrencyScope.currencyOf(context);
    // 组头合计 + 全部账户余额 + 隐藏掩码一起采样，组头与账户行共用同一槽宽 A。
    final amountStrings = <String>[
      moneyNumberTextOf(
        group.totalCents,
        currency: currency,
        kind: group.totalCents < 0 ? MoneyKind.expense : MoneyKind.neutral,
      ),
      for (final account in group.accounts)
        moneyNumberTextOf(
          account.balanceCents,
          currency: currency,
          kind: account.balanceCents < 0
              ? MoneyKind.expense
              : MoneyKind.neutral,
        ),
      _maskedAmount,
    ];
    return AmountColumnLayout(
      horizontalPadding: Tokens.s16 * 2,
      leadingFixed: Tokens.avatarMd + Tokens.s12,
      trailingSlotWidth: 0,
      amountStrings: amountStrings,
      currency: currency,
      amountStyle: amountColumnBodyStyle(context),
      builder: (BuildContext context, double amountColumnWidth, double _) {
        return AppCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: <Widget>[
              _header(context, s, amountColumnWidth),
              if (!collapsed) _body(context, s, amountColumnWidth),
            ],
          ),
        );
      },
    );
  }

  /// 账户行区域：可拖动时用可重排列表，否则保持普通列（测试/无回调用）。
  Widget _body(BuildContext context, RstarStrings s, double amountColumnWidth) {
    if (onReorderAccounts == null) {
      return Column(
        children: <Widget>[
          for (var i = 0; i < group.accounts.length; i++) ...<Widget>[
            if (i > 0) _divider(context),
            _row(
              context,
              s,
              group.accounts[i],
              amountColumnWidth: amountColumnWidth,
            ),
          ],
        ],
      );
    }
    return ReorderableListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      buildDefaultDragHandles: false,
      itemCount: group.accounts.length,
      itemBuilder: (context, i) => _item(context, s, i, amountColumnWidth),
      // `onReorderItem` 的 newIndex 已按「移除后插入」调整，不要再减 1。
      onReorderItem: _onReorder,
    );
  }

  Widget _divider(BuildContext context) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Tokens.hairlineOf(context),
  );

  /// 可重排列表项：分隔线随行移动，行本身保留原点击 / 长按行为。
  Widget _item(
    BuildContext context,
    RstarStrings s,
    int index,
    double amountColumnWidth,
  ) {
    final a = group.accounts[index];
    return Column(
      key: ValueKey<String>('account-reorder-item-${a.id}'),
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (index > 0) _divider(context),
        _row(
          context,
          s,
          a,
          amountColumnWidth: amountColumnWidth,
          dragIndex: index,
        ),
      ],
    );
  }

  /// 组内重排：把该组 id 的新顺序交给上层持久化。
  void _onReorder(int oldIndex, int newIndex) {
    final callback = onReorderAccounts;
    if (callback == null) return;
    final ids = <int>[for (final a in group.accounts) a.id];
    if (oldIndex < 0 || oldIndex >= ids.length) return;
    if (newIndex < 0 || newIndex >= ids.length) return;
    final moved = ids.removeAt(oldIndex);
    ids.insert(newIndex, moved);
    callback(ids);
  }

  /// 组头：左箭头 + 名称、右固定金额槽（整行可点，箭头只是折叠状态的指示）。
  Widget _header(
    BuildContext context,
    RstarStrings s,
    double amountColumnWidth,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: accountGroupHeaderKey(group.index),
        onTap: onToggle,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: Row(
              children: <Widget>[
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
                const SizedBox(width: Tokens.s4),
                Expanded(
                  child: Text(
                    s.accountGroupName(group.index),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontSize: Tokens.fontCardTitle,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (amountColumnWidth > 0) ...<Widget>[
                  const SizedBox(width: Tokens.s8),
                  TrailingAmountColumn(
                    width: amountColumnWidth,
                    child: hideAmount
                        ? _maskText(
                            fontSize: Tokens.fontBody,
                            color: scheme.onSurface,
                            align: TextAlign.right,
                          )
                        : MoneyText(
                            group.totalCents,
                            kind: group.totalCents < 0
                                ? MoneyKind.expense
                                : MoneyKind.neutral,
                            size: MoneySize.body,
                            textAlign: TextAlign.right,
                          ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 账户行：稳定圆标 + 名称 / 类型副行 + 余额（负余额用支出色）。
  ///
  /// 单击进属性（编辑表单）；可拖动时长按约 300ms 开始组内排序。
  /// 对账 / 核对 / 年费入口都在属性表单里，行本身不再挂长按菜单。
  Widget _row(
    BuildContext context,
    RstarStrings s,
    AccountRowDto a, {
    required double amountColumnWidth,
    int? dragIndex,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canDrag =
        dragIndex != null && onReorderAccounts != null && reorderEnabled;
    Widget row = Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: accountRowKey(a.id),
        onTap: () => (onOpenAccount ?? onEditAccount)(a),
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
                  icon: _kindIcon(a.kind),
                  color: Tokens.categoryColor(a.kind),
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
                        style: theme.textTheme.bodyLarge,
                      ),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        _subtitle(a, s, CurrencyScope.maybeCurrencyOf(context)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (amountColumnWidth > 0) ...<Widget>[
                  const SizedBox(width: Tokens.s8),
                  TrailingAmountColumn(
                    width: amountColumnWidth,
                    child: hideAmount
                        ? _maskText(
                            fontSize: Tokens.fontBody,
                            color: scheme.onSurface,
                            align: TextAlign.right,
                          )
                        : MoneyText(
                            a.balanceCents,
                            kind: a.balanceCents < 0
                                ? MoneyKind.expense
                                : MoneyKind.neutral,
                            size: MoneySize.body,
                            textAlign: TextAlign.right,
                          ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    if (!canDrag) return row;
    return DelayedReorderableDragStartListener(index: dragIndex, child: row);
  }

  /// 账户副行：信用卡仅在真实额度 > 0 时显示「已用 / 额度」，
  /// 否则只显示类型（不伪造示例额度）；账单日 / 还款日 > 0 时追加显示。
  String _subtitle(AccountRowDto a, RstarStrings s, CurrencyInfo? currency) {
    final String base;
    if (a.kind != _kindCreditCard || a.limitCents <= 0) {
      base = s.accountKindName(a.kind);
    } else {
      final used = a.balanceCents < 0 ? -a.balanceCents : 0;
      final usedText = hideAmount
          ? _maskedAmount
          : moneyTextOf(used, currency: currency);
      final limitText = hideAmount
          ? _maskedAmount
          : moneyTextOf(a.limitCents, currency: currency);
      base = '${s.creditUsed} $usedText / ${s.creditLimit} $limitText';
    }
    final parts = <String>[base];
    if (a.kind == _kindCreditCard) {
      if (a.billingDate > 0) parts.add('${s.billingDay} ${a.billingDate}');
      if (a.repayDate > 0) parts.add('${s.dueDate} ${a.repayDate}');
    }
    if (a.checked) parts.add(s.accountChecked);
    return parts.join(' · ');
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

/// 净资产 Hero：渐变卡 + 44sp 净资产 + 二级统计（总资产 / 总负债）+ 右上眼睛。
///
/// 不再使用固定高度 + Stack 定位：内容按自身高度排布，避免大字号或换行时
/// 溢出，也保证摘要卡与首个分组的 12dp 间距可被实测。
class _NetAssetCard extends StatelessWidget {
  const _NetAssetCard({
    super.key,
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
    final scheme = Theme.of(context).colorScheme;
    // v5.2 目标（ui-reference/validation/v5-account-393-light.png）：Hero 为**平坦白卡**，
    // 不再使用渐变封面；次要文字用 onSurfaceVariant，金额用 onSurface。
    final labelStyle = TextStyle(
      fontSize: Tokens.fontLabel,
      color: scheme.onSurfaceVariant,
    );
    return AppCard(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s16,
        Tokens.s16,
        Tokens.s16,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: Text(s.netAssets, style: labelStyle)),
              // 48dp 触控目标；视觉 glyph 仍为 24dp（v5.2 §4）。
              SizedBox(
                width: Tokens.touchTarget,
                height: Tokens.touchTarget,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  tooltip: hidden ? s.showAmount : s.hideAmount,
                  onPressed: onToggleHide,
                  icon: Icon(
                    hidden
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: Tokens.iconLg,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s4),
          if (hidden)
            _maskText(fontSize: Tokens.fontDisplay, color: scheme.onSurface)
          else
            MoneyText(netCents, size: MoneySize.display),
          const SizedBox(height: Tokens.s16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: _CoverTotal(
                  label: s.totalAssets,
                  cents: assetsCents,
                  hidden: hidden,
                ),
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: _CoverTotal(
                  label: s.totalLiabilities,
                  cents: liabilitiesCents,
                  hidden: hidden,
                  alignEnd: true,
                  // 目标视觉：总负债为风险色（与支出同一语义色）。
                  valueColor: Tokens.expenseOf(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Hero 底部的二级统计（标签 12sp + 金额 15sp；隐藏时打码）。
class _CoverTotal extends StatelessWidget {
  const _CoverTotal({
    required this.label,
    required this.cents,
    required this.hidden,
    this.alignEnd = false,
    this.valueColor,
  });

  final String label;
  final int cents;
  final bool hidden;

  /// 是否右对齐（总负债列）。
  final bool alignEnd;

  /// 金额色（null = 主文字色；总负债传风险色）。
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final align = alignEnd ? TextAlign.end : TextAlign.start;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: alignEnd
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: align,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        if (hidden)
          _maskText(
            fontSize: Tokens.fontBody,
            color: valueColor ?? scheme.onSurface,
            align: align,
          )
        else
          MoneyText(
            cents,
            size: MoneySize.body,
            color: valueColor,
            textAlign: align,
          ),
      ],
    );
  }
}

/// 新建 / 编辑账户表单（底部 Sheet，外观与记一笔页同一套组件：
/// AppCard 分组 + PillTabs 类型选择 + KeyPad 金额键盘 + PickerSheet 外壳）。
class AccountFormSheet extends StatefulWidget {
  const AccountFormSheet({
    super.key,
    required this.bookId,
    this.edit,
    this.save,
    this.onReconcile,
    this.onUndoReconcile,
    this.onSetChecked,
    this.onAnnualFee,
  });

  final int bookId;

  /// 编辑目标（null = 新建）。
  final AccountRowDto? edit;

  /// 保存注入（null = 走 bridge `saveAccountFull`）。
  ///
  /// 测试用它捕获表单实际回传的 [AccountSaveInput]，尤其是三个已无 UI 的隐藏字段
  /// （卡号 / 账单日归属 / 还款日类型）是否原样带上。
  final Future<void> Function(AccountSaveInput input)? save;

  /// 对账入口（打开实际余额输入并落差额；成功返回 true）。
  final Future<bool> Function()? onReconcile;

  /// 撤销最近一次对账（成功返回 true）。
  final Future<bool> Function()? onUndoReconcile;

  /// 设置核对标记（参数为目标状态；成功返回 true）。
  final Future<bool> Function(bool checked)? onSetChecked;

  /// 信用卡年费规则入口（保存成功返回 true）。
  final Future<bool> Function()? onAnnualFee;

  @override
  State<AccountFormSheet> createState() => _AccountFormSheetState();
}

class _AccountFormSheetState extends State<AccountFormSheet> {
  final TextEditingController _name = TextEditingController();
  late final AmountInput _balance;
  late final AmountInput _limit;
  bool _amountsReady = false;

  int get _decimals => CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_amountsReady) return;
    _amountsReady = true;
    final d = _decimals;
    _balance = AmountInput(decimals: d);
    _limit = AmountInput(decimals: d);
    final e = widget.edit;
    if (e != null) {
      _maxLimitText.text = e.maxLimitCents > 0
          ? moneyInputTextOf(
              e.maxLimitCents,
              currency: CurrencyScope.maybeCurrencyOf(context),
            )
          : '';
      if (e.limitCents > 0) prefillCents(_limit, e.limitCents, decimals: d);
    }
  }

  int _kind = 0;
  bool _includeInNet = true;
  bool _saving = false;

  /// 信用卡账单日/还款日（0 = 未设置；F2-01）。
  int _billingDate = 0;
  int _repayDate = 0;
  int _repayDayType = 0;
  int _hideType = 0;

  /// 本地核对标记：属性里对账 / 撤销 / 手动切换后立即反映，不等重开表单。
  late bool _checked;

  /// v7 账户扩展：卡号 / 共享额度组 / 最大额度 / 到期 / 账单日归属。
  final TextEditingController _cardNum = TextEditingController();
  final TextEditingController _sharedGroup = TextEditingController();
  final TextEditingController _maxLimitText = TextEditingController();
  DateTime? _expireDate;
  int _billingDayMode = 0;

  /// 键盘当前编辑的金额字段：0 = 初始余额，1 = 信用额度，null = 键盘收起。
  int? _activeField;

  /// 名称为空的字段级错误（输入变化后立即清除）。
  String? _nameError;

  /// 最大额度字段级错误（非法格式或负数）。
  String? _maxLimitError;

  /// 清空共享额度组后在表单内给予即时反馈（弹层下 SnackBar 不可见）。
  bool _sharedLimitClearedNotice = false;

  /// 表单级错误：校验失败与 bridge 失败都固定在页脚上方显示，不走 SnackBar。
  String? _formError;

  bool get _isEdit => widget.edit != null;

  /// 初始余额仅新建可填（编辑时余额由明细驱动）。
  bool get _canEditBalance => !_isEdit;

  /// 信用额度仅信用卡类型可填。
  bool get _canEditLimit => _kind == _kindCreditCard;

  /// 本表单是否有可编辑金额（决定是否显示键盘）。
  bool get _hasAmountEditor => _canEditBalance || _canEditLimit;

  /// 是否给键盘提供 ±：仅新建时编辑「初始余额」，且类型不是现金 / 储蓄卡。
  ///
  /// 信用额度行不提供：负额度会被 bridge 的 `limit_for_kind` 静默变成「无额度」。
  bool get _canToggleSign =>
      _canEditBalance && _activeField == 0 && _kind != 0 && _kind != 1;

  AmountInput get _activeInput => _activeField == 1 ? _limit : _balance;

  /// 名称输入变化：清掉字段级错误，保存错误保留到下一次点保存。
  void _onNameChanged() {
    if (_nameError != null) setState(() => _nameError = null);
  }

  void _onMaxLimitChanged() {
    if (_maxLimitError != null) setState(() => _maxLimitError = null);
  }

  void _onSharedGroupChanged() {
    if (_sharedLimitClearedNotice && _sharedGroup.text.trim().isNotEmpty) {
      setState(() => _sharedLimitClearedNotice = false);
    } else {
      setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    _checked = e?.checked ?? false;
    if (e != null) {
      _name.text = e.name;
      _kind = e.kind;
      _includeInNet = e.includeInNet;
      _billingDate = e.billingDate;
      _repayDate = e.repayDate;
      _repayDayType = e.repayDayType;
      _hideType = e.hideType;
      _cardNum.text = e.cardNum;
      _sharedGroup.text = e.sharedLimitGroup;
      _expireDate = e.expireDateMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(e.expireDateMs)
          : null;
      _billingDayMode = e.billingDayMode;
    }
    // 进表单不自动弹键盘：点「初始余额 / 信用额度」行才展开（E1）。
    _name.addListener(_onNameChanged);
    _maxLimitText.addListener(_onMaxLimitChanged);
    _sharedGroup.addListener(_onSharedGroupChanged);
  }

  @override
  void dispose() {
    _name.removeListener(_onNameChanged);
    _maxLimitText.removeListener(_onMaxLimitChanged);
    _sharedGroup.removeListener(_onSharedGroupChanged);
    _name.dispose();
    _cardNum.dispose();
    _sharedGroup.dispose();
    _maxLimitText.dispose();
    super.dispose();
  }

  /// 额度取值：仅信用卡且 > 0 时上传（其余传 0 = 未设置，bridge 侧同样兜底）。
  int get _limitCents => _canEditLimit ? _limit.cents : 0;

  /// 账单日/还款日选择行（0 = 未设置）。
  Widget _dayRow(String label, int value, ValueChanged<int> onChanged) {
    final day = value.clamp(0, 31);
    return ListTile(
      title: Text(label),
      trailing: DropdownButton<int>(
        value: day,
        underline: const SizedBox.shrink(),
        items: <DropdownMenuItem<int>>[
          for (var d = 0; d <= 31; d++)
            DropdownMenuItem<int>(value: d, child: Text(d == 0 ? '--' : '$d')),
        ],
        onChanged: (v) => onChanged(v ?? 0),
      ),
    );
  }

  /// 选择卡有效期（清空按钮可选）。
  Future<void> _pickExpireDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _expireDate ?? DateTime.now(),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() => _expireDate = picked);
  }

  /// 切换账户类型：非信用卡时把键盘焦点收回初始余额。
  ///
  /// 现金 / 储蓄卡不接受负余额（± 在此隐藏）；从其它类型切过来时把已输入的
  /// 负号收回，避免隐藏状态把负数带进保存。
  void _selectKind(int kind) => setState(() {
    _kind = kind;
    // 切走信用卡后额度行消失：键盘目标落回初始余额；无可编辑金额则收起。
    if (!_canEditLimit && _activeField == 1) {
      _activeField = _canEditBalance ? 0 : null;
    }
    if ((kind == 0 || kind == 1) && _balance.negative) _balance.toggleSign();
  });

  /// 切换初始余额正负号。
  void _toggleBalanceSign() => setState(_balance.toggleSign);

  void _pushDigit(int d) {
    if (_activeInput.pushDigit(d)) setState(() {});
  }

  void _pushDot() {
    if (_activeInput.pushDot()) setState(() {});
  }

  void _pushBackspace() {
    if (_activeInput.pushBackspace()) setState(() {});
  }

  /// 属性内对账：成功后对账行立刻显示「已核对」。
  Future<void> _runReconcile() async {
    final action = widget.onReconcile;
    if (action == null) return;
    if (await action() && mounted) setState(() => _checked = true);
  }

  /// 属性内撤销对账：成功即清除核对标记。
  Future<void> _runUndoReconcile() async {
    final action = widget.onUndoReconcile;
    if (action == null) return;
    if (await action() && mounted) setState(() => _checked = false);
  }

  /// 属性内切换「已核对」标记（只改标记，不动余额）。
  Future<void> _runToggleChecked() async {
    final action = widget.onSetChecked;
    if (action == null) return;
    final next = !_checked;
    if (await action(next) && mounted) setState(() => _checked = next);
  }

  /// 属性内打开信用卡年费规则 Sheet。
  Future<void> _runAnnualFee() async {
    await widget.onAnnualFee?.call();
  }

  /// 保存：新增/编辑统一走 save_account_full（新增含初始余额；编辑不改余额）。
  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      // 字段下红字 + 页脚上方错误条：弹层里的用户看不到 ScaffoldMessenger。
      setState(() {
        _nameError = s.enterName;
        _formError = s.enterName;
      });
      return;
    }
    final maxLimitRaw = _maxLimitText.text.trim();
    var maxLimitCents = 0;
    if (maxLimitRaw.isNotEmpty) {
      final parsed = _parseCentsText(maxLimitRaw, decimals: _decimals);
      if (parsed == null) {
        setState(() {
          _maxLimitError = s.amountInputInvalid;
          _formError = s.amountInputInvalid;
        });
        return;
      }
      if (parsed < 0) {
        setState(() {
          _maxLimitError = s.maxLimitNegativeError;
          _formError = s.maxLimitNegativeError;
        });
        return;
      }
      maxLimitCents = parsed;
    }
    setState(() {
      _saving = true;
      _nameError = null;
      _maxLimitError = null;
      _formError = null;
    });
    try {
      final e = widget.edit;
      final isEdit = e != null;
      // 三个隐藏状态无 UI：`cardNum` 为三态字段（无清空入口，保持原值回传）；
      // `billingDayMode` / `repayDayType` 为普通整型（无 clear 字段，按原值回传）。
      final (cardNum, clearCardNum) = _triStateString(
        _cardNum.text,
        e?.cardNum,
        isEdit,
      );
      final existingIcon = (e?.icon ?? '').trim();
      final expireMs = _expireDate?.millisecondsSinceEpoch;
      final hasExpire = expireMs != null && expireMs > 0;
      final hadExpire = isEdit && e.expireDateMs > 0;
      final (sharedGroup, clearSharedGroup) = _triStateString(
        _sharedGroup.text,
        e?.sharedLimitGroup,
        isEdit,
      );
      final input = AccountSaveInput(
        id: e?.id ?? 0,
        bookId: widget.bookId,
        name: name,
        kind: _kind,
        initialBalanceCents: e == null ? _balance.cents : 0,
        limitCents: _limitCents,
        includeInNet: _includeInNet,
        billingDate: _billingDate,
        repayDate: _repayDate,
        repayDayType: _repayDayType,
        hideType: _hideType,
        maxLimitCents: maxLimitCents,
        cardNum: cardNum,
        clearCardNum: clearCardNum,
        icon: existingIcon.isEmpty ? null : existingIcon,
        clearIcon: false,
        expireDateMs: hasExpire ? expireMs : null,
        clearExpireDateMs: isEdit && !hasExpire && hadExpire,
        sharedLimitGroup: sharedGroup,
        clearSharedLimitGroup: clearSharedGroup,
        billingDayMode: _billingDayMode,
        // 排序由列表拖动维护（ADR-0071）：0 = 新建接队尾 / 编辑保持原值。
        sort: 0,
        currencyId: e?.currencyId ?? 0,
      );
      final save = widget.save;
      if (save != null) {
        await save(input);
      } else {
        await saveAccountFull(input: input);
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = userError(err, s, fallback: s.msgSaveFailed);
      });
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
    if (confirmed != true || !mounted) return;
    try {
      await softDeleteAccount(id: e.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _formError = userError(err, s, fallback: s.msgDeleteFailed);
      });
    }
  }

  /// 收起自绘键盘（进入文本框 / 点同一金额行时调用）。
  void _collapseKeypad() {
    if (_activeField == null) return;
    setState(() => _activeField = null);
  }

  /// 进入系统 IME 前先收起自绘键盘：两者互斥，避免叠在一起。
  void _beforeIme() {
    if (_activeField != null) setState(() => _activeField = null);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final keyboardOpen = _hasAmountEditor && _activeField != null;
    return PickerSheet(
      title: _isEdit ? s.editAccount : s.newAccount,
      // 固定页脚：内容单子滚动，保存按钮与错误条不随滚动移出屏幕。
      scrollable: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s8,
                0,
                Tokens.s8,
                Tokens.s16,
              ),
              child: _buildFields(context, s, theme, scheme),
            ),
          ),
          AnimatedSize(
            duration: Tokens.chipDuration,
            curve: Tokens.chipCurve,
            alignment: Alignment.bottomCenter,
            child: keyboardOpen
                ? KeyPad(
                    mode: KeyPadMode.compact,
                    onDigit: _pushDigit,
                    onDot: _pushDot,
                    onBackspace: _pushBackspace,
                    // 只有初始余额行、非现金 / 储蓄卡时才有 ±；其余情况仍是计算器键。
                    onToggleSign: _canToggleSign ? _toggleBalanceSign : null,
                    againLabel: s.keyAgain,
                    saveLabel: s.save,
                    enabled: !_saving,
                    onCollapse: _collapseKeypad,
                    allowDecimal: _decimals == 2,
                  )
                : const SizedBox.shrink(),
          ),
          if (_formError != null) _errorBanner(scheme, _formError!),
          _footer(context, s, scheme),
        ],
      ),
    );
  }

  /// 表单内行间分隔线（左右与字段对齐）。
  Widget _formDivider(ColorScheme scheme) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: scheme.outlineVariant,
  );

  /// 滚动区字段（名称 / 类型 / 金额 / 账户操作 / 开关 / 信用卡日期 / 扩展信息）。
  Widget _buildFields(
    BuildContext context,
    RstarStrings s,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    return Column(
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
            onTap: _beforeIme,
            decoration: cardInputDecoration(hint: s.nameHint),
          ),
        ),
        if (_nameError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s4,
              Tokens.s4,
              0,
            ),
            child: Text(
              _nameError!,
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.error,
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
            items: <String>[for (var k = 0; k < 8; k++) s.accountKindName(k)],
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
        if (_isEdit) ...<Widget>[
          SectionHeader(
            s.accountActions,
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s16,
              Tokens.s4,
              Tokens.s8,
            ),
          ),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                ListTile(
                  key: const ValueKey<String>('accountForm.reconcile'),
                  leading: const Icon(Icons.fact_check_outlined),
                  title: Text(s.accountReconcile),
                  subtitle: _checked ? Text(s.accountChecked) : null,
                  trailing: _checked
                      ? Icon(
                          Icons.check_circle,
                          size: Tokens.iconMd,
                          color: scheme.primary,
                        )
                      : null,
                  onTap: widget.onReconcile == null ? null : _runReconcile,
                ),
                if (_checked) ...<Widget>[
                  _formDivider(scheme),
                  ListTile(
                    key: const ValueKey<String>('accountForm.undoReconcile'),
                    leading: const Icon(Icons.undo),
                    title: Text(s.undoReconcile),
                    onTap: widget.onUndoReconcile == null
                        ? null
                        : _runUndoReconcile,
                  ),
                ],
                _formDivider(scheme),
                ListTile(
                  key: const ValueKey<String>('accountForm.markChecked'),
                  leading: Icon(
                    _checked
                        ? Icons.check_box_outlined
                        : Icons.check_box_outline_blank,
                  ),
                  title: Text(
                    _checked ? s.accountMarkUnchecked : s.accountMarkChecked,
                  ),
                  onTap: widget.onSetChecked == null ? null : _runToggleChecked,
                ),
                // 年费规则属于已存账户：按落库类型展示，不跟随表单里未保存的类型切换。
                if (widget.edit!.kind == _kindCreditCard) ...<Widget>[
                  _formDivider(scheme),
                  ListTile(
                    key: const ValueKey<String>('accountForm.annualFee'),
                    leading: const Icon(Icons.credit_score_outlined),
                    title: Text(s.annualFee),
                    onTap: widget.onAnnualFee == null ? null : _runAnnualFee,
                  ),
                ],
              ],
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
        if (_kind == _kindCreditCard) ...<Widget>[
          SectionHeader(
            s.billingDay,
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s16,
              Tokens.s4,
              Tokens.s8,
            ),
          ),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                _dayRow(
                  s.billingDay,
                  _billingDate,
                  (v) => setState(() => _billingDate = v),
                ),
                Divider(
                  height: Tokens.dividerThickness,
                  thickness: Tokens.dividerThickness,
                  indent: Tokens.s16,
                  endIndent: Tokens.s16,
                  color: scheme.outlineVariant,
                ),
                _dayRow(
                  s.dueDate,
                  _repayDate,
                  (v) => setState(() => _repayDate = v),
                ),
              ],
            ),
          ),
        ],
        SectionHeader(
          s.accountExtra,
          padding: const EdgeInsets.fromLTRB(
            Tokens.s4,
            Tokens.s16,
            Tokens.s4,
            Tokens.s8,
          ),
        ),
        AppCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: <Widget>[
              ListTile(
                title: Text(s.sharedLimitGroup),
                subtitle: Text(
                  _sharedLimitClearedNotice
                      ? s.sharedLimitCleared
                      : s.sharedLimitHint,
                ),
                trailing: SizedBox(
                  // 窄屏 320dp 下给标题与副标题留出可读宽度（上限仍为 180dp）。
                  width: (MediaQuery.sizeOf(context).width * 0.42).clamp(
                    112.0,
                    180.0,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _sharedGroup,
                          textAlign: TextAlign.end,
                          onTap: _beforeIme,
                          decoration: cardTrailingInputDecoration(hint: '--'),
                        ),
                      ),
                      if (_sharedGroup.text.trim().isNotEmpty)
                        IconButton(
                          key: const ValueKey<String>(
                            'accountForm.clearSharedLimit',
                          ),
                          tooltip: s.sharedLimitClear,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: Tokens.touchTarget,
                            minHeight: Tokens.touchTarget,
                          ),
                          icon: const Icon(Icons.clear, size: Tokens.iconSm),
                          onPressed: () {
                            setState(() {
                              _sharedGroup.clear();
                              _sharedLimitClearedNotice = true;
                            });
                          },
                        ),
                    ],
                  ),
                ),
              ),
              Divider(
                height: Tokens.dividerThickness,
                thickness: Tokens.dividerThickness,
                indent: Tokens.s16,
                endIndent: Tokens.s16,
                color: scheme.outlineVariant,
              ),
              ListTile(
                title: Text(s.maxLimit),
                subtitle: _maxLimitError == null
                    ? null
                    : Text(
                        _maxLimitError!,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.error,
                        ),
                      ),
                trailing: SizedBox(
                  width: (MediaQuery.sizeOf(context).width * 0.36).clamp(
                    96.0,
                    140.0,
                  ),
                  child: TextField(
                    controller: _maxLimitText,
                    textAlign: TextAlign.end,
                    onTap: _beforeIme,
                    keyboardType: TextInputType.numberWithOptions(
                      signed: true,
                      decimal: _decimals == 2,
                    ),
                    decoration: cardTrailingInputDecoration(
                      hint: _decimals == 0 ? '0' : '0.00',
                    ),
                  ),
                ),
              ),
              Divider(
                height: Tokens.dividerThickness,
                thickness: Tokens.dividerThickness,
                indent: Tokens.s16,
                endIndent: Tokens.s16,
                color: scheme.outlineVariant,
              ),
              ListTile(
                title: Text(s.accountExpireDate),
                subtitle: Text(
                  '${s.accountExpireDateHint} · '
                  '${_expireDate == null ? s.notSet : '${_expireDate!.year}-${_expireDate!.month.toString().padLeft(2, '0')}-${_expireDate!.day.toString().padLeft(2, '0')}'}',
                ),
                trailing: _expireDate == null
                    ? null
                    : IconButton(
                        key: const ValueKey<String>(
                          'accountForm.clearExpireDate',
                        ),
                        tooltip: s.clear,
                        icon: const Icon(Icons.clear, size: Tokens.iconSm),
                        onPressed: () => setState(() => _expireDate = null),
                      ),
                onTap: _pickExpireDate,
              ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s12),
        AppCard(
          padding: EdgeInsets.zero,
          child: SwitchListTile(
            title: Text(s.hideWhenZero),
            value: _hideType == 1,
            onChanged: (v) => setState(() => _hideType = v ? 1 : 0),
          ),
        ),
      ],
    );
  }

  /// 页脚上方常驻错误条（errorContainer 底）：滚动与键盘都不影响可见性。
  Widget _errorBanner(ColorScheme scheme, String message) {
    return Container(
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.error_outline,
            size: Tokens.iconSm,
            color: scheme.onErrorContainer,
          ),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onErrorContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 固定页脚：整宽主按钮 + 编辑态删除（次按钮）。
  Widget _footer(BuildContext context, RstarStrings s, ColorScheme scheme) {
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            color: Tokens.hairlineOf(context),
            width: Tokens.borderWidth,
          ),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          FilledButton(onPressed: _saving ? null : _save, child: Text(s.save)),
          if (_isEdit) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: scheme.error),
              onPressed: _saving ? null : _delete,
              child: Text(s.deleteAccount),
            ),
          ],
        ],
      ),
    );
  }

  /// 金额行（点击成为键盘目标；当前目标用主色强调；再点同一行收起）。
  Widget _amountRow(int index, String label, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final input = index == 0 ? _balance : _limit;
    final active = _activeField == index;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () {
          // 自绘键盘与系统 IME 互斥：切到金额行前先让文本框失焦。
          FocusManager.instance.primaryFocus?.unfocus();
          setState(() {
            _activeField = active ? null : index;
          });
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                // 金额作为非 Flex 子项按固有宽度贴右；仅当超过可用内容宽的比例上限
                // 时才在 FittedBox 内收缩，避免与标签平分剩余空间而离开右缘。
                final maxAmountWidth = constraints.maxWidth * 0.55;
                return Row(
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
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxAmountWidth),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          input.isEmpty ? input.emptyDisplay : input.display,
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
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 信用卡年费规则编辑 Sheet（固定金额 / 刷次数免）。
class _CreditFeeSheet extends StatefulWidget {
  const _CreditFeeSheet({required this.account});

  final AccountRowDto account;

  @override
  State<_CreditFeeSheet> createState() => _CreditFeeSheetState();
}

class _CreditFeeSheetState extends State<_CreditFeeSheet> {
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _count = TextEditingController();
  int _type = 0;
  bool _loading = true;
  bool _saving = false;
  bool _hasExisting = false;
  String? _error;
  String? _progress;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final fee = await getCreditFee(accountId: widget.account.id);
      if (!mounted) return;
      setState(() {
        _hasExisting = fee != null;
        if (fee != null) {
          _type = fee.feeType.toInt().clamp(0, 3);
          if (fee.valueCents > 0) {
            _amount.text = moneyInputTextOf(
              fee.valueCents,
              currency: CurrencyScope.maybeCurrencyOf(context),
            );
          }
          if (fee.valueCount > 0) _count.text = '${fee.valueCount}';
        }
        _loading = false;
      });
      if (fee != null) _loadProgress();
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _loading = false;
      });
    }
  }

  @override
  void dispose() {
    _amount.dispose();
    _count.dispose();
    super.dispose();
  }

  /// 本自然年内的达标进度（次数/金额/月数）。
  Future<void> _loadProgress() async {
    final now = DateTime.now();
    final start = DateTime(now.year).millisecondsSinceEpoch;
    final end = DateTime(now.year + 1).millisecondsSinceEpoch;
    try {
      final p = await creditFeeProgress(
        accountId: widget.account.id,
        startMs: start,
        endMs: end,
        utcOffsetMs: now.timeZoneOffset.inMilliseconds,
      );
      if (!mounted) return;
      setState(() {
        _progress = p.feeType < 0
            ? null
            : '${p.current}/${p.target}${p.met ? ' ✓' : ''}';
      });
    } catch (_) {}
  }

  Future<void> _save() async {
    final s = stringsOf(context);
    final cents = (_type == 0 || _type == 2)
        ? _parseCentsText(
            _amount.text,
            decimals: CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2,
          )
        : 0;
    final count = (_type == 1 || _type == 3)
        ? int.tryParse(_count.text.trim())
        : 0;
    if ((_type == 0 || _type == 2) && (cents == null || cents <= 0)) {
      setState(() => _error = s.annualFeeAmount);
      return;
    }
    if ((_type == 1 || _type == 3) && (count == null || count <= 0)) {
      setState(() => _error = s.annualFeeCount);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await saveCreditFee(
        accountId: widget.account.id,
        feeType: _type,
        valueCount: count ?? 0,
        valueCents: cents ?? 0,
        startMs: 0,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.msgSaveFailed);
        _saving = false;
      });
    }
  }

  Future<void> _delete() async {
    setState(() => _saving = true);
    try {
      await deleteCreditFee(accountId: widget.account.id);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.msgDeleteFailed);
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(Tokens.s24),
        child: SizedBox(
          height: Tokens.s32 * 3,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }
    // 内容由 PickerSheet 提供 90% 限高、IME 底边距与单子滚动；这里只负责内容。
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: <ButtonSegment<int>>[
                ButtonSegment<int>(value: 0, label: Text(s.annualFeeTypeFixed)),
                ButtonSegment<int>(value: 1, label: Text(s.annualFeeTypeCount)),
                ButtonSegment<int>(
                  value: 2,
                  label: Text(s.annualFeeTypeAmount),
                ),
                ButtonSegment<int>(
                  value: 3,
                  label: Text(s.annualFeeTypeMonths),
                ),
              ],
              selected: <int>{_type},
              onSelectionChanged: _saving
                  ? null
                  : (values) => setState(() => _type = values.first),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          if (_type == 0 || _type == 2)
            TextField(
              controller: _amount,
              keyboardType: TextInputType.numberWithOptions(
                decimal:
                    (CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2) ==
                    2,
              ),
              decoration: InputDecoration(
                labelText: _type == 0
                    ? s.annualFeeAmount
                    : s.annualFeeTypeAmount,
              ),
            )
          else
            TextField(
              controller: _count,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: _type == 1
                    ? s.annualFeeCount
                    : s.annualFeeTypeMonths,
              ),
            ),
          if (_progress != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Text(
                '${s.annualFeeProgress}: $_progress',
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.error,
                ),
              ),
            ),
          const SizedBox(height: Tokens.s16),
          FilledButton(onPressed: _saving ? null : _save, child: Text(s.save)),
          if (_hasExisting)
            TextButton(
              onPressed: _saving ? null : _delete,
              child: Text(s.annualFeeDelete),
            ),
        ],
      ),
    );
  }
}
