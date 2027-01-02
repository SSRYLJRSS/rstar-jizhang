// B4 云目标页与备份页首载回归：生产加载器在 initState 触发时不得因
// build 前读取 Localizations context 而误报加载失败；不联网、合成数据。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_coordinator.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

const _zh = RstarStringsZh();
const _platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');

class _FakeConfigApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      final value = invocation.namedArguments[#value] as String;
      configs[key] = value;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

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

class _Sync implements PhotoSyncController {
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

class _Restore implements PhotoRestoreController {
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

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 3200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    RustLib.initMock(api: _FakeConfigApi());
    AlipanClient.debugConfigs = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, (call) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, null);
    AlipanClient.resetAuthDebugForTest();
    BackupCoordinator.instance.resetForTest();
    RustLib.dispose();
  });

  testWidgets('CloudPage 首帧生产加载器成功加载，不报加载失败', (tester) async {
    _tall(tester);
    useNetworkGateForTest();
    await tester.pumpWidget(
      _app(
        CloudPage(
          photoSync: _Sync(),
          photoRestore: _Restore(),
          webdavStore: WebDavCredentialStore(store: _MemorySecretStore()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(_zh.backupCloudNotConfigured), findsOneWidget);
    expect(find.textContaining(_zh.loadFailed), findsNothing);
    expect(find.text(_zh.errGeneric), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('BackupPage 云摘要首帧生产加载器成功加载，不报云盘操作失败', (tester) async {
    _tall(tester);
    useNetworkGateForTest();
    await tester.pumpWidget(
      _app(
        BackupPage(
          loadSnapshot: () async => const BackupSnapshot(
            dir: '/tmp/b4-first-load',
            files: <BackupFileDto>[],
            auto: false,
            intervalHours: 24,
            keep: 10,
            lastMs: 0,
          ),
          photoSync: _Sync(),
          webdavStore: WebDavCredentialStore(store: _MemorySecretStore()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('backup-cloud-entry')),
      findsOneWidget,
    );
    expect(find.text(_zh.backupCloudNotConfigured), findsWidgets);
    expect(find.text(_zh.backupWebdavNotConfigured), findsWidgets);
    expect(find.textContaining(_zh.loadFailed), findsNothing);
    expect(find.textContaining(_zh.backupCloudFailed), findsNothing);
  });
}
