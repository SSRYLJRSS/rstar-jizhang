// v2 导出提示 / 导出预检阻塞 / 版本拒绝（93-P2-11）widget 与 unit 测试。
//
// 覆盖：CSV/XLSX 成功路径的 needsV2/v2Reasons/issues/issuesTruncated/
// reimportable 提示与复制关闭、无提示仅 toast、保存取消不弹提示、
// EXPORT_ERR 阻塞至少 5 码与未知码本地化零保存、标准导入 CSV/XLSX
// 版本拒绝短句、PHOTO_EXPORT_ERR 不误伤与映射 helper 兜底。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const int _fixedNow = 1766300000000;
const int _offsetMs = 8 * 3600 * 1000;

RstarStrings _strings(String locale) =>
    locale == 'zh' ? const RstarStringsZh() : const RstarStringsEn();

AppInfo _appInfo({int bookId = 42, String bookName = '日常账本'}) => AppInfo(
  bookId: bookId,
  bookName: bookName,
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

ExportIssueDto _warning(String code, int count, {String reason = ''}) =>
    ExportIssueDto(
      code: code,
      severity: 'warning',
      count: count,
      reason: reason,
    );

CsvExportDto _csvDto(
  String path, {
  int rows = 5,
  String formatVersion = 'v2',
  bool needsV2 = false,
  List<String> v2Reasons = const <String>[],
  bool reimportable = true,
  List<ExportIssueDto> issues = const <ExportIssueDto>[],
  bool issuesTruncated = false,
}) => CsvExportDto(
  path: path,
  rows: rows,
  amountSumCents: 12345,
  formatVersion: formatVersion,
  needsV2: needsV2,
  v2Reasons: v2Reasons,
  reimportable: reimportable,
  issues: issues,
  issuesTruncated: issuesTruncated,
);

ExportFileDto _xlsxDto(
  String path, {
  int rows = 7,
  String formatVersion = 'v2',
  bool needsV2 = false,
  List<String> v2Reasons = const <String>[],
  bool reimportable = true,
  List<ExportIssueDto> issues = const <ExportIssueDto>[],
  bool issuesTruncated = false,
}) => ExportFileDto(
  path: path,
  rows: rows,
  formatVersion: formatVersion,
  needsV2: needsV2,
  v2Reasons: v2Reasons,
  reimportable: reimportable,
  issues: issues,
  issuesTruncated: issuesTruncated,
);

class _ExportRangeCall {
  _ExportRangeCall({
    required this.dir,
    required this.bookId,
    required this.startMs,
    required this.endMs,
    required this.utcOffsetMs,
  });
  final String dir;
  final int bookId;
  final int startMs;
  final int endMs;
  final int utcOffsetMs;
}

class _Capture {
  final List<_ExportRangeCall> csvCalls = <_ExportRangeCall>[];
  final List<_ExportRangeCall> xlsxCalls = <_ExportRangeCall>[];
  final List<String> saveNames = <String>[];
  final List<String> savePaths = <String>[];
  int saveCalls = 0;
  int listBatchesCalls = 0;
}

PhotoPackageGateway _gateway(
  _Capture cap, {
  required String backupDir,
  required Future<CsvExportDto> Function(_ExportRangeCall call) exportCsvFn,
  required Future<ExportFileDto> Function(_ExportRangeCall call) exportXlsxFn,
  Future<bool?> Function(String path, String name)? saveFileAs,
  Future<ImportPreflightDto> Function(String path)? preflight,
  Future<PickedFile> Function()? pickFile,
  int utcOffsetMs = _offsetMs,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: (bookId, limit) async {
    cap.listBatchesCalls++;
    return const <ImportBatchDto>[];
  },
  refreshPhotoCacheFn: () async {},
  pickFileFn: pickFile ?? () async => const PickedFile(),
  importPreflightFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
      }) async {
        final handler = preflight;
        if (handler == null) throw StateError('unexpected preflight');
        return handler(path);
      },
  backupDirFn: () async => backupDir,
  exportCsvFn:
      ({
        required String dir,
        required int bookId,
        required int startMs,
        required int endMs,
        required int utcOffsetMs,
      }) async {
        final call = _ExportRangeCall(
          dir: dir,
          bookId: bookId,
          startMs: startMs,
          endMs: endMs,
          utcOffsetMs: utcOffsetMs,
        );
        cap.csvCalls.add(call);
        return exportCsvFn(call);
      },
  exportXlsxFn:
      ({
        required String dir,
        required int bookId,
        required int startMs,
        required int endMs,
        required int utcOffsetMs,
      }) async {
        final call = _ExportRangeCall(
          dir: dir,
          bookId: bookId,
          startMs: startMs,
          endMs: endMs,
          utcOffsetMs: utcOffsetMs,
        );
        cap.xlsxCalls.add(call);
        return exportXlsxFn(call);
      },
  saveFileAsFn: (path, name) async {
    cap.saveCalls++;
    cap.savePaths.add(path);
    cap.saveNames.add(name);
    final handler = saveFileAs;
    if (handler == null) return true;
    return handler(path, name);
  },
  nowMsFn: () => _fixedNow,
  utcOffsetMsFn: () => utcOffsetMs,
);

