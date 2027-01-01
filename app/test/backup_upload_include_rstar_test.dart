// 云上传统一管线（B1b1）：临时目录现打 `.rstar` 上传到云端 `v5/`，
// 已存口令加密 / 无口令或读取失败按明文；不生成 `.db`、不依赖本地备份目录与
// `cloud_include_bundle` 开关；临时目录始终清理。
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
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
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

const String _tempRstarName = 'rstar-20260101-000000.rstar';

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

class _FakePasswordStore implements BackupPasswordStore {
  _FakePasswordStore({
    this.statusValue = const BackupPasswordStatus(has: true),
    this.password = 'password123',
    this.throwOnStatus = false,
  });

  BackupPasswordStatus statusValue;
  String? password;
  bool throwOnStatus;

  @override
  Future<BackupPasswordStatus> status() async {
    if (throwOnStatus) throw StateError('keystore unavailable');
    return statusValue;
  }

  @override
  Future<String?> getPassword() async => password;

  @override
  Future<bool> setPassword(String value) async {
    password = value;
    statusValue = const BackupPasswordStatus(has: true);
    return true;
  }

  @override
  Future<bool> clearPassword() async {
    password = null;
    statusValue = const BackupPasswordStatus(has: false);
    return true;
  }
}

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.values);

  final Map<String, String> values;
  final List<({String dir, String? password})> rstarCalls =
      <({String dir, String? password})>[];
  int createBackupCalls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiEstimateRstarBackup) {
      return Future<RstarBackupEstimateDto>.value(
        const RstarBackupEstimateDto(
          dbBytes: 1,
          photoBytes: 0,
          rulesBytes: 0,
          photoCount: 0,
          estimatedPackageBytes: 1,
          scratchBytes: 0,
          requiredFreeBytes: 1,
        ),
      );
    }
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
      createBackupCalls++;
      throw StateError('云上传不应生成 .db 快照');
    }
    if (name == #crateApiCreateRstarBackup) {
      final dir = invocation.namedArguments[#dir] as String;
      final password = invocation.namedArguments[#password] as String?;
      rstarCalls.add((dir: dir, password: password));
      final path = '$dir/$_tempRstarName';
      return File(path)
          .writeAsBytes(<int>[1, 2, 3, 4], flush: true)
          .then(
            (_) => RstarBackupDto(
              path: path,
              name: _tempRstarName,
              sizeBytes: 4,
              createdMs: 0,
              photoCount: 0,
              encrypted: password != null,
              formatVersion: password != null ? 3 : 4,
              ruleOverrideIncluded: true,
              ruleSubscriptionCount: 0,
            ),
          );
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeTransport implements AlipanTransport {
  bool v5Exists = true;
  bool failCreate = false;
  final List<String> created = <String>[];
  final List<({String name, String parent})> fileCreates =
      <({String name, String parent})>[];
  final List<({String name, String parent})> folderCreates =
      <({String name, String parent})>[];

  Map<String, dynamic> _folder(String id, String name) => <String, dynamic>{
    'file_id': id,
    'name': name,
    'type': 'folder',
    'size': 0,
    'created_at': '',
  };

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
        return _folder('folder', kAlipanFolderName);
      }
      if (filePath == kAlipanV5FolderPath) {
        if (!v5Exists) {
          throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
        }
        return _folder('v5-folder', kAlipanV5FolderName);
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
      final parent = '${body['parent_file_id']}';
      if ('${body['type']}' == 'folder') {
        folderCreates.add((name: name, parent: parent));
        return _folder('id-$name', name);
      }
      if (failCreate) {
        throw AlipanException('上传失败', statusCode: 500);
      }
      created.add(name);
      fileCreates.add((name: name, parent: parent));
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
  late BackupPasswordStore previousStore;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-upload-v5-');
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
    for (final entry in root.listSync()) {
      try {
        entry.deleteSync(recursive: true);
      } catch (_) {}
    }
    backupDir = Directory('${root.path}/$kBackupDirName');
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
    previousStore = BackupPasswords.replaceForTest(_FakePasswordStore());
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
  });

  tearDown(() {
    BackupService.debugStorageFreeBytes = null;
    BackupPasswords.replaceForTest(previousStore);
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  List<String> leftoverUploadDirs() => root
      .listSync()
      .whereType<Directory>()
      .map((d) => d.path)
      .where(
        (p) => p.split(Platform.pathSeparator).last.startsWith('rstar-upload-'),
      )
      .toList();

  test('已存口令：临时 .rstar 加密生成并只上传到 v5，无 .db、临时目录已清理', () async {
    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, _tempRstarName);
    expect(api.createBackupCalls, 0);
    expect(api.rstarCalls, hasLength(1));
    expect(api.rstarCalls.single.password, 'password123');
    expect(api.rstarCalls.single.dir, isNot(startsWith(backupDir.path)));
    expect(transport.created, <String>[_tempRstarName]);
    expect(transport.fileCreates.single.parent, 'v5-folder');
    expect(transport.created.where((n) => n.endsWith('.db')), isEmpty);
    expect(leftoverUploadDirs(), isEmpty);
    expect(configs[kAlipanLastUploadNameKey], _tempRstarName);
    expect(configs[kAlipanLastUploadMsKey], isNotEmpty);
  });

  test('无已存口令：按 B1 过渡上传明文 .rstar（password=null）', () async {
    BackupPasswords.replaceForTest(
      _FakePasswordStore(statusValue: const BackupPasswordStatus(has: false)),
    );

    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, _tempRstarName);
    expect(api.rstarCalls.single.password, isNull);
    expect(transport.created, <String>[_tempRstarName]);
    expect(transport.fileCreates.single.parent, 'v5-folder');
    expect(leftoverUploadDirs(), isEmpty);
  });

  test('口令子系统异常：不阻断上传，降级明文 .rstar', () async {
    BackupPasswords.replaceForTest(_FakePasswordStore(throwOnStatus: true));

    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, _tempRstarName);
    expect(api.rstarCalls.single.password, isNull);
    expect(transport.created, <String>[_tempRstarName]);
  });

  test('口令读取返回空：按无口令明文上传', () async {
    BackupPasswords.replaceForTest(_FakePasswordStore(password: ''));

    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, _tempRstarName);
    expect(api.rstarCalls.single.password, isNull);
  });

  test('忽略 include_bundle 开关与本地备份目录：只上传临时 .rstar', () async {
    final localName = 'rstar-20250101-000000.rstar';
    await File('${backupDir.path}/$localName').writeAsBytes(<int>[9]);
    configs[kCloudIncludeBundleKey] = '1';

    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, _tempRstarName);
    expect(api.rstarCalls, hasLength(1));
    expect(api.rstarCalls.single.dir, isNot(startsWith(backupDir.path)));
    expect(transport.created, <String>[_tempRstarName]);
    expect(transport.created, isNot(contains(localName)));
    expect(File('${backupDir.path}/$localName').existsSync(), isTrue);
  });

  test('v5 目录不存在：上传前自动创建 v5 目录再上传', () async {
    transport.v5Exists = false;

    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, _tempRstarName);
    expect(transport.folderCreates, hasLength(1));
    expect(transport.folderCreates.single.name, kAlipanV5FolderName);
    expect(transport.folderCreates.single.parent, 'folder');
    expect(transport.fileCreates.single.parent, 'id-$kAlipanV5FolderName');
  });

  test('上传失败：不写成功时间/文件名，临时目录仍清理', () async {
    transport.failCreate = true;

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(isA<AlipanException>()),
    );

    expect(configs.containsKey(kAlipanLastUploadMsKey), isFalse);
    expect(configs.containsKey(kAlipanLastUploadNameKey), isFalse);
    expect(configs.containsKey(kAlipanLastErrorKey), isFalse);
    expect(leftoverUploadDirs(), isEmpty);
  });

  test('uploadLatest 空间不足：写包/建临时目录/上传前失败', () async {
    BackupService.debugStorageFreeBytes = (_) async => 0;

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(isA<InsufficientStorageException>()),
    );

    expect(api.rstarCalls, isEmpty);
    expect(transport.created, isEmpty);
    expect(transport.fileCreates, isEmpty);
    expect(leftoverUploadDirs(), isEmpty);
    expect(configs.containsKey(kAlipanLastUploadMsKey), isFalse);
    expect(configs.containsKey(kAlipanLastUploadNameKey), isFalse);
    expect(configs[kAlipanLastAttemptMsKey], isNotNull);
  });

  testWidgets('云盘页不再渲染已下线的包含加密包开关与旧提示', (tester) async {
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

    expect(find.byKey(const Key('cloud-include-bundle')), findsNothing);
    expect(configs.containsKey(kCloudIncludeBundleKey), isFalse);
    final s = RstarStrings.fromTag('zh');
    expect(find.text(s.cloudIncludeBundleSkip), findsNothing);
    expect(find.text(s.cloudKeepSplitHint), findsNothing);
  });

  group('上传设置卡隐藏已下线的包含加密包/旧分池提示', () {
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

    testWidgets('无密码/有密码都不再展示开关、旧分池提示与最新加密包时间', (tester) async {
      final s = RstarStrings.fromTag('zh');
      await tester.pumpWidget(
        host(card(hasPassword: false, includeBundle: false, enabled: true)),
      );
      expect(find.byKey(const Key('cloud-include-bundle')), findsNothing);
      expect(find.text(s.cloudIncludeBundleSkip), findsNothing);
      expect(find.text(s.cloudKeepSplitHint), findsNothing);
      expect(find.text(s.backupCloudAutoHint), findsOneWidget);

      await tester.pumpWidget(
        host(
          card(
            hasPassword: true,
            includeBundle: true,
            enabled: true,
            latestBundleMs: 1764000000000,
          ),
        ),
      );
      expect(find.byKey(const Key('cloud-include-bundle')), findsNothing);
      expect(find.textContaining(s.cloudLatestBundleAt('')), findsNothing);
      expect(find.text(s.cloudKeepSplitHint), findsNothing);
    });

    testWidgets('保留自动上传/节奏/保留操作', (tester) async {
      var auto = false;
      var toggled = false;
      await tester.pumpWidget(
        host(
          UploadSettingsCard(
            auto: true,
            uploadMode: 'daily',
            keep: 5,
            includeBundle: false,
            hasPassword: true,
            latestBundleMs: 0,
            enabled: true,
            onAutoChanged: (value) => auto = value,
            onPickUploadMode: () {},
            onPickKeep: () {},
            onIncludeBundleChanged: (value) => toggled = value,
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('cloud-auto-upload')));
      await tester.pump();
      expect(auto, isFalse);
      expect(toggled, isFalse);
      expect(find.byKey(const Key('cloud-include-bundle')), findsNothing);
    });
  });
}
