// 订阅页与订阅二级页共用的弹窗、导入 Sheet 与来源隐私细节条目。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';
import 'auto_feed_defaults.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';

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

/// 来源与隐私细节条目（订阅详情「来源与记录」折叠项使用）。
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
