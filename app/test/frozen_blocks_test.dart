// 云页四个冻结区块：key 与行为必须存在（重排布局前先锁行为）。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/pages/widgets/cloud_account_section.dart';
import 'package:rstar_flutter/src/pages/widgets/paired_restore_section.dart';
import 'package:rstar_flutter/src/pages/widgets/photo_sync_card.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/pages/widgets/upload_settings_card.dart';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: Scaffold(body: SingleChildScrollView(child: home)),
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
  testWidgets('照片同步卡保留开关/计数/立即同步', (tester) async {
    var toggled = false;
    var synced = 0;
    await tester.pumpWidget(
      _app(
        PhotoSyncCard(
          status: const PhotoSyncStatus(
            enabled: true,
            explained: true,
            synced: 2,
            pending: 8,
            pendingDeletes: 1,
          ),
          actionsEnabled: true,
          onToggle: (value) => toggled = value,
          onSyncNow: () => synced++,
        ),
      ),
    );

    expect(find.byKey(const Key('photo-sync-switch')), findsOneWidget);
    expect(find.byKey(const Key('photo-sync-now')), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const Key('photo-sync-now'))).width,
      greaterThan(500),
      reason: '立即同步按钮应整宽，不随文字收缩',
    );
    expect(find.text('已同步 2 张'), findsOneWidget);
    expect(find.text('待传 8 张'), findsOneWidget);
    expect(find.text('待删 1 张'), findsOneWidget);

    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await tester.pump();
    expect(toggled, isFalse, reason: '当前为开，切换回调收到 false');

    await tester.tap(find.byKey(const Key('photo-sync-now')));
    await tester.pump();
    expect(synced, 1);
  });

  testWidgets('配对恢复区保留候选 key 与恢复回调', (tester) async {
    CloudRestoreCandidate? restored;
    await tester.pumpWidget(
      _app(
        PairedRestoreSection(
          restoring: false,
          restoringName: '',
          progress: null,
          loading: false,
          error: '',
          candidates: <CloudRestoreCandidate>[_candidate()],
          actionsEnabled: true,
          onRestore: (candidate) => restored = candidate,
          onRetry: () {},
        ),
      ),
    );

    expect(find.byKey(const Key('photo-restore-db-1')), findsOneWidget);
    expect(find.textContaining('明细 3 笔'), findsOneWidget);
    expect(find.textContaining('无 meta'), findsOneWidget);
    await tester.tap(find.byKey(const Key('photo-restore-db-1')));
    await tester.pump();
    expect(restored?.ledger.fileId, 'db-1');
  });

  testWidgets('上传设置保留自动上传/节奏/保留/包含加密包', (tester) async {
    var auto = false;
    var include = false;
    var modePicked = false;
    var keepPicked = false;
    await tester.pumpWidget(
      _app(
        UploadSettingsCard(
          auto: true,
          uploadMode: 'daily',
          keep: 5,
          includeBundle: false,
          hasPassword: true,
          latestBundleMs: 1764000000000,
          enabled: true,
          onAutoChanged: (value) => auto = value,
          onPickUploadMode: () => modePicked = true,
          onPickKeep: () => keepPicked = true,
          onIncludeBundleChanged: (value) => include = value,
        ),
      ),
    );

    expect(find.byKey(const Key('cloud-auto-upload')), findsOneWidget);
    expect(find.byKey(const Key('cloud-include-bundle')), findsOneWidget);
    expect(find.text('每日一次'), findsOneWidget);
    expect(find.text('数据库快照与加密备份包分别保留'), findsOneWidget);
    expect(find.textContaining('最新加密包'), findsOneWidget);

    await tester.tap(find.byKey(const Key('cloud-auto-upload')));
    await tester.pump();
    expect(auto, isFalse);
    await tester.tap(find.byKey(const Key('cloud-include-bundle')));
    await tester.pump();
    expect(include, isTrue);
    await tester.tap(find.text('每日一次'));
    await tester.pump();
    expect(modePicked, isTrue);
    await tester.tap(find.text('5'));
    await tester.pump();
    expect(keepPicked, isTrue);
  });

  testWidgets('账号与退出账号保留状态与点击', (tester) async {
    var connectedTap = 0;
    var logoutTap = 0;
    await tester.pumpWidget(
      _app(
        Column(
          children: <Widget>[
            CloudAccountCard(
              connected: false,
              configured: true,
              needsReauth: true,
              busy: false,
              onConnect: () => connectedTap++,
            ),
            CloudLogoutTile(busy: false, onLogout: () => logoutTap++),
          ],
        ),
      ),
    );

    expect(find.text('需要重新登录阿里云盘'), findsOneWidget);
    expect(find.text('退出账号'), findsOneWidget);
    await tester.tap(find.text('重新登录'));
    await tester.pump();
    expect(connectedTap, 1);
    await tester.tap(find.text('退出账号'));
    await tester.pump();
    expect(logoutTap, 1);
  });

  testWidgets('配对恢复警告独立成行，不被副标题两行截断', (tester) async {
    const candidate = CloudRestoreCandidate(
      ledger: CloudFile(fileId: 'db-2', name: 'rstar-2026.db', size: 1024),
      meta: null,
      metaMissing: true,
      detailCount: 3,
      photoCount: 2,
      totalBytes: 2048,
      warning: 'meta 非法：仅按无 meta 处理',
    );
    await tester.pumpWidget(
      _app(
        PairedRestoreSection(
          restoring: false,
          restoringName: '',
          progress: null,
          loading: false,
          error: '',
          candidates: const <CloudRestoreCandidate>[candidate],
          actionsEnabled: true,
          onRestore: (_) {},
          onRetry: () {},
        ),
      ),
    );
    expect(find.textContaining('\nmeta 非法：仅按无 meta 处理'), findsOneWidget);
    final tiles = tester
        .widgetList<GroupedListTile>(find.byType(GroupedListTile))
        .toList();
    expect(
      tiles.any(
        (t) =>
            t.subtitle != null &&
            t.subtitle!.contains('\nmeta 非法：仅按无 meta 处理') &&
            t.subtitleMaxLines >= 4,
      ),
      isTrue,
    );
  });
}
