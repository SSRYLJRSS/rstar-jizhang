// bridge 会话辅助：确保 ledger.db 已打开（WP-12）。
//
// open_db 幂等（WP-11 语义）：重复调用返回同一连接上的 AppInfo；
// 各页面进入时调用本函数取 book_id / month_start 等基础信息。
library;

import 'package:path_provider/path_provider.dart';

import 'rust/api.dart';

/// 打开（或复用）账本库，返回默认账本信息。
Future<AppInfo> ensureDb() async {
  // Android 上 getApplicationSupportDirectory = 应用 files 目录（ledger.db 所在）
  final dir = (await getApplicationSupportDirectory()).path;
  return openDb(dir: dir);
}
