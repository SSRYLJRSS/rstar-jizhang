// 批次 4 云盘页组件测试：首次说明、进度、批量删除确认、恢复列表/恢复中。
//
// 全部用注入的 fake 控制器；不联网、不读写真实索引。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';
import 'support/storage_space_test_support.dart';

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

/// 云盘页很长；放大测试视口，避免 ListView 懒构建把下半页留在屏幕外。
void _enlarge(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

CloudSnapshot _connected() => CloudSnapshot(
  connected: true,
  configured: true,
  files: const <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
);

CloudSnapshot _needsReauth() => const CloudSnapshot(
  connected: false,
  configured: true,
  needsReauth: true,
  files: <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: <BackupFileDto>[],
  localLastMs: 0,
);

class _FakeSync implements PhotoSyncController {
  _FakeSync(this._status);

  final ValueNotifier<PhotoSyncStatus> _status;
  final List<bool> enabledCalls = <bool>[];
  int explainedCalls = 0;
  bool invokeConfirm = false;
  bool? confirmResult;
  bool syncReturnsNull = false;

  @override
  ValueListenable<PhotoSyncStatus> get status => _status;

  void setStatus(PhotoSyncStatus status) => _status.value = status;

  @override
  Future<PhotoSyncStatus> refresh() async => _status.value;

  @override
  Future<void> setEnabled(bool enabled) async {
    enabledCalls.add(enabled);
    _status.value = _status.value.copyWith(enabled: enabled, explained: true);
  }

  @override
  Future<void> markExplained() async {
    explainedCalls++;
    _status.value = _status.value.copyWith(explained: true);
  }

  @override
  Future<PhotoSyncResult?> syncNow({PhotoDeleteConfirm? confirmDeletes}) async {
    if (invokeConfirm && confirmDeletes != null) {
      confirmResult = await confirmDeletes(
        PhotoDeleteBatch(
          keys: <String>[for (var i = 0; i < 12; i++) 'book_1/p$i.jpg'],
          syncedTotal: 50,
        ),
      );
    }
    if (syncReturnsNull) return null;
    return PhotoSyncResult();
  }

  @override
  void onBookkeepingSaved() {}

  @override
  Future<void> onStartup() async {}

  @override
  Future<void> onAppResume() async {}
}

class _FakeRestore implements PhotoRestoreController {
  _FakeRestore({
    required this.candidates,
    required this.preview,
    required this.result,
    this.gate,
  });

  final List<CloudRestoreCandidate> candidates;
  final LedgerRestorePreview preview;
  final LedgerRestoreResult result;
  final Completer<void>? gate;
  bool committed = false;
  bool? allowMissing;
  int cancelCalls = 0;

  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async => candidates;

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) async {
    onProgress?.call(
      const PhotoRestoreProgress(
        phase: 'photos',
        done: 1,
        total: 2,
        bytesDone: 10,
        bytesTotal: 20,
      ),
    );
    if (gate != null) await gate!.future;
    return preview;
  }

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) async {
    committed = true;
    this.allowMissing = allowMissing;
    return result;
  }

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {
    cancelCalls++;
  }
}

LedgerRestorePreview _preview({List<String> missing = const <String>[]}) =>
    LedgerRestorePreview(
      ledgerName: 'rstar-2026.db',
      ledgerFile: const CloudFile(
        fileId: 'db-1',
        name: 'rstar-2026.db',
        size: 1024,
      ),
      metaFile: null,
      meta: null,
      metaMissing: true,
      detailCount: 3,
      amountSumCents: 12345,
      schemaVersion: 9,
      photoCount: 2,
      missingPhotoKeys: missing,
      warnings: const <String>[],
      stagingDir: '/tmp/staging',
      stagedDbPath: '/tmp/staging/db.sqlite',
      stagedPhotosDir: '/tmp/staging/photos',
      generation: 'gen-pair',
      keySetSha256: 'keys',
      scan: const PhotoScanSnapshot(
        generation: 'gen-pair',
        keySetSha256: 'keys',
        photos: <PhotoScanItem>[],
      ),
    );

