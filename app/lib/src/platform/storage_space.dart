// 存储空间预检（B1b2）：备份/恢复写盘前统一用 `storageFreeBytes` 判断。
//
// 口径保守：平台查询失败（null）按空间不足处理，避免在未知容量下继续写入。
library;

import '../platform/channel.dart';

/// 稳定错误标记（`userError` 据此映射本地化文案）。
const String kStorageSpaceErrorMarker = 'STORAGE_SPACE_ERR:insufficient_space';

/// 可用空间查询函数（生产默认走 [PlatformChannel.storageFreeBytes]）。
typedef StorageFreeBytesFn = Future<int?> Function(String path);

/// 存储空间不足（写盘前预检失败）。
class InsufficientStorageException implements Exception {
  /// 创建。
  const InsufficientStorageException({
    required this.requiredBytes,
    this.availableBytes,
  });

  /// 本次至少需要的字节数。
  final int requiredBytes;

  /// 查询到的可用字节数（查询失败 = null）。
  final int? availableBytes;

  @override
  String toString() => kStorageSpaceErrorMarker;
}

/// 查询 [path] 所在卷可用字节；失败返回 null。
Future<int?> platformStorageFreeBytes(String path) =>
    PlatformChannel.storageFreeBytes(path);

/// 确保 [path] 所在卷至少剩余 [requiredBytes]；不足或查询失败抛
/// [InsufficientStorageException]。
Future<void> ensureStorageSpace({
  required String path,
  required int requiredBytes,
  StorageFreeBytesFn? freeBytes,
}) async {
  final query = freeBytes ?? PlatformChannel.storageFreeBytes;
  final free = await query(path);
  if (free == null || free < requiredBytes) {
    throw InsufficientStorageException(
      requiredBytes: requiredBytes,
      availableBytes: free,
    );
  }
}
