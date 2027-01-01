// 「从文件恢复」回归：原生 SAF 选文件把内容复制到 cache 后，必须按显示名
// 扩展名分流到 `.rstar` / `.db`，不能被笼统判成「不是可识别的备份」。
//
// 只用注入的 picker 与合成路径；不读写真实文件、不触发真实恢复。
// 注意：testWidgets 的 fake-async 区里 await 真实 dart:io（createTemp/copy）
// 不会推进，所以这里只覆盖不碰文件系统的分支；文件复制/清理由真机验收。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/storage_space_test_support.dart';

const String _invalidText = 'The selected file is not a recognized backup';

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  home: home,
);

/// 竖长画布：让本地卡片里的「从文件恢复」按钮在可命中范围内。
void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpPage(
  WidgetTester tester, {
  required Future<PickedFile> Function() pickFile,
}) async {
  await tester.pumpWidget(
    _app(
      BackupPage(
        pickFile: pickFile,
        // 只渲染本地卡片；云端摘要同步给出，避免额外异步与网络。
        loadSnapshot: () async => const BackupSnapshot(
          dir: '/tmp/backups',
          files: <BackupFileDto>[],
          auto: false,
          intervalHours: 24,
          keep: 5,
          lastMs: 0,
        ),
        loadCloud: () async => const CloudSummary(),
      ),
    ),
  );
  // 不用 pumpAndSettle：两帧足够让注入的 future 完成并重建。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _tapRestoreFromFile(WidgetTester tester) async {
  final button = find.widgetWithText(OutlinedButton, 'Restore from file');
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  setUp(() {
    installGenerousStorageFreeBytes();
    AlipanClient.resetAuthDebugForTest();
  });
  tearDown(() {
    removeStorageFreeBytesMock();
    AlipanClient.resetAuthDebugForTest();
  });

  test('扩展名分流：.rstar / .db 大小写不敏感，其余不可识别', () {
    expect(pickedBackupKind('/tmp/picked-1-0.rstar'), PickedBackupKind.rstar);
    expect(pickedBackupKind('/tmp/picked-1-0.RSTAR'), PickedBackupKind.rstar);
    expect(pickedBackupKind('/tmp/picked-1-0.db'), PickedBackupKind.db);
    expect(
      pickedBackupKind('/sdcard/Download/rstar-backup.db'),
      PickedBackupKind.db,
    );
    expect(pickedBackupKind('/tmp/picked-1-0.bin'), PickedBackupKind.unknown);
    expect(pickedBackupKind('/tmp/picked-1-0'), PickedBackupKind.unknown);
  });

  testWidgets('用户取消选择：不提示「不是备份」', (tester) async {
    _tallSurface(tester);
    await _pumpPage(tester, pickFile: () async => const PickedFile());
    await _tapRestoreFromFile(tester);

    expect(find.textContaining(_invalidText), findsNothing);
  });

  testWidgets('复制失败返回错误码时提示无法读取，而非「不是备份」', (tester) async {
    _tallSurface(tester);
    await _pumpPage(
      tester,
      pickFile: () async => const PickedFile(errorCode: 'too_large'),
    );
    await _tapRestoreFromFile(tester);

    expect(
      find.textContaining('Could not read the selected file'),
      findsOneWidget,
    );
    expect(find.textContaining(_invalidText), findsNothing);
  });

  testWidgets('SAF 复制出的 .rstar 路径进入恢复分支，不再判为无效', (tester) async {
    _tallSurface(tester);
    await _pumpPage(
      tester,
      // 模拟原生：content:// 已复制成保留扩展名的 cache 副本。
      pickFile: () async => const PickedFile(
        path: '/data/app/cache/picked-1-0.rstar',
        name: 'rstar-backup-20261214-032018.rstar',
      ),
    );
    await _tapRestoreFromFile(tester);

    // 走的是 .rstar 恢复分支（宿主测试未初始化 RustLib，因此停在这里）；
    // 若仍按扩展名判无效，只会出现 _invalidText 本身。错误原文不直接展示。
    expect(find.text(_invalidText), findsNothing);
    expect(find.textContaining('not been initialized'), findsNothing);
    expect(find.textContaining('Failed to restore backup'), findsOneWidget);
  });

  testWidgets('无法识别的扩展名仍提示不是备份', (tester) async {
    _tallSurface(tester);
    await _pumpPage(
      tester,
      pickFile: () async => const PickedFile(
        path: '/data/app/cache/picked-1-1.bin',
        name: 'notes.txt',
      ),
    );
    await _tapRestoreFromFile(tester);

    expect(find.textContaining(_invalidText), findsOneWidget);
  });
}
