// B3a：WebDAV 凭据槽隔离、旧凭据兼容、预设/HTTPS 约束与自签证书策略。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/backup_remote_backend.dart';
import 'package:rstar_flutter/src/cloud/secure_secret_store.dart';
import 'package:rstar_flutter/src/cloud/sha256.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';

import 'support/webdav_test_certs.dart';

class _MemoryStore implements SecureSecretStore {
  final Map<String, String> values = <String, String>{};
  final List<String> cleared = <String>[];
  final Set<String> unavailableSlots = <String>{};
  final Set<String> invalidSlots = <String>{};
  bool failSet = false;
  bool corruptReadBack = false;

  @override
  Future<SecureSecretStatus> status(String slot) async {
    if (unavailableSlots.contains(slot)) {
      return const SecureSecretStatus(
        has: false,
        error: kSecureSecretUnavailable,
      );
    }
    if (invalidSlots.contains(slot)) {
      return const SecureSecretStatus(has: false, error: kSecureSecretInvalid);
    }
    if (!SecureSecretSlots.all.contains(slot)) {
      return const SecureSecretStatus(
        has: false,
        error: kSecureSecretUnknownSlot,
      );
    }
    return SecureSecretStatus(has: (values[slot] ?? '').isNotEmpty);
  }

  @override
  Future<String?> get(String slot) async {
    if (corruptReadBack && slot == SecureSecretSlots.webdavCred) {
      return 'corrupted-read-back';
    }
    return values[slot];
  }

  @override
  Future<bool> set(String slot, String value) async {
    if (failSet) return false;
    if (!SecureSecretSlots.all.contains(slot) || value.isEmpty) return false;
    values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    if (!SecureSecretSlots.all.contains(slot)) return false;
    cleared.add(slot);
    values.remove(slot);
    return true;
  }
}

WebDavCertificateInfo _pinA(int port) => WebDavCertificateInfo(
  host: '127.0.0.1',
  port: port,
  sha256: kWebDavTestCertAFingerprint,
  startValidityMs: DateTime.utc(2027, 1, 2).millisecondsSinceEpoch,
  endValidityMs: DateTime.utc(2036, 1, 2).millisecondsSinceEpoch,
);

