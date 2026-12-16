// 小星六表导入（B3b）：选文件 → 预检 → 预览 → 提交 → 结果/撤销。
//
// 文件选择走系统 SAF（`PlatformChannel.pickFile`），不提供自定义文件浏览器。
// 页面只通过 [XxjzSheetImportService] 访问 bridge，便于 widget 测试注入假实现。
// 金额/条数来自预检 DTO（`i64` 分），渲染时统一用 [formatCents]，不重新做换算。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../design/components/app_card.dart';
import '../design/components/money_text.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../rust/api.dart';
import '../xxjz_sheet_import_service.dart';

/// 选择文件回调（默认系统 SAF；测试可替换）。
typedef XxjzSheetPickFile = Future<PickedFile> Function();

/// 入口页：选择 `.xls` 与可选图片 ZIP，预检后进入预览。
class XxjzSheetImportPage extends StatefulWidget {
  /// 创建入口页。
  const XxjzSheetImportPage({super.key, this.service, this.pickFile});

  /// bridge/照片服务（默认 [BridgeXxjzSheetImportService]）。
  final XxjzSheetImportService? service;

  /// 文件选择（默认 `PlatformChannel.pickFile`）。
  final XxjzSheetPickFile? pickFile;

  @override
  State<XxjzSheetImportPage> createState() => _XxjzSheetImportPageState();
}

class _XxjzSheetImportPageState extends State<XxjzSheetImportPage> {
  late final XxjzSheetImportService _service =
      widget.service ?? const BridgeXxjzSheetImportService();
  late final XxjzSheetPickFile _pickFile =
      widget.pickFile ?? PlatformChannel.pickFile;

  Uint8List? _xlsBytes;
  String _xlsName = '';
  Uint8List? _zipBytes;
  String _zipName = '';
  bool _busy = false;
  String? _error;

  static String _fileNameOf(String path) {
    final parts = path.split(RegExp(r'[/\\]'));
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _deleteTemp(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // cache 清理失败不影响已读入内存的字节
    }
  }

  Future<(String, Uint8List)?> _pickBytes() async {
    final s = stringsOf(context);
    final picked = await _pickFile();
    if (!mounted || picked.cancelled) return null;
    final path = picked.path;
    if (path == null || path.isEmpty) {
      setState(() => _error = '${s.pickFileFailed}（${picked.errorCode}）');
      return null;
    }
    try {
      final bytes = await File(path).readAsBytes();
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      return (name, Uint8List.fromList(bytes));
    } catch (_) {
      if (mounted) setState(() => _error = s.xxjzSheetReadFailed);
      return null;
    } finally {
      await _deleteTemp(path);
    }
  }

  Future<void> _pickXls() async {
    final picked = await _pickBytes();
    if (picked == null || !mounted) return;
    setState(() {
      _xlsName = picked.$1;
      _xlsBytes = picked.$2;
      _error = null;
    });
  }

  Future<void> _pickZip() async {
    final picked = await _pickBytes();
    if (picked == null || !mounted) return;
    setState(() {
      _zipName = picked.$1;
      _zipBytes = picked.$2;
      _error = null;
    });
  }

