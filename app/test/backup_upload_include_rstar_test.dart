// 云上传统一管线（B1b1）：临时目录现打 v5 `external_sync` `.rstar` 上传到云端 `v5/`，
// 已存口令加密 / 无口令须已确认 ack 才明文，读取失败直接失败不降明文；不生成 `.db`、
// 不依赖本地备份目录与 `cloud_include_bundle` 开关；临时目录始终清理。
//
// 网络层用 fake transport、configs/备份生成用 RustLib mock、目录用
// path_provider 方法通道指向临时根：不联网、不碰生产默认路径。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/backup_quick_sync.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/cloud/webdav_backend.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/pages/widgets/upload_settings_card.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';
import 'support/webdav_fixture_server.dart';
import 'support/webdav_test_certs.dart';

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
    this.throwOnGet = false,
  });

  BackupPasswordStatus statusValue;
  String? password;
  bool throwOnStatus;
  bool throwOnGet;

  @override
  Future<BackupPasswordStatus> status() async {
    if (throwOnStatus) throw StateError('keystore unavailable');
    return statusValue;
  }

  @override
  Future<String?> getPassword() async {
    if (throwOnGet) throw StateError('keystore read failed');
    return password;
  }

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

class _FakeSecrets implements SecureSecretStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<SecureSecretStatus> status(String slot) async =>
      SecureSecretStatus(has: values.containsKey(slot));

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

String _uploadNameFor(_FakeConfigApi api) => buildRstarBackupFileName(
  deviceName: 'Test-Phone',
  installId: 'a1b2',
  nowMs: api.rstarCalls.single.nowMs,
  auto: false,
);

