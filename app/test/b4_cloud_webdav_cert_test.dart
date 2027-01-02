// B4 云目标页：WebDAV 自签证书首次信任与轮换确认弹窗（指纹/有效期/取消保留旧值）。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_remote_backend.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

const _zh = RstarStringsZh();

const String _url = 'https://dav.example.test:8443/dav/';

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

String _fingerprint(String hex) {
  final upper = hex.toUpperCase();
  return <String>[
    for (var i = 0; i + 1 < upper.length; i += 2) upper.substring(i, i + 2),
  ].join(':');
}

WebDavCertificateInfo _cert(String sha) => WebDavCertificateInfo(
  host: 'dav.example.test',
  port: 8443,
  sha256: sha,
  startValidityMs: DateTime.utc(2027, 1, 1).millisecondsSinceEpoch,
  endValidityMs: DateTime.utc(2028, 1, 1).millisecondsSinceEpoch,
);

CloudSnapshot _snap({
  bool webdavConfigured = false,
  List<WebDavCertificateInfo> certs = const <WebDavCertificateInfo>[],
}) => CloudSnapshot(
  connected: false,
  configured: true,
  files: const <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
  webdavConfigured: webdavConfigured,
  webdavUrl: webdavConfigured ? _url : '',
  webdavRootFolder: webdavConfigured ? kBackupRootFolderName : '',
  webdavUsername: webdavConfigured ? 'alice' : '',
  webdavCertificates: certs,
);

Future<void> _openWebdavTab(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey<String>('cloud-tab-webdav')));
  await tester.pumpAndSettle();
}

