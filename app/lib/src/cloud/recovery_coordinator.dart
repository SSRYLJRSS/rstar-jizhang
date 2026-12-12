// 恢复 orchestration 的串行门（P0）：云恢复、本地 `.rstar`/`.db` 恢复共用。
//
// 恢复会换库/换代；自动上传与照片同步必须先让路，且两次恢复不能交错。
// 这里只做 Dart 层的「串行 + 进行中」标志，和 Rust 的进程内恢复门互补：
// Rust 门挡住 native 调用，这里挡住 Dart 侧的长任务（上传/快照/第二次恢复）。
library;

import 'dart:async';

import '../platform/channel.dart';
import 'photo_sync_service.dart';

/// 恢复临界区串行器（进程内单例）。
class RecoveryCoordinator {
  RecoveryCoordinator._();

  /// 全局单例。
  static final RecoveryCoordinator instance = RecoveryCoordinator._();

  Future<void> _tail = Future<void>.value();
  int _pending = 0;

  /// 是否有恢复正在执行或排队。
  bool get inProgress => _pending > 0;

  /// 串行执行 [action]；前一次恢复结束（成功/失败）后才开始下一次。
  Future<T> runExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _pending++;
    final previous = _tail;
    _tail = previous
        .then((_) async {
          try {
            completer.complete(await action());
          } catch (error, stack) {
            completer.completeError(error, stack);
          } finally {
            _pending--;
          }
        })
        .catchError((Object _) {
          // 单个恢复失败不阻断后续排队者。
        });
    return completer.future;
  }
}

/// 恢复动作统一包装：串行恢复 + 暂停照片同步 + 原生恢复标志。
///
/// 三条恢复（本地 `.rstar`、本地 `.db`、云端 `.rstar`/配对）都走这里，
/// 保证恢复期间没有第二轮照片同步/自动上传，原生事件也能延后重试。
Future<T> runRecoveryExclusive<T>(Future<T> Function() action) {
  return RecoveryCoordinator.instance.runExclusive(() async {
    await PlatformChannel.setRecoveryInProgress(true);
    await PhotoSyncService.instance.pauseForRestore();
    try {
      return await action();
    } finally {
      PhotoSyncService.instance.resumeAfterRestore();
      await PlatformChannel.setRecoveryInProgress(false);
    }
  });
}
