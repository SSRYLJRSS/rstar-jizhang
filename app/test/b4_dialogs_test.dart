// B4 关键确认弹窗：快速同步二选一、移动网络确认、无密码明文上传风险。
//
// 锁定已拍板的文案与主/次/取消按钮顺序（主按钮恢复云端/先去设密码），
// 不依赖真实网络或账号。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/widgets/backup_confirm_dialogs.dart';

const _zh = RstarStringsZh();

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

/// 打开弹窗并把返回值写入 [captured]。
Widget _trigger(Future<Object?> Function(BuildContext context) open) =>
    Scaffold(
      body: Builder(
        builder: (context) => Center(
          child: TextButton(
            key: const ValueKey<String>('open-dialog'),
            onPressed: () => open(context),
            child: const Text('open'),
          ),
        ),
      ),
    );

void main() {
  testWidgets('快速同步二选一：主按钮恢复云端、次按钮保留本机覆盖、稍后处理，返回三态', (tester) async {
    late Future<QuickSyncDialogAction?> result;
    await tester.pumpWidget(
      _app(
        _trigger((context) {
          result = showQuickSyncDecisionDialog(
            context: context,
            targetName: '阿里云盘',
            deviceName: 'Pixel 8',
            timeText: '01-02 03:04',
          );
          return result;
        }),
      ),
    );
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('quick-sync-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.quickSyncDialogTitle), findsOneWidget);
    expect(
      find.text(_zh.quickSyncDialogBody('阿里云盘', 'Pixel 8', '01-02 03:04')),
      findsOneWidget,
    );
    expect(find.text(_zh.quickSyncBulletRestore), findsOneWidget);
    expect(find.text(_zh.quickSyncBulletKeep), findsOneWidget);

    final restore = find.byKey(const ValueKey<String>('quick-sync-restore'));
    final keep = find.byKey(const ValueKey<String>('quick-sync-keep'));
    final later = find.byKey(const ValueKey<String>('quick-sync-later'));
    expect(tester.widget<FilledButton>(restore), isA<FilledButton>());
    expect(tester.widget<OutlinedButton>(keep), isA<OutlinedButton>());
    expect(tester.widget<TextButton>(later), isA<TextButton>());
    expect(find.text(_zh.quickSyncRestoreAction), findsOneWidget);
    expect(find.text(_zh.quickSyncKeepLocalAction), findsOneWidget);
    expect(find.text(_zh.quickSyncLaterAction), findsOneWidget);

    await tester.tap(restore);
    await tester.pumpAndSettle();
    expect(await result, QuickSyncDialogAction.restore);
  });

  testWidgets('快速同步二选一：保留本机覆盖与稍后处理各自返回对应动作', (tester) async {
    late Future<QuickSyncDialogAction?> result;
    Widget host() => _app(
      _trigger((context) {
        result = showQuickSyncDecisionDialog(
          context: context,
          targetName: 'WebDAV',
          deviceName: 'Pixel 8',
          timeText: '01-02 03:04',
        );
        return result;
      }),
    );

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('quick-sync-keep')));
    await tester.pumpAndSettle();
    expect(await result, QuickSyncDialogAction.keepLocal);

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('quick-sync-later')));
    await tester.pumpAndSettle();
    expect(await result, QuickSyncDialogAction.later);
  });

  testWidgets('移动网络确认：目标专属正文与一次性授权提示，取消/继续返回布尔值', (tester) async {
    late Future<bool> result;
    Widget host() => _app(
      _trigger((context) {
        result = showMobileUploadConfirmDialog(
          context: context,
          targetName: '阿里云盘',
        );
        return result;
      }),
    );

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('mobile-upload-confirm-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.backupWifiConfirmTitle), findsOneWidget);
    expect(find.text(_zh.backupWifiConfirmBodyTarget('阿里云盘')), findsOneWidget);
    expect(find.text(_zh.backupWifiConfirmOnceHint), findsOneWidget);
    expect(find.text(_zh.cancel), findsOneWidget);
    expect(find.text(_zh.backupWifiConfirmContinue), findsOneWidget);
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('mobile-upload-confirm')),
      ),
      isA<FilledButton>(),
    );

    await tester.tap(find.widgetWithText(TextButton, _zh.cancel));
    await tester.pumpAndSettle();
    expect(await result, isFalse);

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('mobile-upload-confirm')),
    );
    await tester.pumpAndSettle();
    expect(await result, isTrue);
  });

  testWidgets('无密码明文上传：主按钮先去设密码（AES-256）、次按钮了解风险明文上传，返回三态', (tester) async {
    late Future<PlainUploadDialogAction?> result;
    Widget host() => _app(
      _trigger((context) {
        result = showPlainUploadRiskDialog(context);
        return result;
      }),
    );

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('plain-upload-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.cloudPlainUploadRiskTitle), findsOneWidget);
    expect(find.text(_zh.cloudPlainUploadRiskBody), findsOneWidget);
    expect(find.text(_zh.cloudPlainUploadGoPasswordHint), findsOneWidget);
    expect(find.text(_zh.cloudPlainUploadRiskConfirmHint), findsOneWidget);
    expect(find.text(_zh.cloudPlainUploadGoPassword), findsOneWidget);
    expect(find.text('先去设密码（启用 AES-256）'), findsOneWidget);
    expect(find.text('了解风险，明文上传'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('plain-upload-go-password')),
      ),
      isA<FilledButton>(),
    );
    expect(
      tester.widget<OutlinedButton>(
        find.byKey(const ValueKey<String>('plain-upload-accept')),
      ),
      isA<OutlinedButton>(),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('plain-upload-go-password')),
    );
    await tester.pumpAndSettle();
    expect(await result, PlainUploadDialogAction.goPassword);

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('plain-upload-accept')));
    await tester.pumpAndSettle();
    expect(await result, PlainUploadDialogAction.acceptPlain);

    await tester.pumpWidget(host());
    await tester.tap(find.byKey(const ValueKey<String>('open-dialog')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, _zh.cancel));
    await tester.pumpAndSettle();
    expect(await result, PlainUploadDialogAction.cancel);
  });
}
