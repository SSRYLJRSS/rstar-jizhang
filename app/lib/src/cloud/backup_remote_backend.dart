// 云备份统一后端契约（备份改造 B3a）。
//
// `PhotoCloud` 与 `CloudRestoreSource` 分别服务照片同步和配对恢复；各云盘实现
// 还要暴露备份列表、上传、下载、删除、存在性与元数据。这里把这些调用面收口为
// [BackupRemoteBackend]，阿里云盘与 WebDAV 共用同一组上层语义，后续调度/页面
// 不再直接耦合具体客户端。
library;

import 'dart:io';

import 'cloud_restore.dart' show CloudRestoreSource;
import 'photo_sync.dart' show CloudFile, PhotoCloud;

/// 应用备份目录布局（各后端在自身命名空间内保持一致）。
const String kBackupRootFolderName = 'R星记账备份';
const String kBackupV5FolderName = 'v5';
const String kBackupPhotosFolderName = 'photos';
const String kBackupMetaFolderName = 'meta';

/// 规范化并校验相对应用备份根目录的路径（`/` 分隔）。
///
/// 根返回空串；拒绝绝对路径、反斜杠、`.`/`..`、空段与控制字符，避免后端
/// 拼 URL 或云盘路径时越出备份根目录。
String normalizeBackupRemotePath(String path) {
  final trimmed = path.replaceAll('\\', '/');
  final parts = <String>[];
  for (final part in trimmed.split('/')) {
    if (part.isEmpty) continue;
    if (part == '.' || part == '..') {
      throw FormatException('非法的远端相对路径', path);
    }
    for (final rune in part.runes) {
      if (rune < 0x20 || (rune >= 0x7f && rune <= 0x9f)) {
        throw FormatException('远端路径含控制字符', path);
      }
    }
    parts.add(part);
  }
  return parts.join('/');
}

/// 取相对路径的最后一段（根为空串）。
String backupRemoteBasename(String path) {
  final normalized = normalizeBackupRemotePath(path);
  if (normalized.isEmpty) return '';
  final slash = normalized.lastIndexOf('/');
  return slash < 0 ? normalized : normalized.substring(slash + 1);
}

/// 远端后端类型。
enum BackupRemoteBackendKind {
  /// 阿里云盘。
  alipan,

  /// 标准 WebDAV。
  webdav,
}

/// 远端资源的只读元数据。
class BackupRemoteMetadata {
  /// 创建。
  const BackupRemoteMetadata({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    this.etag = '',
    this.lastModified = '',
    this.createdAt = '',
    this.reference = '',
  });

  /// 相对应用备份根目录的路径（`/` 分隔，根为 `''`）。
  final String path;

  /// 资源名（根为空串）。
  final String name;

  /// 是否目录。
  final bool isDirectory;

  /// 字节数（目录通常为 0）。
  final int size;

  /// 服务端 ETag 原文（可为空/弱）。
  final String etag;

  /// 服务端最后修改时间原文。
  final String lastModified;

  /// 服务端创建时间原文。
  final String createdAt;

  /// 具体后端的文件 id / 路径引用（如阿里云盘 file_id）。
  final String reference;
}

/// 云备份统一后端。
///
/// 现有 `PhotoCloud` / `CloudRestoreSource` 方法保持原签名与旧行为；新增的
/// 存在性/元数据/新包上传入口供统一调度复用。
abstract class BackupRemoteBackend implements PhotoCloud, CloudRestoreSource {
  /// 后端类型。
  BackupRemoteBackendKind get backendKind;

  /// 相对应用备份根目录的 [relativePath] 是否存在。
  Future<bool> exists(String relativePath);

  /// 读取相对应用备份根目录的 [relativePath] 元数据；不存在返回 null。
  Future<BackupRemoteMetadata?> stat(String relativePath);

  /// 确保 `v5/` 存在并返回其位置引用（阿里云盘为目录 id，WebDAV 为相对路径）。
  Future<String> ensureV5Folder();

  /// 上传新 `.rstar` 备份到 `v5/`；同名冲突的语义由后端现有约定决定。
  Future<CloudFile> uploadV5File({required File file, required String name});

  /// 确保 `v5/meta/` 存在并返回其位置引用。
  Future<String> ensureV5MetaFolder();

  /// 写入 `v5/meta/<name>`（存在则覆盖为 [content]）。
  Future<CloudFile> writeV5MetaText({
    required String name,
    required String content,
  });

  /// 读取 `v5/meta/<name>`；不存在返回 null。
  Future<String?> readV5MetaText(String name);

  /// 列出 `v5/meta/` 下的文件（不进备份列表/不计份数）。
  Future<List<CloudFile>> listV5MetaFiles();

  /// 删除 `v5/meta/<name>`；不存在按成功处理。
  Future<void> deleteV5MetaFile(String name);
}
