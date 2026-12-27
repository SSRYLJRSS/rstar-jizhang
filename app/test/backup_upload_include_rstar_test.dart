// 「包含加密备份包」开关对统一上传管线的作用：'1' 带最新加密 `.rstar`，
// '0' 只传 `.db` 快照。
//
// 网络层用 fake transport、configs/备份生成用 RustLib mock、目录用
// path_provider 方法通道指向临时根：不联网、不碰生产默认路径。
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/pages/widgets/upload_settings_card.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

const String _snapshotName = 'rstar-20260101-000000.db';
const String _bundleName = 'rstar-20260101-000000.rstar';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

CloudSnapshot _cloudSnap({
  bool includeBundle = false,
  bool hasPassword = true,
}) => CloudSnapshot(
  // 上传设置卡只在已连接时渲染；这里只测配置写入，云端列表留空。
  connected: true,
  files: const <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
  includeBundle: includeBundle,
  hasPassword: hasPassword,
);

/// 云盘页需要的同步控制器；本测试不涉及照片同步。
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

/// 云盘页需要的恢复控制器；本测试不涉及恢复。
class _FakeRestore implements PhotoRestoreController {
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

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.values);

  final Map<String, String> values;
  bool Function(String path)? encryptedFor;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(values[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      values[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    if (name == #crateApiCreateBackup) {
      final dir = invocation.namedArguments[#dir] as String;
      final path = '$dir/$_snapshotName';
      return File(path)
          .writeAsBytes(<int>[1, 2, 3, 4], flush: true)
          .then(
            (_) => BackupFileDto(
              path: path,
              name: _snapshotName,
              sizeBytes: 4,
              createdMs: 0,
              detailCount: 0,
              amountSumCents: 0,
              schemaVersion: 1,
              valid: true,
              legacy: false,
            ),
          );
    }
    if (name == #crateApiRstarPackageEncrypted) {
      final path = invocation.namedArguments[#path] as String;
      return Future<bool>.value(encryptedFor?.call(path) ?? true);
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeTransport implements AlipanTransport {
  final List<String> created = <String>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
        return <String, dynamic>{
          'file_id': 'folder',
          'name': kAlipanFolderName,
          'type': 'folder',
          'size': 0,
          'created_at': '',
        };
      }
      throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
    }
    if (path.endsWith('/openFile/list')) {
      return <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_marker': '',
      };
    }
    if (path.endsWith('/openFile/create')) {
      final name = '${body['name']}';
      created.add(name);
      return <String, dynamic>{
        'file_id': 'id-$name',
        'name': name,
        'size': body['size'],
        'rapid_upload': true,
      };
    }
    throw StateError('未处理的请求：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory backupDir;
  late Map<String, String> configs;
  late _FakeConfigApi api;
  late _FakeTransport transport;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-include-bundle-');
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() async {
    useNetworkGateForTest();
    // `BackupService` 缓存备份目录，所以根不变、只清空其内容。
    backupDir = Directory('${root.path}/$kBackupDirName');
    if (await backupDir.exists()) await backupDir.delete(recursive: true);
    await backupDir.create(recursive: true);
    configs = <String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
      kAlipanKeep: '5',
    };
    api = _FakeConfigApi(configs);
    RustLib.initMock(api: api);
    AlipanClient.debugConfigs = <String, String>{
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };
    transport = _FakeTransport();
    AlipanClient.debugTransport = transport;
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('开关为 1：带上最新加密 .rstar', () async {
    await File('${backupDir.path}/$_bundleName').writeAsBytes(<int>[9]);
    configs[kCloudIncludeBundleKey] = '1';

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, _bundleName);
    expect(transport.created, <String>[_snapshotName, _bundleName]);
  });

  test('开关为 0：只传 .db 快照，不碰加密包', () async {
    await File('${backupDir.path}/$_bundleName').writeAsBytes(<int>[9]);
    configs[kCloudIncludeBundleKey] = '0';

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, isNull);
    expect(transport.created, <String>[_snapshotName]);
    expect(transport.created.where((name) => name.endsWith('.rstar')), isEmpty);
  });

  test('键未写入：默认关闭，只传 .db 快照，不出现 .rstar', () async {
    await File('${backupDir.path}/$_bundleName').writeAsBytes(<int>[9]);
    // 不写 kCloudIncludeBundleKey：未写入必须按「关」处理。
    expect(configs.containsKey(kCloudIncludeBundleKey), isFalse);

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, isNull);
    expect(transport.created, <String>[_snapshotName]);
    expect(transport.created.where((name) => name.endsWith('.rstar')), isEmpty);
  });

  test('开关为 1：只自动上传加密 v3，不上传明文 v4', () async {
    final encName = 'rstar-enc-20260101-000000.rstar';
    final plainName = 'rstar-plain-20260102-000000.rstar';
    await File('${backupDir.path}/$encName').writeAsBytes(<int>[9]);
    await File('${backupDir.path}/$plainName').writeAsBytes(<int>[8]);
    configs[kCloudIncludeBundleKey] = '1';
    // 用路径区分加密态：plain 文件模拟 v4 明文。
    api.encryptedFor = (path) => !path.contains('plain');

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, encName);
    expect(transport.created, <String>[_snapshotName, encName]);
    expect(transport.created, isNot(contains(plainName)));
  });

  test('开关为 1 但只有明文 v4：不上传任何 .rstar', () async {
    final plainName = 'rstar-plain-20260102-000000.rstar';
    await File('${backupDir.path}/$plainName').writeAsBytes(<int>[8]);
    configs[kCloudIncludeBundleKey] = '1';
    api.encryptedFor = (_) => false;

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, isNull);
    expect(transport.created, <String>[_snapshotName]);
  });

  testWidgets('云盘页切换开关：写入配置 1，再切回 0', (tester) async {
    // 卡片在列表下段，默认视口未构建；放大视口让整页布局出来。
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _cloudSnap(),
          photoSync: _FakeSync(),
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final toggle = find.byKey(const Key('cloud-include-bundle'));
    expect(toggle, findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(configs[kCloudIncludeBundleKey], '1');

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(configs[kCloudIncludeBundleKey], '0');
  });

  group('上传设置卡「包含加密备份包」', () {
    UploadSettingsCard card({
      required bool hasPassword,
      required bool includeBundle,
      required bool enabled,
      int latestBundleMs = 0,
      ValueChanged<bool>? onInclude,
    }) => UploadSettingsCard(
      auto: false,
      uploadMode: kAlipanUploadInstant,
      keep: 5,
      includeBundle: includeBundle,
      hasPassword: hasPassword,
      latestBundleMs: latestBundleMs,
      enabled: enabled,
      onAutoChanged: (_) {},
      onPickUploadMode: () {},
      onPickKeep: () {},
      onIncludeBundleChanged: onInclude ?? (_) {},
    );

    Widget host(UploadSettingsCard card) =>
        _app(Scaffold(body: SingleChildScrollView(child: card)));

    testWidgets('无密码：明示没有加密包可上传，开关为关', (tester) async {
      // ADR-0070 要求无密码时「跳过并在 UI 明示」；可操作性由 enabled 决定
      // （见下一条），与是否有密码无直接关联。
      final s = RstarStrings.fromTag('zh');
      await tester.pumpWidget(
        host(card(hasPassword: false, includeBundle: false, enabled: true)),
      );

      expect(find.text(s.cloudIncludeBundleSkip), findsOneWidget);
      final sw = tester.widget<Switch>(
        find.byKey(const Key('cloud-include-bundle')),
      );
      expect(sw.value, isFalse);
    });

    testWidgets('有密码：开关可操作，展示最新加密包时间', (tester) async {
      final s = RstarStrings.fromTag('zh');
      var toggled = true;
      await tester.pumpWidget(
        host(
          card(
            hasPassword: true,
            includeBundle: true,
            enabled: true,
            latestBundleMs: 1764000000000,
            onInclude: (value) => toggled = value,
          ),
        ),
      );

      expect(find.text(s.cloudIncludeBundleSkip), findsNothing);
      expect(find.textContaining(s.cloudLatestBundleAt('')), findsOneWidget);
      final sw = tester.widget<Switch>(
        find.byKey(const Key('cloud-include-bundle')),
      );
      expect(sw.value, isTrue);
      expect(sw.onChanged, isNotNull);

      await tester.tap(find.byKey(const Key('cloud-include-bundle')));
      await tester.pump();
      expect(toggled, isFalse);
    });

    testWidgets('enabled=false：开关不可操作', (tester) async {
      await tester.pumpWidget(
        host(card(hasPassword: true, includeBundle: false, enabled: false)),
      );

      final sw = tester.widget<Switch>(
        find.byKey(const Key('cloud-include-bundle')),
      );
      expect(sw.onChanged, isNull);
    });
  });
}
