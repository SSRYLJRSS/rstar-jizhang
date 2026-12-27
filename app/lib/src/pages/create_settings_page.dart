// 记账默认项设置（F3-03）：默认类型、默认账户、再记重置与常用备注。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../currency.dart';
import '../design/components/app_card.dart';
import '../design/components/money_text.dart';
import '../design/components/card_input.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// 新建账单默认类型键。
const String kCreateDefaultKindKey = 'create_default_kind';

/// 新建账单默认账户旧全局键（A15：保留用于迁移回退与动态键前缀）。
const String kCreateDefaultAccountKey = 'create_default_account';

/// 按账本隔离的默认账户配置键（A15：`create_default_account_<bookId>`）。
String createDefaultAccountKeyForBook(int bookId) =>
    '${kCreateDefaultAccountKey}_$bookId';

/// 「再记一笔」时是否清空金额（1/空 = 是）。
const String kCreateResetAmountKey = 'create_reset_amount';

/// 常用备注（JSON 字符串数组）。
const String kCreateCommonRemarksKey = 'create_common_remarks';

/// 常用分类数量（4..12，默认 8）。
const String kCreateCommonCategoryCountKey = 'create_common_category_count';

/// 记账默认项页。
class CreateSettingsPage extends StatefulWidget {
  /// 创建页面。
  const CreateSettingsPage({
    super.key,
    this.bookId,
    this.loadAccounts,
    this.loadConfig,
    this.saveConfig,
  });

  /// 预置账本 id（测试注入；null = 启动时 `ensureDb()`）。
  final int? bookId;

  /// 加载账本账户（测试注入；null = `listAccountsFull`）。
  final Future<List<AccountRowDto>> Function(int bookId)? loadAccounts;

  /// 读取配置（测试注入；null = `getConfig`）。
  final Future<String> Function(String key)? loadConfig;

  /// 写入配置（测试注入；null = `setConfig`）。
  final Future<void> Function(String key, String value)? saveConfig;

  @override
  State<CreateSettingsPage> createState() => _CreateSettingsPageState();
}

class _CreateSettingsPageState extends State<CreateSettingsPage> {
  List<AccountRowDto> _accounts = const <AccountRowDto>[];
  int _bookId = 1;
  int _kind = 0;
  int _accountId = 0;
  bool _resetAmount = true;
  int _commonCount = 8;
  List<String> _remarks = <String>[];
  bool _loading = true;
  String? _loadError;
  final TextEditingController _remarkCtrl = TextEditingController();

  Future<String> _getCfg(String key) =>
      widget.loadConfig?.call(key) ?? getConfig(key: key);

