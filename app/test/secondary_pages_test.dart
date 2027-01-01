// UI-10 回归：次级页面统一规格（v5 迁移期页面规格，内部文档已清理）。
//
// 覆盖：
// - 占位页在 showUnfinished=false 时不出现「后续版本接入」文案，也不渲染任何功能实现；
// - 关于页版本读取失败显示不可用；
// - 回收站彻底删除先确认，并明确对象与不可恢复后果；
// - 备份失败（首次加载失败 / 上次自动备份失败）都给出可用的重试入口；
// - 首页首屏本地先出，云端失败只影响云入口与云端记录；
// - 云页只保留账号、最新云端备份与上传设置，不再重复本地备份状态。
//
// 全部使用合成数据，不触发真实备份、恢复或上传。

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/about_page.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/pages/placeholder_page.dart';
import 'package:rstar_flutter/src/pages/recycle_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  home: home,
);

/// 竖长画布：让整页列表（含空态动作）都在可命中范围内。
void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 320dp 窄屏（无横向溢出的最低宽度要求）。
void _narrowSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 带一笔软删明细的合成回收站数据。
RecycleDto _recycleWithDetail() => RecycleDto(
  details: <RecycleRowDto>[
    RecycleRowDto(
      tab: 0,
      id: 7,
      title: 'Lunch',
      amountText: '-12.34',
      timeMs: 1764000000000,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  accounts: const <RecycleRowDto>[],
  groups: const <RecycleRowDto>[],
  categories: const <RecycleRowDto>[],
  books: const <RecycleRowDto>[],
  budgetGroups: const <RecycleRowDto>[],
  budgets: const <RecycleRowDto>[],
  cycles: const <RecycleRowDto>[],
);

BackupFileDto _localFile() => const BackupFileDto(
  path: '/tmp/backups/rstar-local.db',
  name: 'rstar-local.db',
  sizeBytes: 4096,
  createdMs: 1764000000000,
  detailCount: 3,
  amountSumCents: -1234,
  schemaVersion: 1,
  valid: true,
  legacy: false,
);

/// 超长文件名的备份记录（窄屏省略测试）。
BackupFileDto _longNameFile() => const BackupFileDto(
  path: '/tmp/backups/rstar-2026-11-30-very-long-name.db',
  name: 'rstar-2026-11-30-very-long-backup-name-for-narrow-screen.db',
  sizeBytes: 12345678,
  createdMs: 1764000000000,
  detailCount: 128,
  amountSumCents: -123456789,
  schemaVersion: 1,
  valid: true,
  legacy: false,
);

/// 本地快照默认搭档：云端摘要不联网、立即返回。
CloudSummary _noCloud() => const CloudSummary();

class _FakePasswordStore implements BackupPasswordStore {
  _FakePasswordStore(this.password);

  String? password;
  int clears = 0;

  @override
  Future<BackupPasswordStatus> status() async =>
      BackupPasswordStatus(has: password != null);

  @override
  Future<bool> setPassword(String value) async {
    password = value;
    return true;
  }

  @override
  Future<String?> getPassword() async => password;

  @override
  Future<bool> clearPassword() async {
    password = null;
    clears++;
    return true;
  }
}

class _FakeSync implements PhotoSyncController {
  final ValueNotifier<PhotoSyncStatus> _status = ValueNotifier<PhotoSyncStatus>(
    const PhotoSyncStatus(),
  );

  @override
  ValueListenable<PhotoSyncStatus> get status => _status;

  @override
  Future<PhotoSyncStatus> refresh() async => _status.value;

  @override
  Future<void> setEnabled(bool enabled) async {}

  @override
  Future<void> markExplained() async {}

  @override
  Future<PhotoSyncResult?> syncNow({
    PhotoDeleteConfirm? confirmDeletes,
  }) async => PhotoSyncResult();

  @override
  void onBookkeepingSaved() {}

  @override
  Future<void> onStartup() async {}

  @override
  Future<void> onAppResume() async {}
}

class _EmptyRestore implements PhotoRestoreController {
  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async =>
      const <CloudRestoreCandidate>[];

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) => throw UnimplementedError();

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) => throw UnimplementedError();

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {}
}

