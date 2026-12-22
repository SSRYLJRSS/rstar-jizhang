// 账单导入与导出页（ADR-0088 / standard-ledger-v1）：
// 单一「导入标准账单（CSV / XLSX）」入口与同构 18 列标准表导出。
//
// 明确不随标准表往返：照片附件（走 .rstar 备份 / 图片导出 / 云同步）、
// 退款子单/差额行（from_src=5）、系统对账行（detail_type=4）、组合分组、
// 拆分/合并血缘、明细关联组、核对标记、周期绑定与借贷双币种异额。
library;

import 'dart:async';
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
import '../skill_links.dart';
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

const int _photoMiB = 1024 * 1024;
const int _photoImportReserveBytes = 8 * _photoMiB + 32 * _photoMiB;
const MethodChannel _photoPlatformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

/// 导入前所需空间（仅 `photos/**` 解压字节 + 8 MiB 峰值 + 32 MiB 余量）。
@visibleForTesting
int requiredPhotoImportBytes(int totalUncompressedBytes) =>
    totalUncompressedBytes + _photoImportReserveBytes;

/// 确认页/调用实参与 probe 回显必须一致；否则 begin 前返回稳定错误码。
@visibleForTesting
String? photoExportTimestampMismatch({
  required int capturedExportedAtMs,
  required PhotoExportProbeDto probe,
  required int beginExportedAtMs,
}) {
  if (probe.exportedAtMs.toInt() != capturedExportedAtMs ||
      beginExportedAtMs != capturedExportedAtMs) {
    return 'PHOTO_EXPORT_ERR:exported_at_mismatch';
  }
  return null;
}

/// 导出跳过项整句；整行损坏时整体替换「第 K 张」片段。
@visibleForTesting
String photoExportSkipLineText(
  PhotoExportSkippedPhotoDto item,
  RstarStrings s,
) {
  final order = item.sourceOrder;
  final index = item.sourceIndex;
  final position = order != null
      ? s.photoExportNthPhoto(order.toInt())
      : index != null
      ? s.photoExportNthPhoto(index.toInt() + 1)
      : s.photoSupplementInvalidPosition;
  final rawKey = item.key.trim();
  final base = rawKey.isEmpty ? '' : rawKey.split(RegExp(r'[/\\]')).last.trim();
  final file = base.isEmpty ? s.photoExportUnknownFile : base;
  return s.photoExportSkipLine(
    item.dataRow.toInt(),
    position,
    file,
    s.photoExportReason(item.reason),
  );
}

/// 导出结果主文案：空账本由调用方拦截，这里区分零图、全跳过、正常/部分。
@visibleForTesting
String photoExportResultText(
  PhotoExportReportDto report,
  PhotoExportProbeDto probe,
  RstarStrings s,
) {
  final skipped =
      report.photosSkippedMissing.toInt() +
      report.photosSkippedUnsupported.toInt() +
      report.photosSkippedInvalid.toInt();
  if (skipped == 0 && probe.referencedPhotos.toInt() == 0) {
    return s.photoExportNoPhotos;
  }
  if (report.photosIncluded.toInt() == 0 && skipped > 0) {
    return s.photoExportAllSkipped(skipped);
  }
  return s.photoExportDone(report.photosIncluded.toInt());
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < _photoMiB) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / _photoMiB).toStringAsFixed(1)} MB';
}

String _volumeKey(String path) {
  final normalized = path.replaceAll('\\', '/');
  final drive = RegExp(r'^([A-Za-z]):/').firstMatch(normalized);
  if (drive != null) return drive.group(1)!.toLowerCase();
  if (normalized.startsWith('/')) {
    final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.length >= 2) return '/${parts[0]}/${parts[1]}';
    if (parts.isNotEmpty) return '/${parts.first}';
    return '/';
  }
  final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? normalized : parts.first;
}

bool _sameVolume(String a, String b) => _volumeKey(a) == _volumeKey(b);

bool _isImportTerminal(PhotoImportStateDto state) =>
    state == PhotoImportStateDto.done ||
    state == PhotoImportStateDto.failed ||
    state == PhotoImportStateDto.canceled;

bool _isExportTerminal(PhotoExportStateDto state) =>
    state == PhotoExportStateDto.done ||
    state == PhotoExportStateDto.failed ||
    state == PhotoExportStateDto.canceled;

int? _duplicateBatchId(Object error) {
  final message = errorText(error);
  final hash = RegExp(r'批次\s*#(\d+)').firstMatch(message);
  if (hash != null) return int.tryParse(hash.group(1)!);
  final code = RegExp(r'(?:CSV_ERR|XLSX_ERR):duplicate:\s*#?(\d+)')
      .firstMatch(message);
  return code == null ? null : int.tryParse(code.group(1)!);
}

bool _isPhotoErrorCode(Object error, String code) =>
    errorText(error).contains('PHOTO_PKG_ERR:$code') ||
    errorText(error).contains('PHOTO_EXPORT_ERR:$code');

