// 订阅页与订阅二级页共用的弹窗、导入 Sheet 与规则联网设置组件。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../network_control_page.dart';
import 'auto_feed_defaults.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';
import 'rules_feed_scheduler.dart';
import 'rules_update_state.dart';

/// 导入提交结果：`close` 为 true 关闭 Sheet，`error` 非空留在 Sheet 内提示。
class ImportSubmit {
  const ImportSubmit._({this.error, this.close = false});

  /// 导入成功并关闭。
  const ImportSubmit.done() : this._(close: true);

  /// 校验/提交失败。
  const ImportSubmit.error(String message) : this._(error: message);

  /// 取消/不关闭不报错。
  const ImportSubmit.stay() : this._();

  /// 错误文案。
  final String? error;

  /// 是否关闭 Sheet。
  final bool close;
}

/// 重命名订阅弹窗。
class RenameSubscriptionDialog extends StatefulWidget {
  /// 创建重命名弹窗。
  const RenameSubscriptionDialog({super.key, required this.initialName});

  /// 初始名称。
  final String initialName;

  @override
  State<RenameSubscriptionDialog> createState() =>
      _RenameSubscriptionDialogState();
}

class _RenameSubscriptionDialogState extends State<RenameSubscriptionDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit(RstarStrings s) {
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty || trimmed.runes.length > 40) {
      setState(() => _error = s.autoSubInvalidName);
      return;
    }
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.autoSubRenameTitle),
      content: TextField(
        key: const ValueKey<String>('auto_sub_rename_field'),
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        enabled: true,
        decoration: InputDecoration(
          labelText: s.autoSubNameLabel,
          hintText: s.autoSubNameHint,
          errorText: _error,
        ),
        onSubmitted: (_) => _submit(s),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('auto_sub_rename_save'),
          onPressed: () => _submit(s),
          child: Text(s.save),
        ),
      ],
    );
  }
}

/// 文件导入确认 Sheet。
class FileImportSheet extends StatefulWidget {
  /// 创建文件导入 Sheet。
  const FileImportSheet({
    super.key,
    required this.parsed,
    required this.fileName,
    required this.initialName,
    required this.onSubmit,
  });

  /// 已解析的规则包。
  final ParsedPack parsed;

  /// 清洗后的来源文件名。
  final String fileName;

  /// 默认显示名。
  final String initialName;

  /// 提交回调。
  final Future<ImportSubmit> Function(String rawName) onSubmit;

  @override
  State<FileImportSheet> createState() => _FileImportSheetState();
}

