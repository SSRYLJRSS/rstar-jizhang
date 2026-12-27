// 启动数据库救援页（A17 / ADR-0087）：当启动闸门检测到 `RESCUE_ERR:*`、
// `.rollback-incomplete` 或 `rules_rescue_blocked` 时阻断进入 `AppShell`。
//
// 安全与交互边界：
// - 只展示服务端脱敏后的候选元数据（不显示、不拼接任何本机绝对路径）；
// - 流程：校验 → 预览计数与摘要 → 二次确认恢复 → 成功后可选清理损坏现场或保留现场；
// - 全部二次确认弹层在组件内部渲染（不依赖父级 Navigator），因为本页由
//   `MaterialApp.builder` 直接挂载在根 Navigator 之上；
// - 任意异步错误只映射稳定错误码文案，清理忙碌状态后允许继续重试或换选副本。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart'
    show
        AppInfo,
        BridgeError,
        DbRescueCandidateDto,
        DbRescueInfoDto,
        RescueVerifyDto,
        commitDbRescue,
        discardDbRescueArtifacts,
        inspectDbRescue,
        verifyRescueCandidate;

/// 救援页扫描函数签名。
typedef RescueInspector = Future<DbRescueInfoDto> Function(String dir);

/// 救援候选校验函数签名。
typedef RescueVerifier = Future<RescueVerifyDto> Function(
  String dir,
  String candidateId,
);

/// 救援提交函数签名。
typedef RescueCommitter = Future<AppInfo> Function(
  String dir,
  String candidateId,
  String confirmToken,
);

/// 救援现场清理函数签名。
typedef RescueDiscarder = Future<void> Function(
  String dir,
  String confirmToken,
);

/// 救援流程页 Scaffold Key（兼容启动闸门与回归测试）。
const Key rescuePageScaffoldKey = Key('startup-rescue-blocked-page');

/// 重试启动闸门按钮 Key（兼容 `migration_gate_test`）。
const Key rescueRetryStartupKey = Key('startup-error-retry');

/// 退出应用按钮 Key（兼容 `migration_gate_test`）。
const Key rescueQuitKey = Key('startup-error-quit');

/// 重试扫描救援信息按钮 Key。
const Key rescueScanRetryKey = Key('rescue-scan-retry');

/// 提交恢复按钮 Key。
const Key rescueRestoreButtonKey = Key('rescue-restore-button');

/// 恢复二次确认弹窗确认按钮 Key。
const Key rescueRestoreConfirmKey = Key('rescue-restore-confirm');

/// 清理损坏现场按钮 Key。
const Key rescueCleanupButtonKey = Key('rescue-cleanup-button');

/// 清理二次确认弹窗确认按钮 Key。
const Key rescueCleanupConfirmKey = Key('rescue-cleanup-confirm');

/// 取消清理并保留现场按钮 Key。
const Key rescueCleanupKeepKey = Key('rescue-cleanup-keep');

/// 恢复成功后进入账本按钮 Key。
const Key rescueContinueButtonKey = Key('rescue-continue-button');

/// 放弃救援并清理现场按钮 Key。
const Key rescueAbandonButtonKey = Key('rescue-abandon-button');

/// 放弃救援二次确认弹窗确认按钮 Key。
const Key rescueAbandonConfirmKey = Key('rescue-abandon-confirm');

/// 候选卡片 Key。
Key rescueCandidateCardKey(String candidateId) =>
    Key('rescue-candidate-$candidateId');

/// 候选校验按钮 Key。
Key rescueVerifyButtonKey(String candidateId) =>
    Key('rescue-verify-$candidateId');

/// 映射 `RESCUE_ERR:<code>:` 到本地化文案，绝不透传原始后端错误或路径。
String rescueErrorText(Object error, RstarStrings s) {
  final msg = error is BridgeError ? error.message : '$error';
  const marker = 'RESCUE_ERR:';
  final start = msg.indexOf(marker);
  if (start >= 0) {
    final rest = msg.substring(start + marker.length);
    final colon = rest.indexOf(':');
    final code = (colon < 0 ? rest : rest.substring(0, colon)).trim();
    return switch (code) {
      'corrupt_candidate' => s.rescueErrCorruptCandidate,
      'rollback_incomplete' => s.rescueErrRollbackIncomplete,
      'rules_rescue_blocked' => s.rescueErrRulesBlocked,
      _ => s.rescueErrGenericIo,
    };
  }
  if (msg.contains('.rollback-incomplete') ||
      msg.contains('rollback_incomplete')) {
    return s.rescueErrRollbackIncomplete;
  }
  if (msg.contains('rules_rescue_blocked') || msg.contains('rescue_blocked')) {
    return s.rescueErrRulesBlocked;
  }
  return s.rescueErrGenericIo;
}