void main() {
  group('地址与预设', () {
    test('坚果云预设固定地址，自定义无常驻地址', () {
      expect(kWebDavNutstoreUrl, 'https://dav.jianguoyun.com/dav/');
      expect(WebDavPreset.nutstore.url, kWebDavNutstoreUrl);
      expect(WebDavPreset.nutstore.isBuiltIn, isTrue);
      expect(WebDavPreset.custom.isBuiltIn, isFalse);
      expect(WebDavPreset.custom.url, isEmpty);
      expect(WebDavPreset.all.map((p) => p.id), <String>['nutstore', 'custom']);
    });

    test('强制 HTTPS 并补尾斜杠；拒绝明文、凭据、查询与片段', () {
      expect(
        normalizeWebDavServerUrl('https://dav.jianguoyun.com/dav'),
        'https://dav.jianguoyun.com/dav/',
      );
      expect(
        normalizeWebDavServerUrl('  https://Dav.JianguoYun.com/dav/  '),
        'https://dav.jianguoyun.com/dav/',
      );
      expect(
        normalizeWebDavServerUrl(
          'https://nas.example.test:8443/remote.php/dav/files/me',
        ),
        'https://nas.example.test:8443/remote.php/dav/files/me/',
      );
      for (final raw in <String>[
        '',
        'not a url',
        'http://dav.jianguoyun.com/dav/',
        'ftp://example.test/',
        'https://user:pass@example.test/dav/',
        'https://example.test/dav/?x=1',
        'https://example.test/dav/#frag',
        'https:///dav/',
      ]) {
        expect(
          () => normalizeWebDavServerUrl(raw),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.code,
              'code',
              raw.startsWith('http://') || raw.startsWith('ftp://')
                  ? kWebDavErrInsecureEndpoint
                  : kWebDavErrInvalidEndpoint,
            ),
          ),
          reason: raw,
        );
      }
    });
  });

  group('凭据模型与旧格式兼容', () {
    test('字段校验：用户名/密码/根目录', () {
      final ok = WebDavCredentials(
        serverUrl: kWebDavNutstoreUrl,
        username: 'alice@example.test',
        appPassword: 'app-password',
      );
      ok.validate();
      expect(ok.isNutstorePreset, isTrue);
      expect(ok.normalizedRootFolder, 'R星记账备份');
      expect(ok.toJson()['preset'], 'nutstore');

      final custom = WebDavCredentials(
        serverUrl: 'https://nas.example.test/dav/',
        username: 'alice',
        appPassword: 'pw',
        rootFolder: 'backup/rstar',
        presetId: 'custom',
      )..validate();
      expect(custom.normalizedRootFolder, 'backup/rstar');
      expect(custom.isNutstorePreset, isFalse);

      for (final bad in <WebDavCredentials>[
        WebDavCredentials(
          serverUrl: kWebDavNutstoreUrl,
          username: '',
          appPassword: 'pw',
        ),
        WebDavCredentials(
          serverUrl: kWebDavNutstoreUrl,
          username: 'a:b',
          appPassword: 'pw',
        ),
        WebDavCredentials(
          serverUrl: kWebDavNutstoreUrl,
          username: 'ali\nce',
          appPassword: 'pw',
        ),
        WebDavCredentials(
          serverUrl: kWebDavNutstoreUrl,
          username: 'alice',
          appPassword: '',
        ),
        WebDavCredentials(
          serverUrl: kWebDavNutstoreUrl,
          username: 'alice',
          appPassword: 'pa\u0000ss',
        ),
      ]) {
        expect(
          bad.validate,
          throwsA(
            isA<WebDavException>().having(
              (e) => e.code,
              'code',
              kWebDavErrInvalidCredentials,
            ),
          ),
        );
      }
      expect(
        () => WebDavCredentials(
          serverUrl: 'https://nas.example.test/dav/',
          username: 'alice',
          appPassword: 'pw',
          rootFolder: '../outside',
        ).validate(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrInvalidEndpoint,
          ),
        ),
      );
    });

    test('序列化往返保留证书指纹；规范化输入', () {
      final creds = WebDavCredentials(
        serverUrl: 'https://127.0.0.1:9443/dav',
        username: 'alice',
        appPassword: 'secret-password',
        rootFolder: 'R星记账备份',
        presetId: 'custom',
        certificates: <WebDavCertificateInfo>[_pinA(9443)],
      );
      final encoded = jsonEncode(creds.toJson());
      final parsed = WebDavCredentials.fromJsonText(encoded);
      expect(parsed.serverUrl, 'https://127.0.0.1:9443/dav/');
      expect(parsed.username, 'alice');
      expect(parsed.appPassword, 'secret-password');
      expect(parsed.certificates, hasLength(1));
      expect(parsed.certificates.single.sha256, kWebDavTestCertAFingerprint);
      expect(parsed.certificates.single.hostPort, '127.0.0.1:9443');
    });

    test('兼容旧键名 url/user/password/root 与旧证书键', () {
      final legacy = jsonEncode(<String, dynamic>{
        'url': 'https://old.example.test/dav',
        'user': 'old-user',
        'password': 'old-app-password',
        'root': 'legacy-root',
        'certificates': <Map<String, dynamic>>[
          <String, dynamic>{
            'host': 'OLD.EXAMPLE.TEST',
            'port': 443,
            'fingerprint': kWebDavTestCertAFingerprint.toUpperCase(),
            'start_validity_ms': 1767225600000,
            'end_validity_ms': 4102444800000,
          },
        ],
      });
      final parsed = WebDavCredentials.fromJsonText(legacy);
      expect(parsed.serverUrl, 'https://old.example.test/dav/');
      expect(parsed.username, 'old-user');
      expect(parsed.appPassword, 'old-app-password');
      expect(parsed.normalizedRootFolder, 'legacy-root');
      expect(parsed.presetId, 'custom');
      expect(parsed.certificates.single.hostPort, 'old.example.test:443');
      expect(parsed.certificates.single.sha256, kWebDavTestCertAFingerprint);
    });

    test('旧槽位 prefs 常量与旧凭据格式兼容', () {
      expect(kWebDavLegacySlotPrefs, 'rstar_webdav_cred');
      expect(SecureSecretSlots.webdavCred, 'webdav_cred');
      expect(SecureSecretSlots.all, contains(SecureSecretSlots.webdavCred));
      // 旧版仅存 url/user/password 的槽位内容也能读取。
      final old = WebDavCredentials.fromJsonText(
        '{"url":"https://dav.example.test/dav/","user":"u","password":"p"}',
      );
      expect(old.serverUrl, 'https://dav.example.test/dav/');
      expect(old.presetId, 'custom');
    });

    test('非法 JSON、非对象、坏证书与不合规地址都映射凭据无效', () {
      for (final raw in <String>[
        '{bad-json',
        '[]',
        '"text"',
        '{"url":"http://example.test/dav/","user":"u","password":"p"}',
        '{"url":"https://example.test/dav/","user":"","password":"p"}',
        '{"url":"https://example.test/dav/","user":"u","password":""}',
        '{"url":"https://example.test/dav/","user":"u","password":"p","certificates":[{"host":"h","port":443,"sha256":"zz","start_validity_ms":1,"end_validity_ms":2}]}',
        '{"url":"https://example.test/dav/","user":"u","password":"p","certificates":[{"host":"h","port":0,"sha256":"${'a' * 64}","start_validity_ms":1,"end_validity_ms":2}]}',
      ]) {
        expect(
          () => WebDavCredentials.fromJsonText(raw),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.code,
              'code',
              kWebDavErrCredentialInvalid,
            ),
          ),
          reason: raw,
        );
      }
    });

    test('证书指纹规范化与格式校验', () {
      final upper = kWebDavTestCertAFingerprint.toUpperCase();
      expect(normalizeCertFingerprint(upper), kWebDavTestCertAFingerprint);
      expect(
        normalizeCertFingerprint(
          kWebDavTestCertAFingerprint
              .replaceAllMapped(RegExp(r'.{2}'), (m) => '${m[0]}:')
              .toUpperCase(),
        ),
        kWebDavTestCertAFingerprint,
      );
      validateCertFingerprint(kWebDavTestCertAFingerprint);
      for (final bad in <String>['', 'abc', 'g' * 64, 'a' * 63]) {
        expect(
          () => validateCertFingerprint(bad),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.code,
              'code',
              kWebDavErrCertInvalid,
            ),
          ),
        );
      }
    });

    test('共享 sha256Bytes 与已知向量一致', () {
      expect(
        sha256HexOf(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256HexOf(const <int>[]),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('confirm 已信任的 host:port 替换指纹并保留其它 host', () {
      final pinOther = WebDavCertificateInfo(
        host: 'other.example.test',
        port: 443,
        sha256: kWebDavTestCertBFingerprint,
        startValidityMs: 1,
        endValidityMs: 2,
      );
      final creds = WebDavCredentials(
        serverUrl: 'https://dav.example.test/dav/',
        username: 'u',
        appPassword: 'p',
        certificates: <WebDavCertificateInfo>[
          WebDavCertificateInfo(
            host: 'dav.example.test',
            port: 443,
            sha256: kWebDavTestCertAFingerprint,
            startValidityMs: 1,
            endValidityMs: 2,
          ),
          pinOther,
        ],
      );
      final next = creds.withCertificatePin(
        WebDavCertificateInfo(
          host: 'dav.example.test',
          port: 443,
          sha256: kWebDavTestCertBFingerprint,
          startValidityMs: 1,
          endValidityMs: 2,
        ),
      );
      expect(next.certificates, hasLength(2));
      expect(
        next.certificates
            .firstWhere((c) => c.host == 'dav.example.test')
            .sha256,
        kWebDavTestCertBFingerprint,
      );
      expect(
        next.certificates
            .firstWhere((c) => c.host == 'other.example.test')
            .sha256,
        kWebDavTestCertBFingerprint,
      );
    });
  });

  group('自签证书策略', () {
    final start = DateTime.utc(2027, 1, 1, 23, 12, 13);
    final end = DateTime.utc(2036, 12, 29, 23, 12, 13);
    final candidate = WebDavCertificateInfo(
      host: '127.0.0.1',
      port: 8443,
      sha256: kWebDavTestCertAFingerprint,
      startValidityMs: start.millisecondsSinceEpoch,
      endValidityMs: end.millisecondsSinceEpoch,
    );
    final trusted = WebDavCertificateInfo(
      host: '127.0.0.1',
      port: 8443,
      sha256: kWebDavTestCertAFingerprint,
      startValidityMs: start.millisecondsSinceEpoch,
      endValidityMs: end.millisecondsSinceEpoch,
    );
    const policy = WebDavCertificatePolicy();

    test('信任且在有效期通过', () {
      final ok = policy.verify(
        certificate: candidate,
        trusted: <WebDavCertificateInfo>[trusted],
        now: DateTime.utc(2027, 6, 1),
      );
      expect(ok.sha256, kWebDavTestCertAFingerprint);
      expect(ok.hostPort, '127.0.0.1:8443');
    });

    test('未信任与指纹轮换分别报 cert_untrusted / cert_rotated 并带候选', () {
      Object? untrusted;
      try {
        policy.verify(
          certificate: candidate,
          trusted: const <WebDavCertificateInfo>[],
          now: DateTime.utc(2027, 6, 1),
        );
      } catch (e) {
        untrusted = e;
      }
      expect(untrusted, isA<WebDavException>());
      expect((untrusted! as WebDavException).code, kWebDavErrCertUntrusted);
      expect(
        (untrusted as WebDavException).certificate?.sha256,
        kWebDavTestCertAFingerprint,
      );

      final rotatedPin = trusted.copyWithFingerprint(
        kWebDavTestCertBFingerprint,
      );
      Object? rotated;
      try {
        policy.verify(
          certificate: candidate,
          trusted: <WebDavCertificateInfo>[rotatedPin],
          now: DateTime.utc(2027, 6, 1),
        );
      } catch (e) {
        rotated = e;
      }
      expect(rotated, isA<WebDavException>());
      expect((rotated! as WebDavException).code, kWebDavErrCertRotated);
      expect(
        (rotated as WebDavException).certificate?.sha256,
        kWebDavTestCertAFingerprint,
      );
    });

    test('不同 host/port 的指纹不串用', () {
      final otherPort = WebDavCertificateInfo(
        host: '127.0.0.1',
        port: 9443,
        sha256: kWebDavTestCertAFingerprint,
        startValidityMs: trusted.startValidityMs,
        endValidityMs: trusted.endValidityMs,
      );
      expect(
        () => policy.verify(
          certificate: candidate,
          trusted: <WebDavCertificateInfo>[otherPort],
          now: DateTime.utc(2027, 6, 1),
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCertUntrusted,
          ),
        ),
      );
    });

    test('未生效、已过期、有效期倒挂均阻断', () {
      for (final entry in <(DateTime, String)>[
        (DateTime.utc(2026, 12, 31), kWebDavErrCertNotYetValid),
        (DateTime.utc(2037, 1, 1), kWebDavErrCertExpired),
      ]) {
        expect(
          () => policy.verify(
            certificate: candidate,
            trusted: <WebDavCertificateInfo>[trusted],
            now: entry.$1,
          ),
          throwsA(
            isA<WebDavException>().having((e) => e.code, 'code', entry.$2),
          ),
        );
      }
      final inverted = WebDavCertificateInfo(
        host: '127.0.0.1',
        port: 8443,
        sha256: kWebDavTestCertAFingerprint,
        startValidityMs: end.millisecondsSinceEpoch,
        endValidityMs: start.millisecondsSinceEpoch,
      );
      expect(
        () => policy.verify(
          certificate: inverted,
          trusted: <WebDavCertificateInfo>[trusted],
          now: DateTime.utc(2027, 6, 1),
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCertNotYetValid,
          ),
        ),
      );
    });

    test('inspect 以 DER 计算指纹并规范化 host', () {
      final info = policy.inspect(
        host: 'LOCALHOST',
        port: 443,
        der: <int>[1, 2, 3, 4],
        startValidity: start,
        endValidity: end,
      );
      expect(info.host, 'localhost');
      expect(info.sha256, sha256HexOf(<int>[1, 2, 3, 4]));
      expect(info.sha256, hasLength(64));
      expect(info.startValidityMs, start.millisecondsSinceEpoch);
      expect(info.endValidityMs, end.millisecondsSinceEpoch);
    });
  });

  group('凭据槽位存储', () {
    late _MemoryStore memory;
    late WebDavCredentialStore store;

    setUp(() {
      memory = _MemoryStore()
        ..values[SecureSecretSlots.backupPassword] = 'backup-secret'
        ..values[SecureSecretSlots.alipanToken] = 'alipan-secret';
      store = WebDavCredentialStore(store: memory);
    });

    WebDavCredentials sample() => WebDavCredentials(
      serverUrl: kWebDavNutstoreUrl,
      username: 'alice@example.test',
      appPassword: 'app-pass',
      certificates: <WebDavCertificateInfo>[
        WebDavCertificateInfo(
          host: 'dav.jianguoyun.com',
          port: 443,
          sha256: kWebDavTestCertAFingerprint,
          startValidityMs: DateTime.utc(2027, 1, 2).millisecondsSinceEpoch,
          endValidityMs: DateTime.utc(2036, 1, 2).millisecondsSinceEpoch,
        ),
      ],
    );

    test('默认使用独立 webdav_cred 槽；保存、读取、仅清单槽', () async {
      expect(store.slot, SecureSecretSlots.webdavCred);
      expect(await store.load(), isNull);
      expect(await store.save(sample()), isTrue);
      final loaded = await store.load();
      expect(loaded?.username, 'alice@example.test');
      expect(loaded?.certificates.single.sha256, kWebDavTestCertAFingerprint);
      expect(memory.values[SecureSecretSlots.backupPassword], 'backup-secret');
      expect(memory.values[SecureSecretSlots.alipanToken], 'alipan-secret');

      expect(await store.clear(), isTrue);
      expect(memory.cleared, <String>[SecureSecretSlots.webdavCred]);
      expect(memory.values[SecureSecretSlots.backupPassword], 'backup-secret');
      expect(memory.values[SecureSecretSlots.alipanToken], 'alipan-secret');
      expect(await store.load(), isNull);
    });

    test('读取旧槽明文 JSON 兼容', () async {
      memory.values[SecureSecretSlots.webdavCred] = '{"url":"https://old.example.test/dav/","user":"old","password":"pw"}';
      final loaded = await store.load();
      expect(loaded?.serverUrl, 'https://old.example.test/dav/');
      expect(loaded?.username, 'old');
      expect(loaded?.appPassword, 'pw');
    });

    test('槽位不可用/密文无效映射稳定错误码，且不清槽', () async {
      memory.unavailableSlots.add(SecureSecretSlots.webdavCred);
      await expectLater(
        store.load(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCredentialUnavailable,
          ),
        ),
      );
      expect(memory.cleared, isEmpty);

      memory.unavailableSlots.clear();
      memory.invalidSlots.add(SecureSecretSlots.webdavCred);
      await expectLater(
        store.load(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCredentialInvalid,
          ),
        ),
      );
      expect(memory.cleared, isEmpty);
    });

    test('保存失败/读回不一致返回 false；confirmCertificate 更新指纹', () async {
      expect(await store.save(sample()), isTrue);
      final rotated = WebDavCertificateInfo(
        host: 'dav.jianguoyun.com',
        port: 443,
        sha256: kWebDavTestCertBFingerprint,
        startValidityMs: 1,
        endValidityMs: 2,
      );
      final updated = await store.confirmCertificate(rotated);
      expect(updated.certificates.single.sha256, kWebDavTestCertBFingerprint);
      expect(
        (await store.load())?.certificates.single.sha256,
        kWebDavTestCertBFingerprint,
      );
      expect(memory.values[SecureSecretSlots.alipanToken], 'alipan-secret');

      memory.failSet = true;
      expect(await store.save(sample()), isFalse);
      memory.failSet = false;
      memory.corruptReadBack = true;
      expect(await store.save(sample()), isFalse);
      memory.corruptReadBack = false;
    });

    test('confirmCertificate 无凭据或保存失败时抛稳定错误', () async {
      final candidate = WebDavCertificateInfo(
        host: 'dav.jianguoyun.com',
        port: 443,
        sha256: kWebDavTestCertAFingerprint,
        startValidityMs: 1,
        endValidityMs: 2,
      );
      await expectLater(
        store.confirmCertificate(candidate),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCredentialUnavailable,
          ),
        ),
      );
      await store.save(sample());
      memory.failSet = true;
      await expectLater(
        store.confirmCertificate(candidate),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCredentialSaveFailed,
          ),
        ),
      );
      await expectLater(
        store.confirmCertificate(
          WebDavCertificateInfo(
            host: 'dav.jianguoyun.com',
            port: 443,
            sha256: 'bad',
            startValidityMs: 1,
            endValidityMs: 2,
          ),
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrCertInvalid,
          ),
        ),
      );
    });
  });

  group('错误码与双语文案', () {
    final zh = RstarStrings.fromTag('zh');
    final en = RstarStrings.fromTag('en');

    test('所有稳定错误码都有中英非空文案，未知码回退通用文案', () {
      expect(webdavErrorCodes, hasLength(30));
      expect(webdavErrorCodes.toSet(), hasLength(webdavErrorCodes.length));
      for (final code in webdavErrorCodes) {
        expect(code.startsWith('webdav_'), isTrue, reason: code);
        final zhText = webdavErrorText(WebDavException(code), zh);
        final enText = webdavErrorText(WebDavException(code), en);
        expect(zhText.trim(), isNotEmpty, reason: code);
        expect(enText.trim(), isNotEmpty, reason: code);
        expect(zhText, isNot(equals(code)), reason: code);
        expect(enText, isNot(equals(code)), reason: code);
      }
      expect(
        webdavErrorText(const WebDavException('webdav_unknown'), zh),
        zh.webdavErrorHttp,
      );
      expect(
        webdavErrorText(const WebDavException('webdav_unknown'), en),
        en.webdavErrorHttp,
      );
    });

    test('userError 走错误码映射，不泄露底层诊断 message', () {
      const leaky = WebDavException(
        kWebDavErrAuthFailed,
        message: 'internal stack secret token',
      );
      expect(userError(leaky, zh), zh.webdavErrorAuthFailed);
      expect(userError(leaky, en), en.webdavErrorAuthFailed);
      expect(userError(leaky, en), isNot(contains('secret')));
      expect(
        userError(const WebDavException('network_disabled'), zh),
        zh.networkDisabledGeneric,
      );
    });

    test('证书确认与预设文案中英齐全', () {
      for (final s in <RstarStrings>[zh, en]) {
        expect(s.webdavCertificateConfirmUpdate.trim(), isNotEmpty);
        expect(s.webdavPresetNutstore.trim(), isNotEmpty);
        expect(s.webdavPresetCustom.trim(), isNotEmpty);
      }
      expect(zh.webdavPresetNutstore, '坚果云');
      expect(zh.webdavErrorCertRotated, contains('轮换'));
      expect(en.webdavErrorCertRotated.toLowerCase(), contains('changed'));
      // 英文文案不含账单/记账等被其它守卫禁用的词。
      final joined = StringBuffer();
      for (final code in webdavErrorCodes) {
        joined.write(webdavErrorText(WebDavException(code), en));
        joined.write(' ');
      }
      joined
        ..write(en.webdavCertificateConfirmUpdate)
        ..write(' ')
        ..write(en.webdavPresetNutstore)
        ..write(' ')
        ..write(en.webdavPresetCustom);
      final lower = joined.toString().toLowerCase();
      for (final banned in <String>[
        'ledger',
        'bill',
        'alipan',
        'auto-bookkeeping',
      ]) {
        expect(lower, isNot(contains(banned)), reason: banned);
      }
    });
  });

  group('路径辅助', () {
    test('规范化相对路径并拒绝越界', () {
      expect(normalizeBackupRemotePath(''), '');
      expect(normalizeBackupRemotePath('v5/rstar-a.rstar'), 'v5/rstar-a.rstar');
      expect(normalizeBackupRemotePath('/photos//a.jpg'), 'photos/a.jpg');
      expect(backupRemoteBasename('v5/rstar-a.rstar'), 'rstar-a.rstar');
      expect(backupRemoteBasename(''), '');
      for (final bad in <String>['..', 'a/../b', './a', 'a/\u0001b']) {
        expect(
          () => normalizeBackupRemotePath(bad),
          throwsA(isA<FormatException>()),
          reason: bad,
        );
      }
    });
  });
}

extension on WebDavCertificateInfo {
  WebDavCertificateInfo copyWithFingerprint(String sha256) =>
      WebDavCertificateInfo(
        host: host,
        port: port,
        sha256: sha256,
        startValidityMs: startValidityMs,
        endValidityMs: endValidityMs,
      );
}
