// 云页保留区块：照片同步卡与账号状态 key/行为锁定。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/pages/widgets/cloud_account_section.dart';
import 'package:rstar_flutter/src/pages/widgets/photo_sync_card.dart';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: Scaffold(body: SingleChildScrollView(child: home)),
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
    expect(find.text('已同步 2 张 · 待上传 8 张'), findsOneWidget);
    expect(find.text('待删 1 张'), findsOneWidget);

    await tester.tap(find.byKey(const Key('photo-sync-switch')));
    await tester.pump();
    expect(toggled, isFalse, reason: '当前为开，切换回调收到 false');

    await tester.tap(find.byKey(const Key('photo-sync-now')));
    await tester.pump();
    expect(synced, 1);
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
}