String _sourceLabel(String source, RstarStrings s) => switch (source) {
  'restore_journal_rollback' => s.rescueSourceJournalRollback,
  'restore_journal_work' => s.rescueSourceJournalWork,
  'db_rollback' => s.rescueSourceDbRollback,
  'v12_safety' => s.rescueSourceV12Safety,
  'v13_safety' => s.rescueSourceV13Safety,
  'restore_safety' => s.rescueSourceRestoreSafety,
  'backup_safety' => s.rescueSourceBackupSafety,
  _ => s.rescueSourceUnknown,
};

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    final kbTenths = (bytes * 10) ~/ 1024;
    return '${kbTenths ~/ 10}.${kbTenths % 10} KB';
  }
  final mbTenths = (bytes * 10) ~/ (1024 * 1024);
  return '${mbTenths ~/ 10}.${mbTenths % 10} MB';
}

String _formatModifiedMs(int ms) {
  if (ms <= 0) return '—';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

String _safeOpaqueDisplayId(String id) {
  if (id.contains('/') || id.contains(r'\') || id.contains(':')) return '';
  return id;
}

enum _RescueDialogKind { none, confirmRestore, confirmCleanup, confirmAbandon }

enum _CleanupState { pending, cleaned, kept }

/// 根级数据库救援页。
class DbRescuePage extends StatefulWidget {
  /// 创建数据库救援页。
  const DbRescuePage({
    super.key,
    required this.dir,
    required this.onRetryStartup,
    required this.onContinueToApp,
    required this.onQuit,
    this.rollbackIncompleteHint = false,
    this.rulesRescueBlockedHint = false,
    this.inspector,
    this.verifier,
    this.committer,
    this.discarder,
  });

  /// 数据库目录（仅作为不透明参数透传后端，界面绝不展示）。
  final String dir;

  /// 重新执行启动闸门检查。
  final Future<void> Function() onRetryStartup;

  /// 恢复成功后继续进入账本。
  final Future<void> Function(AppInfo info) onContinueToApp;

  /// 退出应用。
  final VoidCallback onQuit;

  /// 启动错误是否提示存在 `.rollback-incomplete`。
  final bool rollbackIncompleteHint;

  /// 启动错误是否提示规则待救援阻塞。
  final bool rulesRescueBlockedHint;

  /// 扫描函数覆盖（测试注入）。
  final RescueInspector? inspector;

  /// 校验函数覆盖（测试注入）。
  final RescueVerifier? verifier;

  /// 提交恢复函数覆盖（测试注入）。
  final RescueCommitter? committer;

  /// 清理现场函数覆盖（测试注入）。
  final RescueDiscarder? discarder;

  @override
  State<DbRescuePage> createState() => _DbRescuePageState();
}

class _DbRescuePageState extends State<DbRescuePage> {
  bool _loading = true;
  bool _busy = false;
  String? _busyMessage;
  Object? _loadErrorRaw;
  String? _actionError;
  String? _actionNotice;

  DbRescueInfoDto? _info;
  String? _selectedCandidateId;
  RescueVerifyDto? _verified;
  AppInfo? _restoredInfo;
  String? _committedToken;
  _CleanupState _cleanupState = _CleanupState.pending;
  bool _abandoned = false;
  _RescueDialogKind _dialog = _RescueDialogKind.none;

  RescueInspector get _inspector =>
      widget.inspector ?? ((String dir) => inspectDbRescue(dir: dir));

  RescueVerifier get _verifier =>
      widget.verifier ??
      ((String dir, String candidateId) =>
          verifyRescueCandidate(dir: dir, candidateId: candidateId));

  RescueCommitter get _committer =>
      widget.committer ??
      ((String dir, String candidateId, String confirmToken) => commitDbRescue(
        dir: dir,
        candidateId: candidateId,
        confirmToken: confirmToken,
      ));

  RescueDiscarder get _discarder =>
      widget.discarder ??
      ((String dir, String confirmToken) =>
          discardDbRescueArtifacts(dir: dir, confirmToken: confirmToken));

  bool _inInit = false;

  @override
  void initState() {
    super.initState();
    _inInit = true;
    _loadInfo();
    _inInit = false;
  }

  Future<void> _loadInfo() async {
    if (!_inInit && mounted) {
      setState(() {
        _loading = true;
        _loadErrorRaw = null;
        _actionError = null;
        _actionNotice = null;
        _verified = null;
        _selectedCandidateId = null;
        _dialog = _RescueDialogKind.none;
      });
    }
    try {
      if (widget.dir.isEmpty) {
        throw const BridgeError(
          message: 'RESCUE_ERR:io: missing data directory',
        );
      }
      final info = await _inspector(widget.dir);
      if (!mounted) return;
      setState(() {
        _info = info;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (_inInit) {
        _info = null;
        _loading = false;
        _loadErrorRaw = e;
        return;
      }
      setState(() {
        _info = null;
        _loading = false;
        _loadErrorRaw = e;
      });
    }
  }

  Future<void> _verifyCandidate(DbRescueCandidateDto candidate) async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _busyMessage = s.rescueVerifying;
      _selectedCandidateId = candidate.candidateId;
      _verified = null;
      _actionError = null;
      _actionNotice = null;
    });
    try {
      final verified = await _verifier(widget.dir, candidate.candidateId);
      if (!mounted) return;
      setState(() {
        _verified = verified;
        _actionError = verified.quickCheckOk
            ? null
            : s.rescuePreviewQuickCheckFailed;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _verified = null;
        _actionError = '${s.rescueVerifyFailed}：${rescueErrorText(e, s)}';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyMessage = null;
        });
      }
    }
  }

  Future<void> _commitRestore() async {
    final verified = _verified;
    if (_busy || verified == null) return;
    final s = stringsOf(context);
    setState(() {
      _dialog = _RescueDialogKind.none;
      _busy = true;
      _busyMessage = s.rescueRestoring;
      _actionError = null;
      _actionNotice = null;
    });
    try {
      final info = await _committer(
        widget.dir,
        verified.candidateId,
        verified.confirmToken,
      );
      if (!mounted) return;
      setState(() {
        _restoredInfo = info;
        _committedToken = verified.confirmToken;
        _cleanupState = _CleanupState.pending;
        _actionNotice = s.rescueRestoreDone;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _actionError = '${s.rescueRestoreFailed}：${rescueErrorText(e, s)}';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyMessage = null;
        });
      }
    }
  }

  Future<void> _cleanupArtifacts() async {
    final token = _committedToken;
    if (_busy || token == null || token.isEmpty) return;
    final s = stringsOf(context);
    setState(() {
      _dialog = _RescueDialogKind.none;
      _busy = true;
      _actionError = null;
      _actionNotice = null;
    });
    try {
      await _discarder(widget.dir, token);
      if (!mounted) return;
      setState(() {
        _cleanupState = _CleanupState.cleaned;
        _committedToken = null;
        _actionNotice = s.rescueCleanupDone;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _cleanupState = _CleanupState.pending;
        _actionError = '${s.rescueCleanupFailed}：${rescueErrorText(e, s)}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _abandonRescue() async {
    final token = _info?.abandonToken;
    if (_busy || token == null || token.isEmpty) return;
    final s = stringsOf(context);
    setState(() {
      _dialog = _RescueDialogKind.none;
      _busy = true;
      _actionError = null;
      _actionNotice = null;
    });
    try {
      await _discarder(widget.dir, token);
      if (!mounted) return;
      setState(() {
        _abandoned = true;
        _actionNotice = s.rescueCleanupDone;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _actionError = '${s.rescueCleanupFailed}：${rescueErrorText(e, s)}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _keepArtifacts() {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _cleanupState = _CleanupState.kept;
      _actionError = null;
      _actionNotice = s.rescueCleanupKept;
    });
  }

  int _activeStep() {
    if (_restoredInfo != null) return 3;
    if (_dialog == _RescueDialogKind.confirmRestore) return 2;
    if (_verified != null) return 1;
    return 0;
  }

  String _reasonText(RstarStrings s) {
    final reason = _info?.reason;
    if (reason == 'rollback_incomplete' ||
        _info?.rollbackIncomplete == true ||
        widget.rollbackIncompleteHint) {
      return s.rescueReasonRollbackIncomplete;
    }
    if (reason == 'rules_rescue_blocked' ||
        _info?.rulesRescueBlocked == true ||
        widget.rulesRescueBlockedHint) {
      return s.rescueReasonRulesBlocked;
    }
    return s.rescueReasonCorruptCandidate;
  }

  bool get _showRulesGuide =>
      _info?.rulesRescueBlocked == true ||
      _info?.reason == 'rules_rescue_blocked' ||
      widget.rulesRescueBlockedHint;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return PopScope(
      canPop: false,
      child: Scaffold(
        key: rescuePageScaffoldKey,
        body: Stack(
          children: <Widget>[
            SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(Tokens.s16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _buildHeader(theme, scheme, s),
                        const SizedBox(height: Tokens.s12),
                        _buildStepStrip(theme, scheme, s),
                        const SizedBox(height: Tokens.s12),
                        _buildStatusCards(theme, scheme, s),
                        if (_busyMessage != null) ...<Widget>[
                          const SizedBox(height: Tokens.s12),
                          _buildBusyCard(theme, s),
                        ],
                        if (_actionError != null) ...<Widget>[
                          const SizedBox(height: Tokens.s12),
                          _buildBannerCard(
                            theme,
                            color: scheme.errorContainer,
                            foreground: scheme.onErrorContainer,
                            icon: Icons.error_outline,
                            text: _actionError!,
                          ),
                        ],
                        if (_actionNotice != null) ...<Widget>[
                          const SizedBox(height: Tokens.s12),
                          _buildBannerCard(
                            theme,
                            color: scheme.primaryContainer,
                            foreground: scheme.onPrimaryContainer,
                            icon: Icons.check_circle_outline,
                            text: _actionNotice!,
                          ),
                        ],
                        const SizedBox(height: Tokens.s12),
                        if (_loading)
                          _buildLoadingCard(theme, s)
                        else if (_restoredInfo != null)
                          _buildRestoredSection(theme, scheme, s)
                        else if (_abandoned)
                          _buildAbandonedSection(theme, s)
                        else if (_loadErrorRaw != null)
                          _buildLoadErrorCard(theme, scheme, s)
                        else ...<Widget>[
                          _buildCandidatesSection(theme, scheme, s),
                          if (_verified != null) ...<Widget>[
                            const SizedBox(height: Tokens.s12),
                            _buildPreviewSection(theme, scheme, s, _verified!),
                          ],
                        ],
                        const SizedBox(height: Tokens.s16),
                        _buildFooterActions(s),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (_dialog != _RescueDialogKind.none) _buildModalDialog(s),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(ThemeData theme, ColorScheme scheme, RstarStrings s) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.health_and_safety_outlined,
                size: Tokens.iconLg,
                color: scheme.error,
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: Text(
                  s.rescuePageTitle,
                  style: theme.textTheme.titleLarge,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Text(s.rescueSubtitle, style: theme.textTheme.bodyMedium),
          const SizedBox(height: Tokens.s4),
          Text(
            s.startupRescueBlocked,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStepStrip(ThemeData theme, ColorScheme scheme, RstarStrings s) {
    final active = _activeStep();
    final labels = <String>[
      s.rescueStepVerify,
      s.rescueStepPreview,
      s.rescueStepConfirm,
      s.rescueStepCleanup,
    ];
    return AppCard(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s12,
        vertical: Tokens.s12,
      ),
      child: Wrap(
        spacing: Tokens.s8,
        runSpacing: Tokens.s8,
        alignment: WrapAlignment.spaceBetween,
        children: <Widget>[
          for (var i = 0; i < labels.length; i++)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  i < active
                      ? Icons.check_circle
                      : i == active
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: Tokens.iconSm,
                  color: i <= active ? scheme.primary : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: Tokens.s4),
                Text(
                  labels[i],
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: i <= active
                        ? scheme.onSurface
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildStatusCards(
    ThemeData theme,
    ColorScheme scheme,
    RstarStrings s,
  ) {
    final info = _info;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildBannerCard(
          theme,
          color: scheme.errorContainer,
          foreground: scheme.onErrorContainer,
          icon: Icons.warning_amber_rounded,
          text: _reasonText(s),
        ),
        if (_showRulesGuide) ...<Widget>[
          const SizedBox(height: Tokens.s8),
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.rescueRulesGuideTitle,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: Tokens.s4),
                Text(
                  s.rescueRulesGuideBody,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
        if (info?.hasPendingJournal == true) ...<Widget>[
          const SizedBox(height: Tokens.s8),
          _buildBannerCard(
            theme,
            color: scheme.surfaceContainerHighest,
            foreground: scheme.onSurface,
            icon: Icons.history_outlined,
            text: s.rescueJournalPendingNotice,
          ),
        ],
        if (info?.quarantinePresent == true) ...<Widget>[
          const SizedBox(height: Tokens.s8),
          _buildBannerCard(
            theme,
            color: scheme.surfaceContainerHighest,
            foreground: scheme.onSurface,
            icon: Icons.folder_outlined,
            text: s.rescueQuarantinePresentNotice,
          ),
        ],
      ],
    );
  }

  Widget _buildLoadingCard(ThemeData theme, RstarStrings s) {
    return AppCard(
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(s.rescueLoading, style: theme.textTheme.bodyMedium),
          ),
        ],
      ),
    );
  }

  Widget _buildBusyCard(ThemeData theme, RstarStrings s) {
    return AppCard(
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              _busyMessage ?? s.rescueLoading,
              style: theme.textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadErrorCard(
    ThemeData theme,
    ColorScheme scheme,
    RstarStrings s,
  ) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.rescueLoadFailed, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s4),
          Text(
            _loadErrorRaw == null
                ? s.rescueErrGenericIo
                : rescueErrorText(_loadErrorRaw!, s),
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
          const SizedBox(height: Tokens.s12),
          FilledButton.tonal(
            key: rescueScanRetryKey,
            onPressed: _busy ? null : _loadInfo,
            child: Text(s.retry),
          ),
        ],
      ),
    );
  }

  Widget _buildCandidatesSection(
    ThemeData theme,
    ColorScheme scheme,
    RstarStrings s,
  ) {
    final candidates = _info?.candidates ?? const <DbRescueCandidateDto>[];
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(s.rescueCandidatesTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s4),
          Text(
            s.rescuePrivacyRedactedHint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          if (candidates.isEmpty)
            Text(
              s.rescueCandidatesEmpty,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            for (var i = 0; i < candidates.length; i++) ...<Widget>[
              if (i > 0) const SizedBox(height: Tokens.s8),
              _buildCandidateItem(theme, scheme, s, candidates[i]),
            ],
        ],
      ),
    );
  }

  Widget _buildCandidateItem(
    ThemeData theme,
    ColorScheme scheme,
    RstarStrings s,
    DbRescueCandidateDto candidate,
  ) {
    final selected = _selectedCandidateId == candidate.candidateId;
    final displayId = _safeOpaqueDisplayId(candidate.candidateId);
    final sizeText = _formatBytes(candidate.sizeBytes.toInt());
    final modText = _formatModifiedMs(candidate.modifiedMs.toInt());
    return Container(
      key: rescueCandidateCardKey(candidate.candidateId),
      padding: const EdgeInsets.all(Tokens.s12),
      decoration: BoxDecoration(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.35)
            : scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(Tokens.r12),
        border: Border.all(
          color: selected ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            _sourceLabel(candidate.source, s),
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.rescueCandidateMeta(sizeText, modText),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (displayId.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              displayId,
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Tokens.s8),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              key: rescueVerifyButtonKey(candidate.candidateId),
              onPressed: _busy ? null : () => _verifyCandidate(candidate),
              child: Text(s.rescueVerifyAction),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewSection(
    ThemeData theme,
    ColorScheme scheme,
    RstarStrings s,
    RescueVerifyDto verified,
  ) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(s.rescuePreviewTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s8),
          Text(
            verified.quickCheckOk
                ? s.rescuePreviewQuickCheckOk
                : s.rescuePreviewQuickCheckFailed,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: verified.quickCheckOk ? scheme.primary : scheme.error,
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.rescuePreviewSchema(verified.schemaVersion),
            style: theme.textTheme.bodySmall,
          ),
          if (verified.needsUpgrade) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.rescuePreviewUpgradeRequired(
                verified.schemaVersion,
                verified.targetSchemaVersion,
              ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Tokens.s4),
          Text(
            s.rescuePreviewCounts(
              verified.booksCount.toInt(),
              verified.detailsCount.toInt(),
            ),
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.rescuePreviewFingerprint(verified.sha256Prefix),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (verified.quickCheckOk) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            FilledButton(
              key: rescueRestoreButtonKey,
              onPressed: _busy
                  ? null
                  : () => setState(
                      () => _dialog = _RescueDialogKind.confirmRestore,
                    ),
              child: Text(s.rescueRestoreAction),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRestoredSection(
    ThemeData theme,
    ColorScheme scheme,
    RstarStrings s,
  ) {
    final restored = _restoredInfo!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(s.rescueCleanupTitle, style: theme.textTheme.titleMedium),
              const SizedBox(height: Tokens.s4),
              Text(
                _cleanupState == _CleanupState.cleaned
                    ? s.rescueCleanupDone
                    : _cleanupState == _CleanupState.kept
                    ? s.rescueCleanupKept
                    : s.rescueCleanupHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (_cleanupState == _CleanupState.pending &&
                  _committedToken != null &&
                  _committedToken!.isNotEmpty) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Wrap(
                  spacing: Tokens.s8,
                  runSpacing: Tokens.s8,
                  children: <Widget>[
                    FilledButton.tonal(
                      key: rescueCleanupButtonKey,
                      onPressed: _busy
                          ? null
                          : () => setState(
                              () => _dialog = _RescueDialogKind.confirmCleanup,
                            ),
                      child: Text(s.rescueCleanupAction),
                    ),
                    TextButton(
                      key: rescueCleanupKeepKey,
                      onPressed: _busy ? null : _keepArtifacts,
                      child: Text(s.rescueCleanupKeepAction),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: Tokens.s12),
        FilledButton(
          key: rescueContinueButtonKey,
          onPressed: _busy ? null : () => widget.onContinueToApp(restored),
          child: Text(s.rescueContinueToApp),
        ),
      ],
    );
  }

  Widget _buildAbandonedSection(ThemeData theme, RstarStrings s) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.rescueCleanupDone, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s12),
          FilledButton(
            onPressed: _busy ? null : widget.onRetryStartup,
            child: Text(s.retry),
          ),
        ],
      ),
    );
  }

  Widget _buildFooterActions(RstarStrings s) {
    final canAbandon =
        _restoredInfo == null &&
        !_abandoned &&
        (_info?.abandonToken.isNotEmpty ?? false);
    return Wrap(
      spacing: Tokens.s8,
      runSpacing: Tokens.s8,
      alignment: WrapAlignment.center,
      children: <Widget>[
        if (_restoredInfo == null && !_abandoned)
          FilledButton(
            key: rescueRetryStartupKey,
            onPressed: _busy ? null : widget.onRetryStartup,
            child: Text(s.retry),
          ),
        if (canAbandon)
          TextButton(
            key: rescueAbandonButtonKey,
            onPressed: _busy
                ? null
                : () => setState(
                    () => _dialog = _RescueDialogKind.confirmAbandon,
                  ),
            child: Text(s.rescueAbandonAction),
          ),
        TextButton(
          key: rescueQuitKey,
          onPressed: _busy ? null : widget.onQuit,
          child: Text(s.migrationDialogExit),
        ),
      ],
    );
  }

  Widget _buildBannerCard(
    ThemeData theme, {
    required Color color,
    required Color foreground,
    required IconData icon,
    required String text,
  }) {
    return Container(
      padding: const EdgeInsets.all(Tokens.s12),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(Tokens.r12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: Tokens.iconMd, color: foreground),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(color: foreground),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModalDialog(RstarStrings s) {
    final (
      title,
      body,
      confirmLabel,
      confirmKey,
      onConfirm,
    ) = switch (_dialog) {
      _RescueDialogKind.confirmRestore => (
        s.rescueRestoreConfirmTitle,
        s.rescueRestoreConfirmBody,
        s.rescueRestoreAction,
        rescueRestoreConfirmKey,
        _commitRestore,
      ),
      _RescueDialogKind.confirmCleanup => (
        s.rescueCleanupConfirmTitle,
        s.rescueCleanupConfirmBody,
        s.rescueCleanupAction,
        rescueCleanupConfirmKey,
        _cleanupArtifacts,
      ),
      _RescueDialogKind.confirmAbandon => (
        s.rescueAbandonConfirmTitle,
        s.rescueAbandonConfirmBody,
        s.rescueAbandonAction,
        rescueAbandonConfirmKey,
        _abandonRescue,
      ),
      _RescueDialogKind.none => (
        '',
        '',
        '',
        const Key('rescue-dialog-noop'),
        () async {},
      ),
    };
    return Positioned.fill(
      child: Stack(
        children: <Widget>[
          ModalBarrier(color: Tokens.scrim, dismissible: false),
          Center(
            child: Padding(
              padding: const EdgeInsets.all(Tokens.s16),
              child: AlertDialog(
                title: Text(title),
                content: Text(body),
                actions: <Widget>[
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () =>
                              setState(() => _dialog = _RescueDialogKind.none),
                    child: Text(s.cancel),
                  ),
                  FilledButton(
                    key: confirmKey,
                    onPressed: _busy ? null : onConfirm,
                    child: Text(confirmLabel),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