Future<bool?> _saveFileAsTriState(String srcPath, String name) async {
  try {
    return await _photoPlatformChannel.invokeMethod<bool>(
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

/// 图文包 UI 依赖；生产默认走真实 bridge/平台通道，测试可替换单点回调。
class PhotoPackageGateway {
  const PhotoPackageGateway({
    this.openDbFn,
    this.listBatchesFn,
    this.refreshPhotoCacheFn,
    this.storageFreeBytesFn,
    this.saveFileAsFn,
    this.tempDirFn,
    this.photoRootFn,
    this.importProbeFn,
    this.importBeginFn,
    this.importPollFn,
    this.importCancelFn,
    this.exportProbeFn,
    this.exportBeginFn,
    this.exportPollFn,
    this.exportCancelFn,
    this.listSupplementsFn,
    this.undoSupplementFn,
    this.cleanupOrphansFn,
    this.nowMsFn,
    this.utcOffsetMsFn,
  });

  final Future<AppInfo> Function()? openDbFn;
  final Future<List<ImportBatchDto>> Function(int bookId, int limit)?
  listBatchesFn;
  final Future<void> Function()? refreshPhotoCacheFn;
  final Future<int?> Function(String path)? storageFreeBytesFn;
  final Future<bool?> Function(String path, String name)? saveFileAsFn;
  final Future<String> Function()? tempDirFn;
  final Future<String> Function()? photoRootFn;
  final Future<PhotoImportProbeDto> Function(String path)? importProbeFn;
  final Future<PhotoImportSessionDto> Function({
    required String path,
    required String sourceFileName,
    required String photoRoot,
    required int nowMs,
    required int utcOffsetMs,
    required bool allowDuplicate,
    required PhotoImportModeDto mode,
    required int availableBytes,
  })?
  importBeginFn;
  final Future<PhotoImportProgressDto> Function(int sessionId)? importPollFn;
  final Future<bool> Function(int sessionId)? importCancelFn;
  final Future<PhotoExportProbeDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  })?
  exportProbeFn;
  final Future<PhotoExportSessionDto> Function({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
    required String photoRoot,
    required String outPath,
    required int availableBytes,
  })?
  exportBeginFn;
  final Future<PhotoExportProgressDto> Function(int sessionId)? exportPollFn;
  final Future<bool> Function(int sessionId)? exportCancelFn;
  final Future<List<PhotoSupplementDto>> Function(int batchId)?
  listSupplementsFn;
  final Future<PhotoImportUndoReportDto> Function(int supplementId, int nowMs)?
  undoSupplementFn;
  final Future<int> Function()? cleanupOrphansFn;
  final int Function()? nowMsFn;
  final int Function()? utcOffsetMsFn;

  Future<AppInfo> openDb() => openDbFn?.call() ?? ensureDb();

  Future<List<ImportBatchDto>> listBatches(int bookId, int limit) =>
      listBatchesFn?.call(bookId, limit) ??
      listImportBatches(bookId: bookId, limit: limit);

  Future<void> refreshPhotoCache() =>
      refreshPhotoCacheFn?.call() ?? refreshPhotoPathCacheFromPlatform();

  Future<int?> storageFreeBytes(String path) =>
      storageFreeBytesFn?.call(path) ?? PlatformChannel.storageFreeBytes(path);

  Future<bool?> saveFileAs(String path, String name) =>
      saveFileAsFn?.call(path, name) ?? _saveFileAsTriState(path, name);

  Future<String> tempDir() async =>
      tempDirFn != null ? tempDirFn!() : (await getTemporaryDirectory()).path;

  Future<String> photoRoot() async => photoRootFn != null
      ? photoRootFn!()
      : '${(await getApplicationSupportDirectory()).path}/$photoRootName';

  Future<PhotoImportProbeDto> importProbe(String path) =>
      importProbeFn?.call(path) ?? photoImportProbe(path: path);

  Future<PhotoImportSessionDto> importBegin({
    required String path,
    required String sourceFileName,
    required String photoRoot,
    required int nowMs,
    required int utcOffsetMs,
    required bool allowDuplicate,
    required PhotoImportModeDto mode,
    required int availableBytes,
  }) =>
      importBeginFn?.call(
        path: path,
        sourceFileName: sourceFileName,
        photoRoot: photoRoot,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        mode: mode,
        availableBytes: availableBytes,
      ) ??
      photoImportBegin(
        path: path,
        sourceFileName: sourceFileName,
        photoRoot: photoRoot,
        nowMs: nowMs,
        utcOffsetMs: utcOffsetMs,
        allowDuplicate: allowDuplicate,
        mode: mode,
        availableBytes: availableBytes,
      );

  Future<PhotoImportProgressDto> importPoll(int sessionId) =>
      importPollFn?.call(sessionId) ?? photoImportPoll(sessionId: sessionId);

  Future<bool> importCancel(int sessionId) =>
      importCancelFn?.call(sessionId) ??
      photoImportCancel(sessionId: sessionId);

  Future<PhotoExportProbeDto> exportProbe({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
  }) =>
      exportProbeFn?.call(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
      ) ??
      photoExportProbe(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
      );

  Future<PhotoExportSessionDto> exportBegin({
    required int bookId,
    required int utcOffsetMs,
    required int exportedAtMs,
    required String photoRoot,
    required String outPath,
    required int availableBytes,
  }) =>
      exportBeginFn?.call(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
        photoRoot: photoRoot,
        outPath: outPath,
        availableBytes: availableBytes,
      ) ??
      photoExportBegin(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
        photoRoot: photoRoot,
        outPath: outPath,
        availableBytes: availableBytes,
      );

  Future<PhotoExportProgressDto> exportPoll(int sessionId) =>
      exportPollFn?.call(sessionId) ?? photoExportPoll(sessionId: sessionId);

  Future<bool> exportCancel(int sessionId) =>
      exportCancelFn?.call(sessionId) ??
      photoExportCancel(sessionId: sessionId);

  Future<List<PhotoSupplementDto>> listSupplements(int batchId) =>
      listSupplementsFn?.call(batchId) ??
      listPhotoSupplements(batchId: batchId);

  Future<PhotoImportUndoReportDto> undoSupplement(
    int supplementId,
    int nowMs,
  ) =>
      undoSupplementFn?.call(supplementId, nowMs) ??
      undoPhotoSupplement(supplementId: supplementId, nowMs: nowMs);

  Future<int> cleanupOrphans() =>
      cleanupOrphansFn?.call() ??
      (() async {
        final root = await photoRoot();
        final removed = await cleanupPhotoImportOrphans(
          photoRoot: root,
          nowMs: nowMs(),
        );
        return removed.toInt();
      })();

  int nowMs() => nowMsFn?.call() ?? DateTime.now().millisecondsSinceEpoch;

  int utcOffsetMs() =>
      utcOffsetMsFn?.call() ?? DateTime.now().timeZoneOffset.inMilliseconds;
}

/// 账单导入与导出页。
class ImportExportPage extends StatefulWidget {
  /// 创建导入导出页。
  const ImportExportPage({
    super.key,
    this.gateway,
    this.skillLinks = kSkillDownloadLinks,
    this.copySkillLink,
  });

  /// 测试/特殊环境可替换的图文包依赖；null 时使用生产 bridge 与平台通道。
  final PhotoPackageGateway? gateway;

  /// Skill 入口链接；生产使用集中常量，测试可注入空置或已填链接。
  final List<SkillDownloadLink> skillLinks;

  /// 测试可替换的剪贴板写入；null 时使用系统剪贴板。
  final SkillLinkCopier? copySkillLink;

  @override
  State<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends State<ImportExportPage> {
  PhotoPackageGateway get _g => widget.gateway ?? const PhotoPackageGateway();

  bool _busy = false;
  String? _running;
  String? _importName;
  ImportReportDto? _importReport;
  List<ImportBatchDto> _batches = const <ImportBatchDto>[];
  String? _error;
  String? _errorDiagnostic;
  VoidCallback? _retry;
  bool _showExport = false;
  final ScrollController _scrollController = ScrollController();

  bool _photoImportProbing = false;
  int _photoImportToken = 0;
  int? _photoImportSessionId;
  PhotoImportProgressDto? _photoImportProgress;
  PhotoImportReportDto? _photoImportReport;
  String? _photoImportSourceName;
  _PhotoImportTargetInfo? _photoImportTarget;
  int? _photoImportUndoneSupplementId;
  String? _photoImportUndoMessage;
  String? _photoImportDiagnostic;
  String? _photoImportNotice;

  PhotoExportProbeDto? _photoExportProbe;
  int? _photoExportExportedAtMs;
  int? _photoExportSessionId;
  PhotoExportProgressDto? _photoExportProgress;
  PhotoExportReportDto? _photoExportReport;
  String? _photoExportTempPath;
  bool? _photoExportSaved;
  String? _photoExportNotice;
  String? _photoExportOutPath;

  @override
  void initState() {
    super.initState();
    _loadBatches();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    final importId = _photoImportSessionId;
    if (importId != null) {
      unawaited(_g.importCancel(importId).catchError((_) => false));
    }
    final exportId = _photoExportSessionId;
    if (exportId != null) {
      unawaited(_g.exportCancel(exportId).catchError((_) => false));
    }
    final temp = _photoExportTempPath;
    _photoExportTempPath = null;
    if (temp != null && temp.isNotEmpty) {
      unawaited(_deletePhotoExportTempFiles(temp));
    }
    super.dispose();
  }

  Future<void> _loadBatches() async {
    try {
      final info = await _g.openDb();
      final batches = await _g.listBatches(info.bookId.toInt(), 20);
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

  void _revealError() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (_scrollController.offset <= 0) return;
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  Future<bool?> _saveFileAsDetailed(String srcPath, String name) =>
      _saveFileAsTriState(srcPath, name);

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
      _errorDiagnostic = null;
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
      _revealError();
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
      _errorDiagnostic = null;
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
      _revealError();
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
      _errorDiagnostic = null;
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
      _revealError();
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      final tmp = pickedPath;
      if (tmp != null && pickedCacheCopy) {
        try {
          final f = File(tmp);
          if (f.existsSync()) f.deleteSync();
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
      _errorDiagnostic = null;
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
      _revealError();
      _toast(userError(e, s, fallback: s.importExportFailed));
    } finally {
      final tmp = tmpPath;
      if (tmp != null) {
        try {
          final f = File(tmp);
          if (f.existsSync()) f.deleteSync();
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

  _PhotoImportTargetInfo? _targetFromProbe(PhotoImportProbeDto probe) {
    if (probe.supplementTargetBatchId.toInt() == 0) return null;
    return _PhotoImportTargetInfo(
      batchId: probe.supplementTargetBatchId.toInt(),
      rowCount: probe.supplementTargetRowCount.toInt(),
      fileName: probe.supplementTargetFileName,
      importedAtMs: probe.supplementTargetImportedAtMs.toInt(),
    );
  }

  void _setPhotoImportError(Object error, {VoidCallback? retry}) {
    if (!mounted) return;
    final s = stringsOf(context);
    final message = errorText(error);
    final localized = message.contains('PHOTO_PKG_ERR:')
        ? photoImportErrorText(error, s)
        : message.contains('PHOTO_EXPORT_ERR:')
        ? photoExportErrorText(error, s)
        : userError(error, s, fallback: s.importExportFailed);
    setState(() {
      _error = localized;
      _errorDiagnostic = photoPackageDiagnosticCode(error);
      _retry = retry;
      _busy = false;
      _running = null;
      _photoImportProbing = false;
      _photoImportProgress = null;
      _photoImportSessionId = null;
    });
    _revealError();
  }

  void _setPhotoExportErrorCode(String code, {VoidCallback? retry}) {
    if (!mounted) return;
    final s = stringsOf(context);
    setState(() {
      _error = s.photoExportError(code);
      _errorDiagnostic = 'PHOTO_EXPORT_ERR:$code';
      _retry = retry;
      _busy = false;
      _running = null;
      _photoExportProgress = null;
      _photoExportSessionId = null;
    });
    _revealError();
  }

  void _setPhotoExportError(Object error, {VoidCallback? retry}) {
    if (!mounted) return;
    final s = stringsOf(context);
    final message = errorText(error);
    final localized = message.contains('PHOTO_EXPORT_ERR:')
        ? photoExportErrorText(error, s)
        : message.contains('PHOTO_PKG_ERR:')
        ? photoImportErrorText(error, s)
        : userError(error, s, fallback: s.importExportFailed);
    setState(() {
      _error = localized;
      _errorDiagnostic = photoPackageDiagnosticCode(error);
      _retry = retry;
      _busy = false;
      _running = null;
      _photoExportProgress = null;
      _photoExportSessionId = null;
    });
    _revealError();
  }

  Future<void> _importPhotoPackage() async {
    if (_busy) return;
    final s = stringsOf(context);
    final token = ++_photoImportToken;
    setState(() {
      _busy = true;
      _running = null;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _photoImportProbing = true;
      _photoImportProgress = null;
      _photoImportReport = null;
      _photoImportNotice = null;
      _photoImportDiagnostic = null;
      _photoImportUndoMessage = null;
      _photoImportUndoneSupplementId = null;
      _photoImportTarget = null;
      _photoImportSourceName = null;
    });
    String? pickedPath;
    var cacheCopy = false;
    try {
      final picked = await PlatformChannel.pickFile();
      if (!mounted || picked.cancelled) return;
      final path = picked.path;
      if (path == null || path.isEmpty) {
        _toast('${s.pickFileFailed}（${picked.errorCode}）');
        return;
      }
      pickedPath = path;
      cacheCopy = picked.cacheCopy;
      if (token != _photoImportToken) return;
      final name = picked.name.isNotEmpty ? picked.name : _fileNameOf(path);
      if (mounted) setState(() => _photoImportSourceName = name);

      final probe = await _g.importProbe(path);
      if (!mounted || token != _photoImportToken) return;
      final photoRoot = await _g.photoRoot();
      if (!mounted || token != _photoImportToken) return;
      final required = requiredPhotoImportBytes(
        probe.totalUncompressedBytes.toInt(),
      );
      final free = await _g.storageFreeBytes(photoRoot);
      if (!mounted || token != _photoImportToken) return;
      final freeBytes = free;
      var spaceOk = freeBytes != null && freeBytes >= required;
      if (spaceOk && cacheCopy) {
        if (!_sameVolume(photoRoot, path)) {
          var zipBytes = 0;
          try {
            zipBytes = await File(path).length();
          } catch (_) {
            zipBytes = 0;
          }
          final cacheFree = await _g.storageFreeBytes(File(path).parent.path);
          if (!mounted || token != _photoImportToken) return;
          if (cacheFree == null || cacheFree < zipBytes) spaceOk = false;
        }
      }
      if (!mounted || token != _photoImportToken) return;
      if (!spaceOk || freeBytes == null) {
        setState(() {
          _photoImportProbing = false;
          _error = s.photoImportSpaceInsufficient;
          _errorDiagnostic = 'PHOTO_PKG_ERR:insufficient_space';
          _retry = _importPhotoPackage;
        });
        _revealError();
        return;
      }
      setState(() => _photoImportProbing = false);
      final target = _targetFromProbe(probe);
      final decision = await showDialog<_PhotoImportDecision>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _PhotoImportConfirmDialog(
          sourceName: name,
          probe: probe,
          target: target,
          availableBytes: freeBytes,
          requiredBytes: required,
        ),
      );
      if (decision == null || !mounted || token != _photoImportToken) return;
      await _startPhotoImport(
        path: path,
        sourceName: name,
        probe: probe,
        target: target,
        decision: decision,
        photoRoot: photoRoot,
        availableBytes: freeBytes,
      );
    } catch (e) {
      if (!mounted || token != _photoImportToken) return;
      _setPhotoImportError(e, retry: _importPhotoPackage);
    } finally {
      final tmp = pickedPath;
      if (tmp != null && cacheCopy) {
        try {
          final f = File(tmp);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      if (mounted && token == _photoImportToken) {
        setState(() {
          _busy = false;
          _photoImportProbing = false;
          _running = null;
        });
      }
    }
  }

  void _cancelPhotoImportProbe() {
    if (!_photoImportProbing) return;
    setState(() {
      _photoImportToken++;
      _photoImportProbing = false;
      _busy = false;
    });
  }

  Future<void> _startPhotoImport({
    required String path,
    required String sourceName,
    required PhotoImportProbeDto probe,
    required _PhotoImportTargetInfo? target,
    required _PhotoImportDecision decision,
    required String photoRoot,
    required int availableBytes,
  }) async {
    try {
      final session = await _g.importBegin(
        path: path,
        sourceFileName: sourceName,
        photoRoot: photoRoot,
        nowMs: _g.nowMs(),
        utcOffsetMs: _g.utcOffsetMs(),
        allowDuplicate: decision.allowDuplicate,
        mode: decision.mode,
        availableBytes: availableBytes,
      );
      final sessionTarget = session.supplementTargetBatchId.toInt() != 0
          ? _PhotoImportTargetInfo(
              batchId: session.supplementTargetBatchId.toInt(),
              rowCount: session.supplementTargetRowCount.toInt(),
              fileName: session.supplementTargetFileName,
              importedAtMs: session.supplementTargetImportedAtMs.toInt(),
            )
          : target;
      if (mounted) {
        setState(() {
          _photoImportTarget =
              decision.mode == PhotoImportModeDto.supplementExisting
              ? sessionTarget
              : null;
          _photoImportSessionId = session.sessionId.toInt();
          _photoImportProgress = PhotoImportProgressDto(
            state: PhotoImportStateDto.running,
            processedPhotos: 0,
            totalPhotos: probe.totalPhotos,
            processedRows: 0,
            totalRows: sessionTarget?.rowCount ?? 0,
          );
          _photoImportReport = null;
          _photoImportNotice = null;
          _photoImportDiagnostic = null;
          _error = null;
          _errorDiagnostic = null;
        });
      }
      await _runPhotoImportSession(session.sessionId.toInt());
    } catch (e) {
      if (!mounted) return;
      if (decision.mode == PhotoImportModeDto.new_ &&
          !decision.allowDuplicate) {
        final duplicateId = _duplicateBatchId(e);
        if (duplicateId != null) {
          final batch = await _findBatch(duplicateId);
          if (!mounted) return;
          if (batch != null) {
            final next = await showDialog<_PhotoImportDecision>(
              context: context,
              barrierDismissible: false,
              builder: (_) => _PhotoDuplicateBatchDialog(batch: batch),
            );
            if (next == null || !mounted) return;
            return _startPhotoImport(
              path: path,
              sourceName: sourceName,
              probe: probe,
              target: target,
              decision: next,
              photoRoot: photoRoot,
              availableBytes: availableBytes,
            );
          }
        }
      }
      if (decision.mode == PhotoImportModeDto.supplementExisting &&
          _isPhotoErrorCode(e, 'supplement_target_has_photos')) {
        final asNew = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _PhotoFallbackConflictDialog(sourceName: sourceName),
        );
        if (asNew == true && mounted) {
          return _startPhotoImport(
            path: path,
            sourceName: sourceName,
            probe: probe,
            target: target,
            decision: const _PhotoImportDecision(
              mode: PhotoImportModeDto.new_,
              allowDuplicate: true,
            ),
            photoRoot: photoRoot,
            availableBytes: availableBytes,
          );
        }
        return;
      }
      _setPhotoImportError(
        e,
        retry: () => _startPhotoImport(
          path: path,
          sourceName: sourceName,
          probe: probe,
          target: target,
          decision: decision,
          photoRoot: photoRoot,
          availableBytes: availableBytes,
        ),
      );
    }
  }

  Future<void> _runPhotoImportSession(int sessionId) async {
    while (true) {
      final progress = await _g.importPoll(sessionId);
      if (mounted) {
        setState(() => _photoImportProgress = progress);
      }
      if (_isImportTerminal(progress.state)) {
        await _finishPhotoImport(progress);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> _finishPhotoImport(PhotoImportProgressDto progress) async {
    if (!mounted) return;
    final s = stringsOf(context);
    if (progress.state == PhotoImportStateDto.done) {
      final report = progress.result;
      if (report == null) {
        final error = BridgeError(
          message: 'PHOTO_PKG_ERR:internal_error: missing report',
        );
        _setPhotoImportError(error, retry: _importPhotoPackage);
        return;
      }
      setState(() {
        _photoImportReport = report;
        _photoImportProgress = null;
        _photoImportSessionId = null;
        _photoImportNotice = null;
        _busy = false;
        _running = null;
      });
      await _g.refreshPhotoCache();
      await _loadBatches();
      return;
    }
    if (progress.state == PhotoImportStateDto.failed) {
      final raw = progress.errorCode ?? 'PHOTO_PKG_ERR:internal_error';
      final error = BridgeError(message: raw);
      setState(() {
        _photoImportProgress = null;
        _photoImportSessionId = null;
        _busy = false;
        _running = null;
        _error = raw.contains('PHOTO_PKG_ERR:')
            ? photoImportErrorText(error, s)
            : raw.contains('PHOTO_EXPORT_ERR:')
            ? photoExportErrorText(error, s)
            : s.importExportFailed;
        _errorDiagnostic = photoPackageDiagnosticCode(error);
        _retry = _importPhotoPackage;
      });
      _revealError();
      return;
    }
    if (progress.state == PhotoImportStateDto.canceled) {
      setState(() {
        _photoImportProgress = null;
        _photoImportSessionId = null;
        _photoImportNotice = s.photoImportCanceled;
        _busy = false;
        _running = null;
      });
    }
  }

  Future<void> _cancelPhotoImport() async {
    final id = _photoImportSessionId;
    if (id == null) return;
    try {
      await _g.importCancel(id);
      final progress = await _g.importPoll(id);
      if (!mounted) return;
      setState(() => _photoImportProgress = progress);
    } catch (e) {
      if (!mounted) return;
      _setPhotoImportError(e, retry: _importPhotoPackage);
    }
  }

  Future<ImportBatchDto?> _findBatch(int batchId) async {
    for (final batch in _batches) {
      if (batch.id.toInt() == batchId) return batch;
    }
    try {
      final info = await _g.openDb();
      final batches = await _g.listBatches(info.bookId.toInt(), 100);
      if (mounted) setState(() => _batches = batches);
      for (final batch in batches) {
        if (batch.id.toInt() == batchId) return batch;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _confirmUndoSupplement(
    int supplementId,
    int affectedRows, {
    ValueChanged<PhotoImportUndoReportDto>? onDone,
  }) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoImportSupplementUndoButton),
        content: Text(s.photoUndoConfirm(affectedRows)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.photoImportSupplementUndoButton),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final result = await _g.undoSupplement(supplementId, _g.nowMs());
      await _g.refreshPhotoCache();
      await _loadBatches();
      final message = s.photoImportUndoDone(
        result.affectedRows.toInt(),
        result.removedKeys.toInt(),
        result.removedFiles.toInt(),
      );
      if (mounted) {
        setState(() {
          _photoImportUndoneSupplementId = supplementId;
          _photoImportUndoMessage = message;
          _photoImportDiagnostic = null;
        });
      }
      onDone?.call(result);
      _toast(message);
    } catch (e) {
      if (!mounted) return;
      final message = photoUndoErrorText(e, s);
      setState(() {
        _photoImportDiagnostic = photoPackageDiagnosticCode(e);
        _photoImportUndoMessage = message;
      });
      _toast(message);
    }
  }

  Future<void> _showPhotoSupplements(ImportBatchDto batch) async {
    if (_busy) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _PhotoSupplementsDialog(
        gateway: _g,
        batch: batch,
        onChanged: () async {
          await _g.refreshPhotoCache();
          await _loadBatches();
        },
      ),
    );
  }

  Future<void> _cleanupPhotoImportOrphans() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _error = null;
      _errorDiagnostic = null;
    });
    try {
      final removed = await _g.cleanupOrphans();
      _toast(s.photoImportCleanupDone(removed));
    } catch (_) {
      _toast(s.photoImportCleanupFailed);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _deletePhotoExportTempFiles(String path) async {
    for (final candidate in <String>[path, '$path.part']) {
      try {
        final f = File(candidate);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  Future<void> _discardRetainedPhotoExportTemp() async {
    final old = _photoExportTempPath;
    _photoExportTempPath = null;
    if (old != null && old.isNotEmpty) {
      await _deletePhotoExportTempFiles(old);
    }
  }

  Future<void> _exportPhotoPackage() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.photoExportProbing;
      _error = null;
      _errorDiagnostic = null;
      _retry = null;
      _photoExportProbe = null;
      _photoExportProgress = null;
      _photoExportReport = null;
      _photoExportNotice = null;
      _photoExportSaved = null;
      _photoExportOutPath = null;
    });
    await _discardRetainedPhotoExportTemp();
    try {
      final info = await _g.openDb();
      final bookId = info.bookId.toInt();
      final exportedAtMs = _g.nowMs();
      final utcOffsetMs = _g.utcOffsetMs();
      final probe = await _g.exportProbe(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: exportedAtMs,
      );
      if (!mounted) return;
      if (probe.ledgerRows.toInt() <= 0) {
        setState(() {
          _photoExportNotice = s.photoExportNoLedgerRows;
          _busy = false;
          _running = null;
        });
        return;
      }
      if (probe.exportedAtMs.toInt() != exportedAtMs) {
        _setPhotoExportErrorCode(
          'exported_at_mismatch',
          retry: _exportPhotoPackage,
        );
        return;
      }
      final tempDir = await _g.tempDir();
      final free = await _g.storageFreeBytes(tempDir);
      final required = probe.requiredExportBytes.toInt();
      if (free == null || free < required) {
        _setPhotoExportErrorCode(
          'insufficient_space',
          retry: _exportPhotoPackage,
        );
        return;
      }
      if (!mounted) return;
      setState(() {
        _running = null;
        _photoExportProbe = probe;
        _photoExportExportedAtMs = exportedAtMs;
      });
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _PhotoExportConfirmDialog(
          probe: probe,
          availableBytes: free,
          requiredBytes: required,
        ),
      );
      if (confirmed != true || !mounted) return;
      final mismatch = photoExportTimestampMismatch(
        capturedExportedAtMs: _photoExportExportedAtMs ?? -1,
        probe: probe,
        beginExportedAtMs: exportedAtMs,
      );
      if (mismatch != null) {
        _setPhotoExportErrorCode(
          'exported_at_mismatch',
          retry: _exportPhotoPackage,
        );
        return;
      }
      final outPath =
          '$tempDir${Platform.pathSeparator}rstar-photo-package-'
          '$bookId-$exportedAtMs.zip';
      _photoExportOutPath = outPath;
      final photoRoot = await _g.photoRoot();
      final session = await _g.exportBegin(
        bookId: bookId,
        utcOffsetMs: utcOffsetMs,
        exportedAtMs: probe.exportedAtMs.toInt(),
        photoRoot: photoRoot,
        outPath: outPath,
        availableBytes: free,
      );
      if (mounted) {
        setState(() {
          _photoExportSessionId = session.sessionId.toInt();
          _photoExportProgress = PhotoExportProgressDto(
            state: PhotoExportStateDto.running,
            processedPhotos: 0,
            totalPhotos: probe.includedPhotos,
            processedRows: 0,
            totalRows: probe.ledgerRows,
          );
        });
      }
      await _runPhotoExportSession(session.sessionId.toInt(), probe);
    } catch (e) {
      final out = _photoExportOutPath;
      if (out != null) await _deletePhotoExportTempFiles(out);
      _photoExportOutPath = null;
      if (!mounted) return;
      _setPhotoExportError(e, retry: _exportPhotoPackage);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _runPhotoExportSession(
    int sessionId,
    PhotoExportProbeDto probe,
  ) async {
    while (true) {
      final progress = await _g.exportPoll(sessionId);
      if (mounted) {
        setState(() => _photoExportProgress = progress);
      }
      if (_isExportTerminal(progress.state)) {
        await _finishPhotoExport(progress, probe);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> _finishPhotoExport(
    PhotoExportProgressDto progress,
    PhotoExportProbeDto probe,
  ) async {
    final outPath = _photoExportOutPath;
    if (progress.state == PhotoExportStateDto.done) {
      final report = progress.result;
      if (report == null) {
        if (outPath != null) await _deletePhotoExportTempFiles(outPath);
        _photoExportOutPath = null;
        if (!mounted) return;
        _setPhotoExportError(
          const BridgeError(
            message: 'PHOTO_EXPORT_ERR:internal_error: missing report',
          ),
          retry: _exportPhotoPackage,
        );
        return;
      }
      _photoExportOutPath = null;
      if (!mounted) {
        await _deletePhotoExportTempFiles(report.path);
        return;
      }
      setState(() {
        _photoExportReport = report;
        _photoExportProgress = null;
        _photoExportSessionId = null;
        _photoExportTempPath = report.path;
        _photoExportNotice = null;
        _photoExportSaved = null;
      });
      return;
    }
    if (outPath != null) await _deletePhotoExportTempFiles(outPath);
    _photoExportOutPath = null;
    if (!mounted) return;
    final s = stringsOf(context);
    if (progress.state == PhotoExportStateDto.failed) {
      final raw = progress.errorCode ?? 'PHOTO_EXPORT_ERR:internal_error';
      final error = BridgeError(message: raw);
      setState(() {
        _photoExportProgress = null;
        _photoExportSessionId = null;
        _busy = false;
        _running = null;
        _error = raw.contains('PHOTO_EXPORT_ERR:')
            ? photoExportErrorText(error, s)
            : raw.contains('PHOTO_PKG_ERR:')
            ? photoImportErrorText(error, s)
            : s.importExportFailed;
        _errorDiagnostic = photoPackageDiagnosticCode(error);
        _retry = _exportPhotoPackage;
      });
      _revealError();
      return;
    }
    if (progress.state == PhotoExportStateDto.canceled) {
      setState(() {
        _photoExportProgress = null;
        _photoExportSessionId = null;
        _photoExportNotice = s.photoExportCanceled;
        _busy = false;
        _running = null;
      });
    }
  }

  Future<void> _cancelPhotoExport() async {
    final id = _photoExportSessionId;
    if (id == null) return;
    try {
      await _g.exportCancel(id);
      final progress = await _g.exportPoll(id);
      if (!mounted) return;
      setState(() => _photoExportProgress = progress);
    } catch (e) {
      if (!mounted) return;
      _setPhotoExportError(e, retry: _exportPhotoPackage);
    }
  }

  Future<void> _savePhotoExport() async {
    final report = _photoExportReport;
    if (report == null || _busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _running = s.photoExportSaveAction;
      _photoExportNotice = null;
    });
    try {
      final saved = await _g.saveFileAs(report.path, 'Rstar-photo-package.zip');
      if (!mounted) return;
      if (saved == true) {
        await _deletePhotoExportTempFiles(report.path);
        if (!mounted) return;
        setState(() {
          _photoExportTempPath = null;
          _photoExportSaved = true;
          _photoExportNotice = s.photoExportSaved;
        });
      } else if (saved == false) {
        setState(() {
          _photoExportSaved = false;
          _photoExportNotice =
              '${s.photoExportNotSaved}\n${s.photoExportTempKeptNote}';
        });
      } else {
        setState(() {
          _photoExportSaved = null;
          _photoExportNotice =
              '${s.photoExportSaveFailed}\n${s.photoExportTempKeptNote}';
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _photoExportSaved = null;
        _photoExportNotice =
            '${s.photoExportSaveFailed}\n${s.photoExportTempKeptNote}';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _running = null;
        });
      }
    }
  }

  Future<void> _restartPhotoExport() async {
    await _discardRetainedPhotoExportTemp();
    if (!mounted) return;
    await _exportPhotoPackage();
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
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_busy &&
                _running != null &&
                !_photoImportProbing &&
                _photoImportProgress == null &&
                _photoExportProgress == null)
              _runningCard(s),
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
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _importStandard,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Tokens.s48,
                        0,
                        Tokens.s16,
                        Tokens.s12,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Icon(
                            Icons.info_outline,
                            size: Tokens.iconSm,
                            color: neutral,
                          ),
                          const SizedBox(width: Tokens.s8),
                          Expanded(
                            child: Text(
                              s.importCsvUnsupported,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: neutral,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.photo_library_outlined,
                      iconColor: neutral,
                      title: s.photoImportTitle,
                      subtitle: s.photoImportHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _importPhotoPackage,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.cleaning_services_outlined,
                      iconColor: neutral,
                      title: s.photoImportCleanupAction,
                      onTap: _busy ? null : _cleanupPhotoImportOrphans,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Tokens.s8),
              _importFormatDetails(s),
              if (_photoImportProbing) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoLoadingCard(
                  s.photoImportProbing,
                  onCancel: _cancelPhotoImportProbe,
                ),
              ],
              if (_photoImportProgress != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoImportProgressCard(s, _photoImportProgress!),
              ],
              if (_photoImportNotice != null &&
                  _photoImportReport == null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _noticeCard(s, _photoImportNotice!),
              ],
              if (_photoImportReport != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoImportResultCard(s, _photoImportReport!),
              ],
              SectionHeader(s.skillDownloadTitle),
              SkillLinksCard(
                links: widget.skillLinks,
                copyText: widget.copySkillLink,
              ),
            ],
            if (_showExport) ...<Widget>[
              SectionHeader(s.exportOptionsTitle),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    GroupedListTile(
                      icon: Icons.upload_file_outlined,
                      iconColor: neutral,
                      title: s.exportCsvTitle,
                      subtitle: s.exportCsvHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportCsv,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.table_chart_outlined,
                      iconColor: neutral,
                      title: s.exportXlsxTitle,
                      subtitle: s.exportXlsxHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportXlsx,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.photo_library_outlined,
                      iconColor: neutral,
                      title: s.exportPhotosZip,
                      subtitle: s.exportPhotosZipHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportPhotos,
                    ),
                    _divider(),
                    GroupedListTile(
                      icon: Icons.inventory_2_outlined,
                      iconColor: neutral,
                      title: s.photoExportPackageTitle,
                      subtitle: s.photoExportPackageHint,
                      subtitleMaxLines: 1,
                      showChevron: true,
                      onTap: _busy ? null : _exportPhotoPackage,
                    ),
                  ],
                ),
              ),
              if (_photoExportProgress != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoExportProgressCard(s, _photoExportProgress!),
              ],
              if (_photoExportNotice != null &&
                  _photoExportReport == null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _noticeCard(s, _photoExportNotice!),
              ],
              if (_photoExportReport != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                _photoExportResultCard(s, _photoExportReport!),
              ],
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
                            onTap: _busy
                                ? null
                                : () => _showPhotoSupplements(batch),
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

  Widget _importFormatDetails(RstarStrings s) {
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Theme(
        data: theme.copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: const ValueKey<String>('import_format_details'),
          tilePadding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
          childrenPadding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            0,
            Tokens.s16,
            Tokens.s16,
          ),
          iconColor: neutral,
          collapsedIconColor: neutral,
          title: Text(
            s.importStandardColumnsTitle,
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text(
            s.importFormatDetailsSubtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: neutral),
          ),
          children: <Widget>[
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.importStandardColumnsBody,
                style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
              ),
            ),
            const SizedBox(height: Tokens.s12),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.importStandardNotRoundTrippedBody,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
            ),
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.error_outline,
                size: Tokens.iconMd,
                color: scheme.error,
              ),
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
          if (_errorDiagnostic != null)
            Padding(
              padding: const EdgeInsets.only(left: Tokens.s32),
              child: _DiagnosticsExpansion(
                title: s.photoDiagnosticsTitle,
                code: _errorDiagnostic!,
              ),
            ),
        ],
      ),
    );
  }

  Widget _photoLoadingCard(String message, {VoidCallback? onCancel}) {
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
              message,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (onCancel != null)
            TextButton(
              onPressed: onCancel,
              child: Text(stringsOf(context).cancel),
            ),
        ],
      ),
    );
  }

  Widget _noticeCard(RstarStrings s, String message) {
    final theme = Theme.of(context);
    return AppCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.info_outline,
            size: Tokens.iconMd,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: Tokens.s8),
          Expanded(child: Text(message, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }

  Widget _photoImportProgressCard(
    RstarStrings s,
    PhotoImportProgressDto progress,
  ) {
    final theme = Theme.of(context);
    final stateText = switch (progress.state) {
      PhotoImportStateDto.running => s.photoImportRunning,
      PhotoImportStateDto.canceling => s.photoImportCanceling,
      PhotoImportStateDto.finalizing => s.photoImportFinalizing,
      PhotoImportStateDto.done => s.photoImportDoneState,
      PhotoImportStateDto.failed => s.photoImportFailedState,
      PhotoImportStateDto.canceled => s.photoImportCanceled,
    };
    final canCancel = progress.state == PhotoImportStateDto.running;
    final showCancel =
        progress.state == PhotoImportStateDto.running ||
        progress.state == PhotoImportStateDto.canceling ||
        progress.state == PhotoImportStateDto.finalizing;
    final totalPhotos = progress.totalPhotos.toInt();
    final processedPhotos = progress.processedPhotos.toInt();
    final totalRows = progress.totalRows.toInt();
    final processedRows = progress.processedRows.toInt();
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              if (progress.state == PhotoImportStateDto.running ||
                  progress.state == PhotoImportStateDto.canceling ||
                  progress.state == PhotoImportStateDto.finalizing)
                const SizedBox(
                  width: Tokens.iconMd,
                  height: Tokens.iconMd,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  progress.state == PhotoImportStateDto.done
                      ? Icons.check_circle_outline
                      : progress.state == PhotoImportStateDto.canceled
                      ? Icons.cancel_outlined
                      : Icons.error_outline,
                  size: Tokens.iconMd,
                ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Text(stateText, style: theme.textTheme.bodyMedium),
              ),
            ],
          ),
          if (totalPhotos > 0) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            LinearProgressIndicator(
              value: (processedPhotos / totalPhotos).clamp(0.0, 1.0),
            ),
            const SizedBox(height: Tokens.s4),
            Text(
              s.photoImportProgressPhotos(processedPhotos, totalPhotos),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          if (totalRows > 0)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.photoImportProgressRows(processedRows, totalRows),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (showCancel)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: canCancel ? _cancelPhotoImport : null,
                child: Text(s.photoImportCancel),
              ),
            ),
        ],
      ),
    );
  }

  Widget _photoExportProgressCard(
    RstarStrings s,
    PhotoExportProgressDto progress,
  ) {
    final theme = Theme.of(context);
    final stateText = switch (progress.state) {
      PhotoExportStateDto.running => s.photoExportRunning,
      PhotoExportStateDto.canceling => s.photoExportCanceling,
      PhotoExportStateDto.finalizing => s.photoExportFinalizing,
      PhotoExportStateDto.done => s.photoImportDoneState,
      PhotoExportStateDto.failed => s.photoImportFailedState,
      PhotoExportStateDto.canceled => s.photoExportCanceled,
    };
    final canCancel = progress.state == PhotoExportStateDto.running;
    final showCancel =
        progress.state == PhotoExportStateDto.running ||
        progress.state == PhotoExportStateDto.canceling ||
        progress.state == PhotoExportStateDto.finalizing;
    final totalPhotos = progress.totalPhotos.toInt();
    final processedPhotos = progress.processedPhotos.toInt();
    final totalRows = progress.totalRows.toInt();
    final processedRows = progress.processedRows.toInt();
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              if (progress.state == PhotoExportStateDto.running ||
                  progress.state == PhotoExportStateDto.canceling ||
                  progress.state == PhotoExportStateDto.finalizing)
                const SizedBox(
                  width: Tokens.iconMd,
                  height: Tokens.iconMd,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  progress.state == PhotoExportStateDto.done
                      ? Icons.check_circle_outline
                      : progress.state == PhotoExportStateDto.canceled
                      ? Icons.cancel_outlined
                      : Icons.error_outline,
                  size: Tokens.iconMd,
                ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Text(stateText, style: theme.textTheme.bodyMedium),
              ),
            ],
          ),
          if (totalPhotos > 0) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            LinearProgressIndicator(
              value: (processedPhotos / totalPhotos).clamp(0.0, 1.0),
            ),
            const SizedBox(height: Tokens.s4),
            Text(
              s.photoExportProgressPhotos(processedPhotos, totalPhotos),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          if (totalRows > 0)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.photoExportProgressRows(processedRows, totalRows),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (showCancel)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: canCancel ? _cancelPhotoExport : null,
                child: Text(s.photoExportCancel),
              ),
            ),
        ],
      ),
    );
  }

  Widget _photoImportResultCard(RstarStrings s, PhotoImportReportDto report) {
    final theme = Theme.of(context);
    final isSupplement = report.mode == PhotoImportModeDto.supplementExisting;
    final imported = report.imported.toInt();
    final skipped = report.skipped.toInt();
    final partial = !isSupplement && imported > 0 && skipped > 0;
    final mainText = isSupplement
        ? s.photoImportSupplementResult(
            report.affectedRows.toInt(),
            report.photosLinked.toInt(),
          )
        : imported == 0
        ? s.photoImportNothingImported(skipped)
        : skipped > 0
        ? s.photoImportPartialSuccess(imported, skipped)
        : s.photoImportFullSuccess(imported);
    final target = _photoImportTarget;
    final undone =
        _photoImportUndoneSupplementId == report.supplementId.toInt();
    return Column(
      children: <Widget>[
        AppCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.all(Tokens.s16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      partial || (isSupplement && skipped > 0)
                          ? Icons.warning_amber_outlined
                          : Icons.check_circle_outline,
                      size: Tokens.iconMd,
                      color: partial || (isSupplement && skipped > 0)
                          ? theme.colorScheme.tertiary
                          : theme.colorScheme.primary,
                    ),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: Text(
                        isSupplement
                            ? s.photoImportSupplementDoneTitle
                            : mainText,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                  ],
                ),
              ),
              if (_photoImportSourceName != null) ...<Widget>[
                _divider(),
                _kvRow(s.importResultFile, _photoImportSourceName!),
              ],
              if (isSupplement) ...<Widget>[
                _divider(),
                _kvRow(mainText, ''),
                if (target != null) ...<Widget>[
                  _divider(),
                  _kvRow(
                    s.photoImportSupplementTargetMeta(
                      target.fileName,
                      localMmddHhmm(target.importedAtMs),
                      target.rowCount,
                    ),
                    '',
                  ),
                ],
              ] else ...<Widget>[
                _divider(),
                _kvRow(s.importTotalRows(report.total.toInt()), ''),
                _divider(),
                _kvRow(s.importImportedRows(imported), ''),
                _divider(),
                _kvRow(s.importSkippedRows(skipped), ''),
              ],
              _divider(),
              _kvRow(
                s.photoImportPhotosLinked(
                  report.photosLinked.toInt(),
                  report.photosWritten.toInt(),
                  report.photosReused.toInt(),
                ),
                '',
              ),
              if (report.issues.isNotEmpty) ...<Widget>[
                _divider(),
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
              ] else if (skipped > 0)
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
        ),
        if (isSupplement && report.supplementId.toInt() != 0) ...<Widget>[
          const SizedBox(height: Tokens.s8),
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (_photoImportUndoMessage != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: Tokens.s8),
                    child: Text(
                      _photoImportUndoMessage!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: undone
                            ? theme.colorScheme.onSurfaceVariant
                            : theme.colorScheme.error,
                      ),
                    ),
                  ),
                if (!undone)
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.tonal(
                      onPressed: _busy
                          ? null
                          : () => _confirmUndoSupplement(
                              report.supplementId.toInt(),
                              report.affectedRows.toInt(),
                            ),
                      child: Text(s.photoImportSupplementUndoButton),
                    ),
                  ),
                if (_photoImportDiagnostic != null)
                  _DiagnosticsExpansion(
                    title: s.photoDiagnosticsTitle,
                    code: _photoImportDiagnostic!,
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _photoExportSkippedSection(
    RstarStrings s,
    PhotoExportReportDto report,
  ) {
    final theme = Theme.of(context);
    Widget group(String title, List<PhotoExportSkippedPhotoDto> items) {
      if (items.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s4,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: Tokens.s4),
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: Tokens.s4),
                child: Text(
                  photoExportSkipLineText(item, s),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s16,
            Tokens.s16,
            0,
          ),
          child: Text(
            s.photoExportSkippedSectionTitle,
            style: theme.textTheme.titleSmall,
          ),
        ),
        group(
          s.photoExportMissingTitle(report.missingPhotos.length),
          report.missingPhotos,
        ),
        group(
          s.photoExportUnsupportedTitle(report.unsupportedPhotos.length),
          report.unsupportedPhotos,
        ),
        group(
          s.photoExportInvalidTitle(report.invalidRefs.length),
          report.invalidRefs,
        ),
        _divider(),
      ],
    );
  }

  Widget _photoExportResultCard(RstarStrings s, PhotoExportReportDto report) {
    final theme = Theme.of(context);
    final probe = _photoExportProbe;
    if (probe == null) return const SizedBox.shrink();
    final skipped =
        report.photosSkippedMissing.toInt() +
        report.photosSkippedUnsupported.toInt() +
        report.photosSkippedInvalid.toInt();
    final hasSkipped = skipped > 0;
    final partial = report.photosIncluded.toInt() > 0 && hasSkipped;
    final mainText = photoExportResultText(report, probe, s);
    final saved = _photoExportSaved;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (hasSkipped) _photoExportSkippedSection(s, report),
          Padding(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  hasSkipped
                      ? Icons.warning_amber_outlined
                      : Icons.check_circle_outline,
                  size: Tokens.iconMd,
                  color: hasSkipped
                      ? theme.colorScheme.tertiary
                      : theme.colorScheme.primary,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(mainText, style: theme.textTheme.titleSmall),
                      if (partial)
                        Padding(
                          padding: const EdgeInsets.only(top: Tokens.s4),
                          child: Text(
                            s.photoExportPartialNote,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          _divider(),
          _kvRow(s.photoExportRows(report.ledgerRows.toInt()), ''),
          _divider(),
          _kvRow(
            s.photoExportPhotosSummary(
              probe.referencedPhotos.toInt(),
              report.photosIncluded.toInt(),
            ),
            '',
          ),
          if (hasSkipped) ...<Widget>[
            _divider(),
            _kvRow(
              s.photoExportSkippedSummary(
                report.photosSkippedMissing.toInt(),
                report.photosSkippedUnsupported.toInt(),
                report.photosSkippedInvalid.toInt(),
              ),
              '',
            ),
          ],
          _divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Text(
              s.photoExportPrivacy,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (_photoExportNotice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s4,
              ),
              child: Text(
                _photoExportNotice!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: saved == true
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
              Tokens.s8,
            ),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                TextButton(
                  onPressed: _busy ? null : _restartPhotoExport,
                  child: Text(s.photoExportRestart),
                ),
                if (saved != true)
                  FilledButton(
                    onPressed: _busy ? null : _savePhotoExport,
                    child: Text(
                      _photoExportNotice == null
                          ? s.photoExportSaveAction
                          : s.photoExportSaveAgain,
                    ),
                  ),
              ],
            ),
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

class _PhotoImportTargetInfo {
  const _PhotoImportTargetInfo({
    required this.batchId,
    required this.rowCount,
    required this.fileName,
    required this.importedAtMs,
  });

  final int batchId;
  final int rowCount;
  final String fileName;
  final int importedAtMs;
}

class _PhotoImportDecision {
  const _PhotoImportDecision({
    required this.mode,
    required this.allowDuplicate,
  });

  final PhotoImportModeDto mode;
  final bool allowDuplicate;
}

class _PhotoImportConfirmDialog extends StatelessWidget {
  const _PhotoImportConfirmDialog({
    required this.sourceName,
    required this.probe,
    required this.target,
    required this.availableBytes,
    required this.requiredBytes,
  });

  final String sourceName;
  final PhotoImportProbeDto probe;
  final _PhotoImportTargetInfo? target;
  final int availableBytes;
  final int requiredBytes;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final conflictRows = probe.conflictRows.toInt();
    final invalidRows = probe.invalidImgRows.toInt();
    final hasConflict = conflictRows > 0 || invalidRows > 0;
    final target = this.target;
    return AlertDialog(
      title: Text(s.photoImportConfirmTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('${s.importResultFile}：$sourceName'),
              const SizedBox(height: Tokens.s8),
              Text(
                s.photoImportPhotosLine(
                  probe.totalPhotos.toInt(),
                  _formatBytes(probe.totalUncompressedBytes.toInt()),
                ),
              ),
              const SizedBox(height: Tokens.s8),
              Text(
                s.photoImportSpaceLine(
                  _formatBytes(availableBytes),
                  _formatBytes(requiredBytes),
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (target != null) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(
                  s.photoImportTargetTitle,
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: Tokens.s4),
                Text(
                  s.photoImportTargetLine(
                    target.fileName,
                    localMmddHhmm(target.importedAtMs),
                    target.rowCount,
                  ),
                ),
              ],
              if (hasConflict) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(
                  s.photoSupplementConflict(conflictRows, invalidRows),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
                if (conflictRows > 200) ...<Widget>[
                  const SizedBox(height: Tokens.s8),
                  Text(
                    s.photoImportConflictTruncated,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (probe.conflictItems.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Tokens.s4),
                  Theme(
                    data: theme.copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      childrenPadding: EdgeInsets.zero,
                      title: Text(
                        s.photoImportConflictListTitle,
                        style: theme.textTheme.bodyMedium,
                      ),
                      children: <Widget>[
                        for (final item in probe.conflictItems.take(200))
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: Tokens.s4),
                              child: Text(
                                s.photoImportConflictRowLine(
                                  item.dataRow.toInt(),
                                  item.existingPhotoCount.toInt(),
                                ),
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ] else if (target != null) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(
                  s.photoImportNewBatchNote,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: Tokens.s12),
              Text(
                s.photoImportPrivacy,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        if (hasConflict) ...<Widget>[
          FilledButton(
            onPressed: null,
            child: Text(s.photoImportSupplementAction),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.new_,
                allowDuplicate: true,
              ),
            ),
            child: Text(s.photoImportNewDuplicateAction),
          ),
        ] else if (target != null) ...<Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.new_,
                allowDuplicate: true,
              ),
            ),
            child: Text(s.photoImportNewDuplicateAction),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.supplementExisting,
                allowDuplicate: false,
              ),
            ),
            child: Text(s.photoImportSupplementAction),
          ),
        ] else
          FilledButton(
            onPressed: () => Navigator.of(context).pop(
              const _PhotoImportDecision(
                mode: PhotoImportModeDto.new_,
                allowDuplicate: false,
              ),
            ),
            child: Text(s.photoImportNewAction),
          ),
      ],
    );
  }
}

