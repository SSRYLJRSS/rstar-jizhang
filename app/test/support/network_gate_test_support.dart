// 联网总开关测试注入：既有测试默认把 gate 设为开启，避免测试环境无 DB 时
// 被 fail-closed 误伤；测试结束自动复位，防止用例间串味（ADR-0091）。

import 'package:flutter_test/flutter_test.dart';

import 'package:rstar_flutter/src/backup_network_policy.dart';
import 'package:rstar_flutter/src/network_gate.dart';

/// 把 [NetworkGate.instance] 覆盖为指定开关，并注册 tearDown 复位。
void useNetworkGateForTest({bool enabled = true}) {
  NetworkGate.instance.overrideForTest(enabled: enabled);
  addTearDown(NetworkGate.instance.resetForTest);
  // 主机测试环境无 Android 网络能力：默认视为非计费 Wi-Fi，旧云上传/照片
  // 同步测试保持原有可达性；Wi-Fi 门控用例显式覆盖为 false。
  BackupNetworkPolicy.debugIsUnmeteredWifi = () async => true;
  addTearDown(BackupNetworkPolicy.resetForTest);
}

/// 覆盖当前是否非计费 Wi-Fi（为 false 模拟手机流量），并注册 teardown 复位。
void useWifiForTest(bool wifi) {
  BackupNetworkPolicy.debugIsUnmeteredWifi = () async => wifi;
  addTearDown(BackupNetworkPolicy.resetForTest);
}
