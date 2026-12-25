// 统一备份记录：时间解析、倒序、来源/旧目录标记与云端过滤。
//
// 全部用合成元数据，不读真实目录或网络。
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_records.dart';
import 'package:rstar_flutter/src/rust/api.dart';

BackupFileDto _db({
  required String name,
  required int createdMs,
  String path = '',
  bool legacy = false,
  int detailCount = 3,
  bool valid = true,
}) => BackupFileDto(
  path: path,
  name: name,
  sizeBytes: 1024,
  createdMs: createdMs,
  detailCount: detailCount,
  amountSumCents: 0,
  schemaVersion: 1,
  valid: valid,
  legacy: legacy,
);

void main() {
  group('时间解析', () {
    test('文件名里的 UTC 时间戳按 UTC 解释', () {
      final ms = parseBackupNameMs('rstar-20260102-030405.rstar');
      expect(ms, DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch);
    });

    test('非法日期与无时间戳返回 null', () {
      expect(parseBackupNameMs('rstar-20261340-000000.rstar'), isNull);
      expect(parseBackupNameMs('rstar-backup.rstar'), isNull);
      expect(parseBackupNameMs('rstar-20260102-030405.db'), isNotNull);
    });

    test('云端 created_at 支持 RFC3339 与空格分隔', () {
      expect(
        parseCloudCreatedMs('2026-01-02T03:04:05Z'),
        DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch,
      );
      // 无时区后缀按本机时区解释（与 Dart 默认一致）。
      expect(
        parseCloudCreatedMs('2026-01-02 03:04:05'),
        DateTime(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch,
      );
      expect(parseCloudCreatedMs(''), 0);
    });
  });

  group('记录合并', () {
    test('本地与云端按时间倒序，旧目录保留只读标记', () {
      final records = buildBackupRecords(
        localBundles: const <RstarFileInfo>[
          RstarFileInfo(
            path: '/new/rstar-20260101-000000.rstar',
            name: 'rstar-20260101-000000.rstar',
            sizeBytes: 2048,
            createdMs: 0,
            encrypted: true,
          ),
          RstarFileInfo(
            path: '/legacy/rstar-20250101-000000.rstar',
            name: 'rstar-20250101-000000.rstar',
            sizeBytes: 1024,
            createdMs: 0,
            encrypted: false,
          ),
        ],
        localDbs: <BackupFileDto>[
          _db(
            name: 'rstar-20251231-235959.db',
            createdMs: 0,
            path: '/new/rstar-20251231-235959.db',
          ),
        ],
        cloudFiles: <AlipanFile>[
          AlipanFile(
            fileId: 'c1',
            name: 'rstar-20260102-000000.db',
            size: 4096,
            createdAt: '',
          ),
          AlipanFile(
            fileId: 'c2',
            name: 'rstar-20240101-000000.rstar',
            size: 512,
            createdAt: '',
            legacyFolder: true,
          ),
          AlipanFile(fileId: 'c3', name: 'notes.txt', size: 1, createdAt: ''),
        ],
        legacyDir: '/legacy',
      );

      // 云端 .txt 被过滤；其余按解析时间倒序。
      expect(records.map((r) => r.name), <String>[
        'rstar-20260102-000000.db',
        'rstar-20260101-000000.rstar',
        'rstar-20251231-235959.db',
        'rstar-20250101-000000.rstar',
        'rstar-20240101-000000.rstar',
      ]);
      final legacyLocal = records.firstWhere(
        (r) => r.name == 'rstar-20250101-000000.rstar',
      );
      expect(legacyLocal.legacy, isTrue);
      expect(legacyLocal.deletable, isFalse);
      expect(legacyLocal.source, BackupRecordSource.localRstar);
      expect(legacyLocal.encrypted, isFalse);

      final legacyCloud = records.last;
      expect(legacyCloud.legacy, isTrue);
      expect(legacyCloud.isCloud, isTrue);
      expect(legacyCloud.deletable, isFalse);

      final cloudDb = records.first;
      expect(cloudDb.isCloud, isTrue);
      expect(cloudDb.isDb, isTrue);
      expect(cloudDb.fileId, 'c1');
    });

    test('文件名无时间戳时回退 createdMs / 云端 created_at', () {
      final records = buildBackupRecords(
        localBundles: const <RstarFileInfo>[],
        localDbs: <BackupFileDto>[
          _db(name: 'manual.db', createdMs: 1000, path: '/b/manual.db'),
        ],
        cloudFiles: <AlipanFile>[
          AlipanFile(
            fileId: 'c1',
            name: 'manual-cloud.db',
            size: 10,
            createdAt: '2026-01-02 03:04:05',
          ),
        ],
      );
      expect(records.first.name, 'manual-cloud.db');
      expect(
        records.first.createdMs,
        DateTime(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch,
      );
      expect(records.last.createdMs, 1000);
    });
  });
}