class _FileImportSheetState extends State<FileImportSheet> {
  late final TextEditingController _nameController = TextEditingController(
    text: widget.initialName,
  );
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.onSubmit(_nameController.text);
    if (!mounted) return;
    if (result.close) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final parsed = widget.parsed;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                s.autoSubImportFileLocal,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: Tokens.s12),
              TextField(
                key: const ValueKey<String>('auto_sub_file_name_field'),
                controller: _nameController,
                maxLength: 40,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: s.autoSubNameLabel,
                  hintText: s.autoSubNameHint,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              Text(
                s.autoSubSummaryLine(
                  '${parsed.version}',
                  parsed.appCount,
                  parsed.ruleCount,
                ),
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.autoSubSourceFile(widget.fileName),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.autoSubOriginFile,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: Tokens.s16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(s.cancel),
                  ),
                  const SizedBox(width: Tokens.s8),
                  FilledButton(
                    key: const ValueKey<String>('auto_sub_file_confirm'),
                    onPressed: _busy ? null : _submit,
                    child: _busy
                        ? const SizedBox(
                            width: Tokens.iconSm,
                            height: Tokens.iconSm,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(s.autoSubImportAction),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 链接导入 Sheet。
class LinkImportSheet extends StatefulWidget {
  /// 创建链接导入 Sheet。
  const LinkImportSheet({super.key, required this.onSubmit});

  /// 提交回调。
  final Future<ImportSubmit> Function(String rawName, String rawUrl) onSubmit;

  @override
  State<LinkImportSheet> createState() => _LinkImportSheetState();
}

class _LinkImportSheetState extends State<LinkImportSheet> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _urlController = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.onSubmit(
      _nameController.text,
      _urlController.text,
    );
    if (!mounted) return;
    if (result.close) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(s.autoSubImportLink, style: theme.textTheme.titleMedium),
              const SizedBox(height: Tokens.s12),
              TextField(
                key: const ValueKey<String>('auto_sub_link_name_field'),
                controller: _nameController,
                maxLength: 40,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: s.autoSubLinkNameLabel,
                  hintText: s.autoSubLinkNameHint,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('auto_sub_link_url_field'),
                controller: _urlController,
                enabled: !_busy,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: s.autoSubLinkUrlLabel,
                  hintText: s.autoSubLinkUrlHint,
                ),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: Tokens.s16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(s.cancel),
                  ),
                  const SizedBox(width: Tokens.s8),
                  FilledButton(
                    key: const ValueKey<String>('auto_sub_link_confirm'),
                    onPressed: _busy ? null : _submit,
                    child: _busy
                        ? const SizedBox(
                            width: Tokens.iconSm,
                            height: Tokens.iconSm,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(s.autoSubImportAction),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 弹出「从链接导入 / 从本地文件导入」选择表；返回 `link` / `file`。
Future<String?> showImportChoiceSheet(BuildContext context) {
  final s = stringsOf(context);
  return showModalBottomSheet<String>(
    context: context,
    builder: (BuildContext sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Text(
              s.autoSubImportSheetTitle,
              style: Theme.of(sheetContext).textTheme.titleMedium,
            ),
          ),
          ListTile(
            key: const ValueKey<String>('auto_sub_add_link'),
            leading: const Icon(Icons.link_outlined),
            title: Text(s.autoSubImportLink),
            onTap: () => Navigator.of(sheetContext).pop('link'),
          ),
          ListTile(
            key: const ValueKey<String>('auto_sub_add_file'),
            leading: const Icon(Icons.file_open_outlined),
            title: Text(s.autoSubImportFileLocal),
            onTap: () => Navigator.of(sheetContext).pop('file'),
          ),
        ],
      ),
    ),
  );
}

/// 重复 id 更新确认弹窗。
Future<bool> confirmDuplicateImportDialog(
  BuildContext context,
  int currentVersion,
) async {
  if (!context.mounted) return false;
  final s = stringsOf(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      title: Text(s.autoSubDuplicateTitle),
      content: Text(s.autoSubDuplicateConfirm(currentVersion)),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('auto_sub_duplicate_cancel'),
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('auto_sub_duplicate_confirm'),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(s.confirm),
        ),
      ],
    ),
  );
  return ok ?? false;
}

/// 更新地址/锚点变更确认弹窗。
Future<bool> confirmAnchorPromptDialog(
  BuildContext context,
  UpdateAnchorPrompt prompt,
) async {
  if (!context.mounted) return false;
  final s = stringsOf(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      title: Text(
        prompt.initial
            ? s.autoSubFileUpdateConfirmTitle
            : s.autoSubAnchorChangeTitle,
      ),
      content: Text(
        prompt.initial
            ? s.autoSubFileUpdateConfirmBody(prompt.newHost)
            : s.autoSubAnchorChangeBody(prompt.oldHost, prompt.newHost),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('auto_sub_anchor_cancel'),
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('auto_sub_anchor_confirm'),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(s.confirm),
        ),
      ],
    ),
  );
  return ok ?? false;
}

/// 展示版本化规则联网说明弹窗；返回 true=同意并继续，false=暂不同意。
///
/// 首页只用日常语言写清关键事实；host/缓存/请求头等细节仅在可展开区域显示。
Future<bool> showRulesConsentDialog(BuildContext context) async {
  final agreed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext _) => const _RulesConsentDialog(),
  );
  return agreed ?? false;
}

/// 来源与隐私细节条目（同意弹窗与共享联网设置区共用）。
List<Widget> rulesPrivacyDetailsChildren(
  RstarStrings s, {
  bool includeScope = true,
}) {
  const small = TextStyle(fontSize: 12);
  return <Widget>[
    if (includeScope) ...<Widget>[
      Text(
        s.rulesOfficialScopeNote,
        key: const ValueKey<String>('rules_official_scope_note'),
        style: small,
      ),
      const SizedBox(height: 6),
    ],
    Text(
      s.rulesOfficialSourceDetailsTitle,
      style: small.copyWith(fontWeight: FontWeight.w600),
    ),
    const SizedBox(height: 4),
    Text(s.rulesOfficialMirrorListTitle, style: small),
    for (var i = 0; i < kOfficialFeedUrls.length; i++)
      Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(
          '${i + 1}. ${kOfficialFeedUrls[i]}',
          key: ValueKey<String>('rules_official_mirror_$i'),
          style: small,
        ),
      ),
    const SizedBox(height: 6),
    Text(s.rulesOfficialCacheNote, style: small),
    const SizedBox(height: 4),
    Text(s.rulesOfficialRequestNote, style: small),
    const SizedBox(height: 4),
    Text(s.rulesOfficialRequestNoIds, style: small),
    const SizedBox(height: 4),
    Text(
      'User-Agent: $kRulesFeedUserAgent',
      key: const ValueKey<String>('rules_official_user_agent'),
      style: small,
    ),
    Text('Accept: $kRulesFeedAccept', style: small),
    const SizedBox(height: 4),
    Text(s.rulesOfficialStorageNote, style: small),
  ];
}

