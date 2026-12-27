// 联网总开关 NetworkGate 状态机回归（ADR-0091，纯 Dart，不联网）。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/network_gate.dart';

class _FakeConfig {
  _FakeConfig({this.read});

  Future<String> Function(String key)? read;
  Future<void> Function(String key, String value)? write;
  int reads = 0;
  int writes = 0;
  final List<(String, String)> written = <(String, String)>[];

  Future<String> readConfig(String key) {
    reads++;
    return read!(key);
  }

  Future<void> writeConfig(String key, String value) async {
    writes++;
    written.add((key, value));
    await write?.call(key, value);
  }
}

NetworkGate _gateWith(_FakeConfig config) =>
    NetworkGate(readConfig: config.readConfig, writeConfig: config.writeConfig);

void main() {
  test('默认开：缺失/空串/未知/损坏值按开；0/false 为关', () async {
    for (final raw in <String>['', '1', 'true', ' TRUE ', 'off', 'maybe']) {
      final config = _FakeConfig(read: (_) async => raw);
      final gate = _gateWith(config);
      await gate.attachStoreAndReload();
      expect(gate.enabled, isTrue, reason: 'raw=$raw');
      expect(gate.isLoadedForRestore, isTrue, reason: 'raw=$raw');
      expect(gate.wasLoadedOff, isFalse, reason: 'raw=$raw');
      expect(config.reads, 1);
    }
    for (final raw in <String>['0', 'false', ' FALSE ']) {
      final config = _FakeConfig(read: (_) async => raw);
      final gate = _gateWith(config);
      await gate.attachStoreAndReload();
      expect(gate.enabled, isFalse, reason: 'raw=$raw');
      expect(gate.isLoadedForRestore, isTrue, reason: 'raw=$raw');
      expect(gate.wasLoadedOff, isTrue, reason: 'raw=$raw');
      await expectLater(gate.guard(), throwsA(isA<NetworkDisabledException>()));
      expect(config.reads, 1);
    }
  });

  test('未 attach：reload 不抛且不读配置；guard 不读不重试并抛异常；getter=false', () async {
    final config = _FakeConfig(read: (_) async => '1');
    final gate = _gateWith(config);
    expect(gate.enabled, isFalse);
    expect(gate.isLoadedForRestore, isFalse);
    await gate.reload();
    expect(config.reads, 0);
    await expectLater(gate.guard(), throwsA(isA<NetworkDisabledException>()));
    expect(config.reads, 0);
    expect(gate.enabled, isFalse);
  });

  test('override 语义：true 未 attach 直返不读；false 覆盖已加载开', () async {
    final config = _FakeConfig(read: (_) async => '1');
    final gate = _gateWith(config);
    gate.overrideForTest(enabled: true);
    expect(gate.enabled, isTrue);
    expect(gate.isLoadedForRestore, isFalse);
    await gate.guard();
    expect(config.reads, 0);

    await gate.attachStoreAndReload();
    expect(gate.enabled, isTrue);
    expect(gate.isLoadedForRestore, isTrue);
    expect(gate.wasLoadedOff, isFalse);

    gate.overrideForTest(enabled: false);
    expect(gate.enabled, isFalse);
    expect(gate.isLoadedForRestore, isTrue);
    expect(gate.wasLoadedOff, isFalse);
    await expectLater(gate.guard(), throwsA(isA<NetworkDisabledException>()));
    expect(config.reads, 1);
  });

  test('attach 读取异常：内部吞掉、fail-closed、不缓存已加载；guard 仅重试一次', () async {
    final config = _FakeConfig(
      read: (_) async => throw StateError('db closed'),
    );
    final gate = _gateWith(config);
    await gate.attachStoreAndReload();
    expect(gate.enabled, isFalse);
    expect(gate.isLoadedForRestore, isFalse);
    expect(config.reads, 1);

    // 重试仍失败：guard 只触发一次 reload，不循环。
    await expectLater(gate.guard(), throwsA(isA<NetworkDisabledException>()));
    expect(config.reads, 2);
    expect(gate.enabled, isFalse);

    // 恢复后 guard 重试成功。
    config.read = (_) async => '1';
    await gate.guard();
    expect(config.reads, 3);
    expect(gate.enabled, isTrue);
    expect(gate.isLoadedForRestore, isTrue);
  });

  test('并发 reload 只读一次配置，加载中 enabled/isLoadedForRestore=false', () async {
    final gateCompleter = Completer<String>();
    final config = _FakeConfig(read: (_) => gateCompleter.future);
    final gate = _gateWith(config);
    final first = gate.attachStoreAndReload();
    expect(gate.enabled, isFalse);
    expect(gate.loading, isTrue);
    expect(gate.isLoadedForRestore, isFalse);
    final second = gate.reload();
    expect(config.reads, 1);
    gateCompleter.complete('1');
    await Future.wait(<Future<void>>[first, second]);
    expect(gate.enabled, isTrue);
    expect(gate.loading, isFalse);
    expect(config.reads, 1);
  });

  test('setEnabled 未 ready 抛 StateError 且不写配置；写失败保持原状态', () async {
    final config = _FakeConfig(read: (_) async => '1');
    final gate = _gateWith(config);
    await expectLater(gate.setEnabled(false), throwsA(isA<StateError>()));
    expect(config.writes, 0);

    await gate.attachStoreAndReload();
    expect(gate.enabled, isTrue);
    config.write = (_, _) async => throw StateError('write failed');
    await expectLater(gate.setEnabled(false), throwsA(isA<StateError>()));
    expect(gate.enabled, isTrue);
    expect(gate.isLoadedForRestore, isTrue);
    expect(gate.wasLoadedOff, isFalse);
    expect(gate.loading, isFalse);
  });

  test('setEnabled 成功写回、清 loading 并通知；在途旧读不覆盖写值', () async {
    final readCompleter = Completer<String>();
    final config = _FakeConfig(read: (_) => readCompleter.future);
    final gate = _gateWith(config);
    var notifications = 0;
    gate.addListener(() => notifications++);
    final loading = gate.attachStoreAndReload();
    expect(gate.loading, isTrue);

    await gate.setEnabled(false);
    expect(config.written, <(String, String)>[('network_enabled', '0')]);
    expect(gate.enabled, isFalse);
    expect(gate.loading, isFalse);
    expect(gate.isLoadedForRestore, isTrue);
    expect(gate.wasLoadedOff, isTrue);
    final notifyAfterWrite = notifications;

    // 旧读随后返回 '1'：必须被写世代作废，不覆盖 setEnabled(false)。
    readCompleter.complete('1');
    await loading;
    expect(gate.enabled, isFalse);
    expect(gate.wasLoadedOff, isTrue);
    expect(notifications, notifyAfterWrite);

    await gate.setEnabled(true);
    expect(gate.enabled, isTrue);
    expect(config.written.last, ('network_enabled', '1'));
    expect(config.writes, 2);
  });

  test('加载中 guard await 当前 in-flight 后按结果返回或抛', () async {
    final readCompleter = Completer<String>();
    final config = _FakeConfig(read: (_) => readCompleter.future);
    final gate = _gateWith(config);
    final loading = gate.attachStoreAndReload();
    final guarded = gate.guard();
    readCompleter.complete('0');
    await loading;
    await expectLater(guarded, throwsA(isA<NetworkDisabledException>()));
  });

  test('resetForTest 清 override/loading/在途并复位替身；生产异常文案可读', () async {
    final config = _FakeConfig(read: (_) async => '1');
    final gate = _gateWith(config);
    final pause = Completer<String>();
    config.read = (_) => pause.future;
    unawaited(gate.attachStoreAndReload());
    gate.overrideForTest(enabled: false);
    gate.resetForTest();
    expect(gate.enabled, isFalse);
    expect(gate.loading, isFalse);
    expect(gate.isLoadedForRestore, isFalse);
    expect(gate.storeReady, isFalse);
    // 复位后在途旧读不再影响新一次 attach。
    config.read = (_) async => '1';
    await gate.attachStoreAndReload();
    expect(gate.enabled, isTrue);

    const error = NetworkDisabledException();
    expect(NetworkDisabledException.code, 'network_disabled');
    expect(error.toString(), startsWith('network_disabled'));
    expect(error.toString(), contains('联网总开关'));
    expect(error.message, isNot('network_disabled'));
  });

  test('注入 reader/writer 通过 configureForTest 可在单例上使用', () async {
    final config = _FakeConfig(read: (_) async => '0');
    addTearDown(NetworkGate.instance.resetForTest);
    NetworkGate.instance.configureForTest(
      readConfig: config.readConfig,
      writeConfig: config.writeConfig,
    );
    await NetworkGate.instance.attachStoreAndReload();
    expect(NetworkGate.instance.enabled, isFalse);
    expect(NetworkGate.instance.wasLoadedOff, isTrue);
    await NetworkGate.instance.setEnabled(true);
    expect(NetworkGate.instance.enabled, isTrue);
    NetworkGate.instance.resetForTest();
    await NetworkGate.instance.reload();
    expect(config.reads, 1);
  });
}