Future<void> _fillForm(
  WidgetTester tester, {
  String? password = 'app-pass',
}) async {
  await tester.enterText(
    find.byKey(const ValueKey<String>('webdav-url-field')),
    _url,
  );
  await tester.enterText(
    find.byKey(const ValueKey<String>('webdav-username-field')),
    'alice',
  );
  if (password != null) {
    await tester.enterText(
      find.byKey(const ValueKey<String>('webdav-password-field')),
      password,
    );
  }
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('首次信任自签证书：展示 host:port/指纹/有效期，信任后存 pin 并重试成功；取消不写不重试', (
    tester,
  ) async {
    _tall(tester);
    useNetworkGateForTest();
    final memory = _MemorySecretStore();
    final store = WebDavCredentialStore(store: memory);
    final candidate = _cert('ab' * 32);
    var probeCalls = 0;
    Future<void> probe(WebDavCredentials credentials) async {
      probeCalls++;
      if (!credentials.certificates.any((c) => c.matches(candidate))) {
        throw WebDavException(kWebDavErrCertUntrusted, certificate: candidate);
      }
    }

    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _snap(),
          photoSync: _Sync(),
          photoRestore: _Restore(),
          webdavStore: store,
          testWebDav: probe,
        ),
      ),
    );
    await _openWebdavTab(tester);
    await _fillForm(tester);
    await tester.tap(find.byKey(const ValueKey<String>('webdav-test')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('webdav-cert-first-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.webdavCertFirstTitle), findsOneWidget);
    expect(
      find.text(
        _zh.webdavCertFirstBody(
          candidate.hostPort,
          '2028-01-01 UTC',
          _fingerprint(candidate.sha256),
        ),
      ),
      findsOneWidget,
    );
    expect(find.text('取消（推荐）'), findsNothing);
    expect(find.widgetWithText(TextButton, _zh.cancel), findsOneWidget);
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('webdav-cert-first-trust')),
      ),
      isA<FilledButton>(),
    );
    expect(find.text(_zh.webdavCertTrustAction), findsOneWidget);
    expect(probeCalls, 1);

    await tester.tap(
      find.byKey(const ValueKey<String>('webdav-cert-first-trust')),
    );
    await tester.pumpAndSettle();
    expect(probeCalls, 2);
    final stored = WebDavCredentials.fromJsonText(
      memory.values[SecureSecretSlots.webdavCred]!,
    );
    expect(stored.certificates, hasLength(1));
    expect(stored.certificates.single.matches(candidate), isTrue);
    expect(
      find.byKey(const ValueKey<String>('webdav-test-result')),
      findsOneWidget,
    );
    expect(find.text(_zh.webdavTestOk), findsWidgets);

    // 取消路径：不保存 pin，也不二次探测。
    final memory2 = _MemorySecretStore();
    var cancelProbes = 0;
    Future<void> probeCancel(WebDavCredentials credentials) async {
      cancelProbes++;
      throw WebDavException(kWebDavErrCertUntrusted, certificate: candidate);
    }

    await tester.pumpWidget(
      _app(
        CloudPage(
          key: UniqueKey(),
          loadSnapshot: () async => _snap(),
          photoSync: _Sync(),
          photoRestore: _Restore(),
          webdavStore: WebDavCredentialStore(store: memory2),
          testWebDav: probeCancel,
        ),
      ),
    );
    await _openWebdavTab(tester);
    await _fillForm(tester);
    await tester.tap(find.byKey(const ValueKey<String>('webdav-test')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('webdav-cert-first-dialog')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('webdav-cert-first-cancel')),
    );
    await tester.pumpAndSettle();
    expect(cancelProbes, 1);
    expect(memory2.values, isEmpty);
    expect(
      find.byKey(const ValueKey<String>('webdav-test-result')),
      findsNothing,
    );
  });

  testWidgets('证书轮换确认：并排展示旧/新指纹；取消保留旧 pin，确认后替换并重试成功', (tester) async {
    _tall(tester);
    useNetworkGateForTest();
    final oldPin = _cert('11' * 32);
    final newPin = _cert('22' * 32);
    final memory = _MemorySecretStore();
    memory.values[SecureSecretSlots.webdavCred] = jsonEncode(
      WebDavCredentials(
        serverUrl: _url,
        username: 'alice',
        appPassword: 'app-pass',
        certificates: <WebDavCertificateInfo>[oldPin],
      ).toJson(),
    );
    final store = WebDavCredentialStore(store: memory);
    var probeCalls = 0;
    Future<void> probe(WebDavCredentials credentials) async {
      probeCalls++;
      if (!credentials.certificates.any((c) => c.matches(newPin))) {
        throw WebDavException(kWebDavErrCertRotated, certificate: newPin);
      }
    }

    await tester.pumpWidget(
      _app(
        CloudPage(
          loadSnapshot: () async => _snap(
            webdavConfigured: true,
            certs: <WebDavCertificateInfo>[oldPin],
          ),
          photoSync: _Sync(),
          photoRestore: _Restore(),
          webdavStore: store,
          testWebDav: probe,
        ),
      ),
    );
    await _openWebdavTab(tester);
    await tester.tap(find.byKey(const ValueKey<String>('webdav-test')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('webdav-cert-rotate-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.webdavCertRotateTitle), findsOneWidget);
    expect(
      find.text(_zh.webdavCertRotateBody(newPin.hostPort)),
      findsOneWidget,
    );
    expect(
      find.text('${_zh.webdavCertOldFp}：${_fingerprint(oldPin.sha256)}'),
      findsOneWidget,
    );
    expect(
      find.text('${_zh.webdavCertNewFp}：${_fingerprint(newPin.sha256)}'),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(TextButton, _zh.webdavCertCancelRecommended),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('webdav-cert-rotate-trust')),
      ),
      isA<FilledButton>(),
    );
    expect(probeCalls, 1);

    // 取消（推荐）：保留旧 pin，不重试。
    await tester.tap(
      find.byKey(const ValueKey<String>('webdav-cert-rotate-cancel')),
    );
    await tester.pumpAndSettle();
    var stored = WebDavCredentials.fromJsonText(
      memory.values[SecureSecretSlots.webdavCred]!,
    );
    expect(stored.certificates, hasLength(1));
    expect(stored.certificates.single.matches(oldPin), isTrue);
    expect(probeCalls, 1);
    expect(
      find.byKey(const ValueKey<String>('webdav-test-result')),
      findsNothing,
    );

    // 再次测试并确认信任新指纹：替换旧 pin、重试成功。
    await tester.tap(find.byKey(const ValueKey<String>('webdav-test')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('webdav-cert-rotate-dialog')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('webdav-cert-rotate-trust')),
    );
    await tester.pumpAndSettle();
    stored = WebDavCredentials.fromJsonText(
      memory.values[SecureSecretSlots.webdavCred]!,
    );
    expect(stored.certificates, hasLength(1));
    expect(stored.certificates.single.matches(newPin), isTrue);
    expect(stored.certificates.single.matches(oldPin), isFalse);
    expect(probeCalls, 3);
    expect(
      find.byKey(const ValueKey<String>('webdav-test-result')),
      findsOneWidget,
    );
    expect(find.text(_zh.webdavTestOk), findsWidgets);
  });
}