class _RulesConsentDialog extends StatefulWidget {
  const _RulesConsentDialog();

  @override
  State<_RulesConsentDialog> createState() => _RulesConsentDialogState();
}

class _RulesConsentDialogState extends State<_RulesConsentDialog> {
  bool _details = false;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return AlertDialog(
      key: const ValueKey<String>('rules_consent_dialog'),
      scrollable: true,
      title: Text(s.rulesConsentTitle),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(s.rulesConsentSummary),
            const SizedBox(height: 8),
            Text(
              s.rulesOfficialScopeNote,
              key: const ValueKey<String>('rules_official_scope_note'),
            ),
            const SizedBox(height: 8),
            Text(s.rulesStopSemantics),
            const SizedBox(height: 8),
            Text(
              s.rulesConsentThirdPartyNotice,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            TextButton(
              key: const ValueKey<String>('rules_consent_details_toggle'),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, Tokens.touchTarget),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => setState(() => _details = !_details),
              child: Text(
                _details
                    ? s.rulesOfficialDetailsHide
                    : s.rulesOfficialDetailsToggle,
              ),
            ),
            if (_details)
              ...rulesPrivacyDetailsChildren(s, includeScope: false),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('rules_consent_decline'),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.rulesConsentDecline),
        ),
        FilledButton(
          key: const ValueKey<String>('rules_consent_agree'),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s.rulesConsentAgree),
        ),
      ],
    );
  }
}

/// 订阅页/订阅二级页共享的「规则联网与全局更新」设置区。
///
/// 只读消费调度器状态；全局自动更新、同意状态与隐私细节均在此单点维护，
/// 不承载规则 Skill 入口。
class RuleNetworkSettingsSection extends StatefulWidget {
  /// 创建共享联网设置区。
  const RuleNetworkSettingsSection({
    super.key,
    required this.scheduler,
    this.onChanged,
  });

  /// 规则联网调度器；null 时仅展示安全默认态（按钮禁用）。
  final RulesFeedScheduler? scheduler;

  /// 同意/自动更新/撤回后的变更回调。
  final VoidCallback? onChanged;

  @override
  State<RuleNetworkSettingsSection> createState() =>
      _RuleNetworkSettingsSectionState();
}

