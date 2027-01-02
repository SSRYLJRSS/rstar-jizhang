// B3b-1：统一备份设置/迁移/默认值/防抖、设备身份与命名、WebDAV 百分号编码。
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

const MethodChannel _platformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.configs);

  final Map<String, String> configs;
  final List<(String, String)> writes = <(String, String)>[];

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
      writes.add((key, value));
      configs[key] = value;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeConfigApi api;

  setUp(() {
    api = _FakeConfigApi(<String, String>{});
    RustLib.initMock(api: api);
    BackupSettingsStore.resetForTest();
  });

  tearDown(() {
    RustLib.dispose();
  });

  test('默认设置：自动开/24h/仅Wi-Fi开/快速同步关/10份/30天/保底3/四域', () {
    const s = BackupSettings();
    expect(s.autoBackup, isTrue);
    expect(s.autoBackupIntervalHours, 24);
    expect(s.retentionMode, BackupRetentionMode.count);
    expect(s.retentionCount, 10);
    expect(s.retentionDays, 30);
    expect(s.wifiOnly, isTrue);
    expect(s.quickSync, isFalse);
    expect(s.domains, kBackupDomainOrder);
    expect(kBackupRetentionFloorCount, 3);
    expect(kBackupIntervalHourOptions, <int>[6, 12, 24, 72, 168]);
    expect(kBackupRetentionCountOptions, <int>[5, 10, 20, 50]);
    expect(kBackupRetentionDayOptions, <int>[7, 30, 90]);
  });

  test('选项归一化：非法/缺失回落默认', () {
    for (final h in kBackupIntervalHourOptions) {
      expect(normalizeBackupIntervalHours(h), h);
    }
    expect(normalizeBackupIntervalHours(null), 24);
    expect(normalizeBackupIntervalHours(0), 24);
    expect(normalizeBackupIntervalHours(48), 24);
    for (final c in kBackupRetentionCountOptions) {
      expect(normalizeBackupRetentionCount(c), c);
    }
    expect(normalizeBackupRetentionCount(null), 10);
    expect(normalizeBackupRetentionCount(3), 10);
    // 旧键兼容解析保留正整数原值（旧 UI 的 3 合法），与保存时选项校验分离。
    expect(parseLegacyBackupRetentionCount(3), 3);
    expect(parseLegacyBackupRetentionCount(1), 1);
    expect(parseLegacyBackupRetentionCount(20), 20);
    expect(parseLegacyBackupRetentionCount(null), 10);
    expect(parseLegacyBackupRetentionCount(0), 10);
    expect(parseLegacyBackupRetentionCount(-3), 10);
    for (final d in kBackupRetentionDayOptions) {
      expect(normalizeBackupRetentionDays(d), d);
    }
    expect(normalizeBackupRetentionDays(null), 30);
    expect(normalizeBackupRetentionDays(14), 30);
    expect(parseBackupRetentionMode('days'), BackupRetentionMode.days);
    expect(parseBackupRetentionMode('count'), BackupRetentionMode.count);
    expect(parseBackupRetentionMode(''), BackupRetentionMode.count);
    expect(parseBackupRetentionMode('weird'), BackupRetentionMode.count);
  });

  test('自动备份间隔/防抖：5 分钟内不触发，时钟回拨保守跳过', () {
    const now = 1_000_000_000_000;
    expect(
      shouldRunAutoBackup(nowMs: now, lastMs: 0, intervalHours: 24),
      isTrue,
    );
    expect(
      shouldRunAutoBackup(
        nowMs: now,
        lastMs: now - 24 * 3600 * 1000 + 1,
        intervalHours: 24,
      ),
      isFalse,
    );
    expect(
      shouldRunAutoBackup(
        nowMs: now,
        lastMs: now - 24 * 3600 * 1000,
        intervalHours: 24,
      ),
      isTrue,
    );
    expect(
      shouldRunAutoBackup(nowMs: now, lastMs: now + 1, intervalHours: 24),
      isFalse,
    );
    // 上次尝试在 5 分钟防抖窗口内：即使从未成功也不触发。
    expect(
      isAutoBackupDebounced(
        nowMs: now,
        lastAttemptMs: now - kBackupMinAutoDebounceMs + 1,
      ),
      isTrue,
    );
    expect(
      isAutoBackupDebounced(
        nowMs: now,
        lastAttemptMs: now - kBackupMinAutoDebounceMs,
      ),
      isFalse,
    );
    expect(
      shouldRunAutoBackup(
        nowMs: now,
        lastMs: 0,
        intervalHours: 24,
        lastAttemptMs: now - 60_000,
      ),
      isFalse,
    );
    expect(
      shouldRunAutoBackup(
        nowMs: now,
        lastMs: 0,
        intervalHours: 24,
        lastAttemptMs: now - kBackupMinAutoDebounceMs,
      ),
      isTrue,
    );
    // 时钟回拨（上次尝试时间在“未来”）：防抖保守跳过，不因负差值误判可跑。
    expect(isAutoBackupDebounced(nowMs: now, lastAttemptMs: now + 1), isTrue);
    expect(
      shouldRunAutoBackup(
        nowMs: now,
        lastMs: 0,
        intervalHours: 24,
        lastAttemptMs: now + 10 * 60 * 1000,
      ),
      isFalse,
    );
    // 上次成功时间在未来（跨设备/时钟回拨）：同样保守跳过。
    expect(
      shouldRunAutoBackup(
        nowMs: now,
        lastMs: now + 10 * 60 * 1000,
        intervalHours: 24,
      ),
      isFalse,
    );
  });

  test('backup_domains 解析/编码：规范序、去重、空回落四域', () {
    expect(parseBackupDomains(''), kBackupDomainOrder);
    expect(parseBackupDomains('["rules","ledger","rules"]'), <String>[
      'ledger',
      'rules',
    ]);
    expect(parseBackupDomains('photos,settings'), <String>[
      'settings',
      'photos',
    ]);
    expect(parseBackupDomains('unknown'), kBackupDomainOrder);
    expect(
      encodeBackupDomains(<String>['photos', 'ledger', 'photos']),
      '["ledger","photos"]',
    );
    expect(
      encodeBackupDomains(<String>['nope']),
      '["ledger","settings","rules","photos"]',
    );
  });

  test('load 空配置返回默认值', () async {
    final s = await BackupSettingsStore.load();
    expect(s.autoBackup, isTrue);
    expect(s.autoBackupIntervalHours, 24);
    expect(s.retentionMode, BackupRetentionMode.count);
    expect(s.retentionCount, 10);
    expect(s.retentionDays, 30);
    expect(s.wifiOnly, isTrue);
    expect(s.quickSync, isFalse);
    expect(s.domains, kBackupDomainOrder);
  });

  test('save 写回统一新键，load 往返一致且不动旧键', () async {
    api.configs[kLegacyAlipanAutoKey] = '1';
    api.configs[kLegacyAlipanKeepKey] = '20';
    api.configs[kLegacyAlipanUploadModeKey] = 'daily';
    const input = BackupSettings(
      autoBackup: false,
      autoBackupIntervalHours: 72,
      retentionMode: BackupRetentionMode.days,
      retentionCount: 20,
      retentionDays: 90,
      wifiOnly: false,
      quickSync: true,
      domains: <String>['ledger', 'rules'],
    );
    await BackupSettingsStore.save(input);
    expect(api.configs[kAutoBackupKey], '0');
    expect(api.configs[kAutoBackupIntervalKey], '72');
    expect(api.configs[kBackupRetentionModeKey], 'days');
    expect(api.configs[kBackupRetentionDaysKey], '90');
    expect(api.configs[kAutoBackupKeepKey], '20');
    expect(api.configs[kBackupWifiOnlyKey], '0');
    expect(api.configs[kBackupQuickSyncKey], '1');
    expect(api.configs[kBackupDomainsKey], '["ledger","rules"]');
    // 旧键保持原值。
    expect(api.configs[kLegacyAlipanAutoKey], '1');
    expect(api.configs[kLegacyAlipanKeepKey], '20');
    expect(api.configs[kLegacyAlipanUploadModeKey], 'daily');

    final loaded = await BackupSettingsStore.load();
    expect(loaded.autoBackup, isFalse);
    expect(loaded.autoBackupIntervalHours, 72);
    expect(loaded.retentionMode, BackupRetentionMode.days);
    expect(loaded.retentionCount, 20);
    expect(loaded.retentionDays, 90);
    expect(loaded.wifiOnly, isFalse);
    expect(loaded.quickSync, isTrue);
    expect(loaded.domains, <String>['ledger', 'rules']);
  });

  test('load 旧键兼容回退：alipan_auto/alipan_keep/alipan_upload_mode', () async {
    api.configs
      ..[kLegacyAlipanAutoKey] = '0'
      ..[kLegacyAlipanKeepKey] = '50'
      ..[kLegacyAlipanUploadModeKey] = 'instant';
    final s = await BackupSettingsStore.load();
    expect(s.autoBackup, isFalse);
    expect(s.retentionCount, 50);
    expect(s.quickSync, isTrue);
    expect(s.wifiOnly, isTrue);
    expect(s.retentionMode, BackupRetentionMode.count);
    expect(s.retentionDays, 30);
  });

  test('迁移旧本地/阿里云盘两套设置：幂等、保留旧键、不覆盖已设新键', () async {
    api.configs
      ..[kLegacyAlipanAutoKey] = '0'
      ..[kLegacyAlipanKeepKey] = '20'
      ..[kLegacyAlipanUploadModeKey] = 'instant';

    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isTrue);
    expect(api.configs[kAutoBackupKey], '0');
    expect(api.configs[kAutoBackupIntervalKey], '24');
    expect(api.configs[kAutoBackupKeepKey], '20');
    expect(api.configs[kBackupRetentionModeKey], 'count');
    expect(api.configs[kBackupRetentionDaysKey], '30');
    expect(api.configs[kBackupWifiOnlyKey], '1');
    expect(api.configs[kBackupQuickSyncKey], '1');
    expect(
      api.configs[kBackupDomainsKey],
      '["ledger","settings","rules","photos"]',
    );
    // 旧键原样保留。
    expect(api.configs[kLegacyAlipanAutoKey], '0');
    expect(api.configs[kLegacyAlipanKeepKey], '20');
    expect(api.configs[kLegacyAlipanUploadModeKey], 'instant');

    final writesAfterFirst = api.writes.length;
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isFalse);
    expect(api.writes.length, writesAfterFirst);
    expect(api.configs[kAutoBackupKey], '0');

    // 已存在的新键/旧本地键不被迁移覆盖。
    api.configs
      ..clear()
      ..addAll(<String, String>{
        kAutoBackupKey: '1',
        kAutoBackupIntervalKey: '72',
        kAutoBackupKeepKey: '50',
        kBackupQuickSyncKey: '0',
        kLegacyAlipanAutoKey: '0',
        kLegacyAlipanKeepKey: '5',
        kLegacyAlipanUploadModeKey: 'instant',
      });
    api.writes.clear();
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isTrue);
    expect(api.configs[kAutoBackupKey], '1');
    expect(api.configs[kAutoBackupIntervalKey], '72');
    expect(api.configs[kAutoBackupKeepKey], '50');
    expect(api.configs[kBackupQuickSyncKey], '0');
    expect(api.configs[kLegacyAlipanAutoKey], '0');
    expect(api.configs[kLegacyAlipanKeepKey], '5');
  });

  test('旧本地 auto_backup_keep=3：load 保留 3，迁移不写成 10', () async {
    api.configs[kAutoBackupKeepKey] = '3';

    expect((await BackupSettingsStore.load()).retentionCount, 3);
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isTrue);
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs.containsKey(kLegacyAlipanKeepKey), isFalse);
    expect(
      api.writes.where((w) => w.$1 == kAutoBackupKeepKey).toList(),
      isEmpty,
    );
    expect((await BackupSettingsStore.load()).retentionCount, 3);

    final writesAfterFirst = api.writes.length;
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isFalse);
    expect(api.writes.length, writesAfterFirst);
    expect(api.configs[kAutoBackupKeepKey], '3');
  });

  test('仅旧云盘 alipan_keep=3：迁移写原值 3、幂等且保留旧键', () async {
    api.configs[kLegacyAlipanKeepKey] = '3';

    expect((await BackupSettingsStore.load()).retentionCount, 3);
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isTrue);
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs[kLegacyAlipanKeepKey], '3');
    expect((await BackupSettingsStore.load()).retentionCount, 3);

    final writesAfterFirst = api.writes.length;
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isFalse);
    expect(api.writes.length, writesAfterFirst);
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs[kLegacyAlipanKeepKey], '3');
  });

  test('本地 auto_backup_keep=3 与云盘 alipan_keep=20 并存：本地优先保留 3', () async {
    api.configs
      ..[kAutoBackupKeepKey] = '3'
      ..[kLegacyAlipanKeepKey] = '20';

    expect((await BackupSettingsStore.load()).retentionCount, 3);
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isTrue);
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs[kLegacyAlipanKeepKey], '20');
    expect((await BackupSettingsStore.load()).retentionCount, 3);

    final writesAfterFirst = api.writes.length;
    expect(await BackupSettingsStore.migrateLegacyIfNeeded(), isFalse);
    expect(api.writes.length, writesAfterFirst);
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs[kLegacyAlipanKeepKey], '20');
  });

  test('设备名规范化：trim/空格与非法字符转 -/空回退 phone/≤24 字符', () {
    expect(normalizeBackupDeviceName(''), 'phone');
    expect(normalizeBackupDeviceName('   '), 'phone');
    expect(normalizeBackupDeviceName('  Xiaomi 13 Pro  '), 'Xiaomi-13-Pro');
    expect(normalizeBackupDeviceName('samsung / SM-G9980'), 'samsung-SM-G9980');
    expect(normalizeBackupDeviceName('a//b:c*d?"<>|'), 'a-b-c-d');
    expect(normalizeBackupDeviceName('小米 14 Ultra'), '小米-14-Ultra');
    final long = normalizeBackupDeviceName(
      'abcdefghijklmnopqrstuvwxyz0123456789',
    );
    expect(long.runes.length, 24);
    expect(long, 'abcdefghijklmnopqrstuvwx');
    // 第 24 个字符为分隔符时截断后不保留尾随 '-'。
    expect(
      normalizeBackupDeviceName('abcdefghijklmnopqrstuvw xyz'),
      'abcdefghijklmnopqrstuvw',
    );
  });

  test('install4 生成：4 位小写 hex，避开既有值碰撞', () {
    final first = generateInstall4(random: Random(7));
    expect(RegExp(r'^[0-9a-f]{4}$').hasMatch(first), isTrue);
    final second = generateInstall4(random: Random(7), avoid: <String>{first});
    expect(second, isNot(first));
    expect(isValidInstall4(second), isTrue);
  });

  test('ensureBackupInstallId：复用已存合法值/重生成非法值并落盘', () async {
    api.configs[kBackupInstallIdKey] = 'a1b2';
    expect(
      await ensureBackupInstallId(
        existingInstallIds: <String>{'a1b2'},
        random: Random(1),
      ),
      'a1b2',
    );
    expect(api.writes, isEmpty);

    api.configs[kBackupInstallIdKey] = 'XYZ';
    final generated = await ensureBackupInstallId(
      existingInstallIds: <String>{'0000', 'ffff'},
      random: Random(1),
    );
    expect(isValidInstall4(generated), isTrue);
    expect(generated, isNot('0000'));
    expect(generated, isNot('ffff'));
    expect(api.configs[kBackupInstallIdKey], generated);
  });

  test('resolveBackupDeviceName：配置覆盖优先；缺失回退 deviceLabel', () async {
    api.configs[kBackupDeviceNameKey] = 'My Phone 16';
    expect(await resolveBackupDeviceName(), 'My-Phone-16');

    api.configs.remove(kBackupDeviceNameKey);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, (call) async {
          if (call.method == 'deviceLabel') return 'Xiaomi 13 Pro';
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_platformChannel, null),
    );
    expect(await resolveBackupDeviceName(), 'Xiaomi-13-Pro');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, null);
    expect(await resolveBackupDeviceName(), 'phone');
  });

  test('resolveBackupIdentity：真实设备名 + 落盘 install4', () async {
    api.configs[kBackupDeviceNameKey] = 'Xiaomi 13 Pro';
    final identity = await resolveBackupIdentity(random: Random(3));
    expect(identity.deviceName, 'Xiaomi-13-Pro');
    expect(isValidInstall4(identity.installId), isTrue);
    expect(api.configs[kBackupInstallIdKey], identity.installId);
  });

  test('文件名生成/校验/同秒冲突追 -1：UTC 时间戳', () {
    final ms = DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch;
    expect(formatBackupUtcStamp(ms), '20260102-030405');
    final name = buildRstarBackupFileName(
      deviceName: 'Xiaomi 13 Pro',
      installId: 'a1b2',
      nowMs: ms,
      auto: false,
    );
    expect(name, 'rstar-Xiaomi-13-Pro-a1b2-20260102-030405-manual.rstar');
    final autoName = buildRstarBackupFileName(
      deviceName: 'Xiaomi 13 Pro',
      installId: 'a1b2',
      nowMs: ms,
      auto: true,
    );
    expect(autoName, endsWith('-auto.rstar'));
    expect(isValidRstarBackupName(name), isTrue);
    expect(
      isValidRstarBackupName('rstar-backup-20260102-030405.rstar'),
      isFalse,
    );

    final parsed = parseRstarBackupName(name)!;
    expect(parsed.deviceName, 'Xiaomi-13-Pro');
    expect(parsed.installId, 'a1b2');
    expect(parsed.stamp, '20260102-030405');
    expect(parsed.auto, isFalse);
    expect(parsed.collisionIndex, 0);

    final base = buildRstarBackupBaseName(
      deviceName: 'Xiaomi 13 Pro',
      installId: 'a1b2',
      nowMs: ms,
      auto: false,
    );
    expect(rstarBackupCandidateName(base, 0), name);
    expect(
      rstarBackupCandidateName(base, 1),
      'rstar-Xiaomi-13-Pro-a1b2-20260102-030405-manual-1.rstar',
    );
    final exists = <String>{name, rstarBackupCandidateName(base, 1)};
    final unique = resolveUniqueRstarBackupName(base, exists: exists.contains);
    expect(unique, 'rstar-Xiaomi-13-Pro-a1b2-20260102-030405-manual-2.rstar');
    expect(parseRstarBackupName(unique)!.collisionIndex, 2);
    expect(
      parseRstarBackupName('rstar-phone-a1b2-20261399-999999-auto.rstar'),
      isNull,
    );
  });

  test('collectInstallIdsForDevice 只收集同设备名段的 install4', () {
    final ids = collectInstallIdsForDevice(<String>[
      'rstar-Xiaomi-13-Pro-a1b2-20260102-030405-manual.rstar',
      'rstar-Xiaomi-13-Pro-ffff-20260102-030406-auto-1.rstar',
      'rstar-Other-1234-20260102-030405-manual.rstar',
      'legacy-backup.rstar',
    ], deviceName: 'Xiaomi 13 Pro');
    expect(ids, <String>{'a1b2', 'ffff'});
  });

  test('WebDAV 路径百分号编码：保留分隔符、编码空格/中文/保留字符', () {
    expect(
      percentEncodeWebDavPath(
        'R星记账备份/v5/rstar-Xiaomi 13 Pro-a1b2-20260102-030405-manual.rstar',
      ),
      'R%E6%98%9F%E8%AE%B0%E8%B4%A6%E5%A4%87%E4%BB%BD/v5/'
      'rstar-Xiaomi%2013%20Pro-a1b2-20260102-030405-manual.rstar',
    );
    expect(percentEncodeWebDavSegment('a b+c?d#e%f'), 'a%20b%2Bc%3Fd%23e%25f');
    expect(percentEncodeWebDavPath('/'), '');
  });
}