  Future<void> _setCfg(String key, String value) =>
      widget.saveConfig?.call(key, value) ?? setConfig(key: key, value: value);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _remarkCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final bookId = widget.bookId ?? (await ensureDb()).bookId.toInt();
      final accounts = widget.loadAccounts != null
          ? await widget.loadAccounts!(bookId)
          : (await listAccountsFull(bookId: bookId)).accounts;
      final kind = int.tryParse(await _getCfg(kCreateDefaultKindKey));
      final perBookKey = createDefaultAccountKeyForBook(bookId);
      final perBookRaw = await _getCfg(perBookKey);
      int? account;
      if (perBookRaw.trim().isNotEmpty) {
        account = int.tryParse(perBookRaw.trim());
      } else {
        // A15：兼容尚未运行迁移的旧全局键，仅当该账户属于当前账本时沿用并迁键。
        final legacy = int.tryParse(await _getCfg(kCreateDefaultAccountKey));
        if (legacy != null &&
            legacy > 0 &&
            accounts.any((a) => a.id.toInt() == legacy)) {
          account = legacy;
          await _setCfg(perBookKey, '$legacy');
        }
      }
      final validAccount =
          account != null &&
              account > 0 &&
              accounts.any((a) => a.id.toInt() == account)
          ? account
          : 0;
      final reset = await _getCfg(kCreateResetAmountKey);
      final count = int.tryParse(await _getCfg(kCreateCommonCategoryCountKey));
      final remarksRaw = await _getCfg(kCreateCommonRemarksKey);
      if (!mounted) return;
      setState(() {
        _bookId = bookId;
        _accounts = accounts;
        _kind = (kind ?? 0).clamp(0, 3);
        _accountId = validAccount;
        _resetAmount = reset.isEmpty || reset == '1';
        _commonCount = (count ?? 8).clamp(4, 12);
        _remarks = _parseRemarks(remarksRaw);
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _loadError = userError(e, s, fallback: s.defaultAccountLoadFailed);
      });
    }
  }

  static List<String> _parseRemarks(String raw) {
    if (raw.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
      }
    } catch (_) {
      // 脏值按空列表处理
    }
    return <String>[];
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _saveKind(int value) async {
    final prev = _kind;
    setState(() => _kind = value);
    try {
      await _setCfg(kCreateDefaultKindKey, '$value');
    } catch (e) {
      if (!mounted) return;
      setState(() => _kind = prev);
      final s = stringsOf(context);
      _snack(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  Future<void> _saveAccount(int value) async {
    final prev = _accountId;
    setState(() => _accountId = value);
    try {
      await _setCfg(createDefaultAccountKeyForBook(_bookId), '$value');
    } catch (e) {
      if (!mounted) return;
      setState(() => _accountId = prev);
      final s = stringsOf(context);
      _snack(userError(e, s, fallback: s.defaultAccountSaveFailed));
    }
  }

  Future<void> _saveReset(bool value) async {
    final prev = _resetAmount;
    setState(() => _resetAmount = value);
    try {
      await _setCfg(kCreateResetAmountKey, value ? '1' : '0');
    } catch (e) {
      if (!mounted) return;
      setState(() => _resetAmount = prev);
      final s = stringsOf(context);
      _snack(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  Future<void> _saveCommonCount(int value) async {
    final prev = _commonCount;
    final count = value.clamp(4, 12);
    setState(() => _commonCount = count);
    try {
      await _setCfg(kCreateCommonCategoryCountKey, '$count');
    } catch (e) {
      if (!mounted) return;
      setState(() => _commonCount = prev);
      final s = stringsOf(context);
      _snack(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  Future<bool> _persistRemarks(List<String> next) async {
    try {
      await _setCfg(kCreateCommonRemarksKey, jsonEncode(next));
      return true;
    } catch (e) {
      if (mounted) {
        final s = stringsOf(context);
        _snack(userError(e, s, fallback: s.msgSaveFailed));
      }
      return false;
    }
  }

  Future<void> _addRemark() async {
    final text = _remarkCtrl.text.trim();
    if (text.isEmpty || _remarks.contains(text)) return;
    final prev = _remarks;
    final next = <String>[..._remarks, text];
    setState(() {
      _remarks = next;
      _remarkCtrl.clear();
    });
    if (!await _persistRemarks(next) && mounted) {
      setState(() {
        _remarks = prev;
        _remarkCtrl.text = text;
      });
    }
  }

  Future<void> _removeRemark(String text) async {
    final prev = _remarks;
    final next = _remarks.where((e) => e != text).toList();
    setState(() => _remarks = next);
    if (!await _persistRemarks(next) && mounted) {
      setState(() => _remarks = prev);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(s.createDefaultsTitle)),
      body: ResponsiveBody(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _loadError != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(Tokens.s24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _loadError!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: Tokens.s12),
                      FilledButton.tonal(
                        onPressed: _load,
                        child: Text(s.retry),
                      ),
                    ],
                  ),
                ),
              )
            : ListView(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s8,
                  Tokens.s16,
                  Tokens.s32,
                ),
                children: <Widget>[
                  SectionHeader(s.defaultKind),
                  AppCard(
                    padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                    child: SegmentedButton<int>(
                      showSelectedIcon: false,
                      segments: <ButtonSegment<int>>[
                        ButtonSegment<int>(
                          value: 0,
                          label: Text(s.kindExpense),
                        ),
                        ButtonSegment<int>(value: 1, label: Text(s.kindIncome)),
                        ButtonSegment<int>(
                          value: 2,
                          label: Text(s.kindTransfer),
                        ),
                        ButtonSegment<int>(value: 3, label: Text(s.kindLoan)),
                      ],
                      selected: <int>{_kind},
                      onSelectionChanged: (values) => _saveKind(values.first),
                    ),
                  ),
                  SectionHeader(s.defaultAccount),
                  Padding(
                    padding: const EdgeInsets.only(bottom: Tokens.s8),
                    child: Text(
                      s.defaultAccountPerBookHint,
                      style: TextStyle(
                        fontSize: Tokens.fontCaption,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: RadioGroup<int>(
                      groupValue: _accountId,
                      onChanged: (value) => _saveAccount(value ?? 0),
                      child: Column(
                        children: <Widget>[
                          RadioListTile<int>(
                            value: 0,
                            title: Text(s.autoFirstAccount),
                          ),
                          for (final a in _accounts)
                            RadioListTile<int>(
                              value: a.id.toInt(),
                              title: Text(a.name),
                              subtitle: Text(
                                moneyTextOf(
                                  a.balanceCents.toInt(),
                                  currency: CurrencyScope.maybeCurrencyOf(
                                    context,
                                  ),
                                ),
                                style: TextStyle(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: Tokens.s8),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: GroupedListTile(
                      icon: Icons.restart_alt,
                      title: s.createResetAmount,
                      trailing: Switch(
                        value: _resetAmount,
                        onChanged: _saveReset,
                      ),
                      onTap: () => _saveReset(!_resetAmount),
                    ),
                  ),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: GroupedListTile(
                      icon: Icons.grid_view_outlined,
                      title: s.commonCategoryCount,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          IconButton(
                            tooltip: s.stepDown,
                            icon: const Icon(Icons.remove_circle_outline),
                            onPressed: _commonCount > 4
                                ? () => _saveCommonCount(_commonCount - 1)
                                : null,
                          ),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 96),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                s.commonCategoryCountValue(_commonCount),
                                style: TextStyle(
                                  fontSize: Tokens.fontLabel,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: s.stepUp,
                            icon: const Icon(Icons.add_circle_outline),
                            onPressed: _commonCount < 12
                                ? () => _saveCommonCount(_commonCount + 1)
                                : null,
                          ),
                        ],
                      ),
                    ),
                  ),
                  SectionHeader(s.commonRemarks),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            Tokens.s16,
                            Tokens.s12,
                            Tokens.s16,
                            Tokens.s4,
                          ),
                          child: Text(
                            s.commonRemarksHint,
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(Tokens.s12),
                          child: Builder(
                            builder: (BuildContext context) {
                              final field = TextField(
                                controller: _remarkCtrl,
                                textInputAction: TextInputAction.done,
                                onSubmitted: (_) => _addRemark(),
                                decoration: cardInputDecoration(
                                  label: s.addRemark,
                                ).copyWith(isDense: true),
                              );
                              final button = FilledButton(
                                onPressed: _addRemark,
                                child: Text(s.addRemark),
                              );
                              // 窄屏大字号下英文按钮文字较宽，横排会挤压输入框并溢出；
                              // 此时改为上下排布，保证输入框与按钮都完整可见。
                              final stacked =
                                  MediaQuery.textScalerOf(context).scale(10) >
                                      14 ||
                                  MediaQuery.sizeOf(context).width < 360;
                              if (stacked) {
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: <Widget>[
                                    field,
                                    const SizedBox(height: Tokens.s8),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: button,
                                    ),
                                  ],
                                );
                              }
                              return Row(
                                children: <Widget>[
                                  Expanded(child: field),
                                  const SizedBox(width: Tokens.s8),
                                  button,
                                ],
                              );
                            },
                          ),
                        ),
                        for (final remark in _remarks)
                          ListTile(
                            title: Text(remark),
                            trailing: IconButton(
                              tooltip: s.delete,
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => _removeRemark(remark),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