  Future<void> _preflight() async {
    final s = stringsOf(context);
    final xls = _xlsBytes;
    if (xls == null) {
      _toast(s.xxjzSheetNoXls);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final root = await _service.photoRoot();
      // 预热/校验 CURRENT，避免预检读到缺省代
      await _service.currentGeneration();
      final preview = await _service.inspect(
        xlsBytes: xls,
        imageZip: _zipBytes,
        photoRoot: root,
        sourceFileName: _xlsName,
        allowMissingImages: true,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => XxjzSheetPreviewPage(
            preview: preview,
            photoRoot: root,
            service: _service,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _inspectErrorText(e, s));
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

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.xxjzSheetImportTitle)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s16,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          Text(
            s.xxjzSheetImportHint,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s16),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
            child: Column(
              children: <Widget>[
                GroupedListTile(
                  icon: Icons.description_outlined,
                  title: s.xxjzSheetPickXls,
                  subtitle: _xlsName.isEmpty ? s.xxjzSheetXlsHint : _xlsName,
                  showChevron: true,
                  onTap: _busy ? null : _pickXls,
                ),
                _divider(theme),
                GroupedListTile(
                  icon: Icons.photo_library_outlined,
                  title: s.xxjzSheetPickZip,
                  subtitle: _zipName.isEmpty ? s.xxjzSheetZipHint : _zipName,
                  showChevron: true,
                  onTap: _busy ? null : _pickZip,
                ),
              ],
            ),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: Tokens.s16),
            _MessageCard(message: _error!, isError: true),
          ],
          const SizedBox(height: Tokens.s24),
          FilledButton(
            onPressed: _busy || _xlsBytes == null ? null : _preflight,
            child: Text(_busy ? s.xxjzSheetPreflighting : s.xxjzSheetPreflight),
          ),
        ],
      ),
    );
  }
}

/// 预览页：账本/条数/金额/图片/时间口径，缺图时给出两选。
class XxjzSheetPreviewPage extends StatefulWidget {
  /// 创建预览页。
  const XxjzSheetPreviewPage({
    super.key,
    required this.preview,
    required this.photoRoot,
    this.service,
    this.nowMs,
    this.onOpenBook,
  });

  /// 预检结果。
  final XxjzSheetPreviewDto preview;

  /// 应用私有照片根。
  final String photoRoot;

  /// bridge/照片服务。
  final XxjzSheetImportService? service;

  /// 当前时间（测试固定；默认系统时间）。
  final int Function()? nowMs;

  /// 打开账本（测试替换；默认 `switchBook` 并回到首页）。
  final Future<void> Function(int bookId)? onOpenBook;

  @override
  State<XxjzSheetPreviewPage> createState() => _XxjzSheetPreviewPageState();
}

class _XxjzSheetPreviewPageState extends State<XxjzSheetPreviewPage> {
  late final XxjzSheetImportService _service =
      widget.service ?? const BridgeXxjzSheetImportService();
  bool _busy = false;
  String? _error;

  int get _missing => widget.preview.missingImages.toInt();

  int _now() => (widget.nowMs ?? () => DateTime.now().millisecondsSinceEpoch)();

