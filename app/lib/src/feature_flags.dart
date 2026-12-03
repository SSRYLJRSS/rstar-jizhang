// RP-34：未完成入口的发布门控。
//
// release 不显示「将在后续版本接入」类入口；debug 构建默认保留，便于继续开发。
// 测试可用 `--dart-define=RSTAR_SHOW_UNFINISHED_ENTRIES=false` 或直接向页面
// 传 `showUnfinished: false` 模拟 release。
library;

import 'package:flutter/foundation.dart';

/// 是否显示未完成/占位入口（release 默认关闭）。
const bool kShowUnfinishedEntries = bool.fromEnvironment(
  'RSTAR_SHOW_UNFINISHED_ENTRIES',
  defaultValue: !kReleaseMode,
);