WebDavCredentials _webdavCredentialsFor(WebDavFixtureServer server) =>
    WebDavCredentials(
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

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.values);

  final Map<String, String> values;
  final List<
    ({
      String dir,
      String? password,
      String appVersion,
      RstarBackupPhotosMode photosMode,
      int nowMs,
      String? deviceName,
      String? installId,
    })
  >
  rstarCalls =
      <
        ({
          String dir,
          String? password,
          String appVersion,
          RstarBackupPhotosMode photosMode,
          int nowMs,
          String? deviceName,
          String? installId,
        })
      >[];
  final List<RstarBackupPhotosMode> estimateCalls = <RstarBackupPhotosMode>[];
  int legacyRstarCalls = 0;
  int createBackupCalls = 0;
  void Function()? onCreateRstarBackupV5;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiEstimateRstarBackup ||
        name == #crateApiEstimateRstarBackupV5) {
      if (name == #crateApiEstimateRstarBackupV5) {
        estimateCalls.add(
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode,
        );
      }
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
      legacyRstarCalls++;
      throw StateError('云上传应走 createRstarBackupV5');
    }
    if (name == #crateApiCreateRstarBackupV5) {
      final dir = invocation.namedArguments[#dir] as String;
      final password = invocation.namedArguments[#password] as String?;
      final appVersion = invocation.namedArguments[#appVersion] as String;
      final photosMode =
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode;
      final nowMs = invocation.namedArguments[#nowMs] as int;
      final deviceName = invocation.namedArguments[#deviceName] as String?;
      final installId = invocation.namedArguments[#installId] as String?;
      rstarCalls.add((
        dir: dir,
        password: password,
        appVersion: appVersion,
        photosMode: photosMode,
        nowMs: nowMs,
        deviceName: deviceName,
        installId: installId,
      ));
      onCreateRstarBackupV5?.call();
      final path = '$dir/$_tempRstarName';
      return File(path)
          .writeAsBytes(<int>[1, 2, 3, 4], flush: true)
          .then(
            (_) => RstarBackupV5Dto(
              path: path,
              name: _tempRstarName,
              sizeBytes: 4,
              createdMs: nowMs,
              photoCount: 0,
              encrypted: password != null,
              formatVersion: 5,
              ruleOverrideIncluded: true,
              ruleSubscriptionCount: 0,
              photosMode: photosMode,
              photoScope: RstarPhotoScope.detailsOnly,
              domains: const <RstarBackupDomain>[
                RstarBackupDomain.ledger,
                RstarBackupDomain.settings,
                RstarBackupDomain.rules,
              ],
              settingsIncluded: true,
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
  String? failMetaContains;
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
        if (name == kAlipanV5FolderName && parent == 'folder') {
          v5Exists = true;
        }
        return _folder('id-$name', name);
      }
      if (failCreate) {
        throw AlipanException('上传失败', statusCode: 500);
      }
      final failMeta = failMetaContains;
      if (failMeta != null && name.contains(failMeta)) {
        throw AlipanException('meta 写入失败', statusCode: 500);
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
  late SecureSecretStore previousSecrets;
  late _FakeSecrets secrets;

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
      kBackupDeviceNameKey: 'Test Phone',
      kBackupInstallIdKey: 'a1b2',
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
    secrets = _FakeSecrets();
    previousSecrets = SecureSecrets.replaceForTest(secrets);
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '2.5.1',
      versionCode: 20501,
      packageName: 'com.rstar.app',
    );
  });

  tearDown(() {
    BackupService.debugStorageFreeBytes = null;
    BackupService.debugAppVersion = null;
    BackupPasswords.replaceForTest(previousStore);
    SecureSecrets.replaceForTest(previousSecrets);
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

  test('已存口令：临时 v5 external_sync 加密生成并只上传到 v5，无 .db、临时目录已清理', () async {
    final outcome = await BackupService.uploadLatest();
    final expectedName = _uploadNameFor(api);

    expect(outcome.rstarName, expectedName);
    expect(api.createBackupCalls, 0);
    expect(api.legacyRstarCalls, 0);
    expect(api.rstarCalls, hasLength(1));
    expect(api.rstarCalls.single.password, 'password123');
    expect(api.rstarCalls.single.dir, isNot(startsWith(backupDir.path)));
    expect(
      api.rstarCalls.single.photosMode,
      RstarBackupPhotosMode.externalSync,
    );
    expect(api.rstarCalls.single.appVersion, '2.5.1');
    expect(api.rstarCalls.single.nowMs, greaterThan(0));
    expect(api.rstarCalls.single.deviceName, 'Test-Phone');
    expect(api.rstarCalls.single.installId, 'a1b2');
    expect(api.estimateCalls, <RstarBackupPhotosMode>[
      RstarBackupPhotosMode.externalSync,
    ]);
    expect(
      transport.created.where((n) => n.endsWith('.rstar')).toList(),
      <String>[expectedName],
    );
    expect(
      transport.fileCreates
          .where((c) => c.name.endsWith('.rstar'))
          .single
          .parent,
      'v5-folder',
    );
    expect(transport.created.where((n) => n.endsWith('.db')), isEmpty);
    expect(leftoverUploadDirs(), isEmpty);
    expect(configs[kAlipanLastUploadNameKey], expectedName);
    expect(configs[kAlipanLastUploadMsKey], isNotEmpty);
  });

  test('无已存口令且未确认 ack：拒绝上传，不生成包不发请求', () async {
    BackupPasswords.replaceForTest(
      _FakePasswordStore(statusValue: const BackupPasswordStatus(has: false)),
    );

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'cloud_plain_upload_ack_required',
        ),
      ),
    );
    expect(api.rstarCalls, isEmpty);
    expect(api.estimateCalls, isEmpty);
    expect(transport.created, isEmpty);
    expect(transport.fileCreates, isEmpty);
    expect(configs.containsKey(kAlipanLastUploadMsKey), isFalse);
    expect(configs.containsKey(kAlipanLastUploadNameKey), isFalse);
    expect(leftoverUploadDirs(), isEmpty);
  });

  test('无已存口令但已持久化 ack：上传明文 v5 external_sync（password=null）', () async {
    BackupPasswords.replaceForTest(
      _FakePasswordStore(statusValue: const BackupPasswordStatus(has: false)),
    );
    configs[kCloudPlainUploadAckKey] = '1';

    final outcome = await BackupService.uploadLatest();
    final expectedName = _uploadNameFor(api);

    expect(outcome.rstarName, expectedName);
    expect(api.rstarCalls.single.password, isNull);
    expect(
      api.rstarCalls.single.photosMode,
      RstarBackupPhotosMode.externalSync,
    );
    expect(api.rstarCalls.single.appVersion, '2.5.1');
    expect(api.rstarCalls.single.deviceName, 'Test-Phone');
    expect(api.rstarCalls.single.installId, 'a1b2');
    expect(api.estimateCalls, <RstarBackupPhotosMode>[
      RstarBackupPhotosMode.externalSync,
    ]);
    expect(
      transport.created.where((n) => n.endsWith('.rstar')).toList(),
      <String>[expectedName],
    );
    expect(
      transport.fileCreates
          .where((c) => c.name.endsWith('.rstar'))
          .single
          .parent,
      'v5-folder',
    );
    expect(leftoverUploadDirs(), isEmpty);
  });

  test('口令子系统异常：直接失败不降明文', () async {
    BackupPasswords.replaceForTest(_FakePasswordStore(throwOnStatus: true));

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'backup_password_unavailable',
        ),
      ),
    );
    expect(api.rstarCalls, isEmpty);
    expect(transport.created, isEmpty);
    expect(leftoverUploadDirs(), isEmpty);
  });

  test('已设置口令但读取返回空：失败不降明文', () async {
    BackupPasswords.replaceForTest(_FakePasswordStore(password: ''));

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'backup_password_unavailable',
        ),
      ),
    );
    expect(api.rstarCalls, isEmpty);
    expect(transport.created, isEmpty);
  });

  test('口令读取抛异常：失败不降明文', () async {
    BackupPasswords.replaceForTest(_FakePasswordStore(throwOnGet: true));

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'backup_password_unavailable',
        ),
      ),
    );
    expect(api.rstarCalls, isEmpty);
    expect(transport.created, isEmpty);
  });

  test('忽略 include_bundle 开关与本地备份目录：只上传临时 .rstar', () async {
    final localName = 'rstar-20250101-000000.rstar';
    await File('${backupDir.path}/$localName').writeAsBytes(<int>[9]);
    configs[kCloudIncludeBundleKey] = '1';

    final outcome = await BackupService.uploadLatest();
    final expectedName = _uploadNameFor(api);

    expect(outcome.rstarName, expectedName);
    expect(api.rstarCalls, hasLength(1));
    expect(api.rstarCalls.single.dir, isNot(startsWith(backupDir.path)));
    expect(
      transport.created.where((n) => n.endsWith('.rstar')).toList(),
      <String>[expectedName],
    );
    expect(transport.created, isNot(contains(localName)));
    expect(File('${backupDir.path}/$localName').existsSync(), isTrue);
  });

  test('v5 目录不存在：上传前自动创建 v5 目录再上传', () async {
    transport.v5Exists = false;

    final outcome = await BackupService.uploadLatest();
    final expectedName = _uploadNameFor(api);

    expect(outcome.rstarName, expectedName);
    final v5Folders = transport.folderCreates
        .where((c) => c.name == kAlipanV5FolderName)
        .toList();
    expect(v5Folders, hasLength(1));
    expect(v5Folders.single.parent, 'folder');
    expect(
      transport.fileCreates
          .where((c) => c.name.endsWith('.rstar'))
          .single
          .parent,
      'id-$kAlipanV5FolderName',
    );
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

  test('上传期间写库递增：recordUploaded 保留打包前 dirty_seq，下次评估需再上传', () async {
    configs[kBackupDbDirtySeqKey] = '5';
    api.onCreateRstarBackupV5 = () {
      configs[kBackupDbDirtySeqKey] = '6';
    };

    await BackupService.uploadLatest();

    final synced = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetAlipan,
    );
    expect(synced, isNotNull);
    expect(synced!.dirtySeq, 5);
    final decision = BackupQuickSync.evaluate(
      remoteFiles: <CloudFile>[
        CloudFile(
          fileId: synced.name,
          name: synced.name,
          size: 4,
          etag: synced.etag,
        ),
      ],
      lastSynced: synced,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
      metaSha256ByName: <String, String>{synced.name: synced.sha256},
    );
    expect(decision.action, QuickSyncAction.uploadLocal);
  });

  test('WebDAV 上传期间写库递增：recordUploaded 保留打包前 dirty_seq 并需再上传', () async {
    final server = await WebDavFixtureServer.start();
    addTearDown(server.close);
    HttpOverrides.global = null;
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
    secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
      credentials.toJson(),
    );
    configs[kBackupDbDirtySeqKey] = '5';
    api.onCreateRstarBackupV5 = () {
      configs[kBackupDbDirtySeqKey] = '6';
    };

    await BackupService.uploadLatestWebDav();

    final synced = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetWebDav,
    );
    expect(synced, isNotNull);
    expect(synced!.dirtySeq, 5);
    final decision = BackupQuickSync.evaluate(
      remoteFiles: <CloudFile>[
        CloudFile(
          fileId: synced.name,
          name: synced.name,
          size: 4,
          etag: synced.etag,
        ),
      ],
      lastSynced: synced,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
      metaSha256ByName: <String, String>{synced.name: synced.sha256},
    );
    expect(decision.action, QuickSyncAction.uploadLocal);
  });

  test('meta 写失败 best-effort：上传仍成功，last_upload 与游标仍刷新', () async {
    transport.failMetaContains = '.meta.json';
    final outcome = await BackupService.uploadLatest();
    final expectedName = _uploadNameFor(api);
    expect(outcome.rstarName, expectedName);
    expect(configs[kAlipanLastUploadMsKey], isNotEmpty);
    expect(configs[kAlipanLastUploadNameKey], outcome.rstarName);
    final synced = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetAlipan,
    );
    expect(synced, isNotNull);
    expect(synced!.name, outcome.rstarName);
    expect(synced.sha256, isEmpty, reason: 'meta 未落盘时不得把远端不可读的摘要写入游标');
    expect(transport.created, contains(outcome.rstarName));
    expect(leftoverUploadDirs(), isEmpty);
    final decision = BackupQuickSync.evaluate(
      remoteFiles: <CloudFile>[
        CloudFile(fileId: 'cloud-rstar-1', name: outcome.rstarName, size: 1),
      ],
      lastSynced: synced,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
    );
    expect(decision.action, QuickSyncAction.upToDate);
    expect(decision.needsUserChoice, isFalse);
    expect(decision.shouldUploadLocal, isFalse);
  });

  test('WebDAV meta 写失败 best-effort：上传仍成功且游标刷新', () async {
    final server = await WebDavFixtureServer.start();
    addTearDown(server.close);
    HttpOverrides.global = null;
    server.failV5MetaWrites = true;
    secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
      _webdavCredentialsFor(server).toJson(),
    );

    final outcome = await BackupService.uploadLatestWebDav();

    expect(outcome.rstarName, endsWith('.rstar'));
    final synced = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetWebDav,
    );
    expect(synced, isNotNull);
    expect(synced!.name, outcome.rstarName);
    expect(synced.sha256, isEmpty, reason: 'meta 未落盘时不得把远端不可读的摘要写入游标');
    expect(synced.etag, isNotEmpty);
    expect(
      server.files.keys.any((k) => k.endsWith('/v5/${outcome.rstarName}')),
      isTrue,
    );
    expect(
      server.files.keys.any((k) => k.contains('/v5/meta/')),
      isFalse,
      reason: '注入 meta PUT 500 后不应落盘 meta',
    );
    final backend = WebDavBackend.fromCredentials(
      _webdavCredentialsFor(server),
    );
    final remoteFiles = await backend.listV5BackupFiles();
    final decision = BackupQuickSync.evaluate(
      remoteFiles: remoteFiles,
      lastSynced: synced,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
    );
    expect(decision.action, QuickSyncAction.upToDate);
    expect(decision.needsUserChoice, isFalse);
    expect(decision.shouldUploadLocal, isFalse);
  });

  test('uploadLatestWebDav 独立防重入：并发调用仅一次上传，完成后释放锁', () async {
    final server = await WebDavFixtureServer.start();
    addTearDown(server.close);
    HttpOverrides.global = null;
    secrets.values[SecureSecretSlots.webdavCred] = jsonEncode(
      _webdavCredentialsFor(server).toJson(),
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    var blocked = false;
    server.beforePut = (request) async {
      if (!blocked && request.appPath.contains('.rstar.part-')) {
        blocked = true;
        entered.complete();
        await release.future;
      }
    };

    final first = BackupService.uploadLatestWebDav();
    await entered.future;
    expect(BackupService.isWebDavUploading, isTrue);
    expect(BackupService.isUploading, isFalse, reason: 'WebDAV 上传锁独立于阿里云盘上传锁');
    final second = BackupService.uploadLatestWebDav();
    await expectLater(
      second,
      throwsA(
        isA<WebDavException>().having(
          (e) => e.code,
          'code',
          kWebDavErrConflict,
        ),
      ),
    );
    expect(api.rstarCalls, hasLength(1), reason: '第二次调用不得重复打包上传');

    release.complete();
    final outcome = await first;
    expect(outcome.rstarName, endsWith('.rstar'));
    expect(BackupService.isWebDavUploading, isFalse);
    expect(server.files.keys.where((k) => k.endsWith('.rstar')), hasLength(1));

    // 锁释放后可再次上传；同秒同名冲突自动追号，不覆盖已有包。
    await BackupService.uploadLatestWebDav();
    expect(api.rstarCalls, hasLength(2));
    expect(server.files.keys.where((k) => k.endsWith('.rstar')), hasLength(2));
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