Future<void> _pumpPage(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      locale: Locale(locale),
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: buildLightTheme(),
      home: ImportExportPage(gateway: gateway),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 400));
}

Finder _key(String key) => find.byKey(ValueKey<String>(key));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _tapKey(WidgetTester tester, String key) =>
    _tap(tester, _key(key));

Future<void> _startExport(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  required bool csv,
  String locale = 'zh',
  Size size = const Size(1100, 4000),
}) async {
  final s = _strings(locale);
  await _pumpPage(tester, gateway, locale: locale, size: size);
  await tester.tap(find.text(s.ioTabExport));
  await tester.pumpAndSettle();
  await _tap(tester, find.text(csv ? s.exportCsvTitle : s.exportXlsxTitle));
  await tester.pumpAndSettle();
  await _tap(tester, find.text(s.exportRangeAll));
  await _flush(tester);
}

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

File _syntheticFile(Directory dir, String name) {
  final f = File('${dir.path}${Platform.pathSeparator}$name');
  f.writeAsStringSync('synthetic content');
  return f;
}

List<String> _mockClipboard() {
  final copied = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      final args = call.arguments;
      if (args is Map) {
        final text = args['text'];
        if (text is String) copied.add(text);
      }
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

void main() {
  const zh = RstarStringsZh();
  const en = RstarStringsEn();

  testWidgets('CSV 导出成功显示新版提示、全部 v2 原因、warnings/截断/不可完整重导，可复制关闭', (
    tester,
  ) async {
    final backup = _tempDir('rstar-export-backup-');
    final outDir = _tempDir('rstar-export-out-');
    final cap = _Capture();
    final copied = _mockClipboard();
    String? tempFile;
    final allV2Reasons = <String>[
      'v2_trigger_refund',
      'v2_trigger_refund_diff',
      'v2_trigger_target_amount',
      'v2_trigger_combo',
      'v2_trigger_due_date',
      'v2_trigger_fee_included',
      'v2_trigger_import_key',
      'v2_trigger_is_reimburse',
      'v2_trigger_loan_role',
      'mystery_v2_code',
    ];
    final expectedReasonTexts = <String>[
      zh.v2ReasonRefund,
      zh.v2ReasonRefundDiff,
      zh.v2ReasonTargetAmount,
      zh.v2ReasonCombo,
      zh.v2ReasonDueDate,
      zh.v2ReasonFeeIncluded,
      zh.v2ReasonImportKey,
      zh.v2ReasonIsReimburse,
      zh.exportWarningLoanRoleCustom,
      zh.exportV2ReasonUnknown,
    ];
    final gateway = _gateway(
      cap,
      backupDir: backup.path,
      exportCsvFn: (call) async {
        tempFile = '${outDir.path}${Platform.pathSeparator}export.csv';
        File(tempFile!).writeAsStringSync('synthetic csv');
        return _csvDto(
          tempFile!,
          rows: 5,
          needsV2: true,
          v2Reasons: allV2Reasons,
          reimportable: false,
          issues: <ExportIssueDto>[
            _warning(
              'export_transfer_category_ignored',
              2,
              reason: 'SECRET_RAW_REASON',
            ),
            _warning('export_category_missing', 3),
            _warning('export_import_key_plaintext_omitted', 1),
            _warning('export_refund_group_out_of_scope', 4),
            _warning('v2_trigger_loan_role', 5),
            _warning('mystery_warning_code', 6, reason: 'SECRET_WARNING_RAW'),
          ],
          issuesTruncated: true,
        );
      },
      exportXlsxFn: (call) async => throw StateError('unexpected xlsx'),
    );
    await _startExport(tester, gateway, csv: true);

    expect(cap.csvCalls, hasLength(1));
    final call = cap.csvCalls.single;
    expect(call.dir, backup.path);
    expect(call.bookId, 42);
    expect(call.startMs, 0);
    expect(call.endMs, 0);
    expect(call.utcOffsetMs, _offsetMs);
    expect(cap.saveCalls, 1);
    expect(cap.saveNames.single, endsWith('.csv'));
    expect(tempFile, isNotNull);
    expect(File(tempFile!).existsSync(), isFalse);

    expect(_key('export_notice_card'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('export_notice_needs_v2')).data,
      '此文件需新版 Rstar',
    );
    expect(
      tester.widget<Text>(_key('export_notice_file')).data,
      contains('.csv'),
    );
    expect(
      tester.widget<Text>(_key('export_notice_format')).data,
      contains('v2'),
    );
    for (var i = 0; i < expectedReasonTexts.length; i++) {
      expect(
        tester.widget<Text>(_key('export_notice_reason_$i')).data,
        contains(expectedReasonTexts[i]),
      );
    }
    expect(find.textContaining('v2_trigger_'), findsNothing);
    expect(find.textContaining('mystery_v2_code'), findsNothing);

    final expectedWarnings = <String>[
      zh.exportWarningTransferCategoryIgnored,
      zh.exportWarningCategoryMissing,
      zh.exportWarningImportKeyPlaintextOmitted,
      zh.exportWarningRefundGroupOutOfScope,
      zh.exportWarningLoanRoleCustom,
      zh.exportWarningUnknown,
    ];
    for (var i = 0; i < expectedWarnings.length; i++) {
      expect(
        tester.widget<Text>(_key('export_notice_warning_$i')).data,
        expectedWarnings[i],
      );
      expect(
        tester.widget<Text>(_key('export_notice_warning_count_$i')).data,
        zh.exportWarningCount(<int>[2, 3, 1, 4, 5, 6][i]),
      );
    }
    expect(find.textContaining('mystery_warning_code'), findsNothing);
    expect(find.textContaining('SECRET_RAW_REASON'), findsNothing);
    expect(find.textContaining('SECRET_WARNING_RAW'), findsNothing);
    expect(
      tester.widget<Text>(_key('export_notice_truncated')).data,
      zh.exportIssuesTruncatedNotice,
    );
    expect(
      tester.widget<Text>(_key('export_notice_not_reimportable')).data,
      zh.exportNotReimportable,
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCsvDone(5)),
      ),
      findsOneWidget,
    );

    await _tapKey(tester, 'export_notice_copy');
    await _flush(tester);
    expect(copied, hasLength(1));
    final noticeCopy = copied.single;
    expect(noticeCopy, contains(zh.exportNoticesTitle));
    expect(noticeCopy, contains(zh.exportNeedsNewRstar));
    expect(noticeCopy, contains(zh.exportV2ReasonsTitle));
    expect(noticeCopy, contains(zh.v2ReasonRefund));
    expect(noticeCopy, contains(zh.exportWarningLoanRoleCustom));
    expect(noticeCopy, contains(zh.exportWarningsTitle));
    expect(noticeCopy, contains(zh.exportWarningTransferCategoryIgnored));
    expect(noticeCopy, contains(zh.exportWarningCount(2)));
    expect(noticeCopy, contains(zh.exportIssuesTruncatedNotice));
    expect(noticeCopy, contains(zh.exportNotReimportable));
    expect(noticeCopy, isNot(contains('v2_trigger_')));
    expect(noticeCopy, isNot(contains('mystery_')));
    expect(noticeCopy, isNot(contains('SECRET_')));
    expect(noticeCopy, isNot(contains(outDir.path)));
    expect(noticeCopy, isNot(contains('synthetic csv')));
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportNoticeCopied),
      ),
      findsOneWidget,
    );

    await _tapKey(tester, 'export_notice_close');
    await tester.pump();
    expect(_key('export_notice_card'), findsNothing);
  });

  testWidgets('XLSX 导出成功显示 warning 提示与数量；无提示时只保留简洁成功 toast', (tester) async {
    final backup = _tempDir('rstar-xlsx-backup-');
    final outDir = _tempDir('rstar-xlsx-out-');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      backupDir: backup.path,
      exportCsvFn: (call) async => throw StateError('unexpected csv'),
      exportXlsxFn: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}export.xlsx';
        File(path).writeAsStringSync('synthetic xlsx');
        return _xlsxDto(
          path,
          rows: 7,
          issues: <ExportIssueDto>[_warning('export_category_missing', 7)],
        );
      },
    );
    await _startExport(tester, gateway, csv: false);
    expect(cap.xlsxCalls, hasLength(1));
    expect(cap.xlsxCalls.single.bookId, 42);
    expect(cap.xlsxCalls.single.utcOffsetMs, _offsetMs);
    expect(cap.saveCalls, 1);
    expect(cap.saveNames.single, endsWith('.xlsx'));
    expect(_key('export_notice_card'), findsOneWidget);
    expect(_key('export_notice_needs_v2'), findsNothing);
    expect(
      find.descendant(
        of: _key('export_notice_card'),
        matching: find.text(zh.exportWarningCategoryMissing),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('export_notice_card'),
        matching: find.text(zh.exportWarningCount(7)),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.exportIssuesTruncatedNotice), findsNothing);
    expect(find.text(zh.exportNotReimportable), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCsvDone(7)),
      ),
      findsOneWidget,
    );

    // 无 needsV2、无 warnings、可完整重导 -> 不显示提示卡，仅简洁成功 toast。
    final cap2 = _Capture();
    final gateway2 = _gateway(
      cap2,
      backupDir: backup.path,
      exportCsvFn: (call) async => throw StateError('unexpected csv'),
      exportXlsxFn: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}export-clean.xlsx';
        File(path).writeAsStringSync('synthetic xlsx');
        return _xlsxDto(path, rows: 3, formatVersion: 'v1');
      },
    );
    await _startExport(tester, gateway2, csv: false);
    expect(cap2.xlsxCalls, hasLength(1));
    expect(_key('export_notice_card'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCsvDone(3)),
      ),
      findsOneWidget,
    );
  });

  testWidgets('CSV/XLSX 导出传入注入时区而非本机时区', (tester) async {
    final backup = _tempDir('rstar-offset-backup-');
    final outDir = _tempDir('rstar-offset-out-');
    final localOffset = DateTime.now().timeZoneOffset.inMilliseconds;
    final injected = localOffset == _offsetMs ? -5 * 3600 * 1000 : _offsetMs;
    expect(injected, isNot(localOffset));

    final csvCap = _Capture();
    final csvGateway = _gateway(
      csvCap,
      backupDir: backup.path,
      utcOffsetMs: injected,
      exportCsvFn: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}offset.csv';
        File(path).writeAsStringSync('synthetic csv');
        return _csvDto(path, rows: 2);
      },
      exportXlsxFn: (call) async => throw StateError('unexpected xlsx'),
    );
    await _startExport(tester, csvGateway, csv: true);
    expect(csvCap.csvCalls, hasLength(1));
    expect(csvCap.csvCalls.single.utcOffsetMs, injected);
    expect(csvCap.csvCalls.single.utcOffsetMs, isNot(localOffset));

    final xlsxCap = _Capture();
    final xlsxGateway = _gateway(
      xlsxCap,
      backupDir: backup.path,
      utcOffsetMs: injected,
      exportCsvFn: (call) async => throw StateError('unexpected csv'),
      exportXlsxFn: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}offset.xlsx';
        File(path).writeAsStringSync('synthetic xlsx');
        return _xlsxDto(path, rows: 2);
      },
    );
    await _startExport(tester, xlsxGateway, csv: false);
    expect(xlsxCap.xlsxCalls, hasLength(1));
    expect(xlsxCap.xlsxCalls.single.utcOffsetMs, injected);
    expect(xlsxCap.xlsxCalls.single.utcOffsetMs, isNot(localOffset));
  });

  testWidgets('保存取消时不显示新版/警告提示，临时文件仍被清理', (tester) async {
    final backup = _tempDir('rstar-export-cancel-backup-');
    final outDir = _tempDir('rstar-export-cancel-out-');
    final cap = _Capture();
    String? tempFile;
    final gateway = _gateway(
      cap,
      backupDir: backup.path,
      exportCsvFn: (call) async {
        tempFile = '${outDir.path}${Platform.pathSeparator}cancel.csv';
        File(tempFile!).writeAsStringSync('synthetic csv');
        return _csvDto(
          tempFile!,
          needsV2: true,
          v2Reasons: const <String>['v2_trigger_refund'],
          issues: <ExportIssueDto>[_warning('export_category_missing', 2)],
        );
      },
      exportXlsxFn: (call) async => throw StateError('unexpected xlsx'),
      saveFileAs: (path, name) async => false,
    );
    await _startExport(tester, gateway, csv: true);
    expect(cap.saveCalls, 1);
    expect(tempFile, isNotNull);
    expect(File(tempFile!).existsSync(), isFalse);
    expect(_key('export_notice_card'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCancelled),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.exportCsvDone(5)), findsNothing);
    expect(find.text(zh.exportNeedsNewRstar), findsNothing);
  });

  testWidgets('导出预检 EXPORT_ERR 阻塞码与未知码均本地化，不保存、无提示/成功，PHOTO_EXPORT_ERR 不误伤', (
    tester,
  ) async {
    final backup = _tempDir('rstar-export-block-backup-');
    final cases = <(String, String, bool)>[
      ('export_ref_deleted', zh.exportErrRefDeleted, true),
      ('export_currency_unusable', zh.exportErrCurrencyUnusable, true),
      (
        'export_currency_snapshot_missing',
        zh.exportErrCurrencySnapshotMissing,
        true,
      ),
      ('export_group_missing', zh.exportErrGroupMissing, true),
      ('export_loan_role_unresolved', zh.exportErrLoanRoleUnresolved, true),
      ('export_refund_inconsistent', zh.exportErrRefundInconsistent, false),
      ('export_refund_combo_overlap', zh.exportErrRefundComboOverlap, false),
      (
        'export_photo_package_v2_required',
        zh.exportErrPhotoPackageV2Required,
        false,
      ),
      ('mystery_export_code', zh.exportErrGeneric, true),
      ('mystery_export_xlsx_code', zh.exportErrGeneric, false),
    ];
    for (var i = 0; i < cases.length; i++) {
      final (code, expected, csv) = cases[i];
      final cap = _Capture();
      final message = 'EXPORT_ERR:$code: /secret/path raw-detail token=abc';
      final gateway = _gateway(
        cap,
        backupDir: backup.path,
        exportCsvFn: (call) async => throw BridgeError(message: message),
        exportXlsxFn: (call) async => throw BridgeError(message: message),
      );
      await _startExport(tester, gateway, csv: csv);
      expect(cap.saveCalls, 0, reason: code);
      expect(cap.savePaths, isEmpty, reason: code);
      expect(_key('export_notice_card'), findsNothing, reason: code);
      expect(_key('page_error_message'), findsOneWidget, reason: code);
      expect(
        tester.widget<Text>(_key('page_error_message')).data,
        '${zh.importExportFailed}：$expected',
        reason: code,
      );
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(expected),
        ),
        findsOneWidget,
        reason: code,
      );
      expect(find.textContaining('/secret/path'), findsNothing, reason: code);
      expect(find.textContaining('raw-detail'), findsNothing, reason: code);
      expect(find.textContaining('token=abc'), findsNothing, reason: code);
      if (code.contains('mystery')) {
        expect(find.textContaining(code), findsNothing, reason: code);
      }
      expect(find.text(zh.exportCsvDone(0)), findsNothing, reason: code);
      expect(find.text(zh.exportNeedsNewRstar), findsNothing, reason: code);
    }

    // 多个 blocking 码以 `; ` 拼接：取首个稳定码映射。
    final capMulti = _Capture();
    final gatewayMulti = _gateway(
      capMulti,
      backupDir: backup.path,
      exportCsvFn: (call) async => throw const BridgeError(
        message: 'EXPORT_ERR:export_currency_unusable; EXPORT_ERR:export_ref_deleted: /secret/path',
      ),
      exportXlsxFn: (call) async => throw StateError('unexpected xlsx'),
    );
    await _startExport(tester, gatewayMulti, csv: true);
    expect(capMulti.saveCalls, 0);
    expect(
      tester.widget<Text>(_key('page_error_message')).data,
      '${zh.importExportFailed}：${zh.exportErrCurrencyUnusable}',
    );
    expect(find.textContaining('/secret/path'), findsNothing);

    // PHOTO_EXPORT_ERR 不进入 EXPORT_ERR 映射（保持既有 photo 错误路径）。
    const photoError = BridgeError(
      message: 'PHOTO_EXPORT_ERR:photo_export_failed: /secret/path',
    );
    expect(userError(photoError, zh), zh.photoImportExportUnknownError);
    expect(userError(photoError, zh), isNot(zh.exportErrGeneric));
    expect(find.textContaining('/secret/path'), findsNothing);
  });

  testWidgets('标准导入 preflight 遇到 CSV_ERR/XLSX_ERR 版本拒绝时显示版本短句与稳定 key，零写入', (
    tester,
  ) async {
    final cases = <String>[
      'CSV_ERR:standard_ledger_version_unsupported: /secret/path #rstar-standard-ledger-v3',
      'XLSX_ERR:standard_ledger_version_unsupported: /secret/path #rstar-standard-ledger-v3',
    ];
    for (var i = 0; i < cases.length; i++) {
      final dir = _tempDir('rstar-version-std-$i-');
      final file = _syntheticFile(dir, 'v3-$i.csv');
      final cap = _Capture();
      final gateway = _gateway(
        cap,
        backupDir: dir.path,
        exportCsvFn: (call) async => throw StateError('unexpected csv'),
        exportXlsxFn: (call) async => throw StateError('unexpected xlsx'),
        pickFile: () async =>
            PickedFile(path: file.path, name: 'v3-$i.csv', cacheCopy: true),
        preflight: (path) async => throw BridgeError(message: cases[i]),
      );
      final s = zh;
      await _pumpPage(tester, gateway);
      await _tap(tester, find.text(s.ledgerPackageImportTitle));
      await _flush(tester);

      expect(_key('version_rejected_notice'), findsOneWidget, reason: cases[i]);
      expect(
        tester.widget<Text>(_key('page_error_message')).data,
        '此文件需要新版 Rstar，请升级后再导入',
        reason: cases[i],
      );
      expect(
        find.text('此文件需要新版 Rstar，请升级后再导入'),
        findsOneWidget,
        reason: cases[i],
      );
      expect(find.textContaining('_version_unsupported'), findsNothing);
      expect(find.textContaining('/secret/path'), findsNothing);
      expect(find.textContaining('#rstar-standard-ledger-v3'), findsNothing);
      expect(_key('import_preflight_target_book'), findsNothing);
      expect(file.existsSync(), isFalse, reason: cases[i]);
    }
  });

  testWidgets('360x640 小屏导出提示卡可滚动不溢出', (tester) async {
    final backup = _tempDir('rstar-export-small-backup-');
    final outDir = _tempDir('rstar-export-small-out-');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      backupDir: backup.path,
      exportCsvFn: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}small.csv';
        File(path).writeAsStringSync('synthetic csv');
        return _csvDto(
          path,
          needsV2: true,
          v2Reasons: const <String>[
            'v2_trigger_refund',
            'v2_trigger_refund_diff',
            'v2_trigger_target_amount',
            'v2_trigger_combo',
            'v2_trigger_due_date',
          ],
          issues: <ExportIssueDto>[
            _warning('export_transfer_category_ignored', 2),
            _warning('export_category_missing', 3),
          ],
          issuesTruncated: true,
          reimportable: false,
        );
      },
      exportXlsxFn: (call) async => throw StateError('unexpected xlsx'),
    );
    await _startExport(tester, gateway, csv: true, size: const Size(360, 640));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(_key('export_notice_copy'));
    await tester.pump();
    expect(_key('export_notice_copy'), findsOneWidget);
    expect(_key('export_notice_close'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('导出 v2 原因/warning helper 全码映射、未知码兜底，版本与 issue 文本本地化', () {
    final v2Cases = <String, String>{
      'v2_trigger_refund': zh.v2ReasonRefund,
      'v2_trigger_refund_diff': zh.v2ReasonRefundDiff,
      'v2_trigger_target_amount': zh.v2ReasonTargetAmount,
      'v2_trigger_combo': zh.v2ReasonCombo,
      'v2_trigger_due_date': zh.v2ReasonDueDate,
      'v2_trigger_fee_included': zh.v2ReasonFeeIncluded,
      'v2_trigger_import_key': zh.v2ReasonImportKey,
      'v2_trigger_is_reimburse': zh.v2ReasonIsReimburse,
      'v2_trigger_loan_role': zh.exportWarningLoanRoleCustom,
      'unknown_v2': zh.exportV2ReasonUnknown,
    };
    for (final entry in v2Cases.entries) {
      expect(exportV2ReasonText(entry.key, zh), entry.value, reason: entry.key);
      expect(
        exportV2ReasonText(entry.key, en),
        isNot(entry.key),
        reason: entry.key,
      );
      expect(exportV2ReasonText(entry.key, zh), isNot(contains('v2_trigger')));
    }
    final warningCases = <String, String>{
      'export_transfer_category_ignored':
          zh.exportWarningTransferCategoryIgnored,
      'export_category_missing': zh.exportWarningCategoryMissing,
      'export_import_key_plaintext_omitted':
          zh.exportWarningImportKeyPlaintextOmitted,
      'export_refund_group_out_of_scope': zh.exportWarningRefundGroupOutOfScope,
      'v2_trigger_loan_role': zh.exportWarningLoanRoleCustom,
      'unknown_warning': zh.exportWarningUnknown,
    };
    for (final entry in warningCases.entries) {
      expect(exportWarningText(entry.key, zh), entry.value, reason: entry.key);
      expect(exportWarningText(entry.key, en), isNot(entry.key));
      expect(exportWarningText(entry.key, zh), isNot(contains('_')));
    }
    expect(
      pageImportErrorText(
        const BridgeError(
          message: 'CSV_ERR:standard_ledger_version_unsupported: /secret',
        ),
        zh,
      ),
      zh.accountInitErrVersionUnsupported,
    );
    expect(
      pageImportErrorText(
        const BridgeError(
          message: 'XLSX_ERR:standard_ledger_version_unsupported: /secret',
        ),
        zh,
      ),
      zh.accountInitErrVersionUnsupported,
    );
    expect(
      pageImportErrorText(
        const BridgeError(message: 'CSV_ERR:future_version_unsupported: x'),
        en,
      ),
      en.accountInitErrVersionUnsupported,
    );
    for (final code in <String>[
      'export_ref_deleted',
      'export_currency_unusable',
      'export_currency_snapshot_missing',
      'export_group_missing',
      'export_loan_role_unresolved',
      'export_refund_inconsistent',
      'export_refund_combo_overlap',
      'export_photo_package_v2_required',
      'unknown_blocking_code',
    ]) {
      final error = BridgeError(message: 'EXPORT_ERR:$code: /secret/path raw');
      final text = userError(error, zh);
      expect(text, isNotEmpty, reason: code);
      expect(text, isNot(code), reason: code);
      expect(text, isNot(contains('export_')), reason: code);
      expect(text, isNot(contains('/secret/path')), reason: code);
      expect(
        text,
        code == 'unknown_blocking_code'
            ? zh.exportErrGeneric
            : isNot(zh.exportErrGeneric),
      );
    }
  });
}
