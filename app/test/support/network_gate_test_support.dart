// 联网总开关测试注入：既有测试默认把 gate 设为开启，避免测试环境无 DB 时
// 被 fail-closed 误伤；测试结束自动复位，防止用例间串味（ADR-0091）。

import 'package:flutter_test/flutter_test.dart';

import 'package:rstar_flutter/src/network_gate.dart';

/// 把 [NetworkGate.instance] 覆盖为指定开关，并注册 tearDown 复位。
void useNetworkGateForTest({bool enabled = true}) {
  NetworkGate.instance.overrideForTest(enabled: enabled);
  addTearDown(NetworkGate.instance.resetForTest);
}