void main() {
  setUp(useNetworkGateForTest);
  setUp(RecoveryCoordinator.instance.resetForTest);

  group('占位页', () {
    testWidgets('showUnfinished=false 不承诺后续版本，也不渲染功能实现', (tester) async {
      await tester.pumpWidget(
        _app(
          const PlaceholderPage(pageKey: PageKey.help, showUnfinished: false),
        ),
      );

      expect(find.textContaining('coming in a later release'), findsNothing);
      expect(
        find.text('This feature is not available in this version'),
        findsOneWidget,
      );
      // 只有返回动作，没有任何业务控件
      expect(find.widgetWithText(OutlinedButton, 'Back'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(Switch), findsNothing);
    });

    testWidgets('开发态仍显示未完成入口说明', (tester) async {
      await tester.pumpWidget(
        _app(
          const PlaceholderPage(pageKey: PageKey.help, showUnfinished: true),
        ),
      );
      expect(find.textContaining('coming in a later release'), findsOneWidget);
    });
  });

  group('关于页', () {
    testWidgets('版本为空时显示不可用，许可入口仍在', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(_app(AboutPage(loadVersion: () async => null)));
      await tester.pump();
      await tester.pump();

      expect(find.text('Version unavailable'), findsOneWidget);
      // 分组标题 + 行标题各一处
      expect(find.text('Open-source licenses'), findsNWidgets(2));
      expect(find.text('Material icon license'), findsOneWidget);
    });
  });

  group('回收站', () {
    testWidgets('彻底删除先确认，并说明无法恢复', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(RecyclePage(loader: () async => _recycleWithDetail())),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('Lunch'), findsOneWidget);

      await tester.ensureVisible(find.byIcon(Icons.delete_forever));
      await tester.tap(find.byIcon(Icons.delete_forever));
      await tester.pumpAndSettle();

      // 确认框点名对象且明确不可恢复
      expect(
        find.text('"Lunch" will be permanently deleted and cannot be undone.'),
        findsOneWidget,
      );
      // 取消是默认安全路径
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Lunch'), findsOneWidget);
    });

    testWidgets('空回收站显示空态而不是无限加载', (tester) async {
      await tester.pumpWidget(
        _app(
          RecyclePage(
            loader: () async => RecycleDto(
              details: const <RecycleRowDto>[],
              accounts: const <RecycleRowDto>[],
              groups: const <RecycleRowDto>[],
              categories: const <RecycleRowDto>[],
              books: const <RecycleRowDto>[],
              budgetGroups: const <RecycleRowDto>[],
              budgets: const <RecycleRowDto>[],
              cycles: const <RecycleRowDto>[],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('Recycle bin is empty'), findsOneWidget);
    });
  });

  group('备份', () {
    testWidgets('加载完成前不显示「从未备份」', (tester) async {
      final gate = Completer<BackupSnapshot>();
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () => gate.future,
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Never'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      gate.complete(
        const BackupSnapshot(
          dir: '/tmp/backups',
          files: <BackupFileDto>[],
          auto: false,
          intervalHours: 24,
          keep: 5,
          lastMs: 0,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Never'), findsOneWidget);
    });

    testWidgets('首次加载失败显示原因与重试', (tester) async {
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => throw StateError('storage offline'),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining(RstarStringsEn().errStorage), findsOneWidget);
      expect(find.textContaining('storage offline'), findsNothing);
      expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
    });

    testWidgets('上次自动备份失败可重试，空列表给出立即备份', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => const BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[],
              auto: true,
              intervalHours: 72,
              keep: 5,
              lastMs: 0,
              lastError: 'disk full',
            ),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.textContaining('Last backup failed'), findsOneWidget);
      expect(find.textContaining('disk full'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      // 频率显示真实配置值（每 3 天）
      expect(find.text('Every 3 days'), findsOneWidget);
      // 空列表有真实动作
      expect(find.widgetWithText(FilledButton, 'Back up now'), findsWidgets);
    });

    // 回归：备份记录空态里的「立即备份」必须真正接线到创建流程，不能是只
    // 存在于空态里的死按钮（真机曾出现点击无反应）。
    testWidgets('备份记录空态的立即备份确认后创建（无密码）', (tester) async {
      _tallSurface(tester);
      var created = 0;
      String? captured = 'unset';
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => const BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 0,
            ),
            loadCloud: () async => _noCloud(),
            createBackup: ({String? password}) async {
              created++;
              captured = password;
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      final emptyAction = find.descendant(
        of: find.byType(EmptyState),
        matching: find.widgetWithText(FilledButton, 'Back up now'),
      );
      expect(emptyAction, findsOneWidget);
      await tester.ensureVisible(emptyAction);
      await tester.tap(emptyAction);
      await tester.pumpAndSettle();

      // 无密码时不再有「如何保存」选择，直接确认不加密（含规则/订阅明文警示）。
      expect(find.text(RstarStringsEn().backupPlainWarning), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, 'Back up now'),
        ),
      );
      await tester.pumpAndSettle();
      expect(created, 1);
      expect(captured, isNull);
    });

    testWidgets('设置密码：未勾选不能保存，勾选后写入密码门面', (tester) async {
      _tallSurface(tester);
      final store = _FakePasswordStore(null);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => const BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 0,
            ),
            loadCloud: () async => _noCloud(),
            passwordStore: store,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('backup-password-action')));
      await tester.pumpAndSettle();
      expect(find.text('Set backup password'), findsOneWidget);

      final save = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, 'Save'),
      );
      expect(tester.widget<FilledButton>(save).onPressed, isNull);

      await tester.enterText(find.byType(TextField).at(0), 'pwd12345');
      await tester.enterText(find.byType(TextField).at(1), 'pwd12345');
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);

      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(store.password, 'pwd12345');
    });

    testWidgets('已设置密码时立即备份使用已保存密码', (tester) async {
      _tallSurface(tester);
      final store = _FakePasswordStore('pwd12345');
      String? captured;
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => BackupSnapshot(
              dir: '/tmp/backups',
              files: const <BackupFileDto>[],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 0,
              hasPassword: store.password != null,
            ),
            loadCloud: () async => _noCloud(),
            passwordStore: store,
            createBackup: ({String? password}) async {
              captured = password;
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(
        find.text('Set (stored on this device, viewable)'),
        findsOneWidget,
      );
      final action = find.descendant(
        of: find.byType(EmptyState),
        matching: find.widgetWithText(FilledButton, 'Back up now'),
      );
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(
        find.textContaining(RstarStringsEn().backupAutoEncryptedHint),
        findsWidgets,
      );
      await tester.tap(find.text('Encrypted backup'));
      await tester.pumpAndSettle();
      expect(captured, 'pwd12345');
    });

    // 回归：旧版本启动时自动备份与 open_db 抢跑，把「数据库未打开」写进
    // backup_last_error；这条瞬态错误不该作为「上次备份失败」展示。
    testWidgets('启动期「数据库未打开」脏值不再展示为备份失败', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => const BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 0,
              lastError: '数据库未打开：请先调用 open_db',
            ),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.textContaining('数据库未打开'), findsNothing);
      expect(find.textContaining('Last backup failed'), findsNothing);
    });

    // 开关打开时的真实失败仍要展示（不能被上面的过滤误伤）。
    testWidgets('自动备份开启时的真实失败仍展示', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => const BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[],
              auto: true,
              intervalHours: 24,
              keep: 5,
              lastMs: 0,
              lastError: 'disk full',
            ),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.textContaining('disk full'), findsOneWidget);
    });

    testWidgets('云端读取失败时本地记录仍立即可见', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[_localFile()],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 1764000000000,
            ),
            loadCloud: () async => throw StateError('cloud offline'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 本地记录与云端错误互不影响：记录仍在，错误单独成条并可重试。
      expect(find.textContaining('Aliyun Drive'), findsWidgets);
      expect(find.textContaining(RstarStringsEn().errNetwork), findsWidgets);
      expect(find.textContaining('cloud offline'), findsNothing);
      expect(
        find.byKey(const Key('backup-record-restore-latest')),
        findsOneWidget,
      );
    });

    testWidgets('最新记录行有恢复按钮；不再并入旧品牌目录，非最新行支持删除', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => BackupSnapshot(
              dir: '/tmp/backups',
              files: <BackupFileDto>[_localFile()],
              auto: false,
              intervalHours: 24,
              keep: 5,
              lastMs: 1764000000000,
              bundles: const <RstarFileInfo>[
                RstarFileInfo(
                  path: '/tmp/backups/rstar-20200101-000000.rstar',
                  name: 'rstar-20200101-000000.rstar',
                  sizeBytes: 128,
                  createdMs: 1577836800000,
                  encrypted: true,
                ),
              ],
            ),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('backup-record-restore-latest')),
        findsOneWidget,
      );
      expect(find.textContaining('Legacy folder'), findsNothing);

      final menus = find.byType(PopupMenuButton<String>);
      expect(menus, findsOneWidget);
      await tester.tap(menus);
      await tester.pumpAndSettle();
      expect(find.text('Restore'), findsWidgets);
      expect(find.text('Delete'), findsOneWidget);
    });
  });

  group('云盘', () {
    testWidgets('登录状态与本地备份分区呈现，不用云朵暗示已同步', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          CloudPage(
            photoSync: _FakeSync(),
            photoRestore: _EmptyRestore(),
            loadSnapshot: () async => CloudSnapshot(
              connected: true,
              files: <AlipanFile>[
                AlipanFile(
                  fileId: 'f1',
                  name: 'rstar-1.db',
                  size: 2048,
                  createdAt: '2026-11-30 10:00',
                ),
              ],
              auto: false,
              keep: 5,
              localFiles: <BackupFileDto>[_localFile()],
              localLastMs: 1764000000000,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      // 云盘页不再重复本地备份状态；账号与最新云端备份分区呈现。
      expect(find.text('Local backup status'), findsNothing);
      expect(find.text('Drive account'), findsWidgets);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('Latest cloud backup'), findsOneWidget);
      expect(find.byIcon(Icons.cloud_done_outlined), findsNothing);
    });

    testWidgets('未连接时不展示本地备份状态，只留连接入口', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          CloudPage(
            photoSync: _FakeSync(),
            photoRestore: _EmptyRestore(),
            loadSnapshot: () async => const CloudSnapshot(
              connected: false,
              files: <AlipanFile>[],
              auto: false,
              keep: 5,
              localFiles: <BackupFileDto>[],
              localLastMs: 0,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('Not connected'), findsOneWidget);
      expect(find.text('Local backup status'), findsNothing);
      expect(find.text('Latest cloud backup'), findsNothing);
    });

    testWidgets('未设置密码时不再展示已下线的包含加密包跳过说明', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(
        _app(
          CloudPage(
            photoSync: _FakeSync(),
            photoRestore: _EmptyRestore(),
            loadSnapshot: () async => const CloudSnapshot(
              connected: true,
              files: <AlipanFile>[],
              auto: true,
              keep: 5,
              localFiles: <BackupFileDto>[],
              localLastMs: 0,
              hasPassword: false,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(
        find.textContaining('no encrypted package to upload'),
        findsNothing,
      );
      expect(find.byKey(const Key('cloud-include-bundle')), findsNothing);
    });
  });

  group('320dp 窄屏', () {
    testWidgets('回收站长标题不横向溢出', (tester) async {
      _narrowSurface(tester);
      await tester.pumpWidget(
        _app(
          RecyclePage(
            loader: () async => RecycleDto(
              details: <RecycleRowDto>[
                RecycleRowDto(
                  tab: 0,
                  id: 9,
                  title: 'A very long deleted detail title that must never overflow the narrow screen',
                  amountText: '-1234567.89',
                  timeMs: 1764000000000,
                  detailType: 0,
                  remark: 'with a long remark too',
                  kind: 0,
                  monthStart: 0,
                  isPause: false,
                  period: 0,
                  imported: false,
                ),
              ],
              accounts: const <RecycleRowDto>[],
              groups: const <RecycleRowDto>[],
              categories: const <RecycleRowDto>[],
              books: const <RecycleRowDto>[],
              budgetGroups: const <RecycleRowDto>[],
              budgets: const <RecycleRowDto>[],
              cycles: const <RecycleRowDto>[],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('备份记录与失败原因不横向溢出', (tester) async {
      _narrowSurface(tester);
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => BackupSnapshot(
              dir: '/storage/emulated/0/Android/data/app/files/Rstar backups',
              files: <BackupFileDto>[_longNameFile()],
              auto: true,
              intervalHours: 168,
              keep: 10,
              lastMs: 1764000000000,
              lastError: 'the backup directory is not writable at the moment',
            ),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('云盘长文件名不横向溢出', (tester) async {
      _narrowSurface(tester);
      await tester.pumpWidget(
        _app(
          CloudPage(
            photoSync: _FakeSync(),
            photoRestore: _EmptyRestore(),
            loadSnapshot: () async => CloudSnapshot(
              connected: true,
              files: <AlipanFile>[
                AlipanFile(
                  fileId: 'f-long',
                  name: 'rstar-2026-11-30-very-long-cloud-backup-name-for-narrow-screen.db',
                  size: 12345678,
                  createdAt: '2026-11-30 10:00:00 +0800',
                ),
              ],
              auto: true,
              keep: 5,
              localFiles: <BackupFileDto>[_longNameFile()],
              localLastMs: 1764000000000,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('导入导出页不横向溢出，且不宣称支持未支持格式', (tester) async {
      _narrowSurface(tester);
      await tester.pumpWidget(_app(const ImportExportPage()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Import standard entries (CSV / XLSX)'), findsOneWidget);
      expect(find.text('Standard columns (18)'), findsOneWidget);
      // 旧格式/外部账单只做说明，没有可点击入口
      expect(find.textContaining('Convert WeChat, Alipay'), findsOneWidget);
    });

    testWidgets('关于页与占位页在窄屏不横向溢出', (tester) async {
      _narrowSurface(tester);
      await tester.pumpWidget(
        _app(
          AboutPage(
            loadVersion: () async => const AppVersion(
              versionName: '1.0.0',
              versionCode: 1,
              packageName: 'com.cxincx.rstar_flutter',
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        _app(
          const PlaceholderPage(
            pageKey: PageKey.receivable,
            showUnfinished: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
