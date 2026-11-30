// 账单导入与导出页（WP-23b）：CSV 导出（本月/今年/全部）与导入（SAF）。
//
// 导出/导入本体在 Rust `csvio`（14 列对齐原版模板）；本页只负责范围选择、
// SAF 选文件/另存与结果提示。微信/支付宝账单解析暂未支持（WP-24）。
library;

import 'package:material_ui/material_ui.dart';

import '../backup_service.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../rust/api.dart';

/// 账单导入与导出页。
class ImportExportPage extends StatefulWidget {
  /// 创建导入导出页。
  const ImportExportPage({super.key});

  @override
  State<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends State<ImportExportPage> {
  bool _busy = false;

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
        ],
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final info = await ensureDb();
      final dir = await BackupService.backupDir();
      var start = 0;
      var end = 0;
      if (picked == 0) {
        (start, end) = _monthWindow();
      } else if (picked == 1) {
        (start, end) = _yearWindow();
      }
      final result = await exportCsv(
        dir: dir,
        bookId: info.bookId,
        startMs: start,
        endMs: end,
        utcOffsetMs: _offsetMs,
      );
      final saved = await PlatformChannel.saveFileAs(
        result.path,
        'R星记账-$picked-${DateTime.now().millisecondsSinceEpoch}.csv',
      );
      if (!mounted) return;
      _toast(saved ? s.exportCsvDone(result.rows) : s.importExportFailed);
    } catch (e) {
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importCsv() async {
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      final path = await PlatformChannel.pickFile();
      if (path == null || !mounted) return;
      final report = await importCsv(
        path: path,
        nowMs: DateTime.now().millisecondsSinceEpoch,
        utcOffsetMs: _offsetMs,
      );
      await ensureDb();
      if (!mounted) return;
      _toast(s.importCsvReport(report.imported, report.skipped));
    } catch (e) {
      _toast('${s.importExportFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(),
      body: ListView(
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
            child: Text(s.drawerImportExport, style: theme.textTheme.headlineLarge),
          ),
          SectionHeader(s.exportCsvTitle),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
            child: GroupedListTile(
              icon: Icons.upload_file_outlined,
              title: s.exportCsvTitle,
              subtitle: s.exportCsvHint,
              showChevron: true,
              onTap: _busy ? null : _exportCsv,
            ),
          ),
          SectionHeader(s.importCsvTitle),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
            child: Column(
              children: <Widget>[
                GroupedListTile(
                  icon: Icons.download_outlined,
                  title: s.importCsvTitle,
                  subtitle: s.importCsvHint,
                  showChevron: true,
                  onTap: _busy ? null : _importCsv,
                ),
                GroupedListTile(
                  icon: Icons.info_outline,
                  title: s.importCsvUnsupported,
                ),
              ],
            ),
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.all(Tokens.s24),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }
}