  Future<void> _cancel() async {
    try {
      await _service.cancel(ticket: widget.preview.ticket);
    } catch (_) {
      // 取消失败不回显；票据会自然过期
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _startImport() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final generation = await _service.currentGeneration();
      if (!mounted) return;
      if (generation != widget.preview.photoGeneration) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(s.xxjzSheetGenerationChangedTitle),
            content: Text(s.xxjzSheetGenerationChanged),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(s.ok),
              ),
            ],
          ),
        );
        if (mounted) Navigator.of(context).pop();
        return;
      }
      final commit = await _service.commit(
        ticket: widget.preview.ticket,
        nowMs: _now(),
      );
      if (!mounted) return;
      await Navigator.of(context).pushReplacement<void, void>(
        MaterialPageRoute<void>(
          builder: (_) => XxjzSheetResultPage(
            commit: commit,
            photoRoot: widget.photoRoot,
            service: _service,
            onOpenBook: widget.onOpenBook,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _commitErrorText(e, s));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final preview = widget.preview;
    final bookName = preview.sameNameExisting
        ? (preview.suggestedBookName == preview.requestedBookName
              ? s.xxjzSheetReuseEmptyBook(preview.suggestedBookName)
              : s.xxjzSheetSameName(preview.suggestedBookName))
        : preview.suggestedBookName;
    return Scaffold(
      appBar: AppBar(title: Text(s.xxjzSheetPreviewTitle)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s16,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          SectionHeader(s.xxjzSheetBookName),
          AppCard(
            child: Column(
              children: <Widget>[
                _InfoRow(label: s.xxjzSheetBookName, value: bookName),
                _divider(theme),
                _InfoRow(
                  label: s.xxjzSheetExpense,
                  value: s.xxjzSheetCountAmount(
                    preview.expenseCount.toInt(),
                    moneyTextOf(
                      preview.expenseTotalCents.toInt(),
                      currency: currency,
                    ),
                  ),
                ),
                _divider(theme),
                _InfoRow(
                  label: s.xxjzSheetIncome,
                  value: s.xxjzSheetCountAmount(
                    preview.incomeCount.toInt(),
                    moneyTextOf(
                      preview.incomeTotalCents.toInt(),
                      currency: currency,
                    ),
                  ),
                ),
                if (preview.transferCount > 0) ...[
                  _divider(theme),
                  _InfoRow(
                    label: s.xxjzSheetTransfer,
                    value: s.xxjzSheetCountAmount(
                      preview.transferCount.toInt(),
                      moneyTextOf(
                        preview.transferTotalCents.toInt(),
                        currency: currency,
                      ),
                    ),
                  ),
                ],
                _divider(theme),
                _InfoRow(
                  label: s.xxjzSheetImages,
                  value: preview.imageRefs == 0 && preview.imageEntries == 0
                      ? s.xxjzSheetImageNone
                      : s.xxjzSheetImageSummary(
                          preview.imageRefs.toInt(),
                          _missing,
                        ),
                ),
                _divider(theme),
                _InfoRow(label: s.xxjzSheetTimeZone, value: ''),
              ],
            ),
          ),
          for (final warning in preview.warnings) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            _MessageCard(message: warning),
          ],
          if (_missing > 0) ...<Widget>[
            const SizedBox(height: Tokens.s16),
            _MessageCard(message: s.xxjzSheetMissingWarning(_missing)),
          ],
          if (_error != null) ...<Widget>[
            const SizedBox(height: Tokens.s16),
            _MessageCard(message: _error!, isError: true),
          ],
          const SizedBox(height: Tokens.s24),
          if (_missing > 0)
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    onPressed: _busy ? null : _cancel,
                    child: Text(s.cancel),
                  ),
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: FilledButton(
                    onPressed: _busy ? null : _startImport,
                    child: Text(
                      _busy ? s.xxjzSheetImporting : s.xxjzSheetImportAnyway,
                    ),
                  ),
                ),
              ],
            )
          else
            FilledButton(
              onPressed: _busy ? null : _startImport,
              child: Text(
                _busy ? s.xxjzSheetImporting : s.xxjzSheetStartImport,
              ),
            ),
        ],
      ),
    );
  }
}

/// 结果页：条数/合计/图片数，打开账本或撤销本次导入。
class XxjzSheetResultPage extends StatefulWidget {
  /// 创建结果页。
  const XxjzSheetResultPage({
    super.key,
    required this.commit,
    required this.photoRoot,
    this.service,
    this.onOpenBook,
  });

  /// 提交结果。
  final XxjzSheetCommitDto commit;

  /// 应用私有照片根。
  final String photoRoot;

  /// bridge/照片服务。
  final XxjzSheetImportService? service;

  /// 打开账本（测试替换；默认 `switchBook`）。
  final Future<void> Function(int bookId)? onOpenBook;

  @override
  State<XxjzSheetResultPage> createState() => _XxjzSheetResultPageState();
}

class _XxjzSheetResultPageState extends State<XxjzSheetResultPage> {
  late final XxjzSheetImportService _service =
      widget.service ?? const BridgeXxjzSheetImportService();
  bool _busy = false;
  String? _error;

  int get _photoCount =>
      widget.commit.photosCopied.toInt() +
      widget.commit.photosReused.toInt() +
      widget.commit.photosRenamed.toInt();

