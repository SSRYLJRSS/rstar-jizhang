// 自动记账设置页的纯展示组件（UI-11）。
//
// 页面顺序对齐 `docs/ui-migration-v5/02-page-specs.md` §8：
// 状态卡（总开关与系统无障碍授权两个独立事实）→ 无障碍说明 → 统计 →
// 默认账本/账户与草稿模式/通知 → 草稿箱 → 支持的应用 → 已保存明细 → 隐私说明。
//
// 本文件不读 bridge、不读平台通道；所有数据和回调由页面注入，测试直接合成数据。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/components/money_text.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 自动记账设置页展示体。
class AutoBookkeepingView extends StatelessWidget {
  /// 创建展示体。
  const AutoBookkeepingView({
    super.key,
    required this.settings,
    required this.apps,
    required this.drafts,
    required this.saved,
    required this.books,
    required this.accounts,
    required this.accessibilityEnabled,
    required this.notificationListenerEnabled,
    required this.notificationListenerConnected,
    required this.enabled,
    required this.draftMode,
    required this.notify,
    required this.nonRmbBook,
    required this.busy,
    this.error,
    required this.onToggleEnabled,
    required this.onToggleDraftMode,
    required this.onToggleNotify,
    required this.onToggleApp,
    required this.onOpenAccessibility,
    required this.onOpenNotificationListener,
    required this.onRefresh,
    required this.onPreview,
    required this.onPickBook,
    required this.onPickAccount,
    required this.onConfirmDraft,
    required this.onDiscardDraft,
    required this.onOpenSaved,
  });

  /// 应用内总开关的测试/无障碍定位 key。
  static const Key masterSwitchKey = Key('auto_master_switch');

  /// 设置与计数。
  final AutoSettingsDto settings;

  /// 已叠加本页未落盘开关值的应用列表。
  final List<AutoAppDto> apps;

  /// 待确认草稿。
  final List<AutoDraftDto> drafts;

  /// 已保存的自动记账明细。
  final List<DetailDto> saved;

  /// 可选账本。
  final List<BookDto> books;

  /// 目标账本下的可选账户。
  final List<AccountDto> accounts;

  /// 系统无障碍服务是否已开启（独立于 [enabled]）。
  final bool accessibilityEnabled;

  /// 系统「通知使用权限」是否已授予（通知监听兜底）。
  final bool notificationListenerEnabled;

  /// 已授权的通知监听服务是否已实际连接。
  final bool notificationListenerConnected;

  /// 应用内总开关的当前显示值（含写入中的临时值）。
  final bool enabled;

  /// 先存草稿的当前显示值。
  final bool draftMode;

  /// 记账后通知的当前显示值。
  final bool notify;

  /// 目标账本是否为非人民币（只读警告）。
  final bool nonRmbBook;

  /// 是否有写请求进行中（期间禁用所有开关，防重复提交）。
  final bool busy;

  /// 行内错误提示（写失败、预览失败等）。
  final String? error;

  /// 总开关变更。
  final ValueChanged<bool> onToggleEnabled;

  /// 草稿模式变更。
  final ValueChanged<bool> onToggleDraftMode;

  /// 通知开关变更。
  final ValueChanged<bool> onToggleNotify;

  /// 单应用开关变更。
  final void Function(String key, bool enabled) onToggleApp;

  /// 去系统设置开启无障碍。
  final VoidCallback onOpenAccessibility;

  /// 去系统设置授予「通知使用权限」。
  final VoidCallback onOpenNotificationListener;

  /// 重新读取（含从系统设置返回后重读）。
  final VoidCallback onRefresh;

  /// 预览悬浮窗。
  final VoidCallback onPreview;

  /// 选择默认账本。
  final VoidCallback onPickBook;

  /// 选择默认账户。
  final VoidCallback onPickAccount;

  /// 确认草稿。
  final ValueChanged<AutoDraftDto> onConfirmDraft;

  /// 删除草稿。
  final ValueChanged<AutoDraftDto> onDiscardDraft;

  /// 打开已保存明细。
  final ValueChanged<DetailDto> onOpenSaved;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return ListView(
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
        if (error != null) ...<Widget>[
          _errorCard(context, error!),
          const SizedBox(height: Tokens.s12),
        ],
        if (nonRmbBook) ...<Widget>[
          _nonRmbCard(context, s),
          const SizedBox(height: Tokens.s12),
        ],
        _statusCard(context, s),
        if (!accessibilityEnabled) ...<Widget>[
          const SizedBox(height: Tokens.s12),
          _serviceHintCard(context, s),
        ],
        SectionHeader(s.autoStatsTitle),
        _statsCard(context, s),
        SectionHeader(s.autoTargetTitle),
        _targetsCard(context, s),
        SectionHeader(
          s.autoDraftBox,
          trailing: drafts.isEmpty
              ? null
              : Text(
                  s.autoDraftCount(drafts.length),
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
        ),
        _draftsCard(context, s),
        SectionHeader(s.autoAppsTitle),
        _appsCard(context, s),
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
    );
  }

