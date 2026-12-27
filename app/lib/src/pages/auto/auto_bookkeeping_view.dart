// 自动记账设置页的纯展示组件。
//
// 页面按「自动记账、通知、统计、系统授权、入账设置、规则、记录与草稿、隐私」
// 分组展示；逐应用开关在规则管理页，草稿与历史记录通过独立入口进入详情页。
//
// 本文件不读 bridge、不读平台通道；所有数据和回调由页面注入，测试直接合成数据。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';
import '../../skill_links.dart';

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
    this.onOpenDrafts,
    this.onOpenSavedList,
  });

  /// 目标账本已软删横幅定位 key。
  static const Key targetBookDeletedBannerKey = Key(
    'auto_target_book_deleted_banner',
  );

  /// 通知栏总开关（入口）的测试/无障碍定位 key。
  static const Key entrySwitchKey = Key('auto_entry_switch');

  /// 通知栏总开关所在行的测试定位 key。
  static const Key entrySwitchRowKey = Key('auto_entry_switch_row');

  /// 自动记账开关的测试/无障碍定位 key。
  static const Key autoSwitchKey = Key('auto_auto_switch');

  /// 草稿箱入口定位 key。
  static const Key draftsEntryKey = Key('auto_drafts_entry');

  /// 历史记录入口定位 key。
  static const Key savedEntryKey = Key('auto_saved_entry');

  /// 无障碍服务行定位 key。
  static const Key accessibilityRowKey = Key('auto_accessibility_row');

  /// 通知监听兜底行定位 key。
  static const Key notificationListenerRowKey = Key(
    'auto_notification_listener_row',
  );

  /// 预览悬浮窗行定位 key。
  static const Key previewRowKey = Key('auto_preview_row');

  /// 通知权限警告行定位 key。
  static const Key permissionWarningRowKey = Key('auto_permission_warning_row');

  /// 通知渠道警告行定位 key。
  static const Key channelWarningRowKey = Key('auto_channel_warning_row');

  /// 设置与计数。
  final AutoSettingsDto settings;

  /// 内置应用开关数据（展示归规则管理页）。
  final List<AutoAppDto> apps;

  /// 待确认草稿（主页只显示入口与数量）。
  final List<AutoDraftDto> drafts;

  /// 已保存的自动记账明细（主页只显示入口与数量）。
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

  /// 单应用开关变更（规则管理页使用；保留构造兼容）。
  final void Function(String key, bool enabled) onToggleApp;

  /// 去系统设置开启无障碍。
  final VoidCallback onOpenAccessibility;

  /// 打开自动记账诊断页。
  final VoidCallback onOpenDiagnostics;

  /// 去系统设置授予「通知使用权限」。
  final VoidCallback onOpenNotificationListener;

  /// 重新读取（页面下拉刷新使用）。
  final VoidCallback onRefresh;

  /// 预览悬浮窗。
  final VoidCallback onPreview;

  /// 选择默认账本。
  final VoidCallback onPickBook;

  /// 选择默认账户。
  final VoidCallback onPickAccount;

  /// 确认草稿（独立草稿页使用；保留构造兼容）。
  final ValueChanged<AutoDraftDto> onConfirmDraft;

  /// 删除草稿（独立草稿页使用；保留构造兼容）。
  final ValueChanged<AutoDraftDto> onDiscardDraft;

  /// 编辑并确认草稿（独立草稿页使用；null = 不显示入口）。
  final ValueChanged<AutoDraftDto>? onEditAndConfirmDraft;

  /// 打开已保存明细（独立历史页使用；保留构造兼容）。
  final ValueChanged<DetailDto> onOpenSaved;

  /// 打开自动记账规则管理页。
  final VoidCallback? onOpenRules;

  /// 打开独立草稿箱页。
  final VoidCallback? onOpenDrafts;

  /// 打开独立历史记录页。
  final VoidCallback? onOpenSavedList;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final compact = MediaQuery.textScalerOf(context).scale(1) >= 1.8;
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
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
        _autoCard(context, s, compact: compact),
        _sectionHeader(s.autoNotificationSectionTitle, compact: compact),
        _notificationsCard(context, s, compact: compact),
        _sectionHeader(s.autoStatsTitle, compact: compact),
        _statsCard(context, s),
        _sectionHeader(s.autoSystemStatusTitle, compact: compact),
        _systemStatusCard(context, s, compact: compact),
        _sectionHeader(s.autoTargetTitle, compact: compact),
        _targetsCard(context, s, compact: compact),
        _sectionHeader(s.autoRulesSectionTitle, compact: compact),
        _rulesEntryCard(context, s, compact: compact),
        const SizedBox(height: Tokens.s12),
        const AppCard(
          key: ValueKey<String>('auto_rule_skill_card'),
          padding: EdgeInsets.zero,
          child: RuleAuthorSkillCard(),
        ),
        _sectionHeader(s.autoRecordsTitle, compact: compact),
        _recordsCard(context, s, compact: compact),
        _sectionHeader(s.autoPrivacyTitle, compact: compact),
        _privacyCard(context, s),
      ],
    );
  }

  Widget _sectionHeader(String title, {required bool compact}) => SectionHeader(
    title,
    padding: compact
        ? const EdgeInsets.fromLTRB(Tokens.s4, Tokens.s8, Tokens.s4, Tokens.s4)
        : const EdgeInsets.fromLTRB(
            Tokens.s4,
            Tokens.s16,
            Tokens.s4,
            Tokens.s8,
          ),
  );

  EdgeInsetsGeometry _tilePadding(bool compact) => EdgeInsets.symmetric(
    horizontal: Tokens.s16,
    vertical: compact ? Tokens.s8 : Tokens.s12,
  );

  Widget _errorCard(BuildContext context, String message) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s12),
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
      padding: const EdgeInsets.all(Tokens.s16),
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
              const SizedBox(width: Tokens.s12),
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
          const SizedBox(height: Tokens.s12),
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
      padding: const EdgeInsets.all(Tokens.s16),
      child: Text(
        s.currencyNonRmbReadOnly,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.error,
        ),
      ),
    );
  }

  Widget _autoCard(
    BuildContext context,
    RstarStrings s, {
    required bool compact,
  }) {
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
        children: <Widget>[
          GroupedListTile(
            icon: Icons.power_settings_new,
            title: s.autoSwitchTitle,
            subtitle: s.autoSwitchSubtitle,
            padding: _tilePadding(compact),
            trailing: Switch(
              key: autoSwitchKey,
              value: enabled,
              onChanged: busy ? null : onToggleEnabled,
            ),
          ),
          _cardDivider(context),
          GroupedListTile(
            icon: Icons.play_circle_outline,
            iconColor: statusColor,
            title: statusText,
            subtitle: enabled ? s.autoStatusHint : null,
            padding: _tilePadding(compact),
            trailing: enabled
                ? compact
                      ? IconButton(
                          key: const ValueKey<String>('auto_pause_button'),
                          tooltip: paused
                              ? s.autoStatusResume
                              : s.autoStatusPause,
                          onPressed: busy
                              ? null
                              : () => onTogglePaused(!paused),
                          icon: Icon(paused ? Icons.play_arrow : Icons.pause),
                        )
                      : TextButton(
                          key: const ValueKey<String>('auto_pause_button'),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, Tokens.touchTarget),
                            padding: const EdgeInsets.symmetric(
                              horizontal: Tokens.s8,
                            ),
                          ),
                          onPressed: busy
                              ? null
                              : () => onTogglePaused(!paused),
                          child: Text(
                            paused ? s.autoStatusResume : s.autoStatusPause,
                          ),
                        )
                : null,
          ),
        ],
      ),
    );
  }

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
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Row(
        children: <Widget>[
          cell(s.autoStatDay, settings.todayCount.toInt()),
          cell(s.autoStatMonth, settings.monthCount.toInt()),
          cell(s.autoStatTotal, settings.totalCount.toInt()),
        ],
      ),
    );
  }

  Widget _notificationsCard(
    BuildContext context,
    RstarStrings s, {
    required bool compact,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            key: entrySwitchRowKey,
            icon: Icons.notifications_active_outlined,
            title: s.autoEntryTitle,
            subtitle: compact ? null : s.autoEntrySubtitle,
            padding: _tilePadding(compact),
            trailing: Switch(
              key: entrySwitchKey,
              value: entryEnabled,
              onChanged: busy ? null : onToggleEntry,
            ),
          ),
          _cardDivider(context),
          GroupedListTile(
            icon: Icons.notifications_outlined,
            title: s.autoNotifyTitle,
            subtitle: s.autoNotifySubtitle,
            padding: _tilePadding(compact),
            trailing: Switch(
              value: notify,
              onChanged: busy ? null : onToggleNotify,
            ),
          ),
          if (!notificationPermissionGranted) ...<Widget>[
            _cardDivider(context),
            GroupedListTile(
              key: permissionWarningRowKey,
              icon: Icons.notifications_off_outlined,
              iconColor: scheme.error,
              title: s.autoNotificationPermissionTitle,
              subtitle: s.autoPermissionWarning,
              padding: _tilePadding(compact),
              showChevron: true,
              onTap: busy ? null : onOpenNotificationSettings,
            ),
          ],
          if (!keepaliveChannelEnabled) ...<Widget>[
            _cardDivider(context),
            GroupedListTile(
              key: channelWarningRowKey,
              icon: Icons.notification_important_outlined,
              iconColor: scheme.error,
              title: s.autoNotificationChannelTitle,
              subtitle: s.autoChannelWarning,
              padding: _tilePadding(compact),
              showChevron: true,
              onTap: busy ? null : onOpenNotificationSettings,
            ),
          ],
        ],
      ),
    );
  }

  Widget _systemStatusCard(
    BuildContext context,
    RstarStrings s, {
    required bool compact,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final listenerStatus = notificationListenerConnected
        ? s.autoNotifListenerOn
        : notificationListenerEnabled
        ? s.autoNotifListenerPending
        : '${s.autoNotifListenerOff} · ${s.autoNotifGoEnable}';
    final listenerIconColor = notificationListenerConnected
        ? scheme.primary
        : (notificationListenerEnabled
              ? scheme.onSurfaceVariant
              : scheme.error);
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            key: accessibilityRowKey,
            icon: Icons.accessibility_new,
            iconColor: accessibilityEnabled ? scheme.primary : scheme.error,
            title: s.autoServiceStateTitle,
            subtitle: accessibilityEnabled
                ? s.autoServiceOn
                : '${s.autoServiceOff} · ${s.autoGoEnable}',
            padding: _tilePadding(compact),
            showChevron: true,
            onTap: busy ? null : onOpenAccessibility,
          ),
          _cardDivider(context),
          GroupedListTile(
            key: notificationListenerRowKey,
            icon: Icons.notifications_active_outlined,
            iconColor: listenerIconColor,
            title: s.autoNotifListenerTitle,
            subtitle: listenerStatus,
            padding: _tilePadding(compact),
            showChevron: !notificationListenerConnected,
            onTap: busy || notificationListenerConnected
                ? null
                : (notificationListenerEnabled
                      ? onRefresh
                      : onOpenNotificationListener),
          ),
          _cardDivider(context),
          GroupedListTile(
            key: previewRowKey,
            icon: Icons.visibility_outlined,
            title: s.autoPreviewPanel,
            subtitle: accessibilityEnabled
                ? s.autoPreviewHint
                : s.autoPreviewNeedService,
            padding: _tilePadding(compact),
            showChevron: accessibilityEnabled,
            onTap: busy || !accessibilityEnabled ? null : onPreview,
          ),
          _cardDivider(context),
          GroupedListTile(
            icon: Icons.monitor_heart_outlined,
            title: s.autoDiagEntry,
            subtitle: s.autoDiagEntryHint,
            padding: _tilePadding(compact),
            showChevron: true,
            onTap: busy ? null : onOpenDiagnostics,
          ),
        ],
      ),
    );
  }

  Widget _targetsCard(
    BuildContext context,
    RstarStrings s, {
    required bool compact,
  }) {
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
            key: const ValueKey<String>('auto_book_row'),
            icon: Icons.menu_book_outlined,
            title: s.autoBookTitle,
            subtitle: bookName.isEmpty ? s.notSet : bookName,
            padding: _tilePadding(compact),
            showChevron: true,
            onTap: busy ? null : onPickBook,
          ),
          _cardDivider(context),
          GroupedListTile(
            key: const ValueKey<String>('auto_account_row'),
            icon: Icons.account_balance_wallet_outlined,
            title: s.autoAccountTitle,
            subtitle: accountName,
            padding: _tilePadding(compact),
            showChevron: true,
            onTap: busy ? null : onPickAccount,
          ),
          _cardDivider(context),
          GroupedListTile(
            icon: Icons.edit_note_outlined,
            title: s.autoDraftMode,
            subtitle: s.autoDraftModeHint,
            padding: _tilePadding(compact),
            trailing: Switch(
              value: draftMode,
              onChanged: busy ? null : onToggleDraftMode,
            ),
          ),
        ],
      ),
    );
  }

  Widget _rulesEntryCard(
    BuildContext context,
    RstarStrings s, {
    required bool compact,
  }) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: GroupedListTile(
        key: const ValueKey<String>('auto_rules_entry'),
        icon: Icons.rule,
        title: s.autoRulesEntry,
        subtitle: s.autoRulesEntrySummary,
        padding: _tilePadding(compact),
        showChevron: true,
        onTap: busy || onOpenRules == null ? null : onOpenRules,
      ),
    );
  }

  Widget _recordsCard(
    BuildContext context,
    RstarStrings s, {
    required bool compact,
  }) {
    final canOpenDrafts = drafts.isNotEmpty && onOpenDrafts != null;
    final canOpenSaved = saved.isNotEmpty && onOpenSavedList != null;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            key: draftsEntryKey,
            icon: Icons.edit_note_outlined,
            title: s.autoDraftBox,
            subtitle: drafts.isEmpty
                ? s.autoDraftEmpty
                : s.autoDraftCount(drafts.length),
            padding: _tilePadding(compact),
            showChevron: canOpenDrafts,
            onTap: busy || !canOpenDrafts ? null : onOpenDrafts,
          ),
          _cardDivider(context),
          GroupedListTile(
            key: savedEntryKey,
            icon: Icons.history,
            title: s.autoSavedTitle,
            subtitle: saved.isEmpty
                ? s.autoSavedEmpty
                : s.autoSavedCount(saved.length),
            padding: _tilePadding(compact),
            showChevron: canOpenSaved,
            onTap: busy || !canOpenSaved ? null : onOpenSavedList,
          ),
        ],
      ),
    );
  }

  Widget _privacyCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Text(
        s.autoPrivacyBody,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
          height: 1.5,
        ),
      ),
    );
  }

  Widget _cardDivider(BuildContext context) => Divider(
    height: Tokens.borderWidth,
    thickness: Tokens.borderWidth,
    color: Tokens.hairlineOf(context),
  );

  String _bookName(int id) {
    for (final book in books) {
      if (book.id == id) return book.name;
    }
    return '';
  }

  String _accountName(int id) {
    for (final account in accounts) {
      if (account.id == id) return account.name;
    }
    return '';
  }
}
