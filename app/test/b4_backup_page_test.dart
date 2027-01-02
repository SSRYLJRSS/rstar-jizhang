// B4 统一「备份与同步」主页：历史筛选、锁定/另存/删除、NB2 云端清空提示与
// 标准账单包互跳；全部合成数据与临时目录，不联网。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_coordinator.dart';
import 'package:rstar_flutter/src/cloud/backup_quick_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart' show CloudFile;
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/cloud/webdav_backend.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';
import 'support/webdav_fixture_server.dart';
import 'support/webdav_test_certs.dart';
import 'support/zip_test_utils.dart';

const _zh = RstarStringsZh();

const String _localNewest = 'rstar-Pixel-8-a1b2-20260105-000000-manual.rstar';
const String _localDb = 'rstar-20260104-000000.db';
const String _alipanName = 'rstar-Pixel-8-a1b2-20260103-000000-auto.rstar';
const String _webdavName = 'rstar-Pixel-8-a1b2-20260102-000000-auto.rstar';
const String _localOlder = 'rstar-Pixel-8-a1b2-20260101-000000-manual.rstar';

class _MemorySecretStore implements SecureSecretStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<SecureSecretStatus> status(String slot) async =>
      SecureSecretStatus(has: (values[slot] ?? '').isNotEmpty);

  @override
  Future<String?> get(String slot) async => values[slot];

  @override
  Future<bool> set(String slot, String value) async {
    values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    values.remove(slot);
    return true;
  }
}

Widget _app(
  Widget home, {
  Map<String, WidgetBuilder> routes = const <String, WidgetBuilder>{},
}) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  routes: routes,
  home: home,
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 3200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

BackupSnapshot _historySnap() => BackupSnapshot(
  dir: '/tmp/b4-history',
  files: const <BackupFileDto>[
    BackupFileDto(
      path: '/tmp/b4-history/$_localDb',
      name: _localDb,
      sizeBytes: 512,
      createdMs: 0,
      detailCount: 3,
      amountSumCents: 0,
      schemaVersion: 13,
      valid: true,
      legacy: false,
    ),
  ],
  auto: true,
  intervalHours: 24,
  keep: 10,
  lastMs: 1767571200000,
  bundles: <RstarFileInfo>[
    RstarFileInfo(
      path: '/tmp/b4-history/$_localNewest',
      name: _localNewest,
      sizeBytes: 128,
      createdMs: 0,
      encrypted: true,
    ),
    RstarFileInfo(
      path: '/tmp/b4-history/$_localOlder',
      name: _localOlder,
      sizeBytes: 64,
      createdMs: 0,
      encrypted: false,
    ),
  ],
);

CloudSummary _historyCloud() => CloudSummary(
  connected: true,
  files: <AlipanFile>[
    AlipanFile(
      fileId: 'ali-1',
      name: _alipanName,
      size: 1024,
      createdAt: '2026-01-03T00:00:00Z',
    ),
  ],
  webdavConfigured: true,
  webdavFiles: const <CloudFile>[
    CloudFile(
      fileId: 'dav/v5/$_webdavName',
      name: _webdavName,
      size: 2048,
      createdAt: '2026-01-02T00:00:00Z',
      etag: '"etag-1"',
    ),
  ],
);

Finder _menu(String name) =>
    find.byKey(ValueKey<String>('backup-record-menu-$name'));

