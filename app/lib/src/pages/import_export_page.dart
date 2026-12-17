// 账单导入与导出页（WP-23b；UI-10 统一次级页面）：CSV 导出（本月/今年/全部）与导入（SAF）。
//
// 导出/导入本体在 Rust `csvio`（14 列对齐原版模板）；本页只负责范围选择、
// SAF 选文件/另存与结果呈现。
//
// 事实边界（不在本页扩展格式支持）：
// - 本应用 14 列 CSV 可导入；支付宝导出账单有预设适配（表头识别/收支过滤/
//   账户兜底）；微信账单仍未支持，只作为说明出现，不提供可点击的假入口；
// - 导入报告含总行数/成功笔数/跳过行数与逐行原因（最多 200 条），页面如实展示。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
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
import 'xxjz_sheet_import_page.dart';

/// 账单导入与导出页。
class ImportExportPage extends StatefulWidget {
  /// 创建导入导出页。
  const ImportExportPage({super.key});

  @override
  State<ImportExportPage> createState() => _ImportExportPageState();
}

class _XxjzLastImport {
  const _XxjzLastImport({required this.book, required this.batch});

  final BookDto book;
  final ImportBatchDto batch;
}

class _ImportExportPageState extends State<ImportExportPage> {
  bool _busy = false;

  /// 当前操作名称（加载态说明；null = 空闲）。
  String? _running;

  /// 最近一次导入的文件名与报告。
  String? _importName;
  ImportReportDto? _importReport;

  /// 最近导入批次（CSV 等通用批次，可撤销）。
  List<ImportBatchDto> _batches = const <ImportBatchDto>[];

  /// 最近一次小星导入（跨账本扫描，结果页离开后仍可撤销）。
  _XxjzLastImport? _lastXxjz;

  /// 最近一次失败原因与可重试动作。
  String? _error;
  VoidCallback? _retry;

  /// false = 导入，true = 导出（页面顶部切换，避免导入导出入口混在一起）。
  bool _showExport = false;

  @override
  void initState() {
    super.initState();
    _loadBatches();
  }

