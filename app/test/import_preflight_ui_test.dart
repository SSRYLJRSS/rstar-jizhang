// 标准 CSV/XLSX 导入预检与确认页（93-P2-10）widget 测试。
//
// 覆盖：目标账本确认与只读预检、重复批次确认、Q4 单行/必跳整组跳过、
// issues_truncated 守卫、Q2 缺失项映射/新建/冲突改名校验与 resolution 组装、
// 提交分发（skipping / with_plan）与参数、成功/拒绝/异常报告、复制脱敏、
// 缓存副本清理规则与小屏滚动不溢出。全部使用合成数据与注入网关。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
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

AppInfo _appInfo() => const AppInfo(
  bookId: 1,
  bookName: '日常账本',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

CsvRowIssueDto _issue(int line, String code, {String reason = ''}) =>
    CsvRowIssueDto(line: line, code: code, reason: reason);

ImportEntityOptionDto _option(
  int id,
  String name, {
  String kind = 'account',
  int detailType = 0,
  String parentGroupName = '',
}) => ImportEntityOptionDto(
  id: id,
  name: name,
  kind: kind,
  detailType: detailType,
  parentGroupName: parentGroupName,
);

ImportMissingItemDto _missing({
  String kind = 'account',
  required String name,
  int detailType = 0,
  String parentGroupName = '',
  bool ambiguous = false,
  List<ImportEntityOptionDto> candidates = const <ImportEntityOptionDto>[],
  bool nameConflict = false,
  List<String> conflictingParentGroups = const <String>[],
}) => ImportMissingItemDto(
  kind: kind,
  name: name,
  detailType: detailType,
  parentGroupName: parentGroupName,
  ambiguous: ambiguous,
  candidates: candidates,
  nameConflict: nameConflict,
  conflictingParentGroups: conflictingParentGroups,
);

ImportRowGroupDto _group({
  String kind = 'refund',
  required List<int> lines,
  int parentLine = 0,
  bool hasInvalidLine = true,
}) => ImportRowGroupDto(
  kind: kind,
  lines: Int64List.fromList(lines),
  parentLine: parentLine,
  hasInvalidLine: hasInvalidLine,
);

ImportPreflightDto _preflight({
  String bookName = '日常账本',
  String formatVersion = 'v1',
  String sourceSha256 = 'sha-synthetic-1',
  int total = 1,
  int validRows = 1,
  int needsMappingRows = 0,
  int invalidRows = 0,
  int duplicateBatchId = 0,
  List<ImportRowGroupDto> groups = const <ImportRowGroupDto>[],
  List<CsvRowIssueDto> issues = const <CsvRowIssueDto>[],
  bool issuesTruncated = false,
  List<ImportMissingItemDto> missingItems = const <ImportMissingItemDto>[],
  bool missingItemsTruncated = false,
}) => ImportPreflightDto(
  bookId: 1,
  bookName: bookName,
  formatVersion: formatVersion,
  sourceSha256: sourceSha256,
  total: total,
  validRows: validRows,
  needsMappingRows: needsMappingRows,
  invalidRows: invalidRows,
  duplicateBatchId: duplicateBatchId,
  groups: groups,
  issues: issues,
  issuesTruncated: issuesTruncated,
  missingItems: missingItems,
  missingItemsTruncated: missingItemsTruncated,
);

ImportReportDto _report({
  int total = 3,
  int imported = 3,
  int skipped = 0,
  int batchId = 9,
  List<CsvRowIssueDto> issues = const <CsvRowIssueDto>[],
}) => ImportReportDto(
  total: total,
  imported: imported,
  skipped: skipped,
  batchId: batchId,
  issues: issues,
  skippedMemberSplitCount: 0,
  droppedTagsCount: 0,
  droppedShopsCount: 0,
);

ImportPlanCommitDto _plan({
  required ImportReportDto report,
  int accounts = 0,
  int groups = 0,
  int categories = 0,
  int members = 0,
}) => ImportPlanCommitDto(
  report: report,
  createdAccounts: accounts,
  createdGroups: groups,
  createdCategories: categories,
  createdMembers: members,
);

ImportBatchDto _batch({
  int id = 77,
  String source = 'csv',
  String fileName = '批次77.csv',
  int total = 8,
  int imported = 8,
  int skipped = 0,
  int status = 1,
}) => ImportBatchDto(
  id: id,
  source: source,
  fileName: fileName,
  createdMs: _fixedNow,
  total: total,
  imported: imported,
  skipped: skipped,
  status: status,
);

class _PreflightCall {
  _PreflightCall({
    required this.path,
    required this.nowMs,
    required this.utcOffsetMs,
  });

  final String path;
  final int nowMs;
  final int utcOffsetMs;
}

class _SkippingCall {
  _SkippingCall({
    required this.path,
    required this.nowMs,
    required this.utcOffsetMs,
    required this.allowDuplicate,
    required this.expectedSourceSha256,
    required this.skippedLines,
  });

  final String path;
  final int nowMs;
  final int utcOffsetMs;
  final bool? allowDuplicate;
  final String expectedSourceSha256;
  final List<int> skippedLines;
}

class _PlanCall {
  _PlanCall({
    required this.path,
    required this.nowMs,
    required this.utcOffsetMs,
    required this.allowDuplicate,
    required this.expectedSourceSha256,
    required this.itemResolutions,
    required this.skippedLines,
  });

  final String path;
  final int nowMs;
  final int utcOffsetMs;
  final bool? allowDuplicate;
  final String expectedSourceSha256;
  final List<ImportItemResolutionDto> itemResolutions;
  final List<int> skippedLines;
}

class _Capture {
  final List<_PreflightCall> preflightCalls = <_PreflightCall>[];
  final List<_SkippingCall> skippingCalls = <_SkippingCall>[];
  final List<_PlanCall> planCalls = <_PlanCall>[];
  int listBatchesCalls = 0;
}

List<int> _lines(Int64List lines) =>
    lines.map((e) => e.toInt()).toList(growable: false);

PhotoPackageGateway _gateway(
  _Capture cap, {
  required Future<PickedFile> Function() pickFile,
  required Future<ImportPreflightDto> Function(String path) preflight,
  Future<ImportReportDto> Function(_SkippingCall call)? onSkipping,
  Future<ImportPlanCommitDto> Function(_PlanCall call)? onPlan,
  Future<List<ImportBatchDto>> Function(int bookId, int limit)? onListBatches,
}) => PhotoPackageGateway(
  openDbFn: () async => _appInfo(),
  listBatchesFn: (bookId, limit) async {
    cap.listBatchesCalls++;
    if (onListBatches == null) return const <ImportBatchDto>[];
    return onListBatches(bookId, limit);
  },
  refreshPhotoCacheFn: () async {},
  pickFileFn: pickFile,
  importPreflightFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
      }) async {
        cap.preflightCalls.add(
          _PreflightCall(path: path, nowMs: nowMs, utcOffsetMs: utcOffsetMs),
        );
        return preflight(path);
      },
  importCommitSkippingFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
        bool? allowDuplicate,
        required String expectedSourceSha256,
        required Int64List skippedLines,
      }) async {
        final call = _SkippingCall(
          path: path,
          nowMs: nowMs,
          utcOffsetMs: utcOffsetMs,
          allowDuplicate: allowDuplicate,
          expectedSourceSha256: expectedSourceSha256,
          skippedLines: _lines(skippedLines),
        );
        cap.skippingCalls.add(call);
        final handler = onSkipping;
        if (handler == null) {
          throw StateError('unexpected importCommitSkipping call');
        }
        return handler(call);
      },
  importCommitWithPlanFn:
      ({
        required String path,
        required int nowMs,
        required int utcOffsetMs,
        bool? allowDuplicate,
        required String expectedSourceSha256,
        required List<ImportItemResolutionDto> itemResolutions,
        required Int64List skippedLines,
      }) async {
        final call = _PlanCall(
          path: path,
          nowMs: nowMs,
          utcOffsetMs: utcOffsetMs,
          allowDuplicate: allowDuplicate,
          expectedSourceSha256: expectedSourceSha256,
          itemResolutions: itemResolutions,
          skippedLines: _lines(skippedLines),
        );
        cap.planCalls.add(call);
        final handler = onPlan;
        if (handler == null) {
          throw StateError('unexpected importCommitWithPlan call');
        }
        return handler(call);
      },
  nowMsFn: () => _fixedNow,
  utcOffsetMsFn: () => _offsetMs,
);

