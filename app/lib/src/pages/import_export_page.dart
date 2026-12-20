// 账单导入与导出页（ADR-0088 / standard-ledger-v1）：
// 单一「导入标准账单（CSV / XLSX）」入口与同构 18 列标准表导出。
//
// 明确不随标准表往返：照片附件（走 .rstar 备份 / 图片导出 / 云同步）、
// 退款子单/差额行（from_src=5）、系统对账行（detail_type=4）、组合分组、
// 拆分/合并血缘、明细关联组、核对标记、周期绑定与借贷双币种异额。
library;

import 'dart:io';

import 'package:flutter/services.dart'
    show MethodChannel, PlatformException, MissingPluginException;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
import '../calendar.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// A14 导出「本月」账单月窗口（显式按账本 `monthStart` 计算）。
TimeWindow exportBillingMonthWindow(DateTime now, int monthStart) =>
    CalendarWindows.billingMonth(now, monthStart);

/// 本地日历日期 `YYYY-MM-DD`（用于导出副标题）。
String formatExportLocalDate(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final y = d.year.toString().padLeft(4, '0');
  final m = d.month.toString().padLeft(2, '0');
  final day = d.day.toString().padLeft(2, '0');
  return '$y-$m-$day';
}

/// 执行导出并在结束（成功 / 取消 / 失败 / 抛异常）后清理临时文件。
@visibleForTesting
Future<bool?> runExportWithTempCleanup({
  required Future<String> Function() exportTempFile,
  required Future<bool?> Function(String path) saveFile,
}) async {
  String? tmpPath;
  try {
    tmpPath = await exportTempFile();
    return await saveFile(tmpPath);
  } finally {
    final tmp = tmpPath;
    if (tmp != null && tmp.isNotEmpty) {
      try {
        final f = File(tmp);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }
}

/// 账单导入与导出页。
class ImportExportPage extends StatefulWidget {
  /// 创建导入导出页。
  const ImportExportPage({super.key});

  @override
  State<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends State<ImportExportPage> {
  bool _busy = false;
  String? _running;
  String? _importName;
  ImportReportDto? _importReport;
  List<ImportBatchDto> _batches = const <ImportBatchDto>[];
  String? _error;
  VoidCallback? _retry;
  bool _showExport = false;

  @override
  void initState() {
    super.initState();
    _loadBatches();
  }

  Future<void> _loadBatches() async {
    try {
      final info = await ensureDb();
      final batches = await listImportBatches(bookId: info.bookId, limit: 20);
      if (!mounted) return;
      setState(() {
        _batches = batches;
      });
    } catch (_) {
      // 批次列表失败不阻塞导入导出主流程。
    }
  }

  Future<void> _undoBatch(ImportBatchDto batch) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.undoImport),
        content: Text(s.undoImportConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.undoImport),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await undoImportBatch(batchId: batch.id);
      await _loadBatches();
      if (!mounted) return;
      _toast(s.batchUndone);
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.deleteFailed));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  static const MethodChannel _platformChannel = MethodChannel(
    'com.cxincx.rstar_flutter/platform',
  );

  Future<bool?> _saveFileAsDetailed(String srcPath, String name) async {
    try {
      return await _platformChannel.invokeMethod<bool>(
            'saveFileAs',
            <String, Object?>{'srcPath': srcPath, 'name': name},
          ) ??
          false;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  int get _offsetMs => DateTime.now().timeZoneOffset.inMilliseconds;

  TimeWindow _monthWindow(int monthStart) =>
      exportBillingMonthWindow(DateTime.now(), monthStart);

  (int, int) _yearWindow() {
    final now = DateTime.now();
    return (
      DateTime(now.year).millisecondsSinceEpoch,
      DateTime(now.year + 1).millisecondsSinceEpoch,
    );
  }

  String _fileNameOf(String path) {
    final parts = path.split(RegExp(r'[/\\]'));
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _exportCsv() async {
    final s = stringsOf(context);
    final picked = await _pickExportRange(s.exportCsvTitle);
    if (picked == null || !mounted) return;
    final (rangeKind, start, end) = picked;
    setState(() {
      _busy = true;
      _running = s.exportCsvTitle;
      _error = null;
      _retry = null;
    });
    try {
      final info = await ensureDb();
      final dir = await BackupService.backupDir();
      final rangeLabel = switch (rangeKind) {
        0 => s.exportRangeMonth,
        1 => s.exportRangeYear,
        3 => s.exportRangeCustom,
        _ => s.exportRangeAll,
      };
      final suggested =
          '${s.appName}-$rangeLabel-${DateTime.now().millisecondsSinceEpoch}.csv';
      var rows = 0;
      final saved = await runExportWithTempCleanup(
        exportTempFile: () async {
          final result = await exportCsv(
            dir: dir,
            bookId: info.bookId,
            startMs: start,
            endMs: end,
            utcOffsetMs: _offsetMs,
          );
          rows = result.rows;
          return result.path;
        },
        saveFile: (path) => _saveFileAsDetailed(path, suggested),
      );
      if (!mounted) return;
      _toast(
        saved == true
            ? s.exportCsvDone(rows)
            : saved == false
            ? s.exportCancelled
            : s.backupSaveFailed,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, s);
        _retry = _exportCsv;
      });
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _exportXlsx() async {
    final s = stringsOf(context);
    final picked = await _pickExportRange(s.exportXlsxTitle);
    if (picked == null || !mounted) return;
    final (_, start, end) = picked;
    setState(() {
      _busy = true;
      _running = s.exportXlsxTitle;
      _error = null;
      _retry = null;
    });
    try {
      final info = await ensureDb();
      final dir = await BackupService.backupDir();
      final suggested =
          '${s.appName}-${DateTime.now().millisecondsSinceEpoch}.xlsx';
      var rows = 0;
      final saved = await runExportWithTempCleanup(
        exportTempFile: () async {
          final result = await exportXlsx(
            dir: dir,
            bookId: info.bookId,
            startMs: start,
            endMs: end,
            utcOffsetMs: _offsetMs,
          );
          rows = result.rows;
          return result.path;
        },
        saveFile: (path) => _saveFileAsDetailed(path, suggested),
      );
      if (!mounted) return;
      _toast(
        saved == true
            ? s.exportCsvDone(rows)
            : saved == false
            ? s.exportCancelled
            : s.backupSaveFailed,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, s);
        _retry = _exportXlsx;
      });
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<(int, int, int)?> _pickExportRange(String title) async {
    final s = stringsOf(context);
    var monthStart = 1;
    try {
      final info = await ensureDb();
      monthStart = info.monthStart;
    } catch (_) {
      // 未打开 DB 时回退自然月 1 日，避免弹层阻塞。
    }
    if (!mounted) return null;
    final monthWin = _monthWindow(monthStart);
    final monthSubtitle = s.exportRangeMonthSubtitle(
      formatExportLocalDate(monthWin.startMs),
      formatExportLocalDate(monthWin.endMs - 1),
    );
    final picked = await PickerSheet.show<int>(
      context: context,
      title: title,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.calendar_month_outlined,
            title: s.exportRangeMonth,
            subtitle: monthSubtitle,
            onTap: () => Navigator.of(context).pop<int>(0),
          ),
          GroupedListTile(
            icon: Icons.calendar_today_outlined,
            title: s.exportRangeYear,
            onTap: () => Navigator.of(context).pop<int>(1),
          ),
          GroupedListTile(
            icon: Icons.all_inbox_outlined,
            title: s.exportRangeAll,
            onTap: () => Navigator.of(context).pop<int>(2),
          ),
          GroupedListTile(
            icon: Icons.date_range_outlined,
            title: s.exportRangeCustom,
            onTap: () => Navigator.of(context).pop<int>(3),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return null;
    if (picked == 0) {
      return (picked, monthWin.startMs, monthWin.endMs);
    }
    if (picked == 1) {
      final (start, end) = _yearWindow();
      return (picked, start, end);
    }
    if (picked == 3) {
      final range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2000),
        lastDate: DateTime.now().add(const Duration(days: 1)),
      );
      if (range == null || !mounted) return null;
      return (
        picked,
        DateTime(
          range.start.year,
          range.start.month,
          range.start.day,
        ).millisecondsSinceEpoch,
        DateTime(
          range.end.year,
          range.end.month,
          range.end.day + 1,
        ).millisecondsSinceEpoch,
      );
    }
    return (picked, 0, 0);
  }

  Future<ImportReportDto> _importStandardFile({
    required String path,
    required String displayName,
  }) async {
    final lower = displayName.toLowerCase();
    final isXlsx = lower.endsWith('.xlsx');
    Future<ImportReportDto> run({bool allowDuplicate = false}) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (isXlsx) {
        return importXlsx(
          path: path,
          nowMs: nowMs,
          utcOffsetMs: _offsetMs,
          allowDuplicate: allowDuplicate ? true : null,
        );
      }
      return importCsv(
        path: path,
        nowMs: nowMs,
        utcOffsetMs: _offsetMs,
        allowDuplicate: allowDuplicate ? true : null,
      );
    }

    try {
      return await run();
    } catch (e) {
      final rawMsg = errorText(e);
      final isDup =
          rawMsg.contains('duplicate:') ||
          rawMsg.contains('重复导入') ||
          rawMsg.contains('CSV_ERR:duplicate') ||
          rawMsg.contains('XLSX_ERR:duplicate');
      if (!isDup || !mounted) rethrow;
      final s = stringsOf(context);
      final again = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.importDuplicateTitle),
          content: Text(userError(e, s, fallback: s.importDuplicateTitle)),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(s.importDuplicateConfirm),
            ),
          ],
        ),
      );
      if (again != true) rethrow;
      return run(allowDuplicate: true);
    }
  }

  Future<void> _importStandard() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.importStandardTitle;
      _error = null;
      _retry = null;
    });
    String? pickedPath;
    var pickedCacheCopy = false;
    try {
      final picked = await PlatformChannel.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      pickedCacheCopy = picked.cacheCopy;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      if (mounted) {
        setState(() {
          _importName = name;
          _importReport = null;
        });
      }
      final report = await _importStandardFile(path: path, displayName: name);
      await ensureDb();
      if (!mounted) return;
      setState(() => _importReport = report);
      await _loadBatches();
      _toast(s.importCsvReport(report.imported, report.skipped));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, s);
        _retry = _importStandard;
      });
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      final tmp = pickedPath;
      if (tmp != null && pickedCacheCopy) {
        try {
          final f = File(tmp);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _exportPhotos() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.exportPhotosZip;
      _error = null;
      _retry = null;
    });
    String? tmpPath;
    try {
      final info = await ensureDb();
      final docs = await getApplicationDocumentsDirectory();
      final bookId = info.bookId.toInt();
      final gen = await currentPhotoGeneration();
      final bookDir = '${gen.path}/photos/book_$bookId';
      final out =
          '${docs.path}/rstar-photos-$bookId-'
          '${DateTime.now().millisecondsSinceEpoch}.zip';
      tmpPath = out;
      final result = await exportPhotosZip(
        bookId: bookId,
        bookDir: bookDir,
        outPath: out,
      );
      final suggested = 'R-star-photos-$bookId.zip';
      final saved = await PlatformChannel.saveFileAs(result.path, suggested);
      if (!mounted) return;
      _toast(
        saved ? s.exportPhotosZipDone(result.files.toInt()) : s.exportCancelled,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, s);
        _retry = _exportPhotos;
      });
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      final tmp = tmpPath;
      if (tmp != null) {
        try {
          final f = File(tmp);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    final report = _importReport;
    return Scaffold(
      appBar: AppBar(title: Text(s.drawerImportExport)),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_busy) _runningCard(s),
            if (_error != null) ...<Widget>[
              _errorCard(s, _error!),
              const SizedBox(height: Tokens.s8),
            ],
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s8,
                0,
                Tokens.s8,
                Tokens.s8,
              ),
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: <ButtonSegment<bool>>[
                  ButtonSegment<bool>(
                    value: false,
                    label: Text(s.ioTabImport),
                    icon: const Icon(Icons.download_outlined),
                  ),
                  ButtonSegment<bool>(
                    value: true,
                    label: Text(s.ioTabExport),
                    icon: const Icon(Icons.upload_outlined),
                  ),
                ],
                selected: <bool>{_showExport},
                onSelectionChanged: (v) =>
                    setState(() => _showExport = v.first),
              ),
            ),
            if (!_showExport) ...<Widget>[
              SectionHeader(s.importSourceTitle),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    GroupedListTile(
                      icon: Icons.table_view_outlined,
                      iconColor: neutral,
                      title: s.importStandardTitle,
                      subtitle: s.importStandardHint,
                      showChevron: true,
                      onTap: _busy ? null : _importStandard,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.info_outline,
                      iconColor: neutral,
                      title: s.importCsvUnsupported,
                      onTap: null,
                    ),
                  ],
                ),
              ),
              SectionHeader(s.importStandardColumnsTitle),
              AppCard(
                child: Text(
                  s.importStandardColumnsBody,
                  style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
                ),
              ),
              const SizedBox(height: Tokens.s8),
              AppCard(
                child: Text(
                  s.importStandardNotRoundTrippedBody,
                  style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                ),
              ),
            ],
            if (_showExport) ...<Widget>[
              SectionHeader(s.exportCsvTitle),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    GroupedListTile(
                      icon: Icons.upload_file_outlined,
                      iconColor: neutral,
                      title: s.exportCsvTitle,
                      subtitle: s.exportCsvHint,
                      showChevron: true,
                      onTap: _busy ? null : _exportCsv,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.table_chart_outlined,
                      iconColor: neutral,
                      title: s.exportXlsxTitle,
                      subtitle: s.exportXlsxHint,
                      showChevron: true,
                      onTap: _busy ? null : _exportXlsx,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.photo_library_outlined,
                      iconColor: neutral,
                      title: s.exportPhotosZip,
                      subtitle: s.exportPhotosZipHint,
                      showChevron: true,
                      onTap: _busy ? null : _exportPhotos,
                    ),
                  ],
                ),
              ),
            ],
            if (report != null) ...<Widget>[
              SectionHeader(s.importResultTitle),
              _importResultCard(s, report),
            ],
            if (_batches.isNotEmpty) ...<Widget>[
              SectionHeader(s.importBatches),
              AppCard(
                padding: EdgeInsets.zero,
                child: Column(
                  children: <Widget>[
                    for (var i = 0; i < _batches.length; i++) ...<Widget>[
                      if (i > 0) _divider(),
                      Builder(
                        builder: (_) {
                          final batch = _batches[i];
                          final legacyReadOnly = batch.source.startsWith(
                            'xxjz-',
                          );
                          final title = batch.fileName.isEmpty
                              ? batch.source
                              : batch.fileName;
                          final statusNote = legacyReadOnly
                              ? ' · ${s.importLegacyReadOnlyBatch}'
                              : (batch.status == 2
                                    ? ' · ${s.batchUndone}'
                                    : '');
                          return GroupedListTile(
                            icon: Icons.inventory_2_outlined,
                            iconColor: neutral,
                            title: title,
                            subtitle:
                                '${s.importCsvReport(batch.imported, batch.skipped)}'
                                '$statusNote',
                            trailing: (!legacyReadOnly && batch.status == 1)
                                ? ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 112,
                                    ),
                                    child: TextButton(
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: Tokens.s4,
                                        ),
                                        minimumSize: const Size(
                                          0,
                                          Tokens.touchTarget,
                                        ),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: _busy
                                          ? null
                                          : () => _undoBatch(batch),
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          s.undoImport,
                                          style: const TextStyle(
                                            fontSize: Tokens.fontLabel,
                                          ),
                                        ),
                                      ),
                                    ),
                                  )
                                : null,
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _runningCard(RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: Tokens.iconMd,
            height: Tokens.iconMd,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              '${_running ?? s.importStandardTitle}…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _errorCard(RstarStrings s, String message) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              '${s.importExportFailed}：$message',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.error),
            ),
          ),
          TextButton(
            onPressed: _busy ? null : _retry,
            style: TextButton.styleFrom(
              minimumSize: const Size(0, Tokens.touchTarget),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(s.retry),
          ),
        ],
      ),
    );
  }

  Widget _importResultCard(RstarStrings s, ImportReportDto report) {
    final theme = Theme.of(context);
    final name = _importName;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: <Widget>[
          if (name != null) ...<Widget>[
            _kvRow(s.importResultFile, name),
            _divider(),
          ],
          _kvRow(s.importTotalRows(report.total.toInt()), ''),
          _divider(),
          _kvRow(s.importImportedRows(report.imported.toInt()), ''),
          _divider(),
          _kvRow(s.importSkippedRows(report.skipped.toInt()), ''),
          if (report.issues.isNotEmpty) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s4,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  s.importIssuesTitle(report.issues.length),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            ),
            for (final issue in report.issues)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s4,
                  Tokens.s16,
                  Tokens.s4,
                ),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    s.importIssueLine(
                      issue.line.toInt(),
                      s.csvRowIssueText(
                        issue.code.isNotEmpty ? issue.code : issue.reason,
                      ),
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            const SizedBox(height: Tokens.s8),
          ] else if (report.skipped > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s12,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  s.importRowDetailsUnavailable,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _kvRow(String label, String value, {TextStyle? valueStyle}) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s16,
          vertical: Tokens.s12,
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: valueStyle ?? theme.textTheme.bodyMedium,
              ),
            ),
            if (value.isNotEmpty)
              Flexible(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}