  Future<void> _loadBatches() async {
    try {
      final info = await ensureDb();
      final books = await listBooks();
      final byBook = <int, List<ImportBatchDto>>{
        info.bookId.toInt(): await listImportBatches(
          bookId: info.bookId,
          limit: 10,
        ),
      };
      _XxjzLastImport? latest;
      for (final book in books) {
        final batches = byBook[book.id.toInt()] ??= await listImportBatches(
          bookId: book.id,
          limit: 10,
        );
        for (final batch in batches) {
          if (batch.status.toInt() != 1 || !batch.source.startsWith('xxjz-')) {
            continue;
          }
          if (latest == null ||
              batch.createdMs.toInt() > latest.batch.createdMs.toInt()) {
            latest = _XxjzLastImport(book: book, batch: batch);
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _batches = byBook[info.bookId.toInt()]!
            .where((batch) => !batch.source.startsWith('xxjz-'))
            .toList(growable: false);
        _lastXxjz = latest;
      });
    } catch (_) {
      // 批次列表失败不阻塞导入导出主流程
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
      _toast('${s.deleteFailed}: ${errorText(e)}');
    }
  }

  Future<void> _undoXxjz(_XxjzLastImport latest) async {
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
      _running = s.xxjzSheetUndo;
    });
    try {
      final support = await getApplicationSupportDirectory();
      await undoXxjzSheetImport(
        bookId: latest.book.id,
        batchId: latest.batch.id,
        photoRoot: '${support.path}/$photoRootName',
      );
      await _loadBatches();
      if (!mounted) return;
      _toast(s.xxjzSheetUndone);
    } catch (e) {
      if (!mounted) return;
      final message = e.toString().contains('本批之外')
          ? s.xxjzSheetUndoNotAllowed
          : s.xxjzSheetUndoFailed;
      _toast(message);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _openXxjzSheetImport() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const XxjzSheetImportPage(),
        settings: const RouteSettings(name: '/import-export/xxjz-sheet'),
      ),
    );
    if (mounted) await _loadBatches();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  int get _offsetMs => DateTime.now().timeZoneOffset.inMilliseconds;

  /// 本地自然月窗口（起止毫秒 UTC）。
  (int, int) _monthWindow() {
    final now = DateTime.now();
    final start = DateTime(now.year, now.month);
    final end = DateTime(now.year, now.month + 1);
    return (start.millisecondsSinceEpoch, end.millisecondsSinceEpoch);
  }

  /// 本地自然年窗口。
  (int, int) _yearWindow() {
    final now = DateTime.now();
    return (
      DateTime(now.year).millisecondsSinceEpoch,
      DateTime(now.year + 1).millisecondsSinceEpoch,
    );
  }

  /// 路径 → 文件名（兼容 `/` 与 `\`）。
  String _fileNameOf(String path) {
    final parts = path.split(RegExp(r'[/\\]'));
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _exportCsv() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.exportCsvTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.calendar_month_outlined,
            title: s.exportRangeMonth,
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
    if (picked == null || !mounted) return;
    var customStart = 0;
    var customEnd = 0;
    if (picked == 3) {
      final range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2000),
        lastDate: DateTime.now().add(const Duration(days: 1)),
      );
      if (range == null || !mounted) return;
      customStart = DateTime(
        range.start.year,
        range.start.month,
        range.start.day,
      ).millisecondsSinceEpoch;
      customEnd = DateTime(
        range.end.year,
        range.end.month,
        range.end.day + 1,
      ).millisecondsSinceEpoch;
    }
    setState(() {
      _busy = true;
      _running = s.exportCsvTitle;
      _error = null;
      _retry = null;
    });
    try {
      final info = await ensureDb();
      final dir = await BackupService.backupDir();
      var start = 0;
      var end = 0;
      if (picked == 0) {
        (start, end) = _monthWindow();
      } else if (picked == 1) {
        (start, end) = _yearWindow();
      } else if (picked == 3) {
        start = customStart;
        end = customEnd;
      }
      final result = await exportCsv(
        dir: dir,
        bookId: info.bookId,
        startMs: start,
        endMs: end,
        utcOffsetMs: _offsetMs,
      );
      final rangeLabel = switch (picked) {
        0 => s.exportRangeMonth,
        1 => s.exportRangeYear,
        3 => s.exportRangeCustom,
        _ => s.exportRangeAll,
      };
      final suggested =
          '${s.appName}-$rangeLabel-${DateTime.now().millisecondsSinceEpoch}.csv';
      final saved = await PlatformChannel.saveFileAs(result.path, suggested);
      if (!mounted) return;
      _toast(saved ? s.exportCsvDone(result.rows) : s.exportCancelled);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _retry = _exportCsv;
      });
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  /// 导出六表 XLSX（支出/收入/转账/借贷/应付/应收）。
  Future<void> _exportXlsx() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.exportXlsxTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.calendar_month_outlined,
            title: s.exportRangeMonth,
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
    if (picked == null || !mounted) return;
    var customStart = 0;
    var customEnd = 0;
    if (picked == 3) {
      final range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2000),
        lastDate: DateTime.now().add(const Duration(days: 1)),
      );
      if (range == null || !mounted) return;
      customStart = DateTime(
        range.start.year,
        range.start.month,
        range.start.day,
      ).millisecondsSinceEpoch;
      customEnd = DateTime(
        range.end.year,
        range.end.month,
        range.end.day + 1,
      ).millisecondsSinceEpoch;
    }
    setState(() {
      _busy = true;
      _running = s.exportXlsxTitle;
      _error = null;
      _retry = null;
    });
    try {
      final info = await ensureDb();
      final dir = await BackupService.backupDir();
      var start = 0;
      var end = 0;
      if (picked == 0) {
        (start, end) = _monthWindow();
      } else if (picked == 1) {
        (start, end) = _yearWindow();
      } else if (picked == 3) {
        start = customStart;
        end = customEnd;
      }
      final result = await exportXlsx(
        dir: dir,
        bookId: info.bookId,
        startMs: start,
        endMs: end,
        utcOffsetMs: _offsetMs,
      );
      final suggested =
          '${s.appName}-${DateTime.now().millisecondsSinceEpoch}.xlsx';
      final saved = await PlatformChannel.saveFileAs(result.path, suggested);
      if (!mounted) return;
      _toast(saved ? s.exportCsvDone(result.rows) : s.exportCancelled);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _retry = _exportXlsx;
      });
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  /// 导入一个文件；后端判定重复导入时先弹窗，用户确认后才带 `allowDuplicate` 再导。
  ///
  /// 默认拒绝保证双击、重启后重试、系统重发都不会静默多建批次；「仍要导入」是
  /// 用户显式同意，两批各自独立、可分别撤销。
  Future<ImportReportDto> _importFile({
    required String path,
    CsvColumnMappingDto? mapping,
    int? alipayFallbackAccountId,
  }) async {
    Future<ImportReportDto> run({bool allowDuplicate = false}) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (alipayFallbackAccountId != null) {
        return importAlipayCsv(
          path: path,
          fallbackAccountId: alipayFallbackAccountId,
          nowMs: nowMs,
          utcOffsetMs: _offsetMs,
          allowDuplicate: allowDuplicate ? true : null,
        );
      }
      return mapping == null
          ? importCsv(
              path: path,
              nowMs: nowMs,
              utcOffsetMs: _offsetMs,
              allowDuplicate: allowDuplicate ? true : null,
            )
          : importCsvMapped(
              path: path,
              mapping: mapping,
              nowMs: nowMs,
              utcOffsetMs: _offsetMs,
              allowDuplicate: allowDuplicate ? true : null,
            );
    }

    try {
      return await run();
    } catch (e) {
      final msg = errorText(e);
      if (!msg.contains('重复导入') || !mounted) rethrow;
      final s = stringsOf(context);
      final again = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.importDuplicateTitle),
          content: Text(msg.replaceFirst('非法数据: ', '')),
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

  Future<void> _importCsv() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.importCsvTitle;
      _error = null;
      _retry = null;
    });
    String? pickedPath;
    try {
      final picked = await PlatformChannel.pickFile();
      // 用户取消选择：保留当前页面状态，不当作失败
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      // 换文件后旧报告不再对应当前文件，先撤下
      if (mounted) {
        setState(() {
          _importName = name;
          _importReport = null;
        });
      }
      final report = await _importFile(path: path);
      await ensureDb();
      if (!mounted) return;
      setState(() => _importReport = report);
      await _loadBatches();
      _toast(s.importCsvReport(report.imported, report.skipped));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _retry = _importCsv;
      });
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      // SAF 副本只服务本次导入；成功/失败/取消都删除缓存文件。
      final tmp = pickedPath;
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

  /// 自定义列映射导入：预览表头 → 用户映射 → 导入并保留逐行失败。
  Future<void> _importMapped() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.importMappedTitle;
      _error = null;
      _retry = null;
    });
    String? pickedPath;
    try {
      final picked = await PlatformChannel.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      final preview = await previewCsvColumns(path: path);
      if (!mounted) return;
      final mapping = await showModalBottomSheet<CsvColumnMappingDto>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => CsvMappingSheet(columns: preview.columns, strings: s),
      );
      if (mapping == null || !mounted) return;
      setState(() {
        _importName = name;
        _importReport = null;
      });
      final report = await _importFile(path: path, mapping: mapping);
      await ensureDb();
      if (!mounted) return;
      setState(() => _importReport = report);
      await _loadBatches();
      _toast(s.importCsvReport(report.imported, report.skipped));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _retry = _importMapped;
      });
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      final tmp = pickedPath;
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

  /// 支付宝账单导入：选文件 → 选兜底账户 → 预设适配入库。
  ///
  /// 账户列（收/付款方式）能对上账本账户时用该账户；对不上（余额宝/花呗等
  /// 未建账）时记到用户选定的兜底账户，避免这些行被整行丢弃。
  Future<void> _importAlipay() async {
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.importAlipayTitle;
      _error = null;
      _retry = null;
    });
    String? pickedPath;
    try {
      final picked = await PlatformChannel.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      final info = await ensureDb();
      final accounts = await listAccounts(bookId: info.bookId);
      if (!mounted) return;
      if (accounts.isEmpty) {
        _toast(s.importAlipayNoAccount);
        return;
      }
      final fallbackId = await PickerSheet.show<int>(
        context: context,
        title: s.importAlipayAccountTitle,
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            for (final a in accounts)
              GroupedListTile(
                icon: Icons.account_balance_wallet_outlined,
                title: a.name,
                onTap: () => Navigator.of(context).pop<int>(a.id.toInt()),
              ),
          ],
        ),
      );
      if (fallbackId == null || !mounted) return;
      setState(() {
        _importName = name;
        _importReport = null;
      });
      final report = await _importFile(
        path: path,
        alipayFallbackAccountId: fallbackId,
      );
      await ensureDb();
      if (!mounted) return;
      setState(() => _importReport = report);
      await _loadBatches();
      _toast(s.importCsvReport(report.imported, report.skipped));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _retry = _importAlipay;
      });
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      final tmp = pickedPath;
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

  /// 导出当前账本照片 ZIP（含 manifest.csv）。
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
        _error = errorText(e);
        _retry = _exportPhotos;
      });
      _toast('${s.importExportFailed}：${errorText(e)}');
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
      appBar: AppBar(),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(0, Tokens.s8, 0, Tokens.s16),
            child: Text(
              s.drawerImportExport,
              style: theme.textTheme.headlineLarge,
            ),
          ),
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
              onSelectionChanged: (v) => setState(() => _showExport = v.first),
            ),
          ),
          if (!_showExport) ...<Widget>[
            if (_lastXxjz != null) ...<Widget>[
              AppCard(
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            s.xxjzSheetLastImportSummary(
                              _lastXxjz!.batch.imported.toInt(),
                            ),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: Tokens.s4),
                          Text(
                            '${s.xxjzSheetResultBook} · ${_lastXxjz!.book.name}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: neutral,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _undoXxjz(_lastXxjz!),
                      child: Text(s.xxjzSheetUndo),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            SectionHeader(s.importSourceTitle),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  GroupedListTile(
                    icon: Icons.description_outlined,
                    iconColor: neutral,
                    title: s.importSourceLocalCsv,
                    subtitle: s.importCsvHint,
                    showChevron: true,
                    onTap: _busy ? null : _importCsv,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.view_column_outlined,
                    iconColor: neutral,
                    title: s.importMappedTitle,
                    subtitle: s.importMappedHint,
                    showChevron: true,
                    onTap: _busy ? null : _importMapped,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.account_balance_wallet_outlined,
                    iconColor: neutral,
                    title: s.importAlipayTitle,
                    subtitle: s.importAlipayHint,
                    showChevron: true,
                    onTap: _busy ? null : _importAlipay,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.star_outline,
                    iconColor: neutral,
                    title: s.xxjzSheetImportTitle,
                    subtitle: s.xxjzSheetImportHint,
                    showChevron: true,
                    onTap: _busy ? null : _openXxjzSheetImport,
                  ),
                  _divider(),
                  // 未支持的来源只做说明，不提供可点击入口
                  GroupedListTile(
                    icon: Icons.info_outline,
                    iconColor: neutral,
                    title: s.importCsvUnsupported,
                    onTap: null,
                  ),
                ],
              ),
            ),
            SectionHeader(s.csvFieldMappingTitle),
            AppCard(
              child: Text(
                s.csvFieldMappingBody,
                style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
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
                  Divider(
                    height: Tokens.dividerThickness,
                    thickness: Tokens.dividerThickness,
                    indent: Tokens.s16,
                    endIndent: Tokens.s16,
                    color: neutral.withValues(alpha: 0.2),
                  ),
                  GroupedListTile(
                    icon: Icons.table_chart_outlined,
                    iconColor: neutral,
                    title: s.exportXlsxTitle,
                    subtitle: s.exportXlsxHint,
                    showChevron: true,
                    onTap: _busy ? null : _exportXlsx,
                  ),
                  Divider(
                    height: Tokens.dividerThickness,
                    thickness: Tokens.dividerThickness,
                    indent: Tokens.s16,
                    endIndent: Tokens.s16,
                    color: neutral.withValues(alpha: 0.2),
                  ),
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
                    if (i > 0)
                      Divider(
                        height: Tokens.dividerThickness,
                        thickness: Tokens.dividerThickness,
                        indent: Tokens.s16,
                        endIndent: Tokens.s16,
                        color: neutral.withValues(alpha: 0.2),
                      ),
                    GroupedListTile(
                      icon: Icons.inventory_2_outlined,
                      iconColor: neutral,
                      title: _batches[i].fileName.isEmpty
                          ? _batches[i].source
                          : _batches[i].fileName,
                      subtitle:
                          '${s.importCsvReport(_batches[i].imported, _batches[i].skipped)}'
                          '${_batches[i].status == 2 ? ' · ${s.batchUndone}' : ''}',
                      trailing: _batches[i].status == 1
                          ? TextButton(
                              onPressed: _busy
                                  ? null
                                  : () => _undoBatch(_batches[i]),
                              child: Text(s.undoImport),
                            )
                          : null,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 进行中的操作：说明当前动作，避免整页只剩一个转圈。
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
              '${_running ?? s.importCsvTitle}…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 失败原因 + 重试（重试会重新打开同一流程）。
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

  /// 导入结果：文件、总行数、成功笔数、跳过行数，以及逐行问题清单（行号 + 原因）。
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
          if (report.skippedMemberSplitCount.toInt() > 0) ...<Widget>[
            _divider(),
            _kvRow(
              s.importSkippedMemberSplit,
              '${report.skippedMemberSplitCount.toInt()}',
            ),
          ],
          if (report.droppedTagsCount.toInt() +
                  report.droppedShopsCount.toInt() >
              0) ...<Widget>[
            _divider(),
            _kvRow(
              s.importDroppedTagsShops,
              '${report.droppedTagsCount.toInt() + report.droppedShopsCount.toInt()}',
            ),
          ],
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
          ] else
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

  /// 标签 / 值行（56dp 最低行高）。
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

/// 自定义列映射 Sheet：按源表头为每个标准字段选一列（商家列已退场）。
class CsvMappingSheet extends StatefulWidget {
  /// 创建映射 Sheet。
  const CsvMappingSheet({
    super.key,
    required this.columns,
    required this.strings,
  });

  /// 源文件表头列名。
  final List<String> columns;

  /// 当前语言文案。
  final RstarStrings strings;

  @override
  State<CsvMappingSheet> createState() => _CsvMappingSheetState();
}

class _CsvMappingSheetState extends State<CsvMappingSheet> {
  late final Map<String, String> _map;
  String? _error;

  @override
  void initState() {
    super.initState();
    _map = <String, String>{
      'type': _auto(<String>['类型', '收/支', '收支', '交易类型', 'type']),
      'date': _auto(<String>['日期', '时间', '交易时间', 'date', 'time']),
      'group': _auto(<String>['大类', '分组', 'group']),
      'category': _auto(<String>['小类', '分类', 'category']),
      'amount': _auto(<String>['金额', '发生金额', 'amount']),
      'account': _auto(<String>['账户', '付款账户', 'account']),
      'target': _auto(<String>['账户2', '对方账户', 'target']),
      'reimburse': _auto(<String>['报销', 'reimburse']),
      'remark': _auto(<String>['备注', 'note', 'remark']),
      'currency': _auto(<String>['币种', 'currency']),
      'base': _auto(<String>['基准金额', 'base']),
      'original': _auto(<String>['原币金额', 'original']),
      'rate': _auto(<String>['汇率x1000', '汇率', 'rate']),
    };
  }

  String _auto(List<String> aliases) {
    for (final column in widget.columns) {
      for (final alias in aliases) {
        if (column.trim().toLowerCase() == alias.toLowerCase()) {
          return column;
        }
      }
    }
    return '';
  }

  Widget _dropdown(String key, String label, {bool required = false}) {
    final s = widget.strings;
    final value = _map[key] ?? '';
    return Padding(
      padding: const EdgeInsets.only(bottom: Tokens.s8),
      child: DropdownButtonFormField<String>(
        initialValue: widget.columns.contains(value) ? value : '',
        decoration: InputDecoration(labelText: required ? '$label *' : label),
        items: <DropdownMenuItem<String>>[
          DropdownMenuItem<String>(value: '', child: Text(s.csvColUnused)),
          for (final column in widget.columns)
            DropdownMenuItem<String>(value: column, child: Text(column)),
        ],
        onChanged: (String? v) => setState(() {
          _map[key] = v ?? '';
          _error = null;
        }),
      ),
    );
  }

  void _submit() {
    final s = widget.strings;
    for (final key in <String>['type', 'date', 'amount', 'account']) {
      if ((_map[key] ?? '').isEmpty) {
        setState(() => _error = s.msgMappingRequired);
        return;
      }
    }
    Navigator.of(context).pop(
      CsvColumnMappingDto(
        detailType: _map['type'] ?? '',
        date: _map['date'] ?? '',
        group: _map['group'] ?? '',
        category: _map['category'] ?? '',
        amount: _map['amount'] ?? '',
        account: _map['account'] ?? '',
        targetAccount: _map['target'] ?? '',
        reimburse: _map['reimburse'] ?? '',
        remark: _map['remark'] ?? '',
        currency: _map['currency'] ?? '',
        baseAmount: _map['base'] ?? '',
        originalAmount: _map['original'] ?? '',
        rate: _map['rate'] ?? '',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s4,
          Tokens.s16,
          Tokens.s8,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              s.importMappedTitle,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: Tokens.s4),
            Text(
              s.importMappedHint,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: Tokens.s12),
            Expanded(
              child: ListView(
                children: <Widget>[
                  _dropdown('type', s.csvColType, required: true),
                  _dropdown('date', s.csvColDate, required: true),
                  _dropdown('amount', s.csvColAmount, required: true),
                  _dropdown('account', s.csvColAccount, required: true),
                  _dropdown('group', s.csvColGroup),
                  _dropdown('category', s.csvColCategory),
                  _dropdown('target', s.csvColAccount2),
                  _dropdown('reimburse', s.csvColReimburse),
                  _dropdown('remark', s.csvColRemark),
                  _dropdown('currency', s.csvColCurrency),
                  _dropdown('base', s.csvColBaseAmount),
                  _dropdown('original', s.csvColOriginalAmount),
                  _dropdown('rate', s.csvColRate),
                ],
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: Tokens.s4),
                child: Text(
                  _error!,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    color: scheme.error,
                  ),
                ),
              ),
            FilledButton(onPressed: _submit, child: Text(s.save)),
          ],
        ),
      ),
    );
  }
}
