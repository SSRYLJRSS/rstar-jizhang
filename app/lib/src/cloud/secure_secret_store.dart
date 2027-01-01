// 多槽位 Keystore 凭据存储门面（B1b2，ADR-0070 槽位扩展）。
//
// 槽位与原生 `SecureSecretSlots.java` 逐字一致；各槽独立 prefs/alias，
// 单槽清除或失效不影响其它槽位。测试用 [SecureSecrets.replaceForTest] 注入
// fake，不依赖真实 Keystore。
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../platform/channel.dart';

/// 槽位名常量（与原生映射一致）。
class SecureSecretSlots {
  SecureSecretSlots._();

  /// 备份密码槽。
  static const String backupPassword = 'backup_password';

  /// 阿里云盘 token 槽。
  static const String alipanToken = 'alipan_token';

  /// WebDAV 凭据槽。
  static const String webdavCred = 'webdav_cred';

  /// 全部已知槽位（顺序固定）。
  static const List<String> all = <String>[
    backupPassword,
    alipanToken,
    webdavCred,
  ];
}

/// 备份密码槽常量（兼容直观调用）。
const String kSecureSecretSlotBackupPassword = SecureSecretSlots.backupPassword;

/// 阿里云盘 token 槽常量。
const String kSecureSecretSlotAlipanToken = SecureSecretSlots.alipanToken;

/// WebDAV 凭据槽常量。
const String kSecureSecretSlotWebdavCred = SecureSecretSlots.webdavCred;

/// 未知槽位错误码。
const String kSecureSecretUnknownSlot = 'unknown_slot';

/// 瞬时 Keystore 不可用（保留密文，稍后可重试）。
const String kSecureSecretUnavailable = 'unavailable';

/// 槽位密文不可解密（仅该槽已清，需要用户重新设置/登录）。
const String kSecureSecretInvalid = 'keystore_invalid';

/// 槽位状态。
class SecureSecretStatus {
  /// 创建。
  const SecureSecretStatus({required this.has, this.error = ''});

  /// 是否存在可解密的密文。
  final bool has;

  /// 不可用原因（空 = 正常）。
  final String error;

  /// 该槽子系统是否正常（无论是否已设置有值）。
  bool get usable => error.isEmpty;
}

/// 多槽位凭据存储抽象（测试注入 fake）。
abstract class SecureSecretStore {
  /// 当前槽位状态（只解密探测，不返回明文）。
  Future<SecureSecretStatus> status(String slot);

  /// 读取槽位明文；不存在/不可解密/未知槽返回 null。
  Future<String?> get(String slot);

  /// 保存/覆盖槽位值；未知槽/空值/失败返回 false。
  Future<bool> set(String slot, String value);

  /// 只清除指定槽位；未知槽返回 false。
  Future<bool> clear(String slot);
}

/// 生产实现：走平台通道（原生 `SecureSecretStore.kt`）。
class PlatformSecureSecretStore implements SecureSecretStore {
  /// 创建。
  const PlatformSecureSecretStore();

  @override
  Future<SecureSecretStatus> status(String slot) async {
    final raw = await PlatformChannel.secretStatus(slot);
    return SecureSecretStatus(has: raw.has, error: raw.error);
  }

  @override
  Future<String?> get(String slot) => PlatformChannel.secretGet(slot);

  @override
  Future<bool> set(String slot, String value) =>
      PlatformChannel.secretSet(slot, value);

  @override
  Future<bool> clear(String slot) => PlatformChannel.secretClear(slot);
}

/// 全局门面（生产只读；测试用 [replaceForTest] 注入 fake）。
class SecureSecrets {
  SecureSecrets._();

  static SecureSecretStore _store = const PlatformSecureSecretStore();

  /// 当前存储实现。
  static SecureSecretStore get store => _store;

  /// 测试替换实现；返回原实现以便还原。
  @visibleForTesting
  static SecureSecretStore replaceForTest(SecureSecretStore next) {
    final previous = _store;
    _store = next;
    return previous;
  }

  /// 测试还原为生产实现。
  @visibleForTesting
  static void resetForTest() {
    _store = const PlatformSecureSecretStore();
  }
}