/// 真实文件 IO 在 FakeAsync 下需交替推进真实事件循环与帧，直到条件成立。
Future<void> _waitFor(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 160 && !done(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 15));
  }
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    BackupCoordinator.instance.resetForTest();
  });

  testWidgets('最近备份只显示 3 条；全部历史可按本机/阿里云盘/WebDAV 筛选', (tester) async {
    _tall(tester);
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => _historySnap(),
          loadCloud: () async => _historyCloud(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 默认最近 3 条：本地最新、本地 .db、阿里云盘；WebDAV 与更早本地不显示。
    expect(find.text(_zh.backupRecentTitle), findsOneWidget);
    expect(_menu(_localNewest), findsOneWidget);
    expect(_menu(_localDb), findsOneWidget);
    expect(_menu(_alipanName), findsOneWidget);
    expect(_menu(_webdavName), findsNothing);
    expect(_menu(_localOlder), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('backup-filter-all')),
      findsNothing,
    );

    await tester.tap(find.byKey(const ValueKey<String>('backup-history-all')));
    await tester.pumpAndSettle();
    expect(find.text(_zh.backupHistoryAll), findsWidgets);
    expect(
      find.byKey(const ValueKey<String>('backup-filter-all')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('backup-filter-local')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('backup-filter-alipan')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('backup-filter-webdav')),
      findsOneWidget,
    );
    expect(_menu(_webdavName), findsOneWidget);
    expect(_menu(_localOlder), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-filter-webdav')),
    );
    await tester.pumpAndSettle();
    expect(_menu(_webdavName), findsOneWidget);
    expect(_menu(_alipanName), findsNothing);
    expect(_menu(_localNewest), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-filter-alipan')),
    );
    await tester.pumpAndSettle();
    expect(_menu(_alipanName), findsOneWidget);
    expect(_menu(_webdavName), findsNothing);
    expect(_menu(_localNewest), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('backup-filter-local')));
    await tester.pumpAndSettle();
    expect(_menu(_localNewest), findsOneWidget);
    expect(_menu(_localDb), findsOneWidget);
    expect(_menu(_localOlder), findsOneWidget);
    expect(_menu(_alipanName), findsNothing);
    expect(_menu(_webdavName), findsNothing);
  });

  testWidgets('本地记录 ⋮：另存、锁定写 lock sidecar 并标记已锁定、确认后删除', (tester) async {
    _tall(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-b4-backup-');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {
        // 临时目录清理失败不影响断言。
      }
    });
    final file = File('${dir.path}${Platform.pathSeparator}$_localNewest')
      ..writeAsBytesSync(<int>[1, 2, 3, 4]);
    final base = _localNewest.substring(0, _localNewest.length - 6);
    final lockFile = File('${dir.path}/meta/$base.lock');
    BackupSnapshot snap() {
      final locks = <String>{};
      final meta = Directory('${dir.path}/meta');
      if (meta.existsSync()) {
        for (final entity in meta.listSync()) {
          final name = entity.uri.pathSegments.last;
          if (name.endsWith('.lock')) {
            locks.add(name.substring(0, name.length - 5));
          }
        }
      }
      return BackupSnapshot(
        dir: dir.path,
        files: const <BackupFileDto>[],
        auto: false,
        intervalHours: 24,
        keep: 10,
        lastMs: 0,
        bundles: <RstarFileInfo>[
          if (file.existsSync())
            RstarFileInfo(
              path: file.path,
              name: _localNewest,
              sizeBytes: 4,
              createdMs: 0,
              encrypted: false,
            ),
        ],
        lockedBases: locks,
      );
    }

    final saved = <(String, String)>[];
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => snap(),
          loadCloud: () async => const CloudSummary(),
          saveFileAs: (srcPath, name) async {
            saved.add((srcPath, name));
            return BackupSaveResult.saved;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 另存：SAF 收到本地真实路径与文件名。
    await tester.tap(_menu(_localNewest));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-action-save-$_localNewest')),
    );
    await tester.pumpAndSettle();
    expect(saved, <(String, String)>[(file.path, _localNewest)]);
    expect(find.text(_zh.exportSavedFile(_localNewest)), findsOneWidget);

    // 锁定：写 meta/<base>.lock，刷新后标记已锁定。
    await tester.tap(_menu(_localNewest));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-action-lock-$_localNewest')),
    );
    await tester.pump();
    await _waitFor(
      tester,
      () =>
          lockFile.existsSync() &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await tester.pumpAndSettle();
    expect(lockFile.existsSync(), isTrue);
    expect(find.text(_zh.backupLockedToast), findsOneWidget);
    expect(find.textContaining(_zh.backupTagLocked), findsWidgets);

    // 删除：先确认，再删主文件与 sidecar。
    await tester.tap(_menu(_localNewest));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-action-delete-$_localNewest')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(_zh.purgeConfirmBody(_localNewest)), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, _zh.delete),
      ),
    );
    await tester.pump();
    await _waitFor(
      tester,
      () =>
          !file.existsSync() &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await tester.pumpAndSettle();
    expect(file.existsSync(), isFalse);
    expect(lockFile.existsSync(), isFalse);
    expect(_menu(_localNewest), findsNothing);
  });

  testWidgets('WebDAV 手动与已锁定 .rstar：统一历史删除清理 sidecar 并刷新消失', (tester) async {
    _tall(tester);
    useNetworkGateForTest();
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final server = (await tester.runAsync(() => WebDavFixtureServer.start()))!;
    addTearDown(() async {
      await tester.runAsync(server.close);
    });

    const manualName = 'rstar-Pixel-8-a1b2-20260106-000000-manual.rstar';
    const lockedName = 'rstar-Pixel-8-a1b2-20260107-000000-auto.rstar';
    final manualBase = manualName.substring(0, manualName.length - 6);
    final lockedBase = lockedName.substring(0, lockedName.length - 6);
    server
      ..seedFile('v5/$manualName', <int>[1, 2, 3])
      ..seedFile('v5/meta/$manualBase.meta.json', utf8.encode('{"m":1}'))
      ..seedFile('v5/$lockedName', <int>[4, 5, 6])
      ..seedFile('v5/meta/$lockedBase.lock', utf8.encode('{"locked":true}'))
      ..seedFile('v5/meta/$lockedBase.meta.json', utf8.encode('{"m":2}'));

    final credentials = WebDavCredentials(
      serverUrl: server.baseUrl,
      username: 'alice',
      appPassword: 'app-pass',
      certificates: <WebDavCertificateInfo>[
        WebDavCertificateInfo(
          host: '127.0.0.1',
          port: server.port,
          sha256: kWebDavTestCertAFingerprint,
          startValidityMs: DateTime.utc(2027, 1, 2).millisecondsSinceEpoch,
          endValidityMs: DateTime.utc(2036, 1, 2).millisecondsSinceEpoch,
        ),
      ],
    );
    final memory = _MemorySecretStore();
    memory.values[SecureSecretSlots.webdavCred] = jsonEncode(
      credentials.toJson(),
    );
    final store = WebDavCredentialStore(store: memory);
    final backend = WebDavBackend.fromCredentials(credentials);

    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => const BackupSnapshot(
            dir: '/tmp/b4-webdav-delete',
            files: <BackupFileDto>[],
            auto: false,
            intervalHours: 24,
            keep: 10,
            lastMs: 0,
          ),
          loadCloud: () async {
            final files = await backend.listV5BackupFiles();
            final meta = await backend.listV5MetaFiles();
            final locked = <String>{
              for (final f in meta)
                if (f.name.endsWith('.lock'))
                  f.name.substring(0, f.name.length - 5),
            };
            return CloudSummary(
              webdavConfigured: true,
              webdavFiles: files,
              webdavLockedBases: locked,
            );
          },
          webdavStore: store,
        ),
      ),
    );
    await tester.pump();
    await _waitFor(
      tester,
      () =>
          _menu(manualName).evaluate().isNotEmpty &&
          _menu(lockedName).evaluate().isNotEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await tester.pumpAndSettle();

    Future<void> deleteViaUi(String name, String base) async {
      await tester.tap(_menu(name));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey<String>('backup-action-delete-$name')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text(_zh.cloudDeleteConfirmBody(name)), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, _zh.delete),
        ),
      );
      await tester.pump();
      await _waitFor(
        tester,
        () =>
            !server.files.containsKey('R星记账备份/v5/$name') &&
            !server.files.containsKey('R星记账备份/v5/meta/$base.meta.json') &&
            !server.files.containsKey('R星记账备份/v5/meta/$base.lock') &&
            _menu(name).evaluate().isEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();
      expect(server.files.containsKey('R星记账备份/v5/$name'), isFalse);
      expect(
        server.files.containsKey('R星记账备份/v5/meta/$base.meta.json'),
        isFalse,
      );
      expect(server.files.containsKey('R星记账备份/v5/meta/$base.lock'), isFalse);
      expect(_menu(name), findsNothing);
    }

    await deleteViaUi(manualName, manualBase);
    await deleteViaUi(lockedName, lockedBase);

    final deletes = server.requests
        .where((r) => r.method == 'DELETE')
        .map((r) => r.appPath)
        .toList();
    for (final suffix in <String>[
      'v5/$manualName',
      'v5/meta/$manualBase.meta.json',
      'v5/$lockedName',
      'v5/meta/$lockedBase.lock',
      'v5/meta/$lockedBase.meta.json',
    ]) {
      expect(
        deletes.where((path) => path.endsWith(suffix)),
        hasLength(1),
        reason: suffix,
      );
    }
    expect(find.text(_zh.deleteFailed), findsNothing);
  });

  testWidgets('NB2：快速同步报告云端被清空时主页显示提示，状态清除后隐藏', (tester) async {
    _tall(tester);
    BackupCoordinator.instance.quickSyncState.value =
        const QuickSyncCheckResult(
          results: <QuickSyncTargetResult>[
            QuickSyncTargetResult(
              targetId: kBackupSyncTargetAlipan,
              result: QuickSyncResult(
                action: QuickSyncAction.upToDate,
                dirtySeq: 0,
                lastSynced: BackupSyncedId(name: 'old.rstar', dirtySeq: 0),
              ),
              cloudEmptied: true,
            ),
          ],
        );
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => const BackupSnapshot(
            dir: '/tmp/b4-empty',
            files: <BackupFileDto>[],
            auto: false,
            intervalHours: 24,
            keep: 10,
            lastMs: 0,
          ),
          loadCloud: () async => const CloudSummary(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('backup-cloud-emptied-hint')),
      findsOneWidget,
    );
    expect(find.text(_zh.backupCloudEmptiedHint), findsOneWidget);

    BackupCoordinator.instance.quickSyncState.value = null;
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('backup-cloud-emptied-hint')),
      findsNothing,
    );
  });

  testWidgets('从文件恢复误选标准账单包：提示并一键跳转 /import-export', (tester) async {
    _tall(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-b4-zip-');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final zip = File('${dir.path}${Platform.pathSeparator}package.zip')
      ..writeAsBytesSync(buildTestZip(const <String>['ledger.csv']));
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => const BackupSnapshot(
            dir: '/tmp/b4-zip',
            files: <BackupFileDto>[],
            auto: false,
            intervalHours: 24,
            keep: 10,
            lastMs: 0,
          ),
          loadCloud: () async => const CloudSummary(),
          pickFile: () async => PickedFile(path: zip.path, name: 'package.zip'),
        ),
        routes: <String, WidgetBuilder>{
          '/import-export': (_) => const Scaffold(body: Text('IMPORT_ROUTE')),
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('backup-restore-file')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('ledger-package-detected-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.backupPackageDetectedTitle), findsOneWidget);
    expect(find.text(_zh.backupPackageDetectedBody), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('ledger-package-go-import')),
    );
    await tester.pumpAndSettle();
    expect(find.text('IMPORT_ROUTE'), findsOneWidget);
  });

  testWidgets('三目标与策略入口：阿里云盘/WebDAV 带页签参数进 /cloud，策略进 /backup-auto', (
    tester,
  ) async {
    _tall(tester);
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => _historySnap(),
          loadCloud: () async => _historyCloud(),
        ),
        routes: <String, WidgetBuilder>{
          '/backup-auto': (_) => const Scaffold(body: Text('AUTO_ROUTE')),
          '/cloud': (ctx) => Scaffold(
            body: Text('CLOUD_ROUTE:${ModalRoute.of(ctx)?.settings.arguments}'),
          ),
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('backup-policy-entry')));
    await tester.pumpAndSettle();
    expect(find.text('AUTO_ROUTE'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('backup-cloud-entry')));
    await tester.pumpAndSettle();
    expect(find.text('CLOUD_ROUTE:alipan'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('backup-webdav-entry')));
    await tester.pumpAndSettle();
    expect(find.text('CLOUD_ROUTE:webdav'), findsOneWidget);
  });
}