class _PhotoDuplicateBatchDialog extends StatelessWidget {
  const _PhotoDuplicateBatchDialog({required this.batch});

  final ImportBatchDto batch;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.photoImportDuplicateExistingTitle),
      content: Text(
        s.photoImportDuplicateExistingLine(
          batch.fileName.isEmpty ? batch.source : batch.fileName,
          localMmddHhmm(batch.createdMs.toInt()),
          batch.total.toInt(),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(
            const _PhotoImportDecision(
              mode: PhotoImportModeDto.new_,
              allowDuplicate: true,
            ),
          ),
          child: Text(s.photoImportDuplicateChooseNew),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            const _PhotoImportDecision(
              mode: PhotoImportModeDto.supplementExisting,
              allowDuplicate: false,
            ),
          ),
          child: Text(s.photoImportDuplicateChooseSupplement),
        ),
      ],
    );
  }
}

class _PhotoFallbackConflictDialog extends StatelessWidget {
  const _PhotoFallbackConflictDialog({required this.sourceName});

  final String sourceName;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.photoImportFallbackConflictTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('${s.importResultFile}：$sourceName'),
          const SizedBox(height: Tokens.s8),
          Text(s.photoSupplementConflictFallback),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s.photoImportNewDuplicateAction),
        ),
      ],
    );
  }
}