  Future<void> _openBook() async {
    final s = stringsOf(context);
    final id = widget.commit.bookId.toInt();
    try {
      final open = widget.onOpenBook;
      if (open != null) {
        await open(id);
      } else {
        final info = await switchBook(bookId: id);
        syncCurrencySession(info);
      }
      if (!mounted) return;
      Navigator.of(context).popUntil((route) => route.isFirst);
    } catch (_) {
      if (mounted) setState(() => _error = s.xxjzSheetOpenBookFailed);
    }
  }

  Future<void> _undo() async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.xxjzSheetUndo),
        content: Text(s.xxjzSheetUndoConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.xxjzSheetUndo),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _service.undo(
        bookId: widget.commit.bookId.toInt(),
        batchId: widget.commit.batchId.toInt(),
        photoRoot: widget.photoRoot,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(s.xxjzSheetUndone)));
      Navigator.of(context).popUntil(
        (route) => route.settings.name == '/import-export' || route.isFirst,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _undoErrorText(e, s));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final commit = widget.commit;
    final missing = commit.missingImages.toInt();
    return Scaffold(
      appBar: AppBar(title: Text(s.xxjzSheetResultTitle)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s16,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          AppCard(
            child: Column(
              children: <Widget>[
                Icon(
                  Icons.check_circle_outline,
                  size: Tokens.s32,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(height: Tokens.s12),
                Text(
                  commit.bookName,
                  style: theme.textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: Tokens.s16),
                _InfoRow(
                  label: s.xxjzSheetResultRows(commit.imported.toInt()),
                  value: s.xxjzSheetResultAmount(
                    moneyTextOf(
                      commit.amountSumCents.toInt(),
                      currency: currency,
                    ),
                  ),
                ),
                _divider(theme),
                _InfoRow(
                  label: s.xxjzSheetImages,
                  value: s.xxjzSheetResultPhotos(_photoCount),
                ),
                if (missing > 0) ...<Widget>[
                  _divider(theme),
                  _InfoRow(
                    label: s.xxjzSheetImages,
                    value: s.xxjzSheetResultMissing(missing),
                  ),
                ],
              ],
            ),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: Tokens.s16),
            _MessageCard(message: _error!, isError: true),
          ],
          const SizedBox(height: Tokens.s24),
          FilledButton(
            onPressed: _busy ? null : _openBook,
            child: Text(s.xxjzSheetOpenBook),
          ),
          const SizedBox(height: Tokens.s12),
          OutlinedButton(
            onPressed: _busy ? null : _undo,
            child: Text(s.xxjzSheetUndo),
          ),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (value.isNotEmpty)
            Flexible(
              child: Text(
                value,
                textAlign: TextAlign.end,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MessageCard extends StatelessWidget {
  const _MessageCard({required this.message, this.isError = false});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = isError
        ? theme.colorScheme.error
        : theme.colorScheme.onSurfaceVariant;
    return AppCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            isError ? Icons.error_outline : Icons.info_outline,
            color: color,
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _divider(ThemeData theme) => Divider(
  height: Tokens.dividerThickness,
  thickness: Tokens.dividerThickness,
  color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
);

String _inspectErrorText(Object error, RstarStrings s) {
  // 直接展示 bridge 的具体原因（哪张表/记录/行），不再退化成一句笼统提示。
  final detail = errorText(error).trim();
  return detail.isEmpty
      ? s.xxjzSheetInspectFailed
      : '${s.xxjzSheetInspectFailed}：$detail';
}

String _commitErrorText(Object error, RstarStrings s) {
  // bridge 的具体原因（哪一步、哪条对账失败）原样带给用户；只回一句
  // 「重试」会让真机问题无法定位。
  final detail = errorText(error).trim();
  return detail.isEmpty
      ? s.xxjzSheetCommitFailed
      : '${s.xxjzSheetCommitFailed}：$detail';
}

String _undoErrorText(Object error, RstarStrings s) {
  if (error.toString().contains('本批之外')) return s.xxjzSheetUndoNotAllowed;
  return s.xxjzSheetUndoFailed;
}
