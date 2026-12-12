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

  bool _busy = false;
  final List<Completer<void>> _waiters = <Completer<void>>[];

  /// 是否有恢复正在执行或排队。
  bool get inProgress => _busy || _waiters.isNotEmpty;

  /// 串行执行 [action]；前一次恢复结束（成功/失败）后才开始下一次。
  ///
  /// 排队者只 await 自己创建 Completer 的 Future（同一 zone），不等待其他
  /// 调用方留下/跨 zone 的链；widget 测试的 fake async 下不会悬空。
  Future<T> runExclusive<T>(Future<T> Function() action) async {
    if (_busy) {
      final wait = Completer<void>();
      _waiters.add(wait);
      await wait.future;
      // 被唤醒时锁已由上一个持有者直接移交，不再置位，避免交接间隙。
    } else {
      _busy = true;
    }
    try {
      return await action();
    } finally {
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete();
      } else {
        _busy = false;
      }
    }
  }

  /// 测试隔离：清空等待者与进行中标志。
  void resetForTest() {
    for (final waiter in _waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _waiters.clear();
    _busy = false;
  }
}

/// 恢复动作统一包装：串行恢复 + 暂停照片同步 + 原生恢复标志。
///
/// 三条恢复（本地 `.rstar`、本地 `.db`、云端 `.rstar`/配对）都走这里，
/// 保证恢复期间没有第二轮照片同步/自动上传，原生事件也能延后重试。
Future<T> runRecoveryExclusive<T>(Future<T> Function() action) {
  return RecoveryCoordinator.instance.runExclusive(() async {
    // 原生标志只是「减少事件丢失」的尽力而为，不阻塞恢复本身；强制门在 Rust。
    PlatformChannel.setRecoveryInProgress(true);
    await PhotoSyncService.instance.pauseForRestore();
    try {
      return await action();
    } finally {
      PhotoSyncService.instance.resumeAfterRestore();
      PlatformChannel.setRecoveryInProgress(false);
    }
  });
}