Future<PickedFile> _pick(
  String path, {
  String name = '合成账单.csv',
  bool cacheCopy = false,
}) async => PickedFile(path: path, name: name, cacheCopy: cacheCopy);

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

Future<void> _openPreflight(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
}) async {
  final s = _strings(locale);
  await _pumpPage(tester, gateway, locale: locale, size: size);
  await tester.tap(find.text(s.ledgerPackageImportTitle));
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _tapKey(WidgetTester tester, String key) =>
    _tap(tester, find.byKey(ValueKey<String>(key)));

Finder _key(String key) => find.byKey(ValueKey<String>(key));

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

void main() {
  const zh = RstarStringsZh();
  const en = RstarStringsEn();

  testWidgets('预检展示目标账本、计数/版本/文件名，默认未确认不可提交；取消零写入并清理缓存副本', (tester) async {
    final dir = _tempDir('rstar-preflight-basic-');
    final file = _syntheticFile(dir, 'cache-copy.csv');
    final cap = _Capture();
    final pre = _preflight(
      bookName: '日常账本',
      formatVersion: 'v2',
      sourceSha256: 'sha-basic-1',
      total: 12,
      validRows: 9,
      invalidRows: 3,
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);
    expect(find.text('将导入到：日常账本'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_preflight_target_book')).data,
      '将导入到：日常账本',
    );
    final confirmBook = tester.widget<CheckboxListTile>(
      _key('import_preflight_confirm_book'),
    );
    expect(confirmBook.value, isFalse);
    expect(
      find.descendant(
        of: _key('import_preflight_confirm_book'),
        matching: find.text('我已确认导入到这个账本'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('import_preflight_file_name'),
        matching: find.text('合成账单.csv'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('import_preflight_format_version'),
        matching: find.text('标准表 v2'),
      ),
      findsOneWidget,
    );
    expect(find.text('总行数：12 行'), findsOneWidget);
    expect(find.text('可直接导入：9 行'), findsOneWidget);
    expect(find.text('待确认缺项：0 行'), findsOneWidget);
    expect(find.text('问题行：3 行'), findsOneWidget);
    expect(find.text('标准表 v2'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(
      find.descendant(
        of: _key('import_preflight_confirm'),
        matching: find.text(zh.importConfirmSkipImport),
      ),
      findsOneWidget,
    );

    expect(cap.preflightCalls, hasLength(1));
    expect(cap.preflightCalls.single.path, file.path);
    expect(cap.preflightCalls.single.nowMs, _fixedNow);
    expect(cap.preflightCalls.single.utcOffsetMs, _offsetMs);
    expect(cap.skippingCalls, isEmpty);
    expect(cap.planCalls, isEmpty);

    await _tapKey(tester, 'import_preflight_cancel');
    await _flush(tester);
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(file.existsSync(), isFalse);
    expect(cap.skippingCalls, isEmpty);
    expect(cap.planCalls, isEmpty);
  });

  testWidgets('cacheCopy=false 取消后保留用户源文件，文件名回落路径 basename', (tester) async {
    const s = RstarStringsZh();
    final dir = _tempDir('rstar-preflight-user-file-');
    final file = _syntheticFile(dir, '用户原文件.csv');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, name: '', cacheCopy: false),
      preflight: (path) async => _preflight(),
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);

    expect(
      find.descendant(
        of: _key('import_preflight_file_name'),
        matching: find.text('用户原文件.csv'),
      ),
      findsOneWidget,
    );
    await _tapKey(tester, 'import_preflight_cancel');
    await _flush(tester);

    expect(file.existsSync(), isTrue);
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(cap.skippingCalls, isEmpty);
    expect(s.ledgerPackageImportTitle, isNotEmpty);
  });

  testWidgets('重复批次显示警告与未勾选确认，勾选后提交 allowDuplicate=true', (tester) async {
    const s = RstarStringsZh();
    final dir = _tempDir('rstar-preflight-dup-');
    final file = _syntheticFile(dir, 'dup.csv');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => _preflight(
        sourceSha256: 'sha-dup-7',
        total: 3,
        validRows: 3,
        duplicateBatchId: 7,
      ),
      onSkipping: (call) async => _report(total: 3, imported: 3, batchId: 8),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);

    expect(_key('import_duplicate_batch_warning'), findsOneWidget);
    expect(find.text('此文件已导入过（批次 #7）'), findsOneWidget);
    final dupCheckbox = tester.widget<CheckboxListTile>(
      _key('import_preflight_allow_duplicate'),
    );
    expect(dupCheckbox.value, isFalse);
    expect(find.text('仍要再导入一次'), findsOneWidget);
    expect(
      find.descendant(
        of: _key('import_preflight_confirm'),
        matching: find.text(zh.importConfirmImport),
      ),
      findsOneWidget,
    );

    await _tapKey(tester, 'import_preflight_confirm_book');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );

    await _tapKey(tester, 'import_preflight_allow_duplicate');
    await tester.pump();
    expect(
      tester
          .widget<CheckboxListTile>(_key('import_preflight_allow_duplicate'))
          .value,
      isTrue,
    );
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNotNull,
    );

    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);
    expect(cap.skippingCalls, hasLength(1));
    final call = cap.skippingCalls.single;
    expect(call.path, file.path);
    expect(call.nowMs, _fixedNow);
    expect(call.utcOffsetMs, _offsetMs);
    expect(call.allowDuplicate, isTrue);
    expect(call.expectedSourceSha256, 'sha-dup-7');
    expect(call.skippedLines, isEmpty);
    expect(cap.planCalls, isEmpty);
    expect(file.existsSync(), isFalse);
    expect(find.text(s.importCsvReport(3, 0)), findsOneWidget);
  });

  testWidgets('Q4 单行坏行按行号升序、默认未勾选、可展开原因、覆盖全部坏行才可提交', (tester) async {
    final dir = _tempDir('rstar-preflight-q4-');
    final file = _syntheticFile(dir, 'q4.csv');
    final cap = _Capture();
    final pre = _preflight(
      sourceSha256: 'sha-q4-1',
      total: 12,
      validRows: 10,
      invalidRows: 2,
      issues: <CsvRowIssueDto>[
        _issue(9, 'invalid_type', reason: '类型不在允许范围'),
        _issue(4, 'date_invalid', reason: '日期格式不可解析'),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: false),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(
        total: 12,
        imported: 10,
        skipped: 2,
        batchId: 5,
        issues: pre.issues,
      ),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);

    expect(find.text('待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入'), findsNothing);
    expect(zh.importSkipAllHint, '请取消导入或确认跳过全部坏行/整组');
    expect(_key('import_skip_all_hint'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_skip_all_hint')).data,
      '请取消导入或确认跳过全部坏行/整组',
    );
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(
      find.descendant(
        of: _key('import_preflight_confirm'),
        matching: find.text('确认跳过并导入'),
      ),
      findsOneWidget,
    );

    final line4Checkbox = tester.widget<Checkbox>(_key('import_skip_issue_4'));
    final line9Checkbox = tester.widget<Checkbox>(_key('import_skip_issue_9'));
    expect(line4Checkbox.value, isFalse);
    expect(line9Checkbox.value, isFalse);
    expect(find.textContaining('date_invalid'), findsNothing);
    expect(find.textContaining('invalid_type'), findsNothing);
    expect(
      find.text(zh.importIssueLine(4, zh.csvRowIssueText('date_invalid'))),
      findsOneWidget,
    );
    expect(
      find.text(zh.importIssueLine(9, zh.csvRowIssueText('invalid_type'))),
      findsOneWidget,
    );
    final line4Y = tester.getTopLeft(_key('import_issue_title_4')).dy;
    final line9Y = tester.getTopLeft(_key('import_issue_title_9')).dy;
    expect(line4Y, lessThan(line9Y));

    expect(_key('import_issue_reason_4'), findsNothing);
    expect(_key('import_issue_reason_9'), findsNothing);
    await _tapKey(tester, 'import_issue_toggle_4');
    await tester.pump();
    expect(
      tester.widget<Text>(_key('import_issue_reason_4')).data,
      '说明：日期格式不可解析',
    );
    await _tapKey(tester, 'import_issue_toggle_9');
    await tester.pump();
    expect(
      tester.widget<Text>(_key('import_issue_reason_9')).data,
      '说明：类型不在允许范围',
    );

    await _tapKey(tester, 'import_preflight_confirm_book');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(_key('import_skip_all_hint'), findsOneWidget);

    await _tapKey(tester, 'import_skip_issue_4');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(_key('import_skip_all_hint'), findsOneWidget);

    await _tapKey(tester, 'import_skip_issue_9');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNotNull,
    );
    expect(_key('import_skip_all_hint'), findsNothing);

    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);
    expect(cap.planCalls, isEmpty);
    expect(cap.skippingCalls, hasLength(1));
    final call = cap.skippingCalls.single;
    expect(call.allowDuplicate, isNull);
    expect(call.skippedLines, <int>[4, 9]);
    expect(call.expectedSourceSha256, 'sha-q4-1');
    expect(call.path, file.path);
    expect(call.nowMs, _fixedNow);
    expect(call.utcOffsetMs, _offsetMs);
    expect(file.existsSync(), isTrue);

    expect(_key('import_preflight_target_book'), findsNothing);
    expect(
      find.descendant(
        of: _key('import_result_batch_id'),
        matching: find.text('批次 #5'),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.importTotalRows(12)), findsOneWidget);
    expect(find.text(zh.importImportedRows(10)), findsOneWidget);
    expect(find.text(zh.importSkippedRows(2)), findsOneWidget);
    expect(_key('import_result_created'), findsNothing);
    expect(find.text(zh.importCsvReport(10, 2)), findsOneWidget);
  });

  testWidgets('必跳整组只有组级复选框，勾选整组把全部组行加入 skippedLines，组内行无独立复选框', (tester) async {
    final dir = _tempDir('rstar-preflight-group-');
    final file = _syntheticFile(dir, 'group.csv');
    final cap = _Capture();
    final pre = _preflight(
      formatVersion: 'v2',
      sourceSha256: 'sha-group-1',
      total: 14,
      validRows: 10,
      invalidRows: 4,
      groups: <ImportRowGroupDto>[
        _group(lines: <int>[4, 5, 6], parentLine: 4, hasInvalidLine: true),
      ],
      issues: <CsvRowIssueDto>[
        _issue(9, 'invalid_type', reason: '类型无效'),
        _issue(6, 'invalid_type', reason: '子行类型无效'),
        _issue(4, 'date_invalid', reason: '父行日期无效'),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(
        total: 14,
        imported: 10,
        skipped: 4,
        batchId: 21,
        issues: <CsvRowIssueDto>[
          _issue(4, 'date_invalid', reason: '父行日期无效'),
          _issue(5, 'skip_group_member'),
          _issue(6, 'invalid_type', reason: '子行类型无效'),
          _issue(9, 'invalid_type', reason: '类型无效'),
        ],
      ),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);

    expect(_key('import_skip_group_0'), findsOneWidget);
    expect(find.text('退款组，共 3 行：第 4, 5, 6 行'), findsOneWidget);
    expect(find.text('组内其余行（含仅缺项的行）会随整组一起跳过'), findsOneWidget);
    expect(_key('import_skip_issue_4'), findsNothing);
    expect(_key('import_skip_issue_5'), findsNothing);
    expect(_key('import_skip_issue_6'), findsNothing);
    expect(_key('import_skip_issue_9'), findsOneWidget);
    expect(_key('import_group_0_toggle_4'), findsOneWidget);
    expect(_key('import_group_0_toggle_6'), findsOneWidget);

    final groupTile = tester.widget<CheckboxListTile>(
      _key('import_skip_group_0'),
    );
    expect(groupTile.value, isFalse);
    expect(tester.widget<Checkbox>(_key('import_skip_issue_9')).value, isFalse);

    await _tapKey(tester, 'import_preflight_confirm_book');
    await _tapKey(tester, 'import_skip_group_0');
    await tester.pump();
    expect(
      tester.widget<CheckboxListTile>(_key('import_skip_group_0')).value,
      isTrue,
    );
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(_key('import_skip_all_hint'), findsOneWidget);

    await _tapKey(tester, 'import_skip_issue_9');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNotNull,
    );

    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);
    expect(cap.planCalls, isEmpty);
    expect(cap.skippingCalls, hasLength(1));
    expect(cap.skippingCalls.single.skippedLines, <int>[4, 5, 6, 9]);
    expect(cap.skippingCalls.single.allowDuplicate, isNull);
    expect(file.existsSync(), isFalse);
    expect(find.textContaining('随整组跳过'), findsWidgets);
  });

  testWidgets('issuesTruncated=true 即使 issues 仅 1 条也禁用确认/跳过并显示固定提示，允许取消', (
    tester,
  ) async {
    final dir = _tempDir('rstar-preflight-trunc-');
    final file = _syntheticFile(dir, 'trunc.csv');
    final cap = _Capture();
    final pre = _preflight(
      formatVersion: 'v2',
      sourceSha256: 'sha-trunc-1',
      total: 201,
      validRows: 0,
      invalidRows: 201,
      issuesTruncated: true,
      groups: <ImportRowGroupDto>[
        _group(
          kind: 'combo',
          lines: <int>[for (var line = 3; line <= 203; line++) line],
          hasInvalidLine: true,
        ),
      ],
      issues: <CsvRowIssueDto>[_issue(3, 'date_invalid', reason: '日期无效')],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);

    const notice = '待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入';
    expect(zh.importIssuesTruncatedNotice, notice);
    expect(_key('import_issues_truncated_warning'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_issues_truncated_warning')).data,
      notice,
    );
    expect(find.textContaining('列表被截断'), findsNothing);
    expect(
      tester.widget<CheckboxListTile>(_key('import_skip_group_0')).onChanged,
      isNull,
    );

    await _tapKey(tester, 'import_preflight_confirm_book');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(_key('import_preflight_cancel')).onPressed,
      isNotNull,
    );

    await _tapKey(tester, 'import_preflight_cancel');
    await _flush(tester);
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(file.existsSync(), isFalse);
    expect(cap.skippingCalls, isEmpty);
    expect(cap.planCalls, isEmpty);
  });

  testWidgets('缺失项默认未选与类型标签；无候选禁用映射、歧义禁建、币种仅映射、冲突需改名、重置清空', (tester) async {
    final dir = _tempDir('rstar-preflight-missing-basic-');
    final file = _syntheticFile(dir, 'missing.csv');
    final cap = _Capture();
    final pre = _preflight(
      total: 6,
      validRows: 0,
      needsMappingRows: 6,
      missingItems: <ImportMissingItemDto>[
        _missing(kind: 'account', name: '现金'),
        _missing(
          kind: 'account',
          name: '微信',
          ambiguous: true,
          candidates: <ImportEntityOptionDto>[
            _option(10, '微信零钱'),
            _option(11, '微信钱包'),
          ],
        ),
        _missing(kind: 'currency', name: 'USD'),
        _missing(
          kind: 'currency',
          name: 'EUR',
          candidates: <ImportEntityOptionDto>[
            _option(88, '欧元', kind: 'currency'),
          ],
        ),
        _missing(
          kind: 'category',
          name: '餐饮',
          detailType: 0,
          parentGroupName: '生活',
          nameConflict: true,
          conflictingParentGroups: <String>['工作', '学习'],
          candidates: <ImportEntityOptionDto>[
            _option(20, '餐饮', kind: 'category', parentGroupName: '生活'),
          ],
        ),
        _missing(kind: 'member', name: '张三'),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: false),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway, size: const Size(1200, 6000));

    expect(find.text('需要处理的缺失项（6）'), findsOneWidget);
    expect(find.text('账户（2）'), findsOneWidget);
    expect(find.text('币种（2）'), findsOneWidget);
    expect(find.text('小类（1）'), findsOneWidget);
    expect(find.text('成员（1）'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_missing_item_title_0')).data,
      '账户：现金',
    );
    expect(
      tester.widget<Text>(_key('import_missing_item_title_2')).data,
      '币种：USD',
    );
    expect(
      tester.widget<Text>(_key('import_missing_item_title_4')).data,
      '小类：餐饮',
    );
    expect(
      tester.widget<Text>(_key('import_missing_item_title_5')).data,
      '成员：张三',
    );
    expect(_key('import_missing_incomplete_hint'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_missing_incomplete_hint')).data,
      '请先处理全部缺失项',
    );
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    for (var i = 0; i < 6; i++) {
      final mapChip = tester.widget<ChoiceChip>(_key('import_missing_map_$i'));
      final createChip = tester.widget<ChoiceChip>(
        _key('import_missing_create_$i'),
      );
      expect(mapChip.selected, isFalse, reason: 'map $i');
      expect(createChip.selected, isFalse, reason: 'create $i');
    }

    expect(_key('import_missing_name_0'), findsNothing);
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_map_0')).onSelected,
      isNull,
    );
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_create_0')).onSelected,
      isNotNull,
    );
    await _tapKey(tester, 'import_missing_create_0');
    await tester.pump();
    final nameField = tester.widget<TextField>(_key('import_missing_name_0'));
    expect(nameField.controller!.text, '现金');
    final dropdown = tester.widget<DropdownButton<int>>(
      _key('import_missing_account_type_0'),
    );
    expect(dropdown.value, 0);
    expect(dropdown.items, hasLength(8));
    expect(dropdown.items!.map((e) => e.value).toList(), <int>[
      0,
      1,
      2,
      3,
      4,
      5,
      6,
      7,
    ]);
    expect(
      tester.widget<Text>(_key('import_missing_account_hint_0')).data,
      '默认期初 0、主币种、排在账户末尾',
    );
    expect(_key('import_missing_icon_0'), findsOneWidget);
    expect(_key('import_missing_account_hint_0'), findsOneWidget);

    await tester.enterText(_key('import_missing_name_0'), '   ');
    await tester.pump();
    expect(find.text(zh.enterName), findsOneWidget);
    await tester.enterText(_key('import_missing_name_0'), ' 备用金 ');
    await tester.pump();
    expect(find.text(zh.enterName), findsNothing);

    await _tap(tester, _key('import_missing_account_type_0'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.accountKindName(4)).last);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<DropdownButton<int>>(_key('import_missing_account_type_0'))
          .value,
      4,
    );
    await tester.enterText(_key('import_missing_icon_0'), 'star');
    await tester.pump();

    await _tapKey(tester, 'import_missing_reset_0');
    await tester.pump();
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_create_0')).selected,
      isFalse,
    );
    expect(_key('import_missing_name_0'), findsNothing);
    expect(_key('import_missing_incomplete_hint'), findsOneWidget);

    expect(find.text('存在重名，请选一个现有项'), findsWidgets);
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_create_1')).onSelected,
      isNull,
    );
    await _tapKey(tester, 'import_missing_map_1');
    await tester.pump();
    expect(_key('import_missing_candidate_1_10'), findsOneWidget);
    expect(_key('import_missing_candidate_1_11'), findsOneWidget);
    final candidate10 = tester.widget<RadioListTile<int>>(
      _key('import_missing_candidate_1_10'),
    );
    final candidate11 = tester.widget<RadioListTile<int>>(
      _key('import_missing_candidate_1_11'),
    );
    expect((candidate10.title! as Text).data, '微信零钱 · 账户 · 候选 1');
    expect((candidate11.title! as Text).data, '微信钱包 · 账户 · 候选 2');
    expect((candidate10.title! as Text).data, isNot(contains('10')));
    expect((candidate11.title! as Text).data, isNot(contains('11')));
    await _tapKey(tester, 'import_missing_candidate_1_10');
    await tester.pump();
    RadioGroup<int> groupOf(String key) => tester.widget<RadioGroup<int>>(
      find.descendant(of: _key(key), matching: find.byType(RadioGroup<int>)),
    );
    expect(groupOf('import_missing_item_1').groupValue, 10);
    await _tapKey(tester, 'import_missing_candidate_1_11');
    await tester.pump();
    expect(groupOf('import_missing_item_1').groupValue, 11);

    expect(
      tester.widget<ChoiceChip>(_key('import_missing_map_2')).onSelected,
      isNull,
    );
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_create_2')).onSelected,
      isNull,
    );
    expect(
      tester.widget<Text>(_key('import_missing_currency_hint_2')).data,
      '币种只能映射到现有项；没有可选项时请先到币种管理补建再重试',
    );
    expect(
      tester.widget<Text>(_key('import_missing_currency_hint_3')).data,
      '币种只能映射到现有项；没有可选项时请先到币种管理补建再重试',
    );
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_map_3')).onSelected,
      isNotNull,
    );
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_create_3')).onSelected,
      isNull,
    );
    await _tapKey(tester, 'import_missing_map_3');
    await tester.pump();
    final singleCandidate = tester.widget<RadioListTile<int>>(
      _key('import_missing_candidate_3_88'),
    );
    expect((singleCandidate.title! as Text).data, '欧元 · 币种');
    expect((singleCandidate.title! as Text).data, isNot(contains('88')));

    expect(
      tester.widget<Text>(_key('import_missing_conflict_4')).data,
      '与其它大类下的小类同名（涉及：工作, 学习），请改用不同名称',
    );
    expect(find.textContaining('类型：支出'), findsWidgets);
    expect(find.textContaining('归属大类：生活'), findsWidgets);
    await _tapKey(tester, 'import_missing_create_4');
    await tester.pump();
    expect(
      tester.widget<TextField>(_key('import_missing_name_4')).controller!.text,
      '餐饮',
    );
    expect(find.text('请改用与原来不同的名称'), findsOneWidget);
    await tester.enterText(_key('import_missing_name_4'), '餐饮2');
    await tester.pump();
    expect(find.text('请改用与原来不同的名称'), findsNothing);

    expect(
      tester.widget<ChoiceChip>(_key('import_missing_map_5')).onSelected,
      isNull,
    );
    expect(
      tester.widget<ChoiceChip>(_key('import_missing_create_5')).onSelected,
      isNotNull,
    );
    await _tapKey(tester, 'import_missing_create_5');
    await tester.pump();
    expect(
      tester.widget<TextField>(_key('import_missing_name_5')).controller!.text,
      '张三',
    );
    expect(_key('import_missing_account_type_5'), findsNothing);
    expect(_key('import_missing_account_hint_5'), findsNothing);
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(cap.planCalls, isEmpty);
    expect(cap.skippingCalls, isEmpty);
  });

  testWidgets('同批新建小类同名报错且改名后可提交', (tester) async {
    final dir = _tempDir('rstar-preflight-cat-dup-');
    final file = _syntheticFile(dir, 'cat.csv');
    final cap = _Capture();
    final pre = _preflight(
      total: 2,
      validRows: 0,
      needsMappingRows: 2,
      missingItems: <ImportMissingItemDto>[
        _missing(kind: 'category', name: '咖啡', parentGroupName: '餐饮'),
        _missing(kind: 'category', name: '奶茶', parentGroupName: '饮品'),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: false),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report(total: 2, imported: 2)),
    );
    await _openPreflight(tester, gateway);

    await _tapKey(tester, 'import_preflight_confirm_book');
    await _tapKey(tester, 'import_missing_create_0');
    await _tapKey(tester, 'import_missing_create_1');
    await tester.enterText(_key('import_missing_name_0'), '甜品');
    await tester.pump();
    await tester.enterText(_key('import_missing_name_1'), ' 甜品 ');
    await tester.pump();
    expect(find.text('这一批里还有同名的新建小类，请换一个名字'), findsNWidgets(2));
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    await tester.enterText(_key('import_missing_name_1'), '甜品2');
    await tester.pump();
    expect(find.text('这一批里还有同名的新建小类，请换一个名字'), findsNothing);
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNotNull,
    );
    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);
    expect(cap.planCalls, hasLength(1));
    expect(
      cap.planCalls.single.itemResolutions
          .map((r) => '${r.kind}:${r.action}:${r.createName}')
          .toList(),
      <String>['category:create:甜品', 'category:create:甜品2'],
    );
  });

  testWidgets('missingItemsTruncated=true 显示固定提示、禁用提交并允许取消', (tester) async {
    final dir = _tempDir('rstar-preflight-missing-trunc-');
    final file = _syntheticFile(dir, 'missing-trunc.csv');
    final cap = _Capture();
    final pre = _preflight(
      total: 1,
      validRows: 0,
      needsMappingRows: 1,
      missingItemsTruncated: true,
      missingItems: <ImportMissingItemDto>[_missing(name: '现金')],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);

    const notice = '需要处理的缺失项超过 200，请先处理或整张拒绝导入';
    expect(zh.importMissingTruncatedNotice, notice);
    expect(_key('import_missing_truncated_warning'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_missing_truncated_warning')).data,
      notice,
    );
    expect(_key('import_missing_item_0'), findsNothing);

    await _tapKey(tester, 'import_preflight_confirm_book');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    await _tapKey(tester, 'import_preflight_cancel');
    await _flush(tester);
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(file.existsSync(), isFalse);
    expect(cap.planCalls, isEmpty);
    expect(cap.skippingCalls, isEmpty);
  });

  testWidgets('Q2 计划提交按原顺序组装完整 resolutions，成功显示批次/新建计数/刷新批次/toast/清理/复制脱敏', (
    tester,
  ) async {
    final dir = _tempDir('rstar-preflight-plan-');
    final file = _syntheticFile(dir, 'plan.csv');
    final cap = _Capture();
    final copied = _mockClipboard();
    final pre = _preflight(
      sourceSha256: 'SECRET_SHA_PLAN',
      total: 8,
      validRows: 0,
      needsMappingRows: 8,
      missingItems: <ImportMissingItemDto>[
        _missing(
          kind: 'currency',
          name: 'EUR',
          candidates: <ImportEntityOptionDto>[
            _option(88, '欧元', kind: 'currency'),
          ],
        ),
        _missing(kind: 'account', name: '现金'),
        _missing(
          kind: 'account',
          name: '微信',
          ambiguous: true,
          candidates: <ImportEntityOptionDto>[
            _option(10, '微信零钱'),
            _option(11, '微信钱包'),
          ],
        ),
        _missing(kind: 'account', name: '备用金'),
        _missing(
          kind: 'member',
          name: '张三',
          candidates: <ImportEntityOptionDto>[
            _option(55, '张三', kind: 'member'),
          ],
        ),
        _missing(
          kind: 'category',
          name: '咖啡',
          detailType: 0,
          parentGroupName: '餐饮',
        ),
        _missing(
          kind: 'category',
          name: '出行',
          detailType: 1,
          parentGroupName: '工作',
          nameConflict: true,
          conflictingParentGroups: <String>['生活', '工作'],
        ),
        _missing(kind: 'group', name: '餐饮', detailType: 0),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => throw StateError('plan expected'),
      onPlan: (call) async => _plan(
        report: _report(total: 8, imported: 8, skipped: 0, batchId: 77),
        accounts: 2,
        groups: 1,
        categories: 2,
        members: 0,
      ),
      onListBatches: (bookId, limit) async => cap.listBatchesCalls <= 1
          ? const <ImportBatchDto>[]
          : <ImportBatchDto>[_batch(id: 77, fileName: '批次77.csv')],
    );
    await _openPreflight(tester, gateway, size: const Size(1200, 6000));
    final batchesBefore = cap.listBatchesCalls;

    await _tapKey(tester, 'import_missing_map_0');
    await _tapKey(tester, 'import_missing_candidate_0_88');
    await _tapKey(tester, 'import_missing_create_1');
    await _tapKey(tester, 'import_missing_map_2');
    await _tapKey(tester, 'import_missing_candidate_2_11');
    await _tapKey(tester, 'import_missing_create_3');
    await tester.enterText(_key('import_missing_name_3'), ' 备用金2 ');
    await tester.pump();
    await _tap(tester, _key('import_missing_account_type_3'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.accountKindName(4)).last);
    await tester.pumpAndSettle();
    await tester.enterText(_key('import_missing_icon_3'), 'star');
    await tester.pump();
    await _tapKey(tester, 'import_missing_map_4');
    await _tapKey(tester, 'import_missing_candidate_4_55');
    await _tapKey(tester, 'import_missing_create_5');
    await _tapKey(tester, 'import_missing_create_6');
    await tester.pump();
    expect(find.text('请改用与原来不同的名称'), findsOneWidget);
    await tester.enterText(_key('import_missing_name_6'), '通勤');
    await tester.pump();
    await _tapKey(tester, 'import_missing_create_7');

    await _tapKey(tester, 'import_preflight_confirm_book');
    await tester.pump();
    await tester.pump();
    expect(_key('import_missing_incomplete_hint'), findsNothing);
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNotNull,
    );

    await _tapKey(tester, 'import_preflight_copy');
    await _flush(tester);
    expect(copied, hasLength(1));
    final preflightCopy = copied.single;
    expect(preflightCopy, contains('导入预检报告'));
    expect(preflightCopy, contains('将导入到：日常账本'));
    expect(preflightCopy, contains('合成账单.csv'));
    expect(preflightCopy, contains('总行数：8 行'));
    expect(preflightCopy, contains('待确认缺项：8 行'));
    expect(preflightCopy, contains('缺失项：8 项'));
    expect(preflightCopy, isNot(contains('SECRET_SHA_PLAN')));
    expect(preflightCopy, isNot(contains(dir.path)));
    expect(preflightCopy, isNot(contains('plan.csv')));
    expect(find.text('已复制报告'), findsOneWidget);

    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);
    expect(cap.skippingCalls, isEmpty);
    expect(cap.planCalls, hasLength(1));
    final call = cap.planCalls.single;
    expect(call.path, file.path);
    expect(call.nowMs, _fixedNow);
    expect(call.utcOffsetMs, _offsetMs);
    expect(call.allowDuplicate, isNull);
    expect(call.expectedSourceSha256, 'SECRET_SHA_PLAN');
    expect(call.skippedLines, isEmpty);
    expect(call.itemResolutions, <ImportItemResolutionDto>[
      const ImportItemResolutionDto(
        kind: 'currency',
        name: 'EUR',
        detailType: 0,
        parentGroupName: '',
        action: 'map_existing',
        existingId: 88,
        createName: '',
        createAccountType: 0,
        createIcon: '',
      ),
      const ImportItemResolutionDto(
        kind: 'account',
        name: '现金',
        detailType: 0,
        parentGroupName: '',
        action: 'create',
        existingId: 0,
        createName: '现金',
        createAccountType: 0,
        createIcon: '',
      ),
      const ImportItemResolutionDto(
        kind: 'account',
        name: '微信',
        detailType: 0,
        parentGroupName: '',
        action: 'map_existing',
        existingId: 11,
        createName: '',
        createAccountType: 0,
        createIcon: '',
      ),
      const ImportItemResolutionDto(
        kind: 'account',
        name: '备用金',
        detailType: 0,
        parentGroupName: '',
        action: 'create',
        existingId: 0,
        createName: '备用金2',
        createAccountType: 4,
        createIcon: 'star',
      ),
      const ImportItemResolutionDto(
        kind: 'member',
        name: '张三',
        detailType: 0,
        parentGroupName: '',
        action: 'map_existing',
        existingId: 55,
        createName: '',
        createAccountType: 0,
        createIcon: '',
      ),
      const ImportItemResolutionDto(
        kind: 'category',
        name: '咖啡',
        detailType: 0,
        parentGroupName: '餐饮',
        action: 'create',
        existingId: 0,
        createName: '咖啡',
        createAccountType: 0,
        createIcon: '',
      ),
      const ImportItemResolutionDto(
        kind: 'category',
        name: '出行',
        detailType: 1,
        parentGroupName: '工作',
        action: 'create',
        existingId: 0,
        createName: '通勤',
        createAccountType: 0,
        createIcon: '',
      ),
      const ImportItemResolutionDto(
        kind: 'group',
        name: '餐饮',
        detailType: 0,
        parentGroupName: '',
        action: 'create',
        existingId: 0,
        createName: '餐饮',
        createAccountType: 0,
        createIcon: '',
      ),
    ]);

    expect(file.existsSync(), isFalse);
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(_key('import_result_batch_id'), findsOneWidget);
    expect(
      find.descendant(
        of: _key('import_result_batch_id'),
        matching: find.text('批次 #77'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('import_result_created'),
        matching: find.text('本次新建：账户 2、大类 1、小类 2'),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.importTotalRows(8)), findsOneWidget);
    expect(find.text(zh.importImportedRows(8)), findsOneWidget);
    expect(find.text(zh.importSkippedRows(0)), findsOneWidget);
    expect(cap.listBatchesCalls, batchesBefore + 1);
    expect(find.text('批次77.csv'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.importCsvReport(8, 0)),
      ),
      findsOneWidget,
    );

    copied.clear();
    await _tapKey(tester, 'import_result_copy');
    await _flush(tester);
    expect(copied, hasLength(1));
    final resultCopy = copied.single;
    expect(resultCopy, contains('批次 #77'));
    expect(resultCopy, contains(zh.importImportedRows(8)));
    expect(resultCopy, contains('本次新建：账户 2、大类 1、小类 2'));
    expect(resultCopy, isNot(contains('SECRET_SHA_PLAN')));
    expect(resultCopy, isNot(contains(dir.path)));
    expect(resultCopy, isNot(contains('plan.csv')));
    expect(find.text('已复制报告'), findsOneWidget);
  });

  testWidgets('提交返回拒绝报告：零写入提示、无成功 toast/结果卡、可复制错误并关闭，清理缓存副本', (tester) async {
    final dir = _tempDir('rstar-preflight-reject-');
    final file = _syntheticFile(dir, 'reject.csv');
    final cap = _Capture();
    final copied = _mockClipboard();
    final pre = _preflight(
      sourceSha256: 'sha-reject-1',
      total: 2,
      validRows: 1,
      invalidRows: 1,
      issues: <CsvRowIssueDto>[_issue(4, 'date_invalid', reason: '日期无效')],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(
        total: 2,
        imported: 0,
        skipped: 1,
        batchId: 0,
        issues: pre.issues,
      ),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);
    await _tapKey(tester, 'import_preflight_confirm_book');
    await _tapKey(tester, 'import_skip_issue_4');
    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);

    expect(cap.skippingCalls, hasLength(1));
    expect(
      tester.widget<Text>(_key('import_preflight_error')).data,
      '导入未完成，未写入任何数据',
    );
    expect(_key('import_preflight_submitting'), findsNothing);
    expect(_key('import_result_batch_id'), findsNothing);
    expect(find.text(zh.importCsvReport(0, 1)), findsNothing);
    expect(file.existsSync(), isFalse);
    expect(_key('import_preflight_error_copy'), findsOneWidget);
    expect(_key('import_preflight_close'), findsOneWidget);
    expect(_key('import_preflight_repreflight'), findsOneWidget);
    expect(cap.planCalls, isEmpty);

    await _tapKey(tester, 'import_preflight_error_copy');
    await _flush(tester);
    expect(copied, hasLength(1));
    expect(copied.single, '${zh.importPreflightTitle}：导入未完成，未写入任何数据');
    expect(copied.single, isNot(contains(dir.path)));
    expect(copied.single, isNot(contains('sha-reject-1')));

    await _tapKey(tester, 'import_preflight_close');
    await _flush(tester);
    expect(_key('import_preflight_error'), findsNothing);
    expect(_key('import_preflight_target_book'), findsNothing);
  });

  testWidgets('提交抛错显示本地化短句、不弹成功 toast、可复制错误并重新预检', (tester) async {
    final dir = _tempDir('rstar-preflight-throw-');
    final file = _syntheticFile(dir, 'stale.csv');
    final cap = _Capture();
    final copied = _mockClipboard();
    var preflightIndex = 0;
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async {
        preflightIndex++;
        if (preflightIndex == 1) {
          return _preflight(sourceSha256: 'sha-stale-1');
        }
        return _preflight(sourceSha256: 'sha-stale-2', total: 2, validRows: 2);
      },
      onSkipping: (call) async => throw const BridgeError(
        message: 'CSV_ERR:preflight_stale: /secret/path 源文变化 token=abc',
      ),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);
    await _tapKey(tester, 'import_preflight_confirm_book');
    await _tapKey(tester, 'import_preflight_confirm');
    await _flush(tester);

    expect(cap.skippingCalls, hasLength(1));
    final errorTextValue = tester
        .widget<Text>(_key('import_preflight_error'))
        .data!;
    expect(errorTextValue, zh.importErrPreflightStale);
    expect(errorTextValue, isNot(contains('/secret/path')));
    expect(errorTextValue, isNot(contains('token=abc')));
    expect(errorTextValue, isNot(contains('preflight_stale')));
    expect(_key('import_result_batch_id'), findsNothing);
    expect(find.text(zh.importCsvReport(1, 0)), findsNothing);
    expect(file.existsSync(), isFalse);

    await _tapKey(tester, 'import_preflight_error_copy');
    await _flush(tester);
    expect(copied, hasLength(1));
    expect(
      copied.single,
      '${zh.importPreflightTitle}：${zh.importErrPreflightStale}',
    );
    expect(copied.single, isNot(contains('token=abc')));

    await _tapKey(tester, 'import_preflight_repreflight');
    await _flush(tester);
    expect(cap.preflightCalls, hasLength(2));
    expect(_key('import_preflight_error'), findsNothing);
    expect(find.text('将导入到：日常账本'), findsOneWidget);
    expect(find.text('总行数：2 行'), findsOneWidget);
    expect(
      tester
          .widget<CheckboxListTile>(_key('import_preflight_confirm_book'))
          .value,
      isFalse,
    );
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(cap.planCalls, isEmpty);
  });

  testWidgets('预检阶段异常按 CSV/XLSX/EXPORT_ERR 映射为本地化短句且不回显源路径', (tester) async {
    final dir = _tempDir('rstar-preflight-errors-');
    final cases = <(String, String)>[
      ('CSV_ERR:invalid_header: /secret/path raw', zh.importCsvUnsupported),
      ('XLSX_ERR:size_limit: /secret/path raw', zh.importExportFailed),
      (
        'EXPORT_ERR:export_currency_unusable: /secret/path raw',
        zh.exportErrCurrencyUnusable,
      ),
    ];
    for (var i = 0; i < cases.length; i++) {
      final (message, expected) = cases[i];
      final file = _syntheticFile(dir, 'error-$i.csv');
      final cap = _Capture();
      final copied = _mockClipboard();
      final gateway = _gateway(
        cap,
        pickFile: () async => _pick(file.path, cacheCopy: true),
        preflight: (path) async => throw BridgeError(message: message),
        onSkipping: (call) async => _report(),
        onPlan: (call) async => _plan(report: _report()),
      );
      await _openPreflight(tester, gateway);
      final cardText = find.text('${zh.importExportFailed}：$expected');
      expect(cardText, findsOneWidget, reason: message);
      expect(
        find.textContaining('/secret/path'),
        findsNothing,
        reason: message,
      );
      expect(find.textContaining('raw'), findsNothing, reason: message);
      expect(file.existsSync(), isFalse, reason: message);
      expect(_key('import_preflight_target_book'), findsNothing);

      copied.clear();
      await _tapKey(tester, 'import_error_copy');
      await _flush(tester);
      expect(copied, hasLength(1));
      expect(copied.single, '${zh.importExportFailed}：$expected');
      expect(copied.single, isNot(contains('/secret/path')));
      expect(cap.skippingCalls, isEmpty);
      expect(cap.planCalls, isEmpty);
    }
  });

  testWidgets('提交中显示进度、禁用重复提交，完成后恢复并只调用一次网关', (tester) async {
    final dir = _tempDir('rstar-preflight-submitting-');
    final file = _syntheticFile(dir, 'submitting.csv');
    final cap = _Capture();
    final completer = Completer<ImportReportDto>();
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: false),
      preflight: (path) async => _preflight(),
      onSkipping: (call) => completer.future,
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway);
    await _tapKey(tester, 'import_preflight_confirm_book');
    await tester.pump();

    await _tapKey(tester, 'import_preflight_confirm');
    await tester.pump();
    expect(cap.skippingCalls, hasLength(1));
    expect(_key('import_preflight_submitting'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('import_preflight_submitting')).data,
      '正在导入…',
    );
    expect(
      tester.widget<FilledButton>(_key('import_preflight_confirm')).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(_key('import_preflight_cancel')).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(_key('import_preflight_copy')).onPressed,
      isNull,
    );
    expect(
      tester
          .widget<CheckboxListTile>(_key('import_preflight_confirm_book'))
          .onChanged,
      isNull,
    );

    await tester.tap(_key('import_preflight_confirm'), warnIfMissed: false);
    await tester.pump();
    expect(cap.skippingCalls, hasLength(1));

    completer.complete(_report(total: 1, imported: 1, skipped: 0, batchId: 31));
    await _flush(tester);
    expect(cap.skippingCalls, hasLength(1));
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(_key('import_result_batch_id'), findsOneWidget);
    expect(find.text(zh.importCsvReport(1, 0)), findsOneWidget);
    expect(file.existsSync(), isTrue);
  });

  testWidgets('小屏 360x640 滚动预检内容无溢出且可取消', (tester) async {
    final dir = _tempDir('rstar-preflight-small-');
    final file = _syntheticFile(dir, 'small.csv');
    final cap = _Capture();
    final pre = _preflight(
      formatVersion: 'v2',
      total: 12,
      validRows: 7,
      needsMappingRows: 2,
      invalidRows: 3,
      duplicateBatchId: 3,
      groups: <ImportRowGroupDto>[
        _group(lines: <int>[4, 5, 6], parentLine: 4, hasInvalidLine: true),
      ],
      issues: <CsvRowIssueDto>[
        _issue(4, 'date_invalid', reason: '日期格式不可解析，包含很长的说明文字'),
        _issue(9, 'invalid_type', reason: '类型不在允许范围，包含很长的说明文字'),
      ],
      missingItems: <ImportMissingItemDto>[
        _missing(
          kind: 'account',
          name: '一个名字非常非常长的合成账户名称',
          ambiguous: true,
          candidates: <ImportEntityOptionDto>[
            _option(10, '候选账户名称也很长很长很长'),
            _option(11, '另一个候选账户名称同样很长'),
          ],
        ),
        _missing(
          kind: 'category',
          name: '餐饮',
          parentGroupName: '一个非常长的大类名称用于小屏换行测试',
          nameConflict: true,
          conflictingParentGroups: <String>['工作', '学习'],
        ),
        _missing(kind: 'currency', name: 'EUR'),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      onSkipping: (call) async => _report(),
      onPlan: (call) async => _plan(report: _report()),
    );
    await _openPreflight(tester, gateway, size: const Size(360, 640));
    expect(tester.takeException(), isNull);
    expect(_key('import_preflight_target_book'), findsOneWidget);

    final listFinder = find.byType(ListView).first;
    final cancelFinder = _key('import_preflight_cancel');
    for (var i = 0; i < 60 && cancelFinder.evaluate().isEmpty; i++) {
      await tester.drag(listFinder, const Offset(0, -200));
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'reveal $i');
    }
    expect(tester.takeException(), isNull);
    expect(cancelFinder, findsOneWidget);
    await _tapKey(tester, 'import_preflight_cancel');
    await _flush(tester);
    expect(_key('import_preflight_target_book'), findsNothing);
    expect(file.existsSync(), isFalse);
    expect(tester.takeException(), isNull);
    expect(cap.skippingCalls, isEmpty);
    expect(cap.planCalls, isEmpty);
  });

  test('合成文案纯函数可解码，防止误用占位编码', () {
    expect(
      utf8.decode(utf8.encode(zh.importPreflightTitle)),
      zh.importPreflightTitle,
    );
    expect(en.importPreflightTitle, isNot(zh.importPreflightTitle));
    expect(
      errorText(const BridgeError(message: 'CSV_ERR:preflight_stale: x')),
      isNotEmpty,
    );
  });
}
