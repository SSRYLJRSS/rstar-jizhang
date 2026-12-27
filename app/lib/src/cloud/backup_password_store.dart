// 备份密码存储门面（ADR-0070）：原生 Keystore 包裹 + SharedPreferences 密文。
//
// 密码只经 MethodChannel 进出原生，不写 configs/SQLite/日志；Dart 侧只保有一个
// 可替换的门面，供自动备份与页面读取。测试注入 fake，不依赖真实 Keystore。
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../platform/channel.dart';

/// 密码最少字符数（与 Rust `backup_package::MIN_PASSWORD_CHARS` 保持一致）。
const int kBackupPasswordMinLength = 8;

/// 原生密码存储不可用（Keystore 缺失/平台通道异常）。
const String kBackupPasswordUnavailable = 'unavailable';

/// 已保存的密文无法解密（Keystore 失效/换机后密钥不在）。
const String kBackupPasswordInvalid = 'keystore_invalid';

/// 备份密码存储状态。
class BackupPasswordStatus {
  /// 创建。
  const BackupPasswordStatus({required this.has, this.error = ''});

  /// 是否存在可解密的密码。
  final bool has;

  /// 不可用原因（空 = 正常）；[kBackupPasswordUnavailable] /
  /// [kBackupPasswordInvalid] 等。
  final String error;

  /// 密码子系统是否正常（无论是否已设置）。
  bool get usable => error.isEmpty;
}

/// 备份密码存储抽象（测试注入 fake）。
abstract class BackupPasswordStore {
  /// 当前状态（只解密探测，不返回明文）。
  Future<BackupPasswordStatus> status();

  /// 保存/覆盖密码（成功后旧密文被替换，旧包仍需旧密码）。
  Future<bool> setPassword(String password);

  /// 读取密码明文；不存在或不可解密返回 null。
  Future<String?> getPassword();

  /// 清除密码（删除密文与 Keystore 别名）。
  Future<bool> clearPassword();
}

/// 生产实现：走平台通道（原生 `BackupPasswordStore.kt`）。
class PlatformBackupPasswordStore implements BackupPasswordStore {
  /// 创建。
  const PlatformBackupPasswordStore();

  @override
  Future<BackupPasswordStatus> status() async {
    final raw = await PlatformChannel.backupPasswordStatus();
    return BackupPasswordStatus(has: raw.has, error: raw.error);
  }

  @override
  Future<bool> setPassword(String password) =>
      PlatformChannel.setBackupPassword(password);

  @override
  Future<String?> getPassword() => PlatformChannel.getBackupPassword();

  @override
  Future<bool> clearPassword() => PlatformChannel.clearBackupPassword();
}

/// 全局门面（生产只读；测试用 [replaceForTest] 注入 fake）。
class BackupPasswords {
  BackupPasswords._();

  static BackupPasswordStore _store = const PlatformBackupPasswordStore();

  /// 当前存储实现。
  static BackupPasswordStore get store => _store;

  /// 测试替换实现；返回原实现以便还原。
  @visibleForTesting
  static BackupPasswordStore replaceForTest(BackupPasswordStore next) {
    final previous = _store;
    _store = next;
    return previous;
  }

  /// 测试还原为生产实现。
  @visibleForTesting
  static void resetForTest() {
    _store = const PlatformBackupPasswordStore();
  }
}
