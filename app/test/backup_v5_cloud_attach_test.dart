// v5 云端 external_sync：候选估算含共享照片、下载到冻结 staging 布局并挂载、
// 云盘页 v5 配对恢复（attach 缺图二次确认）、无口令上传一次性明文确认与自动上传门禁。
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_coordinator.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/pages/backup_auto_settings_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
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

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

RstarRestorePreviewDto _externalPreview(
  String stagingDir, {
  String ticket = 'v5-ext',
}) => RstarRestorePreviewDto(
  ticket: ticket,
  sourceDigest: 'a' * 64,
  createdMs: 0,
  schemaVersion: 12,
  detailCount: 1,
  amountSumCents: 100,
  photoCount: 2,
  bookCount: 1,
  currentBookId: 1,
  targetExists: true,
  targetDetailCount: 1,
  targetBookCount: 1,
  warnings: const <String>[],
  encrypted: false,
  migrationRequired: false,
  targetDigest: 'b' * 64,
  formatVersion: 5,
  rulesInBackup: true,
  ruleOverridePresent: true,
  ruleSubscriptionCount: 0,
  rulesRestoreMode: RstarRulesRestoreMode.replace,
  domains: const <RstarBackupDomain>[
    RstarBackupDomain.ledger,
    RstarBackupDomain.settings,
    RstarBackupDomain.rules,
    RstarBackupDomain.photos,
  ],
  photosMode: RstarBackupPhotosMode.externalSync,
  photoScope: RstarPhotoScope.detailsOnly,
  photoManifestVersion: 2,
  photoKeySetSha256: 'c' * 64,
  deviceName: null,
  installId: null,
  externalStagingDir: stagingDir,
  domainSelectionSupported: true,
  externalPhotoManifestRequired: true,
);

class _CloudApi implements RustLibApi {
  _CloudApi(this.preview)
    : configs = <String, String>{
        kAlipanDriveId: 'drive',
        kAlipanFolderId: 'folder',
        kAlipanKeep: '5',
      };

