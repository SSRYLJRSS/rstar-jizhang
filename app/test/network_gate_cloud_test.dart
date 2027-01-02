// 76d 联网总开关：云盘传输/上传/照片同步/云盘页与备份页门控回归。
//
// 全部使用合成配置、fake transport 与 fake RustLib；不联网、不碰真实数据。

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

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

class _FakeCloudApi implements RustLibApi {
  _FakeCloudApi(this.values);

  final Map<String, String> values;
  final List<(String, String)> writes = <(String, String)>[];
  int createBackupCalls = 0;
  void Function(String key)? onGetConfig;
  void Function(String key)? onSetConfig;
  final List<RstarBackupPhotosMode> estimateModes = <RstarBackupPhotosMode>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiEstimateRstarBackup ||
        name == #crateApiEstimateRstarBackupV5) {
      if (name == #crateApiEstimateRstarBackupV5) {
        estimateModes.add(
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
      onGetConfig?.call(key);
      return Future<String>.value(values[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      final value = invocation.namedArguments[#value] as String;
      onSetConfig?.call(key);
      writes.add((key, value));
      values[key] = value;
      return Future<void>.value();
    }
    if (name == #crateApiCreateBackup) {
      createBackupCalls++;
      final dir = invocation.namedArguments[#dir] as String;
      final path = '$dir/rstar-20260101-000000.db';
      return File(path)
          .writeAsBytes(<int>[1, 2, 3, 4], flush: true)
          .then(
            (_) => BackupFileDto(
              path: path,
              name: 'rstar-20260101-000000.db',
              sizeBytes: 4,
              createdMs: 0,
              detailCount: 0,
              amountSumCents: 0,
              schemaVersion: 12,
              valid: true,
              legacy: false,
            ),
          );
    }
    if (name == #crateApiCreateRstarBackup) {
      createBackupCalls++;
      final dir = invocation.namedArguments[#dir] as String;
      final path = '$dir/rstar-test.rstar';
      return File(path).writeAsBytes(<int>[1, 2], flush: true).then((_) {
        return RstarBackupDto(
          path: path,
          name: 'rstar-test.rstar',
          sizeBytes: 2,
          createdMs: 0,
          photoCount: 0,
          encrypted: false,
          formatVersion: 5,
          ruleOverrideIncluded: true,
          ruleSubscriptionCount: 0,
        );
      });
    }
    if (name == #crateApiCreateRstarBackupV5) {
      createBackupCalls++;
      final dir = invocation.namedArguments[#dir] as String;
      final password = invocation.namedArguments[#password] as String?;
      final photosMode =
          invocation.namedArguments[#photosMode] as RstarBackupPhotosMode;
      final nowMs = invocation.namedArguments[#nowMs] as int;
      final path = '$dir/rstar-test.rstar';
      return File(path).writeAsBytes(<int>[1, 2], flush: true).then((_) {
        return RstarBackupV5Dto(
          path: path,
          name: 'rstar-test.rstar',
          sizeBytes: 2,
          createdMs: nowMs,
          photoCount: 0,
          encrypted: password != null,
          formatVersion: 5,
          ruleOverrideIncluded: true,
          ruleSubscriptionCount: 0,
          photosMode: photosMode,
          photoScope: photosMode == RstarBackupPhotosMode.embedded
              ? RstarPhotoScope.detailsAndAvatars
              : RstarPhotoScope.detailsOnly,
          domains: const <RstarBackupDomain>[
            RstarBackupDomain.ledger,
            RstarBackupDomain.settings,
            RstarBackupDomain.rules,
          ],
          settingsIncluded: true,
        );
      });
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    if (name == #crateApiPhotoSnapshotScan) {
      return Future<PhotoScanDto>.value(
        const PhotoScanDto(
          photos: <PhotoRefDto>[],
          legacyAbsolute: <String>[],
          keySetSha256: '',
          generation: '',
        ),
      );
    }
    if (name == #crateApiOpenDb) {
      return Future<AppInfo>.value(_appInfo);
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeTransport implements AlipanTransport {
  final List<String> posts = <String>[];
  final List<String> puts = <String>[];
  bool rapid = true;
  void Function(String path)? onPost;

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    posts.add(path);
    onPost?.call(path);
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
      return <String, dynamic>{
        'file_id': 'id-$name',
        'upload_id': 'up-$name',
        'name': name,
        'size': body['size'],
        if (rapid) 'rapid_upload': true,
        if (!rapid)
          'part_info_list': <Map<String, dynamic>>[
            <String, dynamic>{
              'part_number': 1,
              'upload_url': 'https://upload.invalid/part1',
            },
          ],
      };
    }
    if (path.endsWith('/openFile/complete')) {
      return <String, dynamic>{
        'file_id': 'id-x',
        'name': 'x',
        'size': 1,
        'created_at': '',
      };
    }
    throw StateError('未处理的请求：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {
    puts.add(url);
  }
}

class _FakeSync implements PhotoSyncController {
  _FakeSync(this._status);

  final ValueNotifier<PhotoSyncStatus> _status;
  int syncNowCalls = 0;

  @override
  ValueListenable<PhotoSyncStatus> get status => _status;

  @override
  Future<PhotoSyncStatus> refresh() async => _status.value;

  @override
  Future<void> setEnabled(bool enabled) async {}

  @override
  Future<void> markExplained() async {}

  @override
  Future<PhotoSyncResult?> syncNow({PhotoDeleteConfirm? confirmDeletes}) async {
    syncNowCalls++;
    return PhotoSyncResult();
  }

  @override
  void onBookkeepingSaved() {}

  @override
  Future<void> onStartup() async {}

  @override
  Future<void> onAppResume() async {}
}

class _FakeRestore implements PhotoRestoreController {
  int listCalls = 0;

  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async {
    listCalls++;
    return const <CloudRestoreCandidate>[
      CloudRestoreCandidate(
        ledger: CloudFile(fileId: 'db-1', name: 'rstar-2026.db', size: 1024),
        meta: null,
        metaMissing: true,
        detailCount: 3,
        photoCount: 2,
        totalBytes: 2048,
      ),
    ];
  }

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
  @override
  Future<BackupPasswordStatus> status() async =>
      const BackupPasswordStatus(has: true);

  @override
  Future<String?> getPassword() async => 'password123';

  @override
  Future<bool> setPassword(String value) async => true;

  @override
  Future<bool> clearPassword() async => true;
}

CloudSnapshot _connectedSnap() => CloudSnapshot(
  connected: true,
  configured: true,
  files: <AlipanFile>[
    AlipanFile(
      fileId: 'rstar-1',
      name: 'rstar-20260101-000000.rstar',
      size: 4,
      createdAt: '',
    ),
  ],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late _FakeCloudApi api;
  late _FakeTransport transport;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;
  late BackupPasswordStore previousPasswords;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-netgate-cloud-');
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

  setUp(() {
    // 清理上次测试残留的备份文件。
    for (final entry in root.listSync()) {
      try {
        entry.deleteSync(recursive: true);
      } catch (_) {}
    }
    api = _FakeCloudApi(<String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
      kAlipanKeep: '5',
      kAlipanAuto: '1',
      kAlipanUploadModeKey: kAlipanUploadDaily,
    });
    RustLib.initMock(api: api);
    AlipanClient.debugConfigs = <String, String>{
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
      kAlipanTokenBundle:
          '{"access":"token","refresh":"r","expires_ms":${DateTime.now().millisecondsSinceEpoch + 3600000},"needs_reauth":false}',
    };
    transport = _FakeTransport();
    AlipanClient.debugTransport = transport;
    RecoveryCoordinator.instance.resetForTest();
    PhotoSyncService.instance.resetForTest();
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    resetInflightForTest();
    previousPasswords = BackupPasswords.replaceForTest(_FakePasswordStore());
    BackupService.debugStorageFreeBytes = (_) async => 1 << 40;
  });

  tearDown(() {
    BackupService.debugStorageFreeBytes = null;
    BackupPasswords.replaceForTest(previousPasswords);
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('AlipanClient 关闭：可读异常 + 专用文案 + 零请求', () async {
    useNetworkGateForTest(enabled: false);

    await expectLater(
      AlipanClient.listFiles(),
      throwsA(
        isA<AlipanException>()
            .having((e) => e.code, 'code', 'network_disabled')
            .having((e) => e.message, 'message', contains('联网总开关已关闭')),
      ),
    );
    expect(transport.posts, isEmpty);
    expect(
      userError(
        AlipanException('联网总开关已关闭', code: 'network_disabled'),
        const RstarStringsZh(),
      ),
      const RstarStringsZh().alipanErrorNetworkDisabled,
    );
  });

  test('AlipanClient 上传在途翻转：不再发起分片 PUT', () async {
    useNetworkGateForTest();
    transport.rapid = false;
    transport.onPost = (path) {
      if (path.endsWith('/openFile/create')) {
        NetworkGate.instance.overrideForTest(enabled: false);
      }
    };
    final file = File('${root.path}/payload')
      ..writeAsBytesSync(<int>[1, 2, 3, 4]);

    await expectLater(
      AlipanClient.uploadWithTransport(
        transport: transport,
        token: 'token',
        drive: 'drive',
        folder: 'folder',
        file: file,
        fileName: 'payload.db',
      ),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'network_disabled',
        ),
      ),
    );
    expect(transport.puts, isEmpty);
  });

  test('BackupService.uploadLatest 关闭：不写尝试/错误键、不建快照、零请求', () async {
    useNetworkGateForTest(enabled: false);

    await expectLater(
      BackupService.uploadLatest(),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'network_disabled',
        ),
      ),
    );
    expect(api.values.containsKey(kAlipanLastAttemptMsKey), isFalse);
    expect(api.values.containsKey(kAlipanLastErrorKey), isFalse);
    expect(api.createBackupCalls, 0);
    expect(transport.posts, isEmpty);
  });

  test('BackupService.tryAutoCloudUpload 关闭：静默跳过且零写入零请求', () async {
    useNetworkGateForTest(enabled: false);
    final before = Map<String, String>.from(api.values);

    await BackupService.tryAutoCloudUpload(
      settings: const BackupSettings(),
      instant: false,
    );

    expect(api.values, before);
    expect(api.writes, isEmpty);
    expect(transport.posts, isEmpty);
  });

  test(
    'BackupService.tryAutoCloudUpload 在途翻转：无旧 attempt 时不写时间/错误，重开后不被退避',
    () async {
      useNetworkGateForTest();
      transport.rapid = false;
      transport.onPost = (path) {
        if (path.endsWith('/openFile/create')) {
          NetworkGate.instance.overrideForTest(enabled: false);
        }
      };

      await BackupService.tryAutoCloudUpload(
        settings: const BackupSettings(),
        instant: false,
      );

      expect(api.values.containsKey(kAlipanLastAttemptMsKey), isFalse);
      expect(api.values.containsKey(kAlipanLastErrorKey), isFalse);
      expect(api.values.containsKey(kAlipanLastUploadMsKey), isFalse);
      final postsAfterClose = transport.posts.length;
      expect(transport.puts, isEmpty);

      transport.onPost = null;
      NetworkGate.instance.overrideForTest(enabled: true);
      await BackupService.tryAutoCloudUpload(
        settings: const BackupSettings(),
        instant: false,
      );
      expect(transport.posts.length, greaterThan(postsAfterClose));
      expect(api.values[kAlipanLastAttemptMsKey], isNotEmpty);
      expect(api.values[kAlipanLastUploadMsKey], isNotEmpty);
    },
  );

  test(
    'BackupService.tryAutoCloudUpload 在途翻转：保留已有旧 attempt，重开后下一轮不被误退避',
    () async {
      useNetworkGateForTest();
      final oldAttempt = DateTime.now().millisecondsSinceEpoch - 16 * 60 * 1000;
      api.values[kAlipanLastAttemptMsKey] = '$oldAttempt';
      transport.rapid = false;
      transport.onPost = (path) {
        if (path.endsWith('/openFile/create')) {
          NetworkGate.instance.overrideForTest(enabled: false);
        }
      };

      await BackupService.tryAutoCloudUpload(
        settings: const BackupSettings(),
        instant: false,
      );

      expect(api.values[kAlipanLastAttemptMsKey], '$oldAttempt');
      expect(api.values.containsKey(kAlipanLastErrorKey), isFalse);
      expect(api.values.containsKey(kAlipanLastUploadMsKey), isFalse);
      final postsAfterClose = transport.posts.length;
      expect(transport.puts, isEmpty);

      transport.onPost = null;
      NetworkGate.instance.overrideForTest(enabled: true);
      await BackupService.tryAutoCloudUpload(
        settings: const BackupSettings(),
        instant: false,
      );
      expect(transport.posts.length, greaterThan(postsAfterClose));
      expect(
        int.parse(api.values[kAlipanLastAttemptMsKey]!),
        greaterThan(oldAttempt),
      );
      expect(api.values[kAlipanLastUploadMsKey], isNotEmpty);
    },
  );

  test('BackupService.uploadLatest 成功但 attempt 写入失败：仍返回成功、不覆盖已写结果', () async {
    useNetworkGateForTest();
    api.onSetConfig = (key) {
      if (key == kAlipanLastAttemptMsKey) {
        throw StateError('attempt write failed');
      }
    };

    final outcome = await BackupService.uploadLatest();

    expect(outcome.rstarName, isNotEmpty);
    expect(api.values[kAlipanLastUploadMsKey], isNotEmpty);
    expect(api.values[kAlipanLastUploadNameKey], outcome.rstarName);
    expect(api.values[kAlipanLastErrorKey], isEmpty);
    expect(api.values.containsKey(kAlipanLastAttemptMsKey), isFalse);
  });

  test('本地自动备份不受总开关影响（云上传静默跳过）', () async {
    useNetworkGateForTest(enabled: false);
    api.values[kAutoBackupKey] = '1';
    api.values[kBackupLastMsKey] = '0';

    final ok = await BackupService.runAutoLocalBackup();

    expect(ok, isTrue);
    expect(api.values[kBackupLastMsKey], isNot('0'));
    expect(transport.posts, isEmpty);
  });

  test('PhotoSyncService.syncNow 关闭：返回 null、不改状态、不写配置', () async {
    useNetworkGateForTest(enabled: false);
    final svc = PhotoSyncService.instance;
    final before = svc.status.value;

    final result = await svc.syncNow();

    expect(result, isNull);
    expect(svc.status.value.running, isFalse);
    expect(svc.status.value.lastError, before.lastError);
    expect(api.writes, isEmpty);
    expect(transport.posts, isEmpty);
  });

  test(
    'PhotoSyncService.syncNow 在途翻转：不写 last_error/last_ms/pending 且可恢复重开',
    () async {
      useNetworkGateForTest();
      final svc = PhotoSyncService.instance;
      // 打开库时翻转：模拟同步执行中用户关闭总开关。
      var flipped = false;
      replaceOpenerForTest((_) async {
        if (!flipped) {
          flipped = true;
          NetworkGate.instance.overrideForTest(enabled: false);
        }
        return _appInfo;
      });

      final result = await svc.syncNow();

      expect(result, isNull);
      expect(svc.status.value.running, isFalse);
      expect(api.values.containsKey(kPhotoSyncLastErrorKey), isFalse);
      expect(api.values.containsKey(kPhotoSyncLastMsKey), isFalse);
      expect(api.values.containsKey(kPhotoSyncPendingKey), isFalse);
      expect(transport.posts, isEmpty);

      // 重开后下一次手动同步可继续执行（未卡在 running）。
      NetworkGate.instance.overrideForTest(enabled: true);
      final again = await svc.syncNow();
      expect(again, isNotNull);
    },
  );

  test('PhotoSyncService._maybeSync 在 refresh 中翻关：不写 pending，重开后无退避', () async {
    useNetworkGateForTest();
    final svc = PhotoSyncService.instance;
    api.values[kPhotoSyncEnabledKey] = '1';
    api.values[kPhotoSyncExplainedKey] = '1';
    AlipanClient.debugConfigs = null;
    var enabledReads = 0;
    api.onGetConfig = (key) {
      if (key == kPhotoSyncEnabledKey && ++enabledReads == 2) {
        NetworkGate.instance.overrideForTest(enabled: false);
      }
    };

    await svc.onStartup();

    expect(api.writes, isEmpty);
    expect(svc.status.value.running, isFalse);
    expect(svc.status.value.lastError, isEmpty);

    NetworkGate.instance.overrideForTest(enabled: true);
    api.onGetConfig = null;
    AlipanClient.debugConfigs = <String, String>{
      kAlipanTokenBundle: '{"access":"a","refresh":"r","expires_ms":9999999999999,"needs_reauth":false}',
    };
    await svc.onStartup();
    expect(api.values[kPhotoSyncLastMsKey], isNotEmpty);
    expect(api.values[kPhotoSyncLastErrorKey], isEmpty);
  });

  test(
    'PhotoSyncService._maybeSync 在 connected 返回前翻关：不写 pending，重开后无退避',
    () async {
      useNetworkGateForTest();
      final svc = PhotoSyncService.instance;
      api.values[kPhotoSyncEnabledKey] = '1';
      api.values[kPhotoSyncExplainedKey] = '1';
      AlipanClient.debugConfigs = null;
      api.onGetConfig = (key) {
        if (key == kAlipanTokenBundle) {
          NetworkGate.instance.overrideForTest(enabled: false);
        }
      };

      await svc.onStartup();

      expect(api.writes, isEmpty);
      expect(svc.status.value.running, isFalse);

      NetworkGate.instance.overrideForTest(enabled: true);
      api.onGetConfig = null;
      AlipanClient.debugConfigs = <String, String>{
        kAlipanTokenBundle: '{"access":"a","refresh":"r","expires_ms":9999999999999,"needs_reauth":false}',
      };
      await svc.onStartup();
      expect(api.values[kPhotoSyncLastMsKey], isNotEmpty);
    },
  );

  test(
    'PhotoSyncService.syncNow 在 connected 返回 false 前翻关：不写 pending，重开后无退避',
    () async {
      useNetworkGateForTest();
      final svc = PhotoSyncService.instance;
      AlipanClient.debugConfigs = null;
      api.onGetConfig = (key) {
        if (key == kAlipanTokenBundle) {
          NetworkGate.instance.overrideForTest(enabled: false);
        }
      };

      final result = await svc.syncNow();

      expect(result, isNull);
      expect(api.writes, isEmpty);
      expect(svc.status.value.running, isFalse);

      NetworkGate.instance.overrideForTest(enabled: true);
      api.onGetConfig = null;
      AlipanClient.debugConfigs = <String, String>{
        kAlipanTokenBundle: '{"access":"a","refresh":"r","expires_ms":9999999999999,"needs_reauth":false}',
      };
      final again = await svc.syncNow();
      expect(again, isNotNull);
    },
  );

  testWidgets('CloudPage 关闭：banner + 跳过恢复候选 + 云端/同步按钮禁用', (tester) async {
    useNetworkGateForTest(enabled: false);
    tester.view.physicalSize = const Size(1200, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final sync = _FakeSync(
      ValueNotifier<PhotoSyncStatus>(
        const PhotoSyncStatus(enabled: true, explained: true),
      ),
    );
    final restore = _FakeRestore();

    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _connectedSnap(),
          photoSync: sync,
          photoRestore: restore,
        ),
      ),
    );
    await tester.pumpAndSettle();

    const zh = RstarStringsZh();
    expect(find.text(zh.cloudNetworkDisabledBanner), findsOneWidget);
    expect(restore.listCalls, 0, reason: '关闭态不自动加载云端恢复候选');
    final upload = tester.widget<FilledButton>(
      find.byKey(const Key('alipan-upload-now')),
    );
    expect(upload.onPressed, isNull);
    final syncNow = tester.widget<FilledButton>(
      find.byKey(const Key('photo-sync-now')),
    );
    expect(syncNow.onPressed, isNull);
    final syncSwitch = tester.widget<Switch>(
      find.byKey(const Key('photo-sync-switch')),
    );
    expect(syncSwitch.onChanged, isNull);
  });

  testWidgets('CloudPage 关闭：连接按钮禁用，点按不启动授权也不泄漏等待', (tester) async {
    useNetworkGateForTest(enabled: false);
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.cxincx.rstar_flutter/platform'),
          (call) async {
            calls.add(call.method);
            return null;
          },
        );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.cxincx.rstar_flutter/platform'),
            null,
          );
    });
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => const CloudSnapshot(
            connected: false,
            configured: true,
            files: <AlipanFile>[],
            auto: false,
            keep: 5,
            localFiles: <BackupFileDto>[],
            localLastMs: 0,
          ),
          photoSync: _FakeSync(ValueNotifier(const PhotoSyncStatus())),
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final connect = tester.widget<FilledButton>(
      find.widgetWithText(
        FilledButton,
        const RstarStringsZh().backupCloudConnect,
      ),
    );
    expect(connect.onPressed, isNull);
    expect(calls, isNot(contains('startAlipanAuth')));
  });

  testWidgets('CloudPage 授权前在途翻转：startAlipanAuthResult networkDisabled 给专属提示', (
    tester,
  ) async {
    useNetworkGateForTest();
    // 读到 client_id 时翻转总开关（模拟点连接后、启动授权页前关闭）。
    api.values[kAlipanClientId] = 'cid';
    api.values[kAlipanClientSecret] = '';
    // 走 mock RustLib 的 configs，才能在读取 client_id 时触发翻转。
    AlipanClient.debugConfigs = null;
    api.onGetConfig = (key) {
      if (key == kAlipanClientId) {
        NetworkGate.instance.overrideForTest(enabled: false);
      }
    };
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.cxincx.rstar_flutter/platform'),
          (call) async {
            calls.add(call.method);
            return null;
          },
        );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.cxincx.rstar_flutter/platform'),
            null,
          );
    });
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => const CloudSnapshot(
            connected: false,
            configured: true,
            files: <AlipanFile>[],
            auto: false,
            keep: 5,
            localFiles: <BackupFileDto>[],
            localLastMs: 0,
          ),
          photoSync: _FakeSync(ValueNotifier(const PhotoSyncStatus())),
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.widgetWithText(
        FilledButton,
        const RstarStringsZh().backupCloudConnect,
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(const RstarStringsZh().alipanErrorNetworkDisabled),
      findsOneWidget,
    );
    expect(calls, isNot(contains('startAlipanAuth')));
    expect(api.values[kAlipanAuthState] ?? '', isEmpty);
    expect(api.values[kAlipanCodeVerifier] ?? '', isEmpty);
    final authWrites = api.writes
        .where(
          ((String, String) write) =>
              write.$1 == kAlipanAuthState || write.$1 == kAlipanCodeVerifier,
        )
        .toList();
    expect(authWrites.last, (kAlipanCodeVerifier, ''));
  });

  testWidgets('CloudPage 授权启动失败：清理临时授权状态并提示失败', (tester) async {
    useNetworkGateForTest();
    api.values[kAlipanClientId] = 'cid';
    api.values[kAlipanClientSecret] = '';
    AlipanClient.debugConfigs = null;
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.cxincx.rstar_flutter/platform'),
          (call) async {
            calls.add(call.method);
            if (call.method == 'startAlipanAuth') return false;
            return null;
          },
        );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.cxincx.rstar_flutter/platform'),
            null,
          );
    });
    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => const CloudSnapshot(
            connected: false,
            configured: true,
            files: <AlipanFile>[],
            auto: false,
            keep: 5,
            localFiles: <BackupFileDto>[],
            localLastMs: 0,
          ),
          photoSync: _FakeSync(ValueNotifier(const PhotoSyncStatus())),
          photoRestore: _FakeRestore(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    const zh = RstarStringsZh();
    await tester.tap(find.widgetWithText(FilledButton, zh.backupCloudConnect));
    await tester.pumpAndSettle();

    expect(calls, contains('startAlipanAuth'));
    expect(find.text(zh.backupCloudFailed), findsOneWidget);
    expect(api.values[kAlipanAuthState] ?? '', isEmpty);
    expect(api.values[kAlipanCodeVerifier] ?? '', isEmpty);
    final authWrites = api.writes
        .where(
          ((String, String) write) =>
              write.$1 == kAlipanAuthState || write.$1 == kAlipanCodeVerifier,
        )
        .toList();
    expect(
      authWrites.map((w) => w.$1),
      containsAll(<String>[kAlipanAuthState, kAlipanCodeVerifier]),
      reason: '授权开始时写入过临时状态，失败后必须清理',
    );
    expect(authWrites.last, (kAlipanCodeVerifier, ''));
  });

  testWidgets('BackupPage 关闭：banner + 本地恢复照常 + 云端记录恢复禁用', (tester) async {
    useNetworkGateForTest(enabled: false);
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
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
          loadCloud: () async => CloudSummary(
            connected: true,
            files: <AlipanFile>[
              AlipanFile(
                fileId: 'cloud-1',
                name: 'rstar-20260101-000000.rstar',
                size: 4,
                createdAt: '',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    const zh = RstarStringsZh();
    expect(find.text(zh.cloudNetworkDisabledBanner), findsOneWidget);
    // 本地「从文件恢复」仍可用。
    final localRestore = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, zh.backupFromFile),
    );
    expect(localRestore.onPressed, isNotNull);
    // 最新云端记录恢复按钮禁用。
    final cloudRestore = tester.widget<TextButton>(
      find.byKey(const Key('backup-record-restore-latest')),
    );
    expect(cloudRestore.onPressed, isNull);
  });
}