class _PhotoExportConfirmDialog extends StatelessWidget {
  const _PhotoExportConfirmDialog({
    required this.probe,
    required this.availableBytes,
    required this.requiredBytes,
  });

  final PhotoExportProbeDto probe;
  final int availableBytes;
  final int requiredBytes;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(s.photoExportConfirmTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(s.photoExportScopeTitle, style: theme.textTheme.titleSmall),
              const SizedBox(height: Tokens.s4),
              Text(s.photoExportScopeBody),
              const SizedBox(height: Tokens.s12),
              Text(s.photoExportRows(probe.ledgerRows.toInt())),
              const SizedBox(height: Tokens.s4),
              Text(
                s.photoExportPhotosSummary(
                  probe.referencedPhotos.toInt(),
                  probe.includedPhotos.toInt(),
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.photoExportSkippedSummary(
                  probe.missingPhotos.toInt(),
                  probe.unsupportedPhotos.toInt(),
                  probe.invalidRefs.toInt(),
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.photoExportSpaceLine(
                  _formatBytes(availableBytes),
                  _formatBytes(requiredBytes),
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Tokens.s12),
              Text(
                s.photoExportPrivacy,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s.photoExportAction),
        ),
      ],
    );
  }
}

class _PhotoSupplementsDialog extends StatefulWidget {
  const _PhotoSupplementsDialog({
    required this.gateway,
    required this.batch,
    required this.onChanged,
  });