  RstarRestorePreviewDto preview;
  final Map<String, String> configs;
  final List<
    ({
      List<RstarBackupDomain> domains,
      bool allowMissing,
      String? confirmToken,
      String ticket,
    })
  >
  commits =
      <
        ({
          List<RstarBackupDomain> domains,
          bool allowMissing,
          String? confirmToken,
          String ticket,
        })
      >[];
  final List<
    ({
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
          String? password,
          String appVersion,
          RstarBackupPhotosMode photosMode,
          int nowMs,
          String? deviceName,
          String? installId,
        })
      >[];
  final List<RstarBackupPhotosMode> estimateModes = <RstarBackupPhotosMode>[];
  List<String> externalKeys = <String>[];
  List<String> scanKeys = <String>[];
  Future<RstarV5RestoreCommitDto> Function(
    int attempt,
    List<RstarBackupDomain> domains,
    bool allowMissing,
    String? confirmToken,
  )?
  onCommit;
  int inspectCalls = 0;
  int cancelCalls = 0;
  int attachApiCalls = 0;
  int openDbCalls = 0;
  int externalKeyCalls = 0;
  int invalidateCalls = 0;
  int reloadSubscriptionsCalls = 0;
  String? lastPhotosDir;
  String? lastManifestPath;
  bool? lastAttachAllowMissing;
  bool? lastCancelThrow;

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
    if (name == #crateApiEstimateRstarBackupV5) {
      estimateModes.add(
        invocation.namedArguments[#photosMode] as RstarBackupPhotosMode,
      );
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
        password: password,
        appVersion: appVersion,
        photosMode: photosMode,
        nowMs: nowMs,
        deviceName: deviceName,
        installId: installId,
      ));
      const fileName = 'rstar-20260101-000000.rstar';
      final path = '$dir${Platform.pathSeparator}$fileName';
      return File(path)
          .writeAsBytes(<int>[1, 2, 3, 4])
          .then(
            (_) => RstarBackupV5Dto(
              path: path,
              name: fileName,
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
    if (name == #crateApiInspectRstarBackup) {
      inspectCalls++;
      return Future<RstarRestorePreviewDto>.value(preview);
    }
    if (name == #crateApiCancelRstarRestore) {
      cancelCalls++;
      if (lastCancelThrow == true) {
        return Future<void>.error(
          const BridgeError(message: 'rollback_incomplete: 保持票据'),
        );
      }
      return Future<void>.value();
    }
    if (name == #crateApiRstarExternalPhotoKeys) {
      externalKeyCalls++;
      return Future<List<String>>.value(externalKeys);
    }
    if (name == #crateApiAttachRstarExternalPhotos) {
      attachApiCalls++;
      lastPhotosDir = invocation.namedArguments[#photosDir] as String;
      lastManifestPath = invocation.namedArguments[#manifestPath] as String;
      lastAttachAllowMissing =
          invocation.namedArguments[#allowMissingPhotos] as bool;
      return Future<RstarExternalAttachDto>.value(
        const RstarExternalAttachDto(
          matchedCount: 1,
          missingPhotoKeys: <String>['book_1/expense%20photo.jpg'],
          photoKeySetSha256: 'keyset',
        ),
      );
    }
    if (name == #crateApiCommitRstarRestoreSelected) {
      final ticket = invocation.namedArguments[#ticket] as String;
      final domains = (invocation.namedArguments[#domains] as List)
          .cast<RstarBackupDomain>();
      final allowMissing =
          invocation.namedArguments[#allowMissingPhotos] as bool;
      final confirmToken = invocation.namedArguments[#confirmToken] as String?;
      commits.add((
        domains: domains,
        allowMissing: allowMissing,
        confirmToken: confirmToken,
        ticket: ticket,
      ));
      final handler = onCommit;
      if (handler != null) {
        return handler(commits.length, domains, allowMissing, confirmToken);
      }
      return Future<RstarV5RestoreCommitDto>.value(
        RstarV5RestoreCommitDto(
          appInfo: _appInfo,
          epoch: 5,
          atMs: 500,
          photosGeneration: 'gen-5',
          missingPhotoKeys: allowMissing
              ? const <String>['book_1/expense photo.jpg']
              : const <String>[],
          selectedDomains: domains,
        ),
      );
    }
    if (name == #crateApiOpenDb) {
      openDbCalls++;
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiPhotoSnapshotScan) {
      return Future<PhotoScanDto>.value(
        PhotoScanDto(
          photos: <PhotoRefDto>[
            for (final key in scanKeys)
              PhotoRefDto(
                key: key,
                refCount: 1,
                path: '',
                sha256: '',
                size: 1,
                mtimeMs: 0,
                missing: false,
              ),
          ],
          legacyAbsolute: const <String>[],
          keySetSha256: 'scan',
          generation: 'gen-5',
        ),
      );
    }
    if (name == #crateApiInvalidateRuleCaches) {
      invalidateCalls++;
      return Future<RuleCatalogDto>.value(
        const RuleCatalogDto(
          schemaVersion: 1,
          apps: <RuleAppDto>[],
          overrides: OverridesStatusDto(loaded: true),
        ),
      );
    }
    if (name == #crateApiReloadSubscriptions) {
      reloadSubscriptionsCalls++;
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
    return super.noSuchMethod(invocation);
  }
}

class _FakeSource implements CloudRestoreSource {
  List<CloudFile> v5 = <CloudFile>[];
  List<CloudFile> manifests = <CloudFile>[];
  List<CloudFile> photos = <CloudFile>[];
  Map<String, String> texts = <String, String>{};
  Map<String, List<int>> payloads = <String, List<int>>{};
  final List<String> downloads = <String>[];

  @override
  Future<List<CloudFile>> listBackupFiles() async => const <CloudFile>[];

  @override
  Future<List<CloudFile>> listV5BackupFiles() async => v5;

  @override
  Future<CloudFile?> findMeta(String ledgerBaseName) async => null;

  @override
  Future<List<CloudFile>> listManifestFiles() async => manifests;

  @override
  Future<List<CloudFile>> listPhotoFiles() async => photos;

  @override
  Future<void> download(
    CloudFile file,
    String destPath, {
    int startAt = 0,
  }) async {
    downloads.add(destPath);
    final bytes = payloads[file.fileId] ?? <int>[];
    final dest = File(destPath);
    await dest.parent.create(recursive: true);
    await dest.writeAsBytes(bytes, flush: true);
  }

  @override
  Future<String?> readCloudText(CloudFile file) async => texts[file.name];

  @override
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) async =>
      null;
}

class _FakeTransport implements AlipanTransport {
  final List<String> created = <String>[];
  final List<String> posts = <String>[];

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
    posts.add(path);
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
        return _folder('folder', kAlipanFolderName);
      }
      if (filePath == kAlipanV5FolderPath) {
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

class _FakePasswordStore implements BackupPasswordStore {
  _FakePasswordStore({
    this.has = false,
    this.password,
    this.throwOnStatus = false,
  });

  bool has;
  String? password;
  bool throwOnStatus;

  @override
  Future<BackupPasswordStatus> status() async {
    if (throwOnStatus) throw StateError('keystore unavailable');
    return BackupPasswordStatus(has: has);
  }

  @override
  Future<String?> getPassword() async => password;

  @override
  Future<bool> setPassword(String value) async {
    password = value;
    has = true;
    return true;
  }

  @override
  Future<bool> clearPassword() async {
    password = null;
    has = false;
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

class _RestoreController
    implements PhotoRestoreController, PhotoExternalAttachController {
  _RestoreController(this.candidates);

  final List<CloudRestoreCandidate> candidates;
  final List<bool> attachAllowMissing = <bool>[];
  int prepareCalls = 0;
  bool missingFirst = false;

  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async => candidates;

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) async {
    prepareCalls++;
    throw StateError('不应把 v5Rstar 当旧 .db 配对恢复');
  }

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) => throw UnimplementedError();

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {}

  @override
  Future<RstarExternalAttachDto> attachExternalPhotos({
    required String ticket,
    required RstarRestorePreviewDto preview,
    required bool allowMissingPhotos,
  }) async {
    attachAllowMissing.add(allowMissingPhotos);
    if (missingFirst && !allowMissingPhotos) {
      throw const BridgeError(
        message: 'photo_missing: missing_photo_keys=book_1/expense photo.jpg',
      );
    }
    return RstarExternalAttachDto(
      matchedCount: allowMissingPhotos ? 0 : 1,
      missingPhotoKeys: allowMissingPhotos
          ? const <String>['book_1/expense photo.jpg']
          : const <String>[],
      photoKeySetSha256: 'keyset',
    );
  }
}

CloudRestoreCandidate _candidate() => const CloudRestoreCandidate(
  ledger: CloudFile(
    fileId: 'v5-rstar-1',
    name: 'rstar-20260102-000000.rstar',
    size: 2048,
  ),
  meta: null,
  metaMissing: false,
  detailCount: 0,
  photoCount: 0,
  totalBytes: 2048 + 300,
  kind: CloudRestoreKind.v5Rstar,
);

CloudSnapshot _snap({bool hasPassword = true}) => CloudSnapshot(
  connected: true,
  configured: true,
  files: const <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
  hasPassword: hasPassword,
);

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 80 && !done(); i++) {
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1300, 3600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const zh = RstarStringsZh();

  late Directory root;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;
  late BackupPasswordStore previousStore;

  setUpAll(() async {
    installGenerousStorageFreeBytes();
    root = await Directory.systemTemp.createTemp('rstar-v5-cloud-');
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
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {
      // 失败的用例可能短暂占用临时文件句柄；清理失败不影响结论。
    }
  });

  setUp(() async {
    useNetworkGateForTest();
    NetworkGate.instance.configureForTest(
      readConfig: (_) async => '1',
      writeConfig: (_, _) async {},
    );
    RecoveryCoordinator.instance.resetForTest();
    PhotoSyncService.instance.resetForTest();
    BackupCoordinator.instance.resetForTest();
    BackupCoordinator.instance.debugAlipanMetaReader = (_) async => null;
    for (final entry in root.listSync()) {
      try {
        entry.deleteSync(recursive: true);
      } catch (_) {}
    }
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    resetInflightForTest();
    previousStore = BackupPasswords.replaceForTest(_FakePasswordStore());
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
    BackupService.debugAppVersion = () async => const AppVersion(
      versionName: '3.1.0',
      versionCode: 30100,
      packageName: 'com.rstar.app',
    );
    AlipanClient.debugConfigs = <String, String>{
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
      kAlipanTokenBundle:
          '{"access":"token","refresh":"r","expires_ms":${DateTime.now().millisecondsSinceEpoch + 3600000},"needs_reauth":false}',
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
      kAlipanKeep: '5',
    };
  });

  tearDown(() {
    BackupService.debugStorageFreeBytes = null;
    BackupService.debugAppVersion = null;
    BackupPasswords.replaceForTest(previousStore);
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    BackupCoordinator.instance.resetForTest();
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  group('external_sync 下载与 attach', () {
    test(
      '下载到 <staging>/manifest.json + <staging>/photos/<key> 并按冻结入参挂载',
      () async {
        final staging = Directory('${root.path}/external-staging');
        final api = _CloudApi(_externalPreview(staging.path))
          ..externalKeys = const <String>[
            'book_1/expense photo.jpg',
            'book_1/missing.jpg',
          ];
        RustLib.initMock(api: api);
        const manifestJson =
            '{"format":"rstar-photo-manifest/v1","manifest_version":2,'
            '"created_ms":1700000000000,"device_id":"synthetic","photos":'
            '[{"key":"book_1/expense photo.jpg","sha256":"'
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
            '"size":3,"file_id":"p1"}]}';
        final source = _FakeSource()
          ..manifests = <CloudFile>[
            const CloudFile(
              fileId: 'm2',
              name: 'manifest-000002.json',
              size: 10,
            ),
          ]
          ..photos = <CloudFile>[
            const CloudFile(
              fileId: 'p1',
              name: 'book_1__expense%20photo.jpg',
              size: 3,
            ),
            const CloudFile(fileId: 'p2', name: 'book_1__other.jpg', size: 4),
          ]
          ..texts = <String, String>{'manifest-000002.json': manifestJson}
          ..payloads = <String, List<int>>{
            'p1': <int>[1, 2, 3],
          };
        PhotoRestoreService.debugSource = source;
        addTearDown(() => PhotoRestoreService.debugSource = null);

        final dto = await PhotoRestoreService.instance.attachExternalPhotos(
          ticket: 'v5-ext',
          preview: _externalPreview(staging.path),
          allowMissingPhotos: false,
        );

        expect(dto.matchedCount, 1);
        expect(
          File('${staging.path}/manifest.json').readAsStringSync(),
          manifestJson,
        );
        expect(
          File('${staging.path}/photos/book_1/expense photo.jpg')
              .readAsBytesSync(),
          <int>[1, 2, 3],
        );
        expect(
          File('${staging.path}/photos/book_1/missing.jpg').existsSync(),
          isFalse,
        );
        expect(source.downloads, hasLength(1));
        expect(
          api.lastPhotosDir,
          '${staging.path}${Platform.pathSeparator}photos',
        );
        expect(
          api.lastManifestPath,
          '${staging.path}${Platform.pathSeparator}manifest.json',
        );
        expect(api.lastAttachAllowMissing, isFalse);
        expect(api.attachApiCalls, 1);
        expect(api.externalKeyCalls, 1);
      },
    );

    test('缺匹配版本 manifest：invalid_photo_manifest 且不下载/不调用 attach', () async {
      final staging = Directory('${root.path}/external-staging');
      final api = _CloudApi(_externalPreview(staging.path));
      RustLib.initMock(api: api);
      final source = _FakeSource()
        ..manifests = <CloudFile>[
          const CloudFile(fileId: 'm1', name: 'manifest-000001.json', size: 10),
        ];
      PhotoRestoreService.debugSource = source;
      addTearDown(() => PhotoRestoreService.debugSource = null);

      try {
        await PhotoRestoreService.instance.attachExternalPhotos(
          ticket: 'v5-ext',
          preview: _externalPreview(staging.path),
          allowMissingPhotos: false,
        );
        fail('expected invalid_photo_manifest');
      } catch (e) {
        expect(rstarV5ErrorCode(e), 'invalid_photo_manifest');
      }
      expect(source.downloads, isEmpty);
      expect(api.attachApiCalls, 0);
      expect(File('${staging.path}/manifest.json').existsSync(), isFalse);
    });
  });

  group('候选 totalBytes 计入共享照片', () {
    test('manifest 可解析按声明 size 之和计入 v5Rstar 候选', () async {
      final source = _FakeSource()
        ..v5 = <CloudFile>[
          const CloudFile(
            fileId: 'v5-1',
            name: 'rstar-20260102-000000.rstar',
            size: 200,
          ),
        ]
        ..manifests = <CloudFile>[
          const CloudFile(fileId: 'm2', name: 'manifest-000002.json', size: 10),
        ]
        ..texts = <String, String>{
          'manifest-000002.json':
              '{"format":"rstar-photo-manifest/v1","manifest_version":2,'
              '"photos":[{"key":"book_1/a.jpg","sha256":"x","size":30,'
              '"file_id":"p1"},{"key":"book_1/b.jpg","sha256":"y",'
              '"size":40,"file_id":"p2"}]}',
        }
        ..photos = <CloudFile>[
          const CloudFile(fileId: 'p1', name: 'book_1__a.jpg', size: 999),
          const CloudFile(fileId: 'p2', name: 'book_1__b.jpg', size: 999),
        ];
      PhotoRestoreService.debugSource = source;
      addTearDown(() => PhotoRestoreService.debugSource = null);

      final list = await PhotoRestoreService.instance.listCandidates();

      expect(list, hasLength(1));
      expect(list.single.kind, CloudRestoreKind.v5Rstar);
      expect(list.single.totalBytes, 270);
    });

    test('manifest 不可解析/缺失：回退远端照片大小之和', () async {
      final source = _FakeSource()
        ..v5 = <CloudFile>[
          const CloudFile(
            fileId: 'v5-1',
            name: 'rstar-20260102-000000.rstar',
            size: 200,
          ),
        ]
        ..manifests = <CloudFile>[
          const CloudFile(fileId: 'm2', name: 'manifest-000002.json', size: 10),
        ]
        ..texts = <String, String>{'manifest-000002.json': 'not-json'}
        ..photos = <CloudFile>[
          const CloudFile(fileId: 'p1', name: 'book_1__a.jpg', size: 10),
          const CloudFile(fileId: 'p2', name: 'book_1__b.jpg', size: 20),
        ];
      PhotoRestoreService.debugSource = source;
      addTearDown(() => PhotoRestoreService.debugSource = null);

      final list = await PhotoRestoreService.instance.listCandidates();

      expect(list.single.totalBytes, 230);
    });
  });

  group('云盘页 v5 配对恢复', () {
    testWidgets('v5Rstar 下载后 attach 缺图二次确认，确认后 allow_missing 重试提交并 rebase', (
      tester,
    ) async {
      _tall(tester);
      final staging = '${root.path}/staging';
      final api = _CloudApi(_externalPreview(staging))
        ..externalKeys = const <String>['book_1/expense photo.jpg'];
      RustLib.initMock(api: api);
      final restore = _RestoreController(<CloudRestoreCandidate>[_candidate()])
        ..missingFirst = true;
      String? downloadedPath;
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => _snap(),
            photoSync: _Sync(),
            photoRestore: restore,
            afterRestore: () async {},
            downloadCloud: (fileId, destPath, {expectedSize}) async {
              downloadedPath = destPath;
              await File(destPath).writeAsBytes(<int>[1, 2, 3, 4]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('photo-restore-v5-rstar-1')));
      await _drive(
        tester,
        () => find.text(zh.rstarSelectDomainsTitle).evaluate().isNotEmpty,
      );
      expect(restore.prepareCalls, 0);
      await tester.tap(
        find
            .descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(FilledButton),
            )
            .last,
      );
      await _drive(
        tester,
        () => find.text(zh.rstarPhotoMissingTitle).evaluate().isNotEmpty,
      );
      expect(restore.attachAllowMissing, <bool>[false]);
      expect(api.commits, isEmpty);
      expect(downloadedPath, isNotNull);

      await tester.tap(find.text(zh.rstarPhotoMissingAllow));
      final missingSummary = zh.rstarPhotoMissingSummary(
        1,
        'book_1/expense photo.jpg',
      );
      await _drive(
        tester,
        () =>
            api.commits.isNotEmpty &&
            find.text(missingSummary).evaluate().isNotEmpty,
      );

      expect(restore.attachAllowMissing, <bool>[false, true]);
      expect(api.commits, hasLength(1));
      expect(api.commits.single.allowMissing, isTrue);
      expect(api.commits.single.domains, <RstarBackupDomain>[
        RstarBackupDomain.ledger,
        RstarBackupDomain.settings,
        RstarBackupDomain.rules,
        RstarBackupDomain.photos,
      ]);
      expect(api.cancelCalls, 0);
      expect(File(downloadedPath!).existsSync(), isFalse);
      expect(find.text(missingSummary), findsOneWidget);
      final index = await tester.runAsync(
        () => PhotoSyncStore.forSupportDir(Directory(root.path)).loadIndex(),
      );
      expect(index, isNotNull);
      expect(index!.photos.keys, contains('book_1/expense photo.jpg'));
      expect(index.suppressDeletes, isTrue);
      expect(index.deletesAllowedThisRound(), isFalse);
      expect(index.generation, 'gen-5');
    });

    testWidgets('v5Rstar 选域取消：取消票据、清理临时副本、不 attach/不提交', (tester) async {
      _tall(tester);
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      final restore = _RestoreController(<CloudRestoreCandidate>[_candidate()]);
      String? downloadedPath;
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => _snap(),
            photoSync: _Sync(),
            photoRestore: restore,
            afterRestore: () async {},
            downloadCloud: (fileId, destPath, {expectedSize}) async {
              downloadedPath = destPath;
              await File(destPath).writeAsBytes(<int>[1, 2, 3, 4]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('photo-restore-v5-rstar-1')));
      await _drive(
        tester,
        () => find.text(zh.rstarSelectDomainsTitle).evaluate().isNotEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, zh.cancel));
      await _drive(tester, () => api.cancelCalls == 1);

      expect(api.commits, isEmpty);
      expect(restore.attachAllowMissing, isEmpty);
      expect(api.cancelCalls, 1);
      expect(File(downloadedPath!).existsSync(), isFalse);
    });
  });

  group('无口令云上传一次性明文确认与自动上传门禁', () {
    testWidgets('手动上传：无口令无 ack 弹确认；取消不传不写 ack', (tester) async {
      _tall(tester);
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      final transport = _FakeTransport();
      AlipanClient.debugTransport = transport;
      BackupPasswords.replaceForTest(
        _FakePasswordStore(has: false, password: null),
      );
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => _snap(hasPassword: false),
            photoSync: _Sync(),
            photoRestore: _RestoreController(const <CloudRestoreCandidate>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('alipan-upload-now')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isNotEmpty,
      );
      expect(find.text(zh.cloudPlainUploadRiskBody), findsOneWidget);
      await tester.tap(find.byKey(const Key('plain-upload-cancel')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isEmpty,
      );

      expect(api.rstarCalls, isEmpty);
      expect(transport.created, isEmpty);
      expect(api.configs[kCloudPlainUploadAckKey], isNull);
      expect(transport.posts, isEmpty);
    });

    testWidgets('手动上传：确认后持久化 ack 并以明文 external_sync 上传', (tester) async {
      _tall(tester);
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      final transport = _FakeTransport();
      AlipanClient.debugTransport = transport;
      BackupPasswords.replaceForTest(
        _FakePasswordStore(has: false, password: null),
      );
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => _snap(hasPassword: false),
            photoSync: _Sync(),
            photoRestore: _RestoreController(const <CloudRestoreCandidate>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('alipan-upload-now')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isNotEmpty,
      );
      await tester.tap(find.byKey(const Key('plain-upload-accept')));
      await _drive(
        tester,
        () =>
            find.text(zh.backupDone).evaluate().isNotEmpty ||
            find.byType(SnackBar).evaluate().isNotEmpty,
      );

      expect(api.configs[kCloudPlainUploadAckKey], '1');
      expect(api.rstarCalls, hasLength(1));
      expect(api.rstarCalls.single.password, isNull);
      expect(
        api.rstarCalls.single.photosMode,
        RstarBackupPhotosMode.externalSync,
      );
      expect(api.rstarCalls.single.appVersion, '3.1.0');
      expect(api.rstarCalls.single.deviceName, 'phone');
      expect(isValidInstall4(api.rstarCalls.single.installId!), isTrue);
      expect(api.estimateModes, <RstarBackupPhotosMode>[
        RstarBackupPhotosMode.externalSync,
      ]);
      expect(
        transport.created.where((n) => n.endsWith('.rstar')),
        hasLength(1),
      );
    });

    testWidgets('手动上传：先去设密码 → 保存密码后以加密上传且不写明文 ack', (tester) async {
      _tall(tester);
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      final transport = _FakeTransport();
      AlipanClient.debugTransport = transport;
      final store = _FakePasswordStore(has: false, password: null);
      BackupPasswords.replaceForTest(store);
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => _snap(hasPassword: false),
            photoSync: _Sync(),
            photoRestore: _RestoreController(const <CloudRestoreCandidate>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('alipan-upload-now')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isNotEmpty,
      );
      expect(find.text(zh.cloudPlainUploadGoPassword), findsOneWidget);
      await tester.tap(find.byKey(const Key('plain-upload-go-password')));
      await _drive(
        tester,
        () => find.text(zh.backupPasswordSetTitle).evaluate().isNotEmpty,
      );
      final fields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      expect(fields, findsNWidgets(2));
      await tester.enterText(fields.at(0), 'password123');
      await tester.enterText(fields.at(1), 'password123');
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, zh.save),
        ),
      );
      await _drive(
        tester,
        () => transport.created.where((n) => n.endsWith('.rstar')).isNotEmpty,
      );

      expect(store.password, 'password123');
      expect(store.has, isTrue);
      expect(api.configs[kCloudPlainUploadAckKey], isNull);
      expect(api.rstarCalls, hasLength(1));
      expect(api.rstarCalls.single.password, 'password123');
      expect(
        transport.created.where((n) => n.endsWith('.rstar')),
        hasLength(1),
      );
    });

    testWidgets('自动备份开启：无口令无 ack 弹明文确认；取消不写；确认写 ack+auto', (tester) async {
      _tall(tester);
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      api.configs[kAutoBackupKey] = '0';
      BackupPasswords.replaceForTest(
        _FakePasswordStore(has: false, password: null),
      );
      await tester.pumpWidget(_app(const BackupAutoSettingsPage()));
      await tester.pumpAndSettle();

      expect(api.configs[kAutoBackupKey], '0');
      await tester.tap(find.byKey(const Key('backup-auto-switch')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isNotEmpty,
      );
      await tester.tap(find.byKey(const Key('plain-upload-cancel')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isEmpty,
      );
      expect(api.configs[kAutoBackupKey], '0');
      expect(api.configs[kCloudPlainUploadAckKey], isNull);

      await tester.tap(find.byKey(const Key('backup-auto-switch')));
      await _drive(
        tester,
        () => find.text(zh.cloudPlainUploadRiskTitle).evaluate().isNotEmpty,
      );
      await tester.tap(find.byKey(const Key('plain-upload-accept')));
      await _drive(tester, () => api.configs[kAutoBackupKey] == '1');
      expect(api.configs[kCloudPlainUploadAckKey], '1');
      expect(api.configs[kAutoBackupKey], '1');
    });

    testWidgets('口令状态读取失败：直接提示不可用，不弹明文确认也不上传', (tester) async {
      _tall(tester);
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      final transport = _FakeTransport();
      AlipanClient.debugTransport = transport;
      BackupPasswords.replaceForTest(_FakePasswordStore(throwOnStatus: true));
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => _snap(hasPassword: false),
            photoSync: _Sync(),
            photoRestore: _RestoreController(const <CloudRestoreCandidate>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('alipan-upload-now')));
      await _drive(
        tester,
        () => find.text(zh.backupPasswordUnavailable).evaluate().isNotEmpty,
      );

      expect(find.text(zh.backupPasswordUnavailable), findsOneWidget);
      expect(find.text(zh.cloudPlainUploadRiskTitle), findsNothing);
      expect(api.rstarCalls, isEmpty);
      expect(transport.created, isEmpty);
      expect(api.configs[kCloudPlainUploadAckKey], isNull);
    });

    test('自动上传：无口令无 ack 跳过并提示设置口令；有 ack 上传；口令状态异常跳过', () async {
      final api = _CloudApi(_externalPreview('${root.path}/staging'));
      RustLib.initMock(api: api);
      final transport = _FakeTransport();
      AlipanClient.debugTransport = transport;
      BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
      api.configs[kAlipanAuto] = '1';
      api.configs[kAlipanUploadModeKey] = kAlipanUploadDaily;
      api.configs[kBackupLastMsKey] = '0';

      // 无口令无 ack：跳过并提示设置口令，不发起上传。
      BackupPasswords.replaceForTest(
        _FakePasswordStore(has: false, password: null),
      );
      await BackupService.tryAutoCloudUpload(
        settings: await BackupSettingsStore.load(),
        instant: false,
      );
      expect(api.rstarCalls, isEmpty);
      expect(transport.created, isEmpty);
      expect(
        api.configs[kAlipanLastErrorKey],
        RstarStrings.fromTag(PlatformDispatcher.instance.locale.languageCode)
            .cloudPlainUploadNeedsPassword,
      );

      // 已持久化 ack：明文 external_sync 上传。
      api.configs[kCloudPlainUploadAckKey] = '1';
      api.configs.remove(kAlipanLastErrorKey);
      await BackupService.tryAutoCloudUpload(
        settings: await BackupSettingsStore.load(),
        instant: false,
      );
      expect(api.rstarCalls.single.password, isNull);
      expect(
        transport.created.where((n) => n.endsWith('.rstar')),
        hasLength(1),
      );

      // 口令子系统异常：跳过并写不可用提示，不降明文。
      api.rstarCalls.clear();
      transport.created.clear();
      api.configs[kAlipanLastAttemptMsKey] = '0';
      BackupPasswords.replaceForTest(_FakePasswordStore(throwOnStatus: true));
      await BackupService.tryAutoCloudUpload(
        settings: await BackupSettingsStore.load(),
        instant: false,
      );
      expect(api.rstarCalls, isEmpty);
      expect(transport.created, isEmpty);
      expect(
        api.configs[kAlipanLastErrorKey],
        RstarStrings.fromTag(PlatformDispatcher.instance.locale.languageCode)
            .backupPasswordUnavailable,
      );
    });
  });
}
