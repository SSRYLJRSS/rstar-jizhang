// 自动记账设置页（WP-23a）。
//
// 数据全部来自 bridge（`auto_settings` / `auto_apps` / `list_auto_details`）；
// 无障碍是否开启经平台通道读取系统设置（`PlatformChannel.isAccessibilityEnabled`）。
// 页面只负责展示与写配置，门控逻辑在 Rust 侧（`auto.rs::store_once`）。
//
// 规格：`docs/ui-spec/01-app-map.md` §24、原版 strings `auto_*`。
library;

import 'package:material_ui/material_ui.dart';

import '../calendar.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../rust/api.dart';

/// 自动记账设置页。
class AutoBookkeepingPage extends StatefulWidget {
  /// 创建自动记账设置页。
  const AutoBookkeepingPage({super.key});

  @override
  State<AutoBookkeepingPage> createState() => _AutoBookkeepingPageState();
}

class _AutoBookkeepingPageState extends State<AutoBookkeepingPage> {
  AutoSettingsDto? _settings;
  List<AutoAppDto> _apps = const <AutoAppDto>[];
  List<DetailDto> _saved = const <DetailDto>[];
  List<AutoDraftDto> _drafts = const <AutoDraftDto>[];
  List<BookDto> _books = const <BookDto>[];
  List<AccountDto> _accounts = const <AccountDto>[];
  bool _accessibility = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final now = DateTime.now();
      // 先取生效账本 id（含配置回落），再按该账本的月起算日算本地账单月窗口，
      // 保证自动“本月”与首页账单月完全一致（RP-02/B6）。
      final probe = await autoSettings(
        nowMs: now.millisecondsSinceEpoch,
        utcOffsetMs: now.timeZoneOffset.inMilliseconds,
      );
      final books = await listBooks();
      var monthStart = info.monthStart;
      for (final b in books) {
        if (b.id.toInt() == probe.bookId.toInt()) {
          monthStart = b.monthStart.toInt();
          break;
        }
      }
      final windows = LocalWindows(now, monthStart);
      final settings = await autoSettingsWindow(
        dayStartMs: windows.day.startMs,
        dayEndMs: windows.day.endMs,
        monthStartMs: windows.month.startMs,
        monthEndMs: windows.month.endMs,
      );
      final apps = await autoApps();
      final saved = await listAutoDetails(bookId: settings.bookId, limit: 50);
      final drafts = await autoDrafts();
      final accounts = await listAccounts(bookId: settings.bookId);
      final accessibility = await PlatformChannel.isAccessibilityEnabled();
      if (!mounted) return;
      setState(() {
        _settings = settings;
        _apps = apps;
        _saved = saved;
        _drafts = drafts;
        _books = books;
        _accounts = accounts;
        _accessibility = accessibility;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = errorText(e));
    }
  }

  /// 写配置（整组值一起写；bridge 侧校验账本/账户归属）。
  Future<void> _save({
    bool? enabled,
    bool? notify,
    int? bookId,
    int? accountId,
    List<String>? disabledApps,
    bool? draftMode,
  }) async {
    final s = _settings;
    if (s == null || _busy) return;
    setState(() => _busy = true);
    try {
      await setAutoSettings(
        enabled: enabled ?? s.enabled,
        notify: notify ?? s.notify,
        bookId: bookId ?? s.bookId,
        defaultAccountId: accountId ?? s.defaultAccountId,
        disabledApps: disabledApps ?? s.disabledApps,
        draftMode: draftMode ?? s.draftMode,
      );
      await _reload();
    } catch (e) {
      if (!mounted) return;
      _toast(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _bookName(int id) {
    for (final b in _books) {
      if (b.id == id) return b.name;
    }
    return '';
  }

  String _accountName(int id) {
    for (final a in _accounts) {
      if (a.id == id) return a.name;
    }
    return '';
  }

  String _appName(String key, RstarStrings s) => switch (key) {
        'alipay' => s.autoAppAlipay,
        'wechat' => s.autoAppWechat,
        'unionpay' => s.autoAppUnionpay,
        'jd' => s.autoAppJd,
        'taobao' => s.autoAppTaobao,
        'meituan' => s.autoAppMeituan,
        'douyin' => s.autoAppDouyin,
        'pdd' => s.autoAppPdd,
        'dcep' => s.autoAppDcep,
        'mybank' => s.autoAppMybank,
        _ => key,
      };

  IconData _appIcon(String key) => switch (key) {
        'alipay' => Icons.account_balance_wallet_outlined,
        'wechat' => Icons.chat_bubble_outline,
        'unionpay' => Icons.credit_card,
        'jd' => Icons.shopping_bag_outlined,
        'taobao' => Icons.storefront_outlined,
        'meituan' => Icons.restaurant_outlined,
        'douyin' => Icons.music_note_outlined,
        'pdd' => Icons.local_mall_outlined,
        'dcep' => Icons.payments_outlined,
        'mybank' => Icons.account_balance_outlined,
        _ => Icons.apps,
      };

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final settings = _settings;
    return Scaffold(
      appBar: AppBar(),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s8,
          Tokens.s8,
          Tokens.s8,
          Tokens.s32,
        ),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s8,
              Tokens.s8,
              Tokens.s16,
            ),
            child: Text(s.autoTitle, style: theme.textTheme.headlineLarge),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Text(
                _error!,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          if (settings == null && _error == null)
            const Padding(
              padding: EdgeInsets.all(Tokens.s24),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (settings != null) ...<Widget>[
            _switchCard(context, s, settings),
            if (!_accessibility) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              _serviceHintCard(context, s),
            ] else
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _previewPanel,
                  child: Text(s.autoPreviewPanel),
                ),
              ),
            const SizedBox(height: Tokens.s12),
            _statsCard(context, s, settings),
            SectionHeader(s.autoAppsTitle),
            _appsCard(context, s, settings),
            SectionHeader(s.autoTargetTitle),
            _targetsCard(context, s, settings),
            if (_drafts.isNotEmpty) ...<Widget>[
              SectionHeader(s.autoDraftBox),
              _draftsCard(context, s),
            ],
            SectionHeader(s.autoSavedTitle),
            _savedCard(context, s),
            SectionHeader(s.autoPrivacyTitle),
            AppCard(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Text(
                s.autoPrivacyBody,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 总开关卡（左侧标题 + 副标题 = 无障碍服务状态，右侧 Switch）。
  Widget _switchCard(
    BuildContext context,
    RstarStrings s,
    AutoSettingsDto settings,
  ) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s4,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(s.autoTitle, style: theme.textTheme.titleMedium),
                const SizedBox(height: Tokens.s4),
                Text(
                  _accessibility ? s.autoServiceOn : s.autoServiceOff,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _accessibility
                        ? theme.colorScheme.primary
                        : theme.colorScheme.error,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: settings.enabled,
            onChanged: _busy ? null : (v) => _save(enabled: v),
          ),
        ],
      ),
    );
  }

  /// 未开启无障碍时的说明卡（用户手动去系统设置开启）。
  Widget _serviceHintCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.autoServiceHint, style: theme.textTheme.bodyMedium),
          const SizedBox(height: Tokens.s12),
          Row(
            children: <Widget>[
              FilledButton.tonal(
                onPressed: () async {
                  await PlatformChannel.openAccessibilitySettings();
                },
                child: Text(s.autoGoEnable),
              ),
              const SizedBox(width: Tokens.s12),
              TextButton(
                onPressed: _reload,
                child: Text(s.refresh),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 今日 / 本月 / 累计 三列统计。
  Widget _statsCard(
    BuildContext context,
    RstarStrings s,
    AutoSettingsDto settings,
  ) {
    final theme = Theme.of(context);
    Widget cell(String label, int value) => Expanded(
          child: Column(
            children: <Widget>[
              Text(
                '$value',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s16),
      child: Row(
        children: <Widget>[
          cell(s.autoStatDay, settings.todayCount),
          cell(s.autoStatMonth, settings.monthCount),
          cell(s.autoStatTotal, settings.totalCount),
        ],
      ),
    );
  }

  Widget _appsCard(
    BuildContext context,
    RstarStrings s,
    AutoSettingsDto settings,
  ) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final app in _apps)
            GroupedListTile(
              icon: _appIcon(app.key),
              title: _appName(app.key, s),
              trailing: Switch(
                value: app.enabled,
                onChanged: _busy
                    ? null
                    : (v) async {
                        setState(() => _busy = true);
                        try {
                          await setAutoAppEnabled(key: app.key, enabled: v);
                          await _reload();
                        } catch (e) {
                          _toast(e.toString());
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
              ),
            ),
        ],
      ),
    );
  }

  Widget _targetsCard(
    BuildContext context,
    RstarStrings s,
    AutoSettingsDto settings,
  ) {
    final theme = Theme.of(context);
    final bookName = _bookName(settings.bookId);
    final accountName = settings.defaultAccountId > 0
        ? _accountName(settings.defaultAccountId)
        : s.autoAccountNone;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            icon: Icons.menu_book_outlined,
            title: s.autoBookTitle,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  bookName,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            onTap: _pickBook,
          ),
          GroupedListTile(
            icon: Icons.account_balance_wallet_outlined,
            title: s.autoAccountTitle,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  accountName,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            onTap: _pickAccount,
          ),
          GroupedListTile(
            icon: Icons.edit_note_outlined,
            title: s.autoDraftMode,
            subtitle: s.autoDraftModeHint,
            trailing: Switch(
              value: settings.draftMode,
              onChanged: _busy ? null : (v) => _save(draftMode: v),
            ),
          ),
          GroupedListTile(
            icon: Icons.notifications_outlined,
            title: s.autoNotifyTitle,
            subtitle: s.autoNotifySubtitle,
            trailing: Switch(
              value: settings.notify,
              onChanged: _busy ? null : (v) => _save(notify: v),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _pickBook() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.autoBookTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          for (final b in _books)
            GroupedListTile(
              icon: Icons.menu_book_outlined,
              title: b.name,
              onTap: () => Navigator.of(context).pop<int>(b.id),
            ),
        ],
      ),
    );
    if (picked != null) {
      await _save(bookId: picked, accountId: 0);
    }
  }

  Future<void> _pickAccount() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.autoAccountTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.block_outlined,
            title: s.autoAccountNone,
            onTap: () => Navigator.of(context).pop<int>(-1),
          ),
          for (final a in _accounts)
            GroupedListTile(
              icon: Icons.account_balance_wallet_outlined,
              title: a.name,
              onTap: () => Navigator.of(context).pop<int>(a.id),
            ),
        ],
      ),
    );
    if (picked != null) {
      await _save(accountId: picked < 0 ? 0 : picked);
    }
  }

  /// 预览悬浮窗（验收/调试）：造合成草稿 → 让无障碍服务弹面板。
  Future<void> _previewPanel() async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final draftId = await autoPreviewPanel(nowMs: now);
      final shown = await PlatformChannel.showPreviewPanel(draftId);
      if (!shown && mounted) {
        _toast(stringsOf(context).autoServiceOff);
      }
      await _reload();
    } catch (e) {
      if (mounted) _toast(errorText(e));
    }
  }

  /// 草稿箱：待确认草稿（保存/删除）。
  Widget _draftsCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final d in _drafts)
            GroupedListTile(
              icon: Icons.edit_note_outlined,
              title: d.categoryName.isEmpty ? s.uncategorized : d.categoryName,
              subtitle:
                  '${localMmddHhmm(d.timeMs)} · ${d.accountName.isEmpty ? s.autoAccountNone : d.accountName}${d.note.isEmpty ? '' : ' · ${d.note}'}',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    '¥${formatCents(d.amountCents)}',
                    style: theme.textTheme.titleSmall,
                  ),
                  const SizedBox(width: Tokens.s8),
                  TextButton(
                    onPressed: () => _confirmDraft(d),
                    child: Text(s.autoDraftConfirm),
                  ),
                  TextButton(
                    onPressed: () => _discardDraft(d),
                    child: Text(s.autoDraftDiscard),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _confirmDraft(AutoDraftDto d) async {
    final s = stringsOf(context);
    try {
      await autoConfirmDraft(
        draftId: d.id,
        kind: d.kind,
        amountCents: d.amountCents,
        categoryId: 0,
        accountId: 0,
        targetAccountId: 0,
        remark: d.note,
        nowMs: DateTime.now().millisecondsSinceEpoch,
        langTag: 'zh',
      );
      await _reload();
      if (mounted) _toast(s.autoDraftConfirmed);
    } catch (e) {
      if (mounted) _toast(errorText(e));
    }
  }

  Future<void> _discardDraft(AutoDraftDto d) async {
    try {
      await autoDiscardDraft(draftId: d.id);
      await _reload();
    } catch (e) {
      if (mounted) _toast(errorText(e));
    }
  }

  Widget _savedCard(BuildContext context, RstarStrings s) {
    if (_saved.isEmpty) {
      return AppCard(
        child: EmptyState(
          message: s.autoSavedEmpty,
          compact: true,
        ),
      );
    }
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final d in _saved)
            GroupedListTile(
              icon: Icons.receipt_outlined,
              title: d.categoryName.isEmpty ? s.uncategorized : d.categoryName,
              subtitle:
                  '${localMmddHhmm(d.timeMs)} · ${accountText(d)}${d.remark.isEmpty ? '' : ' · ${d.remark}'}',
              trailing: MoneyText(
                d.amountCents,
                kind: d.sign == '+'
                    ? MoneyKind.income
                    : (d.sign == '-' ? MoneyKind.expense : MoneyKind.neutral),
                signed: true,
              ),
              onTap: () async {
                await Navigator.of(context).pushNamed(
                  '/create',
                  arguments: d.id,
                );
                await _reload();
              },
            ),
        ],
      ),
    );
  }
}
