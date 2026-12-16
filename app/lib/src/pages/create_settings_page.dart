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
import '../l10n.dart';
import '../rust/api.dart';

/// 新建账单默认类型键。
const String kCreateDefaultKindKey = 'create_default_kind';

/// 新建账单默认账户键（0/空 = 自动第一个）。
const String kCreateDefaultAccountKey = 'create_default_account';

/// 「再记一笔」时是否清空金额（1/空 = 是）。
const String kCreateResetAmountKey = 'create_reset_amount';

/// 常用备注（JSON 字符串数组）。
const String kCreateCommonRemarksKey = 'create_common_remarks';

/// 常用分类数量（4..12，默认 8）。
const String kCreateCommonCategoryCountKey = 'create_common_category_count';

/// 记账默认项页。
class CreateSettingsPage extends StatefulWidget {
  /// 创建页面。
  const CreateSettingsPage({super.key});

  @override
  State<CreateSettingsPage> createState() => _CreateSettingsPageState();
}

class _CreateSettingsPageState extends State<CreateSettingsPage> {
  List<AccountRowDto> _accounts = const <AccountRowDto>[];
  int _kind = 0;
  int _accountId = 0;
  bool _resetAmount = true;
  int _commonCount = 8;
  List<String> _remarks = <String>[];
  bool _loading = true;
  final TextEditingController _remarkCtrl = TextEditingController();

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
    try {
      final info = await ensureDb();
      final page = await listAccountsFull(bookId: info.bookId);
      final kind = int.tryParse(await getConfig(key: kCreateDefaultKindKey));
      final account = int.tryParse(
        await getConfig(key: kCreateDefaultAccountKey),
      );
      final reset = await getConfig(key: kCreateResetAmountKey);
      final count = int.tryParse(
        await getConfig(key: kCreateCommonCategoryCountKey),
      );
      final remarksRaw = await getConfig(key: kCreateCommonRemarksKey);
      if (!mounted) return;
      setState(() {
        _accounts = page.accounts;
        _kind = (kind ?? 0).clamp(0, 3);
        _accountId = account ?? 0;
        _resetAmount = reset.isEmpty || reset == '1';
        _commonCount = (count ?? 8).clamp(4, 12);
        _remarks = _parseRemarks(remarksRaw);
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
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

  Future<void> _saveKind(int value) async {
    setState(() => _kind = value);
    await setConfig(key: kCreateDefaultKindKey, value: '$value');
  }

  Future<void> _saveAccount(int value) async {
    setState(() => _accountId = value);
    await setConfig(key: kCreateDefaultAccountKey, value: '$value');
  }

  Future<void> _saveReset(bool value) async {
    setState(() => _resetAmount = value);
    await setConfig(key: kCreateResetAmountKey, value: value ? '1' : '0');
  }

  Future<void> _saveCommonCount(int value) async {
    final count = value.clamp(4, 12);
    setState(() => _commonCount = count);
    await setConfig(key: kCreateCommonCategoryCountKey, value: '$count');
  }

  Future<void> _persistRemarks() async {
    await setConfig(key: kCreateCommonRemarksKey, value: jsonEncode(_remarks));
  }

  Future<void> _addRemark() async {
    final text = _remarkCtrl.text.trim();
    if (text.isEmpty || _remarks.contains(text)) return;
    setState(() {
      _remarks = <String>[..._remarks, text];
      _remarkCtrl.clear();
    });
    await _persistRemarks();
  }

  Future<void> _removeRemark(String text) async {
    setState(() => _remarks = _remarks.where((e) => e != text).toList());
    await _persistRemarks();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(s.createDefaultsTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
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
                      ButtonSegment<int>(value: 0, label: Text(s.kindExpense)),
                      ButtonSegment<int>(value: 1, label: Text(s.kindIncome)),
                      ButtonSegment<int>(value: 2, label: Text(s.kindTransfer)),
                      ButtonSegment<int>(value: 3, label: Text(s.kindLoan)),
                    ],
                    selected: <int>{_kind},
                    onSelectionChanged: (values) => _saveKind(values.first),
                  ),
                ),
                SectionHeader(s.defaultAccount),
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
                              style: TextStyle(color: scheme.onSurfaceVariant),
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
                          icon: const Icon(Icons.remove_circle_outline),
                          onPressed: _commonCount > 4
                              ? () => _saveCommonCount(_commonCount - 1)
                              : null,
                        ),
                        Text(s.commonCategoryCountValue(_commonCount)),
                        IconButton(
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
                        child: Row(
                          children: <Widget>[
                            Expanded(
                              child: TextField(
                                controller: _remarkCtrl,
                                textInputAction: TextInputAction.done,
                                onSubmitted: (_) => _addRemark(),
                                decoration: cardInputDecoration(
                                  label: s.addRemark,
                                ).copyWith(isDense: true),
                              ),
                            ),
                            const SizedBox(width: Tokens.s8),
                            FilledButton(
                              onPressed: _addRemark,
                              child: Text(s.addRemark),
                            ),
                          ],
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
    );
  }
}
