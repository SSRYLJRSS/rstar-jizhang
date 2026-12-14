// 云端恢复临时根（P0）：下载副本与恢复暂存都放在 app support 下的独立目录。
//
// 为什么要独立：
// - 下载副本若写进 `R星记账备份` 且用 `rstar-` 前缀，会被 `list_snapshots` /
//   prune / 备份记录误当成正式备份；
// - 恢复失败/密码错/取消时副本必须删掉，进程被杀则由启动清理兜底。
library;

import 'dart:io';
import 'dart:math';

import 'package:path_provider/path_provider.dart';

/// 云端恢复临时目录名（与 `ledger.db` 同 app support）。
const String kRestoreTempDirName = 'rstar-restore-temp';

/// 启动清理阈值：超过阈值的残留视为被杀进程遗留。
const Duration kRestoreTempMaxAge = Duration(hours: 1);

/// 云端恢复临时目录。
class CloudRestoreTemp {
  CloudRestoreTemp._();

  /// 目录（不存在则创建）。
  static Future<Directory> directory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/$kRestoreTempDirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 为一次下载分配副本路径。
  ///
  /// 文件名固定 `cloud-<ms>-<rand>.<ext>`，**不用** `rstar-` 前缀：备份列表只认
  /// `rstar-` / `xxjz-` 前缀，这样副本不会出现在记录/prune 里。
  static Future<String> allocate(String extension) async {
    final dir = await directory();
    final random = Random.secure().nextInt(0x7fffffff).toRadixString(16);
    return '${dir.path}${Platform.pathSeparator}'
        'cloud-${DateTime.now().millisecondsSinceEpoch}-$random.$extension';
  }

  /// 删除超过 [maxAge] 的残留副本（启动时调用；恢复中不要调用）。
  ///
  /// [root] 仅测试注入：跳过 path_provider，直接扫描给定目录。
  static Future<void> cleanStale({
    Duration maxAge = kRestoreTempMaxAge,
    Directory? root,
  }) async {
    try {
      final dir = root ?? await directory();
      final now = DateTime.now();
      await for (final entry in dir.list(followLinks: false)) {
        if (entry is! File) continue;
        try {
          final stat = await entry.stat();
          if (now.difference(stat.modified) > maxAge) {
            await entry.delete();
          }
        } catch (_) {
          // 单个文件被占用/已删除：跳过。
        }
      }
    } catch (_) {
      // 目录不可用不影响启动。
    }
  }
}