LedgerRestoreResult _result(LedgerRestorePreview preview) =>
    LedgerRestoreResult(
      preview: preview,
      commit: const LedgerRestoreCommit(
        epoch: 8,
        atMs: 2000,
        generation: 'gen-restored',
        missingPhotoKeys: <String>[],
        safetyCopy: '',
        replaced: true,
      ),
      index: PhotoSyncIndex(deviceId: 'dev'),
    );

CloudRestoreCandidate _candidate() => const CloudRestoreCandidate(
  ledger: CloudFile(fileId: 'db-1', name: 'rstar-2026.db', size: 1024),
  meta: null,
  metaMissing: true,
  detailCount: 3,
  photoCount: 2,
  totalBytes: 2048,
);

void main() {
  setUp(() {
    AlipanClient.resetAuthDebugForTest();
    installGenerousStorageFreeBytes();
    useNetworkGateForTest();
    // 恢复流程 Q1-C 会经 gate 的 config reader 读 network_enabled：给合成开值。
    NetworkGate.instance.configureForTest(
      readConfig: (_) async => '1',
      writeConfig: (_, _) async {},
    );
    // 恢复门与真实照片同步是进程级单例；用例之间清空，避免跨用例排队。
    RecoveryCoordinator.instance.resetForTest();
    PhotoSyncService.instance.resetForTest();
    // 恢复提示按恢复前登录态分支；默认视为已连接。
    AlipanClient.debugConfigs = <String, String>{
      kAlipanTokenBundle:
          '{"access":"a","refresh":"r","expires_ms":0,"needs_reauth":false}',
    };
  });

  tearDown(() {
    removeStorageFreeBytesMock();
    AlipanClient.resetAuthDebugForTest();
  });

  testWidgets('首次开启照片同步：说明只弹一次', (tester) async {
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(enabled: false, explained: false),
      ),
    );
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await tester.pumpAndSettle();
    expect(find.text('开启照片同步'), findsOneWidget);
    expect(find.textContaining('照片会以明文上传'), findsOneWidget);
    expect(find.textContaining('无法撤回'), findsOneWidget);

    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(sync.explainedCalls, 1);
    expect(sync.enabledCalls, <bool>[true]);

    // 已说明后再次开启：不再弹说明。
    sync.setStatus(sync.status.value.copyWith(enabled: false, explained: true));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await tester.pumpAndSettle();
    expect(find.text('开启照片同步'), findsNothing);
    expect(sync.enabledCalls.last, isTrue);
  });

  testWidgets('同步进度与三类计数渲染', (tester) async {
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(
          enabled: true,
          explained: true,
          running: true,
          synced: 2,
          pending: 8,
          pendingDeletes: 1,
          progress: PhotoSyncProgress(
            phase: 'uploading',
            done: 3,
            total: 10,
            bytesDone: 300,
            bytesTotal: 1000,
          ),
        ),
      ),
    );
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已同步 2 张'), findsOneWidget);
    expect(find.text('待传 8 张'), findsOneWidget);
    expect(find.text('待删 1 张'), findsOneWidget);
    expect(find.textContaining('已传 3/10'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  testWidgets('批量删除达到阈值：二次确认显示数量与占比', (tester) async {
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(enabled: true, explained: true),
      ),
    )..invokeConfirm = true;
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('photo-sync-now')));
    await tester.pumpAndSettle();
    expect(find.text('确认删除云端照片'), findsOneWidget);
    expect(find.textContaining('12 张'), findsOneWidget);
    expect(find.textContaining('24%'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(sync.confirmResult, isFalse);

    await tester.tap(find.byKey(const Key('photo-sync-now')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除'));
    await tester.pumpAndSettle();
    expect(sync.confirmResult, isTrue);
  });

  testWidgets('恢复列表显示条数/照片数/大小，确认后提交', (tester) async {
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(enabled: true, explained: true),
      ),
    );
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[_candidate()],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('账本与照片恢复'), findsOneWidget);
    expect(
      find.text('从云端取回整本账本（含全部明细）和照片；会整体替换本机账本与照片，恢复前校验哈希与引用集合。'),
      findsOneWidget,
    );
    expect(find.text('恢复'), findsOneWidget);
    expect(find.text('rstar-2026.db'), findsOneWidget);
    expect(find.textContaining('明细 3 笔'), findsOneWidget);
    expect(find.textContaining('照片 2 张'), findsOneWidget);
    expect(find.textContaining('大小 2.0 KB'), findsOneWidget);
    expect(find.textContaining('无 meta'), findsOneWidget);

    await tester.tap(find.byKey(const Key('photo-restore-db-1')));
    await tester.pumpAndSettle();
    expect(find.text('确认账本与照片恢复'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('明细 3 笔 · 照片 2 张'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('没有 meta'), findsOneWidget);

    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('恢复')),
    );
    await tester.pumpAndSettle();
    expect(restore.committed, isTrue);
    expect(restore.allowMissing, isFalse);
    expect(find.text('已恢复，云端登录态已保留'), findsOneWidget);
  });

  testWidgets('恢复中显示进度；缺图需显式确认才提交', (tester) async {
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(enabled: true, explained: true),
      ),
    );
    final gate = Completer<void>();
    final preview = _preview(missing: <String>['book_1/a.jpg']);
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[_candidate()],
      preview: preview,
      result: _result(preview),
      gate: gate,
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('photo-restore-db-1')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('恢复')),
    );
    await tester.pump();

    expect(find.textContaining('恢复中：照片 1/2'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    gate.complete();
    // 恢复中 `_busy` 会显示不确定进度条，pumpAndSettle 会等不到静止。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('云端缺少照片'), findsOneWidget);
    expect(find.textContaining('book_1/a.jpg'), findsOneWidget);

    await tester.tap(find.text('仍然恢复'));
    await tester.pumpAndSettle();
    expect(restore.committed, isTrue);
    expect(restore.allowMissing, isTrue);
    expect(find.text('已恢复，云端登录态已保留'), findsOneWidget);
  });

  testWidgets('恢复前未连接：成功提示要求重新连接而非谎称登录态已保留', (tester) async {
    AlipanClient.debugConfigs = <String, String>{};
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(const PhotoSyncStatus()),
    );
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[_candidate()],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('photo-restore-db-1')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('恢复')),
    );
    await tester.pumpAndSettle();

    expect(restore.committed, isTrue);
    expect(find.text('已恢复；已退出阿里云盘，请到云端备份重新连接'), findsOneWidget);
    expect(find.text('已恢复，云端登录态已保留'), findsNothing);
  });

  testWidgets('登录失效：显示重新登录并隐藏照片同步入口', (tester) async {
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(const PhotoSyncStatus()),
    );
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _needsReauth(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('需要重新登录阿里云盘'), findsOneWidget);
    expect(find.textContaining('自动同步已暂停'), findsOneWidget);
    expect(find.text('重新登录'), findsOneWidget);
    expect(find.byKey(const Key('photo-sync-switch')), findsNothing);
  });

  testWidgets('同步失败直接展示已本地化 lastError，英文不退化', (tester) async {
    const en = RstarStringsEn();
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(
          enabled: true,
          explained: true,
          lastError: 'Please sign in to Aliyun Drive again',
        ),
      ),
    )..syncReturnsNull = true;
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('photo-sync-now')));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(en.alipanNeedsReauth),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(en.photoSyncFailed),
      ),
      findsNothing,
    );
  });

  testWidgets('同步失败时旧版机器前缀仍映射为本地化文案', (tester) async {
    const en = RstarStringsEn();
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(
          enabled: true,
          explained: true,
          lastError: 'FX_ERR:rate_missing: legacy detail',
        ),
      ),
    )..syncReturnsNull = true;
    final preview = _preview();
    final restore = _FakeRestore(
      candidates: <CloudRestoreCandidate>[],
      preview: preview,
      result: _result(preview),
    );
    _enlarge(tester);
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connected(),
          photoSync: sync,
          photoRestore: restore,
          afterRestore: () async {},
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('photo-sync-now')));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(en.fxErrorRateMissing),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.textContaining('legacy detail'),
      ),
      findsNothing,
    );
  });
}