  Widget _errorCard(BuildContext context, String message) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: scheme.error),
            ),
          ),
        ],
      ),
    );
  }

  Widget _nonRmbCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s12),
      child: Text(
        s.currencyNonRmbReadOnly,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.error,
        ),
      ),
    );
  }

  /// 状态卡：应用内总开关与系统无障碍授权两个独立事实。
  Widget _statusCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            icon: Icons.power_settings_new,
            title: s.autoMasterSwitchTitle,
            subtitle: s.autoMasterSwitchSubtitle,
            trailing: Switch(
              key: masterSwitchKey,
              value: enabled,
              onChanged: busy ? null : onToggleEnabled,
            ),
          ),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s8,
              Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.accessibility_new,
                  size: Tokens.iconLg,
                  color: accessibilityEnabled
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        s.autoServiceStateTitle,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        accessibilityEnabled
                            ? s.autoServiceOn
                            : s.autoServiceOff,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: accessibilityEnabled
                              ? scheme.primary
                              : scheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  onPressed: busy ? null : onRefresh,
                  tooltip: s.refresh,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
          ),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s8,
              Tokens.s12,
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.notifications_active_outlined,
                  size: Tokens.iconLg,
                  color: notificationListenerConnected
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        s.autoNotifListenerTitle,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        notificationListenerConnected
                            ? s.autoNotifListenerOn
                            : notificationListenerEnabled
                            ? s.autoNotifListenerPending
                            : s.autoNotifListenerOff,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: notificationListenerConnected
                              ? scheme.primary
                              : notificationListenerEnabled
                              ? scheme.onSurfaceVariant
                              : scheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
                if (!notificationListenerEnabled)
                  TextButton(
                    onPressed: busy ? null : onOpenNotificationListener,
                    child: Text(s.autoNotifGoEnable),
                  )
                else if (!notificationListenerConnected)
                  IconButton(
                    onPressed: busy ? null : onRefresh,
                    tooltip: s.refresh,
                    icon: const Icon(Icons.refresh),
                  )
                else
                  Icon(
                    Icons.check_circle,
                    size: Tokens.iconMd,
                    color: scheme.primary,
                  ),
              ],
            ),
          ),
          if (accessibilityEnabled)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s8,
                Tokens.s8,
              ),
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: busy ? null : onPreview,
                  icon: const Icon(
                    Icons.visibility_outlined,
                    size: Tokens.iconMd,
                  ),
                  label: Text(s.autoPreviewPanel),
                ),
              ),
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
          Wrap(
            spacing: Tokens.s12,
            runSpacing: Tokens.s8,
            children: <Widget>[
              FilledButton.tonal(
                onPressed: busy ? null : onOpenAccessibility,
                child: Text(s.autoGoEnable),
              ),
              TextButton(
                onPressed: busy ? null : onRefresh,
                child: Text(s.refresh),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 今日 / 本月 / 累计 三列统计（数据全部来自真实设置快照）。
  Widget _statsCard(BuildContext context, RstarStrings s) {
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
          cell(s.autoStatDay, settings.todayCount.toInt()),
          cell(s.autoStatMonth, settings.monthCount.toInt()),
          cell(s.autoStatTotal, settings.totalCount.toInt()),
        ],
      ),
    );
  }

  Widget _targetsCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final valueStyle = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final bookName = _bookName(settings.bookId.toInt());
    // 默认账户 0 表示「未设置」，按支付页识别；绝不自动回落到第一个账户。
    final accountName = settings.defaultAccountId.toInt() > 0
        ? _accountName(settings.defaultAccountId.toInt())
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
                Text(bookName, style: valueStyle),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            onTap: busy ? null : onPickBook,
          ),
          GroupedListTile(
            icon: Icons.account_balance_wallet_outlined,
            title: s.autoAccountTitle,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(accountName, style: valueStyle),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            onTap: busy ? null : onPickAccount,
          ),
          GroupedListTile(
            icon: Icons.edit_note_outlined,
            title: s.autoDraftMode,
            subtitle: s.autoDraftModeHint,
            trailing: Switch(
              value: draftMode,
              onChanged: busy ? null : onToggleDraftMode,
            ),
          ),
          GroupedListTile(
            icon: Icons.notifications_outlined,
            title: s.autoNotifyTitle,
            subtitle: s.autoNotifySubtitle,
            trailing: Switch(
              value: notify,
              onChanged: busy ? null : onToggleNotify,
            ),
          ),
        ],
      ),
    );
  }

  /// 草稿箱：待确认草稿（金额、账户、时间、备注、保存/删除）。
  Widget _draftsCard(BuildContext context, RstarStrings s) {
    if (drafts.isEmpty) {
      return AppCard(
        child: EmptyState(message: s.autoDraftEmpty, compact: true),
      );
    }
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[for (final d in drafts) _draftRow(context, s, d)],
      ),
    );
  }

  Widget _draftRow(BuildContext context, RstarStrings s, AutoDraftDto draft) {
    final theme = Theme.of(context);
    final kind = draft.kind.toInt();
    final (IconData icon, Color color, String sign) = switch (kind) {
      1 => (Icons.south_west, Tokens.incomeOf(context), '+'),
      2 => (Icons.swap_horiz, theme.colorScheme.onSurface, ''),
      _ => (Icons.north_east, Tokens.expenseOf(context), '-'),
    };
    final account = draft.accountName.isEmpty
        ? s.autoAccountNone
        : (draft.targetName.isEmpty
              ? draft.accountName
              : '${draft.accountName} → ${draft.targetName}');
    final title = draft.categoryName.isEmpty
        ? s.uncategorized
        : draft.categoryName;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s8,
        Tokens.s8,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: Tokens.iconLg, color: color),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: Tokens.s4),
                Text(
                  '${localMmddHhmm(draft.timeMs.toInt())} · $account',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (draft.note.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Tokens.s4),
                  Text(
                    draft.note,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Tokens.s8),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Text(
                '$sign¥${formatCents(draft.amountCents.toInt())}',
                style: theme.textTheme.titleSmall?.copyWith(color: color),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  TextButton(
                    onPressed: busy ? null : () => onConfirmDraft(draft),
                    child: Text(s.autoDraftConfirm),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => onDiscardDraft(draft),
                    child: Text(s.autoDraftDiscard),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _appsCard(BuildContext context, RstarStrings s) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final app in apps)
            GroupedListTile(
              icon: _appIcon(app.key),
              title: _appName(app.key, s),
              trailing: Switch(
                key: ValueKey<String>('auto_app_switch_${app.key}'),
                value: app.enabled,
                onChanged: busy ? null : (v) => onToggleApp(app.key, v),
              ),
            ),
        ],
      ),
    );
  }

  Widget _savedCard(BuildContext context, RstarStrings s) {
    if (saved.isEmpty) {
      return AppCard(
        child: EmptyState(message: s.autoSavedEmpty, compact: true),
      );
    }
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final d in saved)
            GroupedListTile(
              icon: Icons.receipt_outlined,
              title: d.categoryName.isEmpty ? s.uncategorized : d.categoryName,
              subtitle:
                  '${localMmddHhmm(d.timeMs.toInt())} · ${accountText(d)}${d.remark.isEmpty ? '' : ' · ${d.remark}'}',
              trailing: MoneyText(
                d.amountCents.toInt(),
                kind: d.sign == '+'
                    ? MoneyKind.income
                    : (d.sign == '-' ? MoneyKind.expense : MoneyKind.neutral),
                signed: true,
              ),
              onTap: () => onOpenSaved(d),
            ),
        ],
      ),
    );
  }

  String _bookName(int id) {
    for (final b in books) {
      if (b.id == id) return b.name;
    }
    return '';
  }

  String _accountName(int id) {
    for (final a in accounts) {
      if (a.id == id) return a.name;
    }
    return '';
  }

  String _appName(String key, RstarStrings s) => switch (key) {
    'alipay' => s.autoAppAlipay,
    'wechat' => s.autoAppWechat,
    'jd' => s.autoAppJd,
    'taobao' => s.autoAppTaobao,
    'meituan' => s.autoAppMeituan,
    'douyin' => s.autoAppDouyin,
    'unionpay' => s.autoAppUnionpay,
    'dcep' => s.autoAppDcep,
    'mybank' => s.autoAppMybank,
    _ => key,
  };

  IconData _appIcon(String key) => switch (key) {
    'alipay' => Icons.account_balance_wallet_outlined,
    'wechat' => Icons.chat_bubble_outline,
    'jd' => Icons.shopping_bag_outlined,
    'taobao' => Icons.storefront_outlined,
    'meituan' => Icons.restaurant_outlined,
    'douyin' => Icons.music_note_outlined,
    'unionpay' => Icons.credit_card_outlined,
    'dcep' => Icons.payments_outlined,
    'mybank' => Icons.account_balance_outlined,
    _ => Icons.apps,
  };
}
