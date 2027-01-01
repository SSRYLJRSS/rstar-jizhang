// B1b2 公共边界回归：存储空间预检（不足/查询失败/恰好足够）、错误文案映射、
// SAF 另存三态（saved/cancelled/failed）与共享临时文件清理。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/platform/storage_space.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ensureStorageSpace', () {
    test('足够与恰好相等通过，路径与需求字节原样传入', () async {
      final seen = <(String, int)>[];
      Future<void> run(int required, int? free) => ensureStorageSpace(
        path: '/data/files',
        requiredBytes: required,
        freeBytes: (path) async {
          seen.add((path, required));
          return free;
        },
      );
      await run(100, 101);
      await run(100, 100);
      expect(seen, <(String, int)>[('/data/files', 100), ('/data/files', 100)]);
    });

    test('不足与查询失败（null）抛 InsufficientStorageException 并带稳定标记', () async {
      await expectLater(
        ensureStorageSpace(
          path: '/data/files',
          requiredBytes: 100,
          freeBytes: (_) async => 99,
        ),
        throwsA(
          isA<InsufficientStorageException>()
              .having((e) => e.requiredBytes, 'required', 100)
              .having((e) => e.availableBytes, 'available', 99)
              .having((e) => e.toString(), 'marker', kStorageSpaceErrorMarker),
        ),
      );
      await expectLater(
        ensureStorageSpace(
          path: '/data/files',
          requiredBytes: 0,
          freeBytes: (_) async => null,
        ),
        throwsA(
          isA<InsufficientStorageException>().having(
            (e) => e.availableBytes,
            'available',
            isNull,
          ),
        ),
      );
    });

    test('userError 将异常与标记优先映射为本地化空间不足文案', () {
      const e = InsufficientStorageException(
        requiredBytes: 10,
        availableBytes: 1,
      );
      for (final s in <RstarStrings>[zh, en]) {
        expect(userError(e, s), s.storageSpaceInsufficient);
        expect(
          userError(Exception('prefix $kStorageSpaceErrorMarker suffix'), s),
          s.storageSpaceInsufficient,
        );
        expect(
          userError(e, s, fallback: s.msgSaveFailed),
          s.storageSpaceInsufficient,
        );
      }
      expect(zh.storageSpaceInsufficient, isNot(zh.errStorage));
      expect(en.storageSpaceInsufficient, isNot(en.errStorage));
    });

    test('userError 将凭据槽瞬时不可用映射为通用存储错误文案（不误报需重新登录）', () {
      final e = AlipanException(
        '凭据存储暂时不可用，请稍后重试',
        code: kAlipanKeystoreUnavailable,
      );
      for (final s in <RstarStrings>[zh, en]) {
        expect(userError(e, s), s.errStorage);
        expect(userError(e, s), isNot(contains('重新登录')));
        expect(userError(e, s, fallback: s.msgSaveFailed), s.errStorage);
      }
    });
  });

  group('SAF 另存三态与清理', () {
    const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
    TestDefaultBinaryMessenger messenger() =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() {
      messenger().setMockMethodCallHandler(channel, (call) async => null);
    });

    tearDown(() {
      messenger().setMockMethodCallHandler(channel, null);
    });

    void respond(Object? Function(MethodCall call) handler) {
      messenger().setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'saveFileAs') return null;
        return handler(call);
      });
    }

    test(
      'saveFileAsResult：true=saved、false/null=cancelled、异常=failed',
      () async {
        Object? result = true;
        Object? thrown;
        respond((_) {
          if (thrown != null) throw thrown;
          return result;
        });

        expect(
          await PlatformChannel.saveFileAsResult('/tmp/a', 'a.rstar'),
          SaveFileAsResult.saved,
        );
        result = false;
        expect(
          await PlatformChannel.saveFileAsResult('/tmp/a', 'a.rstar'),
          SaveFileAsResult.cancelled,
        );
        result = null;
        expect(
          await PlatformChannel.saveFileAsResult('/tmp/a', 'a.rstar'),
          SaveFileAsResult.cancelled,
        );
        thrown = PlatformException(code: 'io');
        expect(
          await PlatformChannel.saveFileAsResult('/tmp/a', 'a.rstar'),
          SaveFileAsResult.failed,
        );
        // 旧 bool 签名只把 saved 视为成功。
        expect(await PlatformChannel.saveFileAs('/tmp/a', 'a.rstar'), isFalse);
        thrown = null;
        result = true;
        expect(await PlatformChannel.saveFileAs('/tmp/a', 'a.rstar'), isTrue);
      },
    );

    test('saveBackupFileAs 与 PhotoPackageGateway 三态映射一致', () async {
      Object? result = true;
      Object? thrown;
      respond((_) {
        if (thrown != null) throw thrown;
        return result;
      });
      final gateway = const PhotoPackageGateway();

      result = true;
      expect(
        await saveBackupFileAs('/tmp/a', 'a.rstar'),
        BackupSaveResult.saved,
      );
      expect(await gateway.saveFileAs('/tmp/a', 'a.rstar'), isTrue);

      result = false;
      expect(
        await saveBackupFileAs('/tmp/a', 'a.rstar'),
        BackupSaveResult.cancelled,
      );
      expect(await gateway.saveFileAs('/tmp/a', 'a.rstar'), isFalse);

      result = null;
      expect(
        await saveBackupFileAs('/tmp/a', 'a.rstar'),
        BackupSaveResult.cancelled,
      );
      expect(await gateway.saveFileAs('/tmp/a', 'a.rstar'), isFalse);

      thrown = PlatformException(code: 'io');
      expect(
        await saveBackupFileAs('/tmp/a', 'a.rstar'),
        BackupSaveResult.failed,
      );
      expect(await gateway.saveFileAs('/tmp/a', 'a.rstar'), isNull);
    });

    test('cleanupTempFile 同步删除（调用后立即可见）、空/不存在/失败不抛', () async {
      final dir = await Directory.systemTemp.createTemp('rstar-tmp-clean-');
      try {
        final file = File('${dir.path}/tmp.bin')..writeAsBytesSync(<int>[1]);
        final pending = cleanupTempFile(file.path);
        expect(file.existsSync(), isFalse);
        await pending;
        expect(file.existsSync(), isFalse);

        await cleanupTempFile(null);
        await cleanupTempFile('');
        await cleanupTempFile('${dir.path}/missing.bin');
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });
  });
}
