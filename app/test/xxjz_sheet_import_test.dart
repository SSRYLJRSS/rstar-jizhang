// B3a：六表导入 Dart 侧最小契约测试。
//
// `flutter test` 不加载原生库，真实的 sqlite/`.xls` 三步走由 Rust bridge
// 集成测试 `xxjz_sheet_inspect_commit_undo_roundtrip` 覆盖；这里用 FRB 的
// mock 入口确认 Dart 侧四个公开函数的签名、调用顺序与 DTO 字段（金额 i64 分）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

class _FakeXxjzSheetApi implements RustLibApi {
  final List<String> calls = <String>[];
  final Map<String, Object?> inspectArgs = <String, Object?>{};
  final Map<String, Object?> commitArgs = <String, Object?>{};
  final Map<String, Object?> undoArgs = <String, Object?>{};

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    final named = invocation.namedArguments;
    if (name == #crateApiInspectXxjzSheetImport) {
      calls.add('inspect');
      inspectArgs.addAll(<String, Object?>{
        'xlsBytes': named[#xlsBytes],
        'imageZip': named[#imageZip],
        'photoRoot': named[#photoRoot],
        'sourceFileName': named[#sourceFileName],
        'allowMissingImages': named[#allowMissingImages],
        'nowMs': named[#nowMs],
      });
      return Future<XxjzSheetPreviewDto>.value(_preview);
    }
    if (name == #crateApiCommitXxjzSheetImport) {
      calls.add('commit');
      commitArgs.addAll(<String, Object?>{
        'ticket': named[#ticket],
        'nowMs': named[#nowMs],
      });
      return Future<XxjzSheetCommitDto>.value(_commit);
    }
    if (name == #crateApiCancelXxjzSheetImport) {
      calls.add('cancel');
      return Future<void>.value();
    }
    if (name == #crateApiUndoXxjzSheetImport) {
      calls.add('undo');
      undoArgs.addAll(<String, Object?>{
        'bookId': named[#bookId],
        'batchId': named[#batchId],
        'photoRoot': named[#photoRoot],
      });
      return Future<XxjzSheetUndoDto>.value(_undo);
    }
    return super.noSuchMethod(invocation);
  }

  static const XxjzSheetPreviewDto _preview = XxjzSheetPreviewDto(
    ticket: 'ticket-1',
    sourceFileName: 'synthetic.xls',
    sourceFingerprint: 'fingerprint-1',
    photoGeneration: 'gen-test',
    requestedBookName: '合成账本',
    suggestedBookName: '合成账本 (2)',
    sameNameExisting: true,
    rowsTotal: 3,
    expenseCount: 1,
    expenseTotalCents: 846,
    incomeCount: 1,
    incomeTotalCents: 10000,
    transferCount: 1,
    transferTotalCents: 500,
    preferentialCount: 0,
    preferentialTotalCents: 0,
    dateMinMs: 0,
    dateMaxMs: 0,
    accountTotals: <XxjzSheetAccountTotalDto>[
      XxjzSheetAccountTotalDto(account: '现金', count: 2, totalCents: 1346),
    ],
    imageEntries: 0,
    imageRefs: 0,
    imageUniqueContents: 0,
    missingImages: 0,
    imageSameNameConflicts: 0,
    imageUnreferenced: 0,
    allowMissingImages: true,
    warnings: <String>['同名账本已存在，将新建「合成账本 (2)」'],
  );

  static const XxjzSheetCommitDto _commit = XxjzSheetCommitDto(
    bookId: 9,
    batchId: 7,
    requestedBookName: '合成账本',
    bookName: '合成账本 (2)',
    sameNameExisting: true,
    nameAdjusted: true,
    imported: 3,
    skipped: 0,
    amountSumCents: 11346,
    sourceFingerprint: 'fingerprint-1',
    photoGeneration: '',
    photosCopied: 0,
    photosReused: 0,
    photosRenamed: 0,
    missingImages: 0,
    warnings: <String>[],
  );

  static const XxjzSheetUndoDto _undo = XxjzSheetUndoDto(
    bookId: 9,
    batchId: 7,
    deletedDetails: 3,
    deletedPhotos: 0,
    leftoverPhotoFiles: 0,
    photoError: '',
  );
}

void main() {
  test('预检 → 提交 → 撤销：Dart 侧签名与调用顺序', () async {
    final api = _FakeXxjzSheetApi();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);

    final preview = await inspectXxjzSheetImport(
      xlsBytes: <int>[1, 2, 3],
      imageZip: null,
      photoRoot: '/tmp/rstar-photos',
      sourceFileName: 'synthetic.xls',
      allowMissingImages: true,
      nowMs: 1000,
    );
    expect(api.calls, <String>['inspect']);
    expect(api.inspectArgs['allowMissingImages'], isTrue);
    expect(api.inspectArgs['photoRoot'], '/tmp/rstar-photos');
    expect(api.inspectArgs['sourceFileName'], 'synthetic.xls');
    expect(api.inspectArgs['nowMs'], 1000);
    expect(preview.ticket, 'ticket-1');
    expect(preview.rowsTotal, 3);
    expect(preview.expenseTotalCents, 846);
    expect(preview.incomeTotalCents, 10000);
    expect(preview.transferTotalCents, 500);
    expect(preview.suggestedBookName, '合成账本 (2)');
    expect(preview.sameNameExisting, isTrue);
    expect(preview.photoGeneration, 'gen-test');

    final commit = await commitXxjzSheetImport(
      ticket: preview.ticket,
      nowMs: 2000,
    );
    expect(api.calls, <String>['inspect', 'commit']);
    expect(api.commitArgs['ticket'], 'ticket-1');
    expect(api.commitArgs['nowMs'], 2000);
    expect(commit.bookId, 9);
    expect(commit.batchId, 7);
    expect(commit.imported, 3);
    expect(commit.amountSumCents, 11346);
    expect(commit.bookName, '合成账本 (2)');
    expect(commit.nameAdjusted, isTrue);

    final undo = await undoXxjzSheetImport(
      bookId: commit.bookId,
      batchId: commit.batchId,
      photoRoot: '/tmp/rstar-photos',
    );
    expect(api.calls, <String>['inspect', 'commit', 'undo']);
    expect(api.undoArgs['bookId'], 9);
    expect(api.undoArgs['batchId'], 7);
    expect(undo.deletedDetails, 3);
    expect(undo.deletedPhotos, 0);
    expect(undo.leftoverPhotoFiles, 0);
  });

  test('取消预检只丢票据，不改库', () async {
    final api = _FakeXxjzSheetApi();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);

    await cancelXxjzSheetImport(ticket: 'ticket-1');
    expect(api.calls, <String>['cancel']);
  });
}
