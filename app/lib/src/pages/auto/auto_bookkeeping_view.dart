// 自动记账设置页的纯展示组件（UI-11）。
//
// 页面顺序对齐 `docs/ui-migration-v5/02-page-specs.md` §8：
// 状态卡（总开关与系统无障碍授权两个独立事实）→ 无障碍说明 → 统计 →
// 默认账本/账户与草稿模式/通知 → 草稿箱 → 支持的应用 → 已保存明细 → 隐私说明。
//
// 本文件不读 bridge、不读平台通道；所有数据和回调由页面注入，测试直接合成数据。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/components/money_text.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';
import 'auto_app_names.dart';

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
    required this.entryEnabled,
    required this.paused,
    required this.notificationPermissionGranted,
    required this.keepaliveChannelEnabled,
    required this.enabled,
    required this.draftMode,
    required this.notify,
    required this.nonRmbBook,
    required this.busy,
    this.error,
    required this.onToggleEntry,
    required this.onToggleEnabled,
    required this.onTogglePaused,
    required this.onToggleDraftMode,
    required this.onToggleNotify,
    required this.onToggleApp,
    required this.onOpenAccessibility,
    required this.onOpenNotificationSettings,
    required this.onOpenDiagnostics,
    required this.onOpenNotificationListener,
    required this.onRefresh,
    required this.onPreview,
    required this.onPickBook,
    required this.onPickAccount,
    required this.onConfirmDraft,
    required this.onDiscardDraft,
    this.onEditAndConfirmDraft,
    required this.onOpenSaved,
    this.onOpenRules,
  });

  /// 目标账本已软删横幅定位 key（A07）。
  static const Key targetBookDeletedBannerKey = Key(
    'auto_target_book_deleted_banner',
  );

  /// 通知栏总开关（入口）的测试/无障碍定位 key。
  static const Key entrySwitchKey = Key('auto_entry_switch');

  /// 自动记账开关的测试/无障碍定位 key。
  static const Key autoSwitchKey = Key('auto_auto_switch');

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

  /// 通知栏总开关（入口）当前值。
  final bool entryEnabled;

  /// 自动记账是否已暂停（只挡新识别）。
  final bool paused;

  /// Android 13+ 通知权限是否已授予。
  final bool notificationPermissionGranted;

  /// 卡片渠道是否未被系统关闭。
  final bool keepaliveChannelEnabled;

  /// 自动记账开关的当前显示值（含写入中的临时值）。
  final bool enabled;

  /// 先存草稿的当前显示值。
  final bool draftMode;

  /// 记账后通知的当前显示值。
  final bool notify;

  /// 目标账本是否为旧非人民币待审计只读（只读警告）。
  final bool nonRmbBook;

  /// 是否有写请求进行中（期间禁用所有开关，防重复提交）。
  final bool busy;

  /// 行内错误提示（写失败、预览失败等）。
  final String? error;

  /// 通知栏总开关变更。
  final ValueChanged<bool> onToggleEntry;

  /// 自动记账开关变更。
  final ValueChanged<bool> onToggleEnabled;

  /// 暂停/恢复自动记账。
  final ValueChanged<bool> onTogglePaused;

  /// 去系统设置开启通知权限/渠道。
  final VoidCallback onOpenNotificationSettings;

  /// 草稿模式变更。
  final ValueChanged<bool> onToggleDraftMode;

  /// 通知开关变更。
  final ValueChanged<bool> onToggleNotify;

  /// 单应用开关变更。
  final void Function(String key, bool enabled) onToggleApp;

  /// 去系统设置开启无障碍。
  final VoidCallback onOpenAccessibility;

  /// 打开自动记账诊断页。
  final VoidCallback onOpenDiagnostics;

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

  /// 编辑并确认草稿（B10；null = 不显示入口）。
  final ValueChanged<AutoDraftDto>? onEditAndConfirmDraft;

  /// 打开已保存明细。
  final ValueChanged<DetailDto> onOpenSaved;

  /// 打开自动记账规则管理页。
  final VoidCallback? onOpenRules;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s32,
      ),
      children: <Widget>[
        if (error != null) ...<Widget>[
          _errorCard(context, error!),
          const SizedBox(height: Tokens.s12),
        ],
        if (settings.targetBookDeleted) ...<Widget>[
          _targetBookDeletedCard(context, s),
          const SizedBox(height: Tokens.s12),
        ],
        if (nonRmbBook) ...<Widget>[
          _nonRmbCard(context, s),
          const SizedBox(height: Tokens.s12),
        ],
        _switchesCard(context, s),
        if (!notificationPermissionGranted ||
            !keepaliveChannelEnabled) ...<Widget>[
          const SizedBox(height: Tokens.s12),
          _notificationWarningCard(context, s),
        ],
        const SizedBox(height: Tokens.s12),
        _autoStatusCard(context, s),
        SectionHeader(s.autoSystemStatusTitle),
        _systemStatusCard(context, s),
        const SizedBox(height: Tokens.s12),
        _rulesEntryCard(context, s),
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

  Widget _targetBookDeletedCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final deletedName = settings.targetBookName.trim();
    final message = deletedName.isEmpty
        ? s.autoTargetBookDeletedBanner
        : '${s.autoTargetBookDeletedBanner}（$deletedName）';
    return AppCard(
      key: targetBookDeletedBannerKey,
      padding: const EdgeInsets.all(Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.warning_amber_rounded,
                size: Tokens.iconMd,
                color: scheme.error,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: Text(
                  message,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.error,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              key: const ValueKey<String>('auto_reselect_book_button'),
              onPressed: busy ? null : onPickBook,
              child: Text(s.autoTargetBookReselect),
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

  /// 两个开关：通知栏总开关（入口）与自动记账，两个事实独立。
  Widget _switchesCard(BuildContext context, RstarStrings s) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            icon: Icons.notifications_active_outlined,
            title: s.autoEntryTitle,
            subtitle: s.autoEntrySubtitle,
            trailing: Switch(
              key: entrySwitchKey,
              value: entryEnabled,
              onChanged: busy ? null : onToggleEntry,
            ),
          ),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          GroupedListTile(
            icon: Icons.power_settings_new,
            title: s.autoSwitchTitle,
            subtitle: s.autoSwitchSubtitle,
            trailing: Switch(
              key: autoSwitchKey,
              value: enabled,
              onChanged: busy ? null : onToggleEnabled,
            ),
          ),
        ],
      ),
    );
  }

  /// 权限/渠道警告：开关开着却看不到卡片时，把用户引到系统设置。
  Widget _notificationWarningCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (!notificationPermissionGranted)
                  Text(
                    s.autoPermissionWarning,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                if (!notificationPermissionGranted && !keepaliveChannelEnabled)
                  const SizedBox(height: Tokens.s4),
                if (!keepaliveChannelEnabled)
                  Text(
                    s.autoChannelWarning,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: busy ? null : onOpenNotificationSettings,
                    child: Text(s.autoWarningOpen),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 自动记账状态行：运行中 / 已暂停 / 已关闭 + 暂停/恢复。
  ///
  /// 自动关时不提供暂停点击，避免出现「自动关但仍可暂停」的未定义状态；
  /// 状态行与卡片共用同一个 paused，卡片不可见时这里仍是恢复入口。
  Widget _autoStatusCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final statusText = !enabled
        ? s.autoStatusOff
        : (paused ? s.autoStatusPaused : s.autoStatusRunning);
    final statusColor = !enabled
        ? scheme.onSurfaceVariant
        : (paused ? scheme.tertiary : scheme.primary);
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.play_circle_outline,
            title: s.autoStatusTitle,
            subtitle: s.autoStatusHint,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              0,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    statusText,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: statusColor,
                    ),
                  ),
                ),
                if (enabled)
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, Tokens.touchTarget),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s8,
                      ),
                    ),
                    onPressed: busy ? null : () => onTogglePaused(!paused),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        paused ? s.autoStatusResume : s.autoStatusPause,
                        style: const TextStyle(fontSize: Tokens.fontLabel),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 系统授权与诊断卡：无障碍、通知监听兜底、诊断入口三行同一卡片。
  ///
  /// 320dp + 1.5x 字体下标题在上、状态与动作换行显示，不截断「通知监听兜底」。
  Widget _systemStatusCard(BuildContext context, RstarStrings s) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          _accessibilityRow(context, s),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          _notificationListenerRow(context, s),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          GroupedListTile(
            icon: Icons.monitor_heart_outlined,
            title: s.autoDiagEntry,
            subtitle: s.autoDiagEntryHint,
            showChevron: true,
            onTap: busy ? null : onOpenDiagnostics,
          ),
        ],
      ),
    );
  }

  Widget _accessibilityRow(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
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
                child: Text(
                  s.autoServiceStateTitle,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            accessibilityEnabled ? s.autoServiceOn : s.autoServiceOff,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: accessibilityEnabled ? scheme.primary : scheme.error,
            ),
          ),
          if (!accessibilityEnabled) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(s.autoServiceHint, style: theme.textTheme.bodySmall),
            const SizedBox(height: Tokens.s8),
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                FilledButton.tonal(
                  onPressed: busy ? null : onOpenAccessibility,
                  child: Text(s.autoGoEnable),
                ),
                IconButton(
                  onPressed: busy ? null : onRefresh,
                  tooltip: s.refresh,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
          ] else ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                TextButton.icon(
                  onPressed: busy ? null : onPreview,
                  icon: const Icon(
                    Icons.visibility_outlined,
                    size: Tokens.iconMd,
                  ),
                  label: Text(s.autoPreviewPanel),
                ),
                IconButton(
                  onPressed: busy ? null : onRefresh,
                  tooltip: s.refresh,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _notificationListenerRow(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final statusText = notificationListenerConnected
        ? s.autoNotifListenerOn
        : notificationListenerEnabled
        ? s.autoNotifListenerPending
        : s.autoNotifListenerOff;
    final statusColor = notificationListenerConnected
        ? scheme.primary
        : notificationListenerEnabled
        ? scheme.onSurfaceVariant
        : scheme.error;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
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
                child: Text(
                  s.autoNotifListenerTitle,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            statusText,
            style: theme.textTheme.bodyMedium?.copyWith(color: statusColor),
          ),
          const SizedBox(height: Tokens.s8),
          if (!notificationListenerEnabled)
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              children: <Widget>[
                TextButton(
                  onPressed: busy ? null : onOpenNotificationListener,
                  child: Text(s.autoNotifGoEnable),
                ),
              ],
            )
          else if (!notificationListenerConnected)
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              children: <Widget>[
                IconButton(
                  onPressed: busy ? null : onRefresh,
                  tooltip: s.refresh,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            )
          else
            Icon(
              Icons.check_circle,
              size: Tokens.iconMd,
              color: scheme.primary,
            ),
        ],
      ),
    );
  }

  /// 规则管理入口：直接打开真实的 AutoRulesPage（不是占位页）。
  Widget _rulesEntryCard(BuildContext context, RstarStrings s) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: GroupedListTile(
        key: const ValueKey<String>('auto_rules_entry'),
        icon: Icons.rule,
        title: s.autoRulesEntry,
        showChevron: true,
        onTap: busy || onOpenRules == null ? null : onOpenRules,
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
                // 窄屏 / 长账本名：取值可收缩省略，不挤压左侧标题。
                Flexible(
                  child: Text(
                    bookName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: valueStyle,
                  ),
                ),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            trailingMaxWidthFactor: 0.48,
            onTap: busy ? null : onPickBook,
          ),
          GroupedListTile(
            icon: Icons.account_balance_wallet_outlined,
            title: s.autoAccountTitle,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Flexible(
                  child: Text(
                    accountName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: valueStyle,
                  ),
                ),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            trailingMaxWidthFactor: 0.48,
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
        Tokens.s12,
        Tokens.s8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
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
              // 金额封顶并按需缩放，避免 2.0x 大字号把左侧分类/备注挤出。
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: kTrailingAmountMaxWidth(context),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    moneyTextOf(
                      draft.amountCents.toInt(),
                      currency: CurrencyScope.maybeCurrencyOf(context),
                      kind: kind == 0
                          ? MoneyKind.expense
                          : kind == 1
                          ? MoneyKind.income
                          : MoneyKind.neutral,
                      signed: kind != 2,
                    ),
                    style: theme.textTheme.titleSmall?.copyWith(color: color),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s4),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Tokens.s4,
            runSpacing: Tokens.s4,
            children: <Widget>[
              if (onEditAndConfirmDraft != null)
                TextButton(
                  key: ValueKey<String>('auto_draft_edit_${draft.id}'),
                  onPressed: busy ? null : () => onEditAndConfirmDraft!(draft),
                  child: Text(s.autoDraftEditAndConfirm),
                ),
              TextButton(
                key: ValueKey<String>('auto_draft_confirm_${draft.id}'),
                onPressed: busy ? null : () => onConfirmDraft(draft),
                child: Text(s.autoDraftConfirm),
              ),
              TextButton(
                key: ValueKey<String>('auto_draft_discard_${draft.id}'),
                onPressed: busy ? null : () => onDiscardDraft(draft),
                child: Text(s.autoDraftDiscard),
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
              icon: autoAppIcon(app.key),
              title: autoAppName(app.key, s),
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
              trailing: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: kTrailingAmountMaxWidth(context),
                ),
                child: MoneyText(
                  d.amountCents.toInt(),
                  kind: d.sign == '+'
                      ? MoneyKind.income
                      : (d.sign == '-' ? MoneyKind.expense : MoneyKind.neutral),
                  signed: true,
                ),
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
}
