// 云端 `.rstar` 恢复确认：只弹一次规则感知确认，取消/失败清理临时副本；
// `.db` 仍保留通用预确认。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';
import 'support/storage_space_test_support.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

const AppInfo _appInfo = AppInfo(
  bookId: 1,
  bookName: 'Test',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

RstarRestorePreviewDto _preview() => RstarRestorePreviewDto(
  ticket: 'cloud-ticket',
  sourceDigest: 'a' * 64,
  createdMs: 0,
  schemaVersion: 12,
  detailCount: 1,
  amountSumCents: 100,
  photoCount: 0,
  bookCount: 1,
  currentBookId: 1,
  targetExists: false,
  targetDetailCount: 0,
  targetBookCount: 0,
  warnings: const <String>[],
  encrypted: false,
  migrationRequired: false,
  targetDigest: 'b' * 64,
  formatVersion: 4,
  rulesInBackup: true,
  ruleOverridePresent: true,
  ruleSubscriptionCount: 1,
  rulesRestoreMode: RstarRulesRestoreMode.replace,
  domains: const <RstarBackupDomain>[RstarBackupDomain.ledger],
  photosMode: RstarBackupPhotosMode.embedded,
  photoScope: RstarPhotoScope.detailsAndAvatars,
  photoManifestVersion: 0,
  photoKeySetSha256: '',
  deviceName: null,
  installId: null,
  externalStagingDir: null,
  domainSelectionSupported: false,
  externalPhotoManifestRequired: false,
);

class _FakeCloudApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};
  int inspectCalls = 0;
  int commitCalls = 0;
  int cancelCalls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configs[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    if (name == #crateApiInspectRstarBackup) {
      inspectCalls++;
      return Future<RstarRestorePreviewDto>.value(_preview());
    }
    if (name == #crateApiCancelRstarRestore) {
      cancelCalls++;
      return Future<void>.value();
    }
    if (name == #crateApiCommitRstarRestore) {
      commitCalls++;
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiReloadSubscriptions) {
      return Future<SubscriptionsReloadDto>.value(
        SubscriptionsReloadDto(
          snapshotVersion: BigInt.one,
          packCount: 0,
          watch: const <String>[],
          notice: const <String>[],
          ocr: const <String>[],
          warnings: const <String>[],
        ),
      );
    }
    if (name == #crateApiOpenDb) {
      return Future<AppInfo>.value(_appInfo);
    }
    return super.noSuchMethod(invocation);
  }
}

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 40 && !done(); i++) {
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 15));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;

  setUpAll(() async {
    installGenerousStorageFreeBytes();
    root = await Directory.systemTemp.createTemp('rstar-cloud-confirm-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, (call) async {
          switch (call.method) {
            case 'getTemporaryDirectory':
            case 'getExternalStorageDirectory':
            case 'getApplicationSupportDirectory':
              return root.path;
          }
          return null;
        });
  });

  tearDownAll(() async {
    removeStorageFreeBytesMock();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() {
    // 重置 Alipan token 串行尾链，避免跨 testWidgets fake-async 区域挂起。
    AlipanClient.resetAuthDebugForTest();
    installGenerousStorageFreeBytes();
    useNetworkGateForTest();
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    resetInflightForTest();
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    RustLib.dispose();
  });

  Future<void> pumpCloudPage(
    WidgetTester tester,
    _FakeCloudApi api, {
    required List<AlipanFile> files,
    required Future<void> Function(
      String fileId,
      String destPath, {
      int? expectedSize,
    })
    download,
  }) async {
    RustLib.initMock(api: api);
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
          loadCloud: () async => CloudSummary(connected: true, files: files),
          downloadCloud: download,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> expectCloudRestoreInsufficient(
    WidgetTester tester,
    int? freeBytes,
  ) async {
    _tallSurface(tester);
    installStorageFreeBytes(freeBytes);
    final api = _FakeCloudApi();
    var downloads = 0;
    await pumpCloudPage(
      tester,
      api,
      files: <AlipanFile>[
        AlipanFile(
          fileId: 'rstar-1',
          name: 'rstar-20260101-000000.rstar',
          size: 4096,
          createdAt: '',
        ),
      ],
      download: (fileId, destPath, {expectedSize}) async {
        downloads++;
      },
    );

    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    final zh = const RstarStringsZh();
    await _drive(
      tester,
      () => find
          .textContaining(zh.storageSpaceInsufficient)
          .evaluate()
          .isNotEmpty,
    );

    expect(downloads, 0, reason: 'free=$freeBytes');
    expect(api.inspectCalls, 0, reason: 'free=$freeBytes');
    expect(
      find.textContaining(zh.storageSpaceInsufficient),
      findsOneWidget,
      reason: 'free=$freeBytes',
    );
  }

  testWidgets('云端 .rstar 恢复空间不足（低空闲）：不下载并提示本地化空间不足文案', (tester) async {
    await expectCloudRestoreInsufficient(tester, 10);
  });

  testWidgets('云端 .rstar 恢复空间查询失败（null）：不下载并提示本地化空间不足文案', (tester) async {
    await expectCloudRestoreInsufficient(tester, null);
  });

  testWidgets('云端 .rstar 只弹一次规则感知确认，不出现通用预确认', (tester) async {
    _tallSurface(tester);
    final api = _FakeCloudApi();
    final downloaded = <String>[];
    await pumpCloudPage(
      tester,
      api,
      files: <AlipanFile>[
        AlipanFile(
          fileId: 'rstar-1',
          name: 'rstar-20260101-000000.rstar',
          size: 4,
          createdAt: '',
        ),
      ],
      download: (fileId, destPath, {expectedSize}) async {
        downloaded.add(destPath);
        File(destPath).writeAsBytesSync(<int>[1, 2, 3, 4]);
      },
    );

    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find
          .text(const RstarStringsZh().rstarPreviewTitle)
          .evaluate()
          .isNotEmpty,
    );

    final zh = const RstarStringsZh();
    expect(api.inspectCalls, 1);
    expect(find.text(zh.rstarPreviewTitle), findsOneWidget);
    expect(find.text(zh.rstarRestoreConfirmWithRules), findsOneWidget);
    expect(find.text(zh.backupRestoreConfirm), findsNothing);
    expect(find.textContaining('规则与订阅也会一起恢复'), findsOneWidget);
    expect(downloaded, hasLength(1));
  });

  testWidgets('云端 .rstar 预览取消：取消票据并删除临时副本', (tester) async {
    _tallSurface(tester);
    final api = _FakeCloudApi();
    String? dest;
    await pumpCloudPage(
      tester,
      api,
      files: <AlipanFile>[
        AlipanFile(
          fileId: 'rstar-1',
          name: 'rstar-20260101-000000.rstar',
          size: 4,
          createdAt: '',
        ),
      ],
      download: (fileId, destPath, {expectedSize}) async {
        dest = destPath;
        File(destPath).writeAsBytesSync(<int>[1, 2, 3, 4]);
      },
    );

    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find
          .text(const RstarStringsZh().rstarPreviewTitle)
          .evaluate()
          .isNotEmpty,
    );
    expect(dest, isNotNull);
    expect(File(dest!).existsSync(), isTrue);

    await tester.tap(
      find.widgetWithText(TextButton, const RstarStringsZh().cancel),
    );
    await _drive(tester, () => !File(dest!).existsSync());

    expect(api.cancelCalls, 1);
    expect(api.commitCalls, 0);
    expect(File(dest!).existsSync(), isFalse);
    expect(find.text(const RstarStringsZh().rstarPreviewTitle), findsNothing);
  });

  testWidgets('云端 .rstar 下载失败：提示失败并清理临时副本', (tester) async {
    _tallSurface(tester);
    final api = _FakeCloudApi();
    String? dest;
    await pumpCloudPage(
      tester,
      api,
      files: <AlipanFile>[
        AlipanFile(
          fileId: 'rstar-1',
          name: 'rstar-20260101-000000.rstar',
          size: 4,
          createdAt: '',
        ),
      ],
      download: (fileId, destPath, {expectedSize}) async {
        dest = destPath;
        File(destPath).writeAsBytesSync(<int>[1, 2, 3, 4]);
        throw const BridgeError(message: 'network');
      },
    );

    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () =>
          dest != null &&
          !File(dest!).existsSync() &&
          find
              .textContaining(const RstarStringsZh().backupRestoreFailed)
              .evaluate()
              .isNotEmpty,
    );

    expect(api.inspectCalls, 0);
    expect(find.text(const RstarStringsZh().rstarPreviewTitle), findsNothing);
    expect(
      find.textContaining(const RstarStringsZh().backupRestoreFailed),
      findsOneWidget,
    );
    expect(dest, isNotNull);
    expect(File(dest!).existsSync(), isFalse);
  });

  testWidgets('云端 .db 仍保留通用预确认，取消不发下载请求', (tester) async {
    _tallSurface(tester);
    final api = _FakeCloudApi();
    var downloads = 0;
    await pumpCloudPage(
      tester,
      api,
      files: <AlipanFile>[
        AlipanFile(
          fileId: 'db-1',
          name: 'rstar-20260101-000000.db',
          size: 4,
          createdAt: '',
        ),
      ],
      download: (fileId, destPath, {expectedSize}) async {
        downloads++;
      },
    );

    await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
    await _drive(
      tester,
      () => find
          .text(const RstarStringsZh().backupCloudRestore)
          .evaluate()
          .isNotEmpty,
    );

    expect(
      find.textContaining(const RstarStringsZh().backupRestoreConfirm),
      findsOneWidget,
    );
    expect(downloads, 0);

    await tester.tap(
      find.widgetWithText(TextButton, const RstarStringsZh().cancel),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(downloads, 0);
  });
}
