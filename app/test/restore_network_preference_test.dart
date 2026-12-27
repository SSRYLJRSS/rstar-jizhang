// Q1-C 恢复联网开关策略回归（ADR-0091）：捕获/单次刷新/回写/notice 分支。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/restore_network_preference.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';

class _FakeConfig {
  _FakeConfig({this.read, this.writeError});

  Future<String> Function(String key)? read;
  Object? writeError;
  int reads = 0;
  final List<(String, String)> writes = <(String, String)>[];

  Future<String> readConfig(String key) {
    reads++;
    return read!(key);
  }

  Future<void> writeConfig(String key, String value) async {
    writes.add((key, value));
    if (writeError != null) throw writeError!;
  }
}

NetworkGate _gateWith(_FakeConfig config) =>
    NetworkGate(readConfig: config.readConfig, writeConfig: config.writeConfig);

void main() {
  test('已加载时直接取本机意图，不额外读配置；override 不影响访问器', () async {
    final config = _FakeConfig(read: (_) async => '0');
    final gate = _gateWith(config);
    await gate.attachStoreAndReload();
    expect(config.reads, 1);

    expect(
      await captureRestoreNetworkIntent(gate: gate),
      RestoreNetworkIntent.off,
    );
    expect(config.reads, 1);
    gate.overrideForTest(enabled: true);
    expect(
      await captureRestoreNetworkIntent(gate: gate),
      RestoreNetworkIntent.off,
    );
    expect(config.reads, 1);

    final onGate = _gateWith(_FakeConfig(read: (_) async => '1'));
    await onGate.attachStoreAndReload();
    onGate.overrideForTest(enabled: false);
    expect(
      await captureRestoreNetworkIntent(gate: onGate),
      RestoreNetworkIntent.on,
    );
  });

  test('未加载时按旧库值捕获：0/false=off，1/缺失/未知=on，读异常=unreadable', () async {
    for (final raw in <String>['0', ' FALSE ']) {
      final gate = _gateWith(_FakeConfig(read: (_) async => raw));
      expect(
        await captureRestoreNetworkIntent(gate: gate),
        RestoreNetworkIntent.off,
      );
    }
    for (final raw in <String>['1', ' true ', '', 'garbage']) {
      final gate = _gateWith(_FakeConfig(read: (_) async => raw));
      expect(
        await captureRestoreNetworkIntent(gate: gate),
        RestoreNetworkIntent.on,
      );
    }
    final failing = _gateWith(
      _FakeConfig(read: (_) async => throw StateError('db closed')),
    );
    expect(
      await captureRestoreNetworkIntent(gate: failing),
      RestoreNetworkIntent.unreadable,
    );
  });

  test('本机关 + 恢复开/缺失：回写 0 一次并返回 keptOff；恢复后只读一次', () async {
    for (final restored in <String>['1', '']) {
      final config = _FakeConfig(read: (_) async => restored);
      final gate = _gateWith(config);
      final notice = await finishRestoreNetworkPreference(
        RestoreNetworkIntent.off,
        gate: gate,
      );
      expect(notice, kRestoreKeptNetworkOffNotice, reason: 'raw=$restored');
      expect(config.reads, 1);
      expect(config.writes, <(String, String)>[(kNetworkEnabledKey, '0')]);
      expect(gate.enabled, isFalse);
      expect(gate.isLoadedForRestore, isTrue);
    }
  });

  test('本机关 + 恢复关：保持关、无写回、无提示', () async {
    final config = _FakeConfig(read: (_) async => '0');
    final gate = _gateWith(config);
    final notice = await finishRestoreNetworkPreference(
      RestoreNetworkIntent.off,
      gate: gate,
    );
    expect(notice, isNull);
    expect(config.writes, isEmpty);
    expect(gate.enabled, isFalse);
  });

  test('本机开 + 恢复关：保守跟随关、无写回、无提示', () async {
    final config = _FakeConfig(read: (_) async => '0');
    final gate = _gateWith(config);
    final notice = await finishRestoreNetworkPreference(
      RestoreNetworkIntent.on,
      gate: gate,
    );
    expect(notice, isNull);
    expect(config.writes, isEmpty);
    expect(gate.enabled, isFalse);
  });

  test('本机开 + 恢复开：无写回、无提示', () async {
    final config = _FakeConfig(read: (_) async => '1');
    final gate = _gateWith(config);
    final notice = await finishRestoreNetworkPreference(
      RestoreNetworkIntent.on,
      gate: gate,
    );
    expect(notice, isNull);
    expect(config.writes, isEmpty);
    expect(gate.enabled, isTrue);
  });

  test('恢复前读不到 + 恢复后读取成功：采用恢复值且不写回（仅此分支用 adopted）', () async {
    for (final restored in <String>['1', '0']) {
      final config = _FakeConfig(read: (_) async => restored);
      final gate = _gateWith(config);
      final notice = await finishRestoreNetworkPreference(
        RestoreNetworkIntent.unreadable,
        gate: gate,
      );
      expect(notice, kRestoreAdoptedNetworkSettingNotice, reason: restored);
      expect(config.writes, isEmpty);
      expect(gate.enabled, restored == '1');
    }
  });

  test('恢复后读取失败：fail-closed 保持关、不写 network_enabled、返回 readFailed', () async {
    final config = _FakeConfig(
      read: (_) async => throw StateError('db closed'),
    );
    final gate = _gateWith(config);
    final notice = await finishRestoreNetworkPreference(
      RestoreNetworkIntent.on,
      gate: gate,
    );
    expect(notice, kRestoreNetworkReadFailedNotice);
    expect(config.writes, isEmpty);
    expect(gate.enabled, isFalse);
    expect(gate.isLoadedForRestore, isFalse);
  });

  test('已 attach 时用 reload（不再 attach 读两次）：commit 后只读一次', () async {
    final config = _FakeConfig(read: (_) async => '0');
    final gate = _gateWith(config);
    await gate.attachStoreAndReload();
    expect(config.reads, 1);
    config.read = (_) async => '1';
    final notice = await finishRestoreNetworkPreference(
      RestoreNetworkIntent.off,
      gate: gate,
    );
    expect(notice, kRestoreKeptNetworkOffNotice);
    expect(config.reads, 2, reason: '仅多一次 reload 读取');
    expect(config.writes, <(String, String)>[(kNetworkEnabledKey, '0')]);
  });

  test('本机关闭回写失败：恢复已完成、当前进程保持 fail-closed，后续 reload 不绕过', () async {
    final config = _FakeConfig(
      read: (_) async => '1',
      writeError: StateError('disk full'),
    );
    final gate = _gateWith(config);
    final notice = await finishRestoreNetworkPreference(
      RestoreNetworkIntent.off,
      gate: gate,
    );
    expect(notice, kRestoreNetworkSaveFailedNotice);
    expect(config.writes, <(String, String)>[(kNetworkEnabledKey, '0')]);
    expect(gate.enabled, isFalse);
    expect(gate.isLoadedForRestore, isTrue);

    await gate.reload();
    expect(gate.enabled, isFalse, reason: '配置仍为 1 时 reload 也不能重新联网');
    expect(config.reads, 2);

    config.writeError = null;
    await gate.setEnabled(false);
    expect(gate.enabled, isFalse);
    expect(config.writes, hasLength(2));
  });

  test('notice key 映射中英文文案，未知 key 返回 null', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();
    expect(
      restoreNetworkNoticeText(zh, kRestoreKeptNetworkOffNotice),
      zh.restoreKeptNetworkOffNotice,
    );
    expect(
      restoreNetworkNoticeText(en, kRestoreAdoptedNetworkSettingNotice),
      en.restoreAdoptedNetworkSettingNotice,
    );
    expect(
      restoreNetworkNoticeText(zh, kRestoreNetworkSaveFailedNotice),
      zh.restoreNetworkSaveFailedNotice,
    );
    expect(
      restoreNetworkNoticeText(zh, kRestoreNetworkReadFailedNotice),
      zh.restoreNetworkReadFailedNotice,
    );
    expect(restoreNetworkNoticeText(zh, null), isNull);
    expect(restoreNetworkNoticeText(zh, 'unknown'), isNull);
  });
}