class _RuleNetworkSettingsSectionState
    extends State<RuleNetworkSettingsSection> {
  bool _busy = false;
  bool _withdrawing = false;
  bool _details = false;
  String? _actionError;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onExternalChanged);
    widget.scheduler?.addListener(_onExternalChanged);
    final scheduler = widget.scheduler;
    if (scheduler != null) {
      unawaited(_loadScheduler(scheduler));
    }
  }

  @override
  void didUpdateWidget(covariant RuleNetworkSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scheduler != widget.scheduler) {
      oldWidget.scheduler?.removeListener(_onExternalChanged);
      widget.scheduler?.addListener(_onExternalChanged);
      final scheduler = widget.scheduler;
      if (scheduler != null) {
        unawaited(_loadScheduler(scheduler));
      }
    }
  }

  @override
  void dispose() {
    widget.scheduler?.removeListener(_onExternalChanged);
    NetworkGate.instance.removeListener(_onExternalChanged);
    super.dispose();
  }

  Future<void> _loadScheduler(RulesFeedScheduler scheduler) async {
    try {
      await scheduler.ensureLoaded();
    } catch (_) {
      // 状态文件不可用时回落安全默认态；组件仍可展示。
    }
    if (mounted) setState(() {});
  }

  void _onExternalChanged() {
    if (mounted) setState(() {});
  }

  String _errorText(String? code, RstarStrings s) {
    switch ((code ?? '').trim()) {
      case 'official_id_source_conflict':
      case 'official_archive_not_allowed':
      case 'archive_not_found':
      case 'archive_corrupt':
        return subscriptionErrorText(code, s);
      default:
        return rulesFeedErrorText(code, s);
    }
  }

  Future<void> _openConsent() async {
    final scheduler = widget.scheduler;
    if (scheduler == null || _busy || scheduler.isBusy) return;
    if (!NetworkGate.instance.enabled) return;
    final agree = await showRulesConsentDialog(context);
    if (!mounted || !NetworkGate.instance.enabled) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      if (agree) {
        await scheduler.acceptConsent(triggerImport: false);
        if (!mounted) return;
        widget.onChanged?.call();
      } else {
        final decision = scheduler.state?.consentDecision ?? 'none';
        if (decision != 'withdrawn') {
          await scheduler.declineConsent();
        }
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _actionError = _errorText(errorCodeOf(e), stringsOf(context)),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _withdraw() async {
    final scheduler = widget.scheduler;
    if (scheduler == null || _withdrawing) return;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const ValueKey<String>('auto_sub_detail_withdraw_dialog'),
        title: Text(s.autoSubDetailWithdrawConfirmTitle),
        content: Text(s.autoSubDetailWithdrawConfirmBody),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('auto_sub_detail_withdraw_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('auto_sub_detail_withdraw_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.autoSubDetailWithdrawConfirmAction),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _withdrawing = true;
      _actionError = null;
    });
    try {
      await scheduler.withdrawConsent();
      if (!mounted) return;
      widget.onChanged?.call();
    } catch (e) {
      if (mounted) {
        setState(
          () => _actionError = _errorText(errorCodeOf(e), stringsOf(context)),
        );
      }
    } finally {
      if (mounted) setState(() => _withdrawing = false);
    }
  }

  Future<void> _setGlobalAutoUpdate(bool enabled) async {
    final scheduler = widget.scheduler;
    if (scheduler == null) return;
    setState(() => _actionError = null);
    try {
      await scheduler.setAutoUpdate(enabled);
      if (!mounted) return;
      widget.onChanged?.call();
    } catch (e) {
      if (mounted) {
        setState(
          () => _actionError = _errorText(errorCodeOf(e), stringsOf(context)),
        );
      }
    }
  }

  void _openNetworkControl() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => const NetworkControlPage(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final scheduler = widget.scheduler;
    final state = scheduler?.state ?? RulesUpdateState.defaults();
    final gateOn = NetworkGate.instance.enabled;
    final schedulerBusy = scheduler?.isBusy ?? false;
    final busy = _busy || schedulerBusy;
    final actionBusy = scheduler == null || busy;
    final decision = state.consentDecision;
    final agreed = state.hasCurrentConsent;
    final withdrawn = decision == 'withdrawn';
    final lastError = state.lastErrorCode.trim();
    final history = state.official.updateHistory;
    final latest = history.isEmpty ? null : history.last;
    final latestSourceHost = latest?.sourceHost ?? '';
    final latestVisited = latest?.visitedHosts ?? const <String>[];
    final canOpenDialog = gateOn && !actionBusy;

    final children = <Widget>[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.cloud_download_outlined,
            size: Tokens.iconLg,
            color: scheme.primary,
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.autoSubDetailNetworkSection,
                  style: theme.textTheme.titleMedium,
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: Tokens.s12),
      if (!gateOn) ...<Widget>[
        Row(
          children: <Widget>[
            Icon(
              Icons.wifi_off_outlined,
              size: Tokens.iconMd,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: Tokens.s8),
            Expanded(
              child: Text(
                s.autoSubNetworkOffShort,
                key: const ValueKey<String>('auto_sub_detail_network_off'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            TextButton(
              key: const ValueKey<String>('auto_sub_detail_go_network'),
              onPressed: _openNetworkControl,
              child: Text(s.autoSubGoNetworkControl),
            ),
          ],
        ),
        const SizedBox(height: Tokens.s8),
      ],
      if (agreed) ...<Widget>[
        Text(
          s.autoSubDetailConsentStatusOn,
          key: const ValueKey<String>('auto_sub_detail_consent_status'),
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: Tokens.s8),
        Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s8,
          children: <Widget>[
            OutlinedButton(
              key: const ValueKey<String>('auto_sub_detail_consent_action'),
              onPressed: _withdrawing ? null : () => unawaited(_withdraw()),
              child: Text(s.autoSubDetailWithdraw),
            ),
          ],
        ),
      ] else if (withdrawn) ...<Widget>[
        Text(
          s.autoSubDetailConsentWithdrawn,
          key: const ValueKey<String>('auto_sub_detail_consent_status'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        Text(
          s.rulesWithdrawInFlight,
          key: const ValueKey<String>('rules_official_withdrawn_status'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s8),
        FilledButton(
          key: const ValueKey<String>('auto_sub_detail_consent_action'),
          onPressed: canOpenDialog ? () => unawaited(_openConsent()) : null,
          child: Text(s.autoSubDetailConsentReagree),
        ),
        if (!gateOn) ...<Widget>[
          const SizedBox(height: Tokens.s4),
          Text(
            s.rulesOfficialManualDisabledOffline,
            key: const ValueKey<String>('rules_reagree_disabled_offline'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: Tokens.s4),
        Text(
          s.rulesReagreeKeepSwitches,
          key: const ValueKey<String>('rules_official_reagree_note'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ] else ...<Widget>[
        Text(
          s.autoSubDetailConsentStatusOff,
          key: const ValueKey<String>('auto_sub_detail_consent_status'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s8),
        FilledButton(
          key: const ValueKey<String>('auto_sub_detail_consent_action'),
          onPressed: canOpenDialog ? () => unawaited(_openConsent()) : null,
          child: Text(s.autoSubDetailConsentOpen),
        ),
        if (!gateOn) ...<Widget>[
          const SizedBox(height: Tokens.s4),
          Text(
            s.rulesOfficialManualDisabledOffline,
            key: const ValueKey<String>('auto_sub_detail_consent_offline'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
      if (agreed && !gateOn) ...<Widget>[
        const SizedBox(height: Tokens.s4),
        Text(
          s.rulesOfficialManualDisabledOffline,
          key: const ValueKey<String>('rules_official_manual_disabled'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
      const SizedBox(height: Tokens.s12),
      Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.rulesOfficialGlobalAutoUpdate,
                  style: theme.textTheme.bodyMedium,
                ),
                Text(
                  s.rulesOfficialGlobalAutoUpdateSubtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            key: const ValueKey<String>('rules_global_auto_update'),
            value: state.autoUpdate,
            onChanged: scheduler == null || busy
                ? null
                : (bool v) => unawaited(_setGlobalAutoUpdate(v)),
          ),
        ],
      ),
      if (_actionError != null) ...<Widget>[
        const SizedBox(height: Tokens.s8),
        Text(
          _actionError!,
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
        ),
      ],
      const SizedBox(height: Tokens.s8),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          key: const ValueKey<String>('rules_official_details_toggle'),
          onPressed: () => setState(() => _details = !_details),
          child: Text(
            _details
                ? s.rulesOfficialDetailsHide
                : s.rulesOfficialDetailsToggle,
          ),
        ),
      ),
      if (_details) ...<Widget>[
        ...rulesPrivacyDetailsChildren(s),
        const SizedBox(height: Tokens.s8),
        Text(
          s.rulesOfficialDiagnosticsTitle,
          style: theme.textTheme.bodySmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        if (lastError.isNotEmpty)
          Text(
            s.rulesOfficialDiagnosticsErrorCode(lastError),
            key: const ValueKey<String>('rules_official_diag_error_code'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        if (latest != null &&
            latest.errorCode.isNotEmpty &&
            latest.errorCode != lastError)
          Text(
            s.rulesOfficialDiagnosticsErrorCode(latest.errorCode),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        if (latestSourceHost.isNotEmpty)
          Text(
            s.rulesOfficialDiagnosticsSourceHost(latestSourceHost),
            key: const ValueKey<String>('rules_official_diag_source_host'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        if (latestVisited.isNotEmpty)
          Text(
            s.rulesOfficialDiagnosticsVisitedHosts(latestVisited.join(', ')),
            key: const ValueKey<String>('rules_official_diag_visited_hosts'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
      ],
      if (scheduler?.loadResult?.corrupt == true) ...<Widget>[
        const SizedBox(height: Tokens.s8),
        Text(
          s.rulesStateCorruptNotice,
          key: const ValueKey<String>('rules_official_corrupt_notice'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    ];

    return AppCard(
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }
}

/// 空态底部设置链：以弹窗承载同一 [RuleNetworkSettingsSection] 组件。
Future<void> showRuleNetworkSettingsSheet(
  BuildContext context, {
  required RulesFeedScheduler? scheduler,
  VoidCallback? onChanged,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (BuildContext sheetContext) => Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
      ),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Tokens.s16),
          child: RuleNetworkSettingsSection(
            key: const ValueKey<String>('auto_sub_detail_network_section'),
            scheduler: scheduler,
            onChanged: onChanged,
          ),
        ),
      ),
    ),
  );
}