  final PhotoPackageGateway gateway;
  final ImportBatchDto batch;
  final Future<void> Function() onChanged;

  @override
  State<_PhotoSupplementsDialog> createState() =>
      _PhotoSupplementsDialogState();
}

class _PhotoSupplementsDialogState extends State<_PhotoSupplementsDialog> {
  bool _loading = true;
  List<PhotoSupplementDto> _items = const <PhotoSupplementDto>[];
  String? _error;
  String? _notice;
  String? _diagnostic;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await widget.gateway.listSupplements(
        widget.batch.id.toInt(),
      );
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _error = errorText(e).contains('PHOTO_PKG_ERR:')
            ? photoImportErrorText(e, s)
            : s.importExportFailed;
        _diagnostic = photoPackageDiagnosticCode(e);
      });
    }
  }

  Future<void> _undo(PhotoSupplementDto item) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoImportAuditUndoAction),
        content: Text(s.photoUndoConfirm(item.affectedRows.toInt())),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.photoImportAuditUndoAction),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final result = await widget.gateway.undoSupplement(
        item.supplementId.toInt(),
        widget.gateway.nowMs(),
      );
      await widget.onChanged();
      if (!mounted) return;
      setState(() {
        _notice = s.photoImportUndoDone(
          result.affectedRows.toInt(),
          result.removedKeys.toInt(),
          result.removedFiles.toInt(),
        );
        _diagnostic = null;
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _notice = photoUndoErrorText(e, s);
        _diagnostic = photoPackageDiagnosticCode(e);
      });
      if (_isPhotoErrorCode(e, 'supplement_already_undone')) {
        await _load();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(s.photoImportAuditTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.photoImportTargetLine(
                    widget.batch.fileName.isEmpty
                        ? widget.batch.source
                        : widget.batch.fileName,
                    localMmddHhmm(widget.batch.createdMs.toInt()),
                    widget.batch.total.toInt(),
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Tokens.s12),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: Tokens.s16),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_error != null)
                  Text(
                    _error!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  )
                else if (_items.isEmpty)
                  Text(s.photoImportUndoNoRecords)
                else
                  for (var i = 0; i < _items.length; i++) ...<Widget>[
                    if (i > 0) const Divider(height: Tokens.s16),
                    Builder(
                      builder: (_) {
                        final item = _items[i];
                        final undoneAt = item.undoneAtMs;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              s.photoImportAuditRecordLine(
                                localMmddHhmm(item.createdAtMs.toInt()),
                                item.affectedRows.toInt(),
                                item.sourceFileName.isEmpty
                                    ? s.photoExportUnknownFile
                                    : item.sourceFileName,
                              ),
                              style: theme.textTheme.bodyMedium,
                            ),
                            const SizedBox(height: Tokens.s4),
                            Text(
                              undoneAt == null
                                  ? s.photoImportAuditStatusActive
                                  : s.photoImportAuditStatusUndone(
                                      localMmddHhmm(undoneAt.toInt()),
                                    ),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: undoneAt == null
                                    ? theme.colorScheme.primary
                                    : theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            if (undoneAt == null)
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton(
                                  onPressed: () => _undo(item),
                                  child: Text(s.photoImportAuditUndoAction),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ],
                if (_notice != null) ...<Widget>[
                  const SizedBox(height: Tokens.s12),
                  Text(_notice!, style: theme.textTheme.bodySmall),
                ],
                if (_diagnostic != null)
                  _DiagnosticsExpansion(
                    title: s.photoDiagnosticsTitle,
                    code: _diagnostic!,
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.close),
        ),
      ],
    );
  }
}

class _DiagnosticsExpansion extends StatefulWidget {
  const _DiagnosticsExpansion({required this.title, required this.code});

  final String title;
  final String code;

  @override
  State<_DiagnosticsExpansion> createState() => _DiagnosticsExpansionState();
}

class _DiagnosticsExpansionState extends State<_DiagnosticsExpansion> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        TextButton(
          onPressed: () => setState(() => _expanded = !_expanded),
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, Tokens.touchTarget),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(widget.title),
        ),
        if (_expanded)
          SelectableText(
            widget.code,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontFamily: 'monospace',
            ),
          ),
      ],
    );
  }
}
