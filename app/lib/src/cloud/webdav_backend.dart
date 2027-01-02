// WebDAV 备份后端（备份改造 B3a）。
//
// 把 WebDAV 协议客户端映射到应用统一的备份目录语义：
//   <应用根>/                   旧根目录（只读兼容）
//   <应用根>/v5/               新版 .rstar
//   <应用根>/v5/meta/          v5 meta/lock/min-app-version
//   <应用根>/photos/           共享照片与 manifest
//   <应用根>/meta/             旧 .db meta（只读兼容）
//
// 同时实现 `PhotoCloud` 与 `CloudRestoreSource`（由 [BackupRemoteBackend]
// 汇总），后续照片同步/配对恢复可直接注入本后端，不再复制调度逻辑。
library;

import 'dart:io';

import 'backup_remote_backend.dart';
import 'photo_sync.dart'
    show
        CloudFile,
        CloudNameConflict,
        CloudNotFound,
        CloudThrottled,
        photoManifestPrefix;
import 'webdav_client.dart';
import 'webdav_credentials.dart';

/// WebDAV 统一备份后端。
class WebDavBackend implements BackupRemoteBackend {
  /// 创建（注入已配置的 [WebDavClient]）。
  const WebDavBackend({required this.client});

  /// 由凭据直接构造。
  factory WebDavBackend.fromCredentials(
    WebDavCredentials credentials, {
    WebDavCertificatePolicy? certificatePolicy,
    Duration connectionTimeout = kWebDavDefaultConnectionTimeout,
    Duration idleTimeout = kWebDavDefaultIdleTimeout,
    int maxRedirects = kWebDavDefaultMaxRedirects,
    int maxPropfindBytes = kWebDavMaxPropfindBytes,
  }) => WebDavBackend(
    client: WebDavClient(
      credentials: credentials,
      certificatePolicy: certificatePolicy,
      connectionTimeout: connectionTimeout,
      idleTimeout: idleTimeout,
      maxRedirects: maxRedirects,
      maxPropfindBytes: maxPropfindBytes,
    ),
  );

  /// 底层客户端（测试/诊断可直接校验请求行为）。
  final WebDavClient client;

  @override
  BackupRemoteBackendKind get backendKind => BackupRemoteBackendKind.webdav;

  @override
  Future<String> ensurePhotosFolder() async {
    try {
      await client.ensureDirectory(kBackupPhotosFolderName);
      return kBackupPhotosFolderName;
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<String> ensureV5Folder() async {
    try {
      await client.ensureDirectory(kBackupV5FolderName);
      return kBackupV5FolderName;
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  Future<String> _ensureMetaFolder() async {
    await client.ensureDirectory(kBackupMetaFolderName);
    return kBackupMetaFolderName;
  }

  @override
  Future<List<CloudFile>> listFolder(String folderId) async {
    final folder = _folderPath(folderId);
    try {
      final resources = await client.listDirectory(folder);
      return <CloudFile>[
        for (final resource in resources)
          if (!resource.isDirectory && _isDirectChild(folder, resource.path))
            _cloudFile(resource),
      ];
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<CloudFile> uploadFile({
    required String folderId,
    required String name,
    required File file,
  }) async {
    final folder = _folderPath(folderId);
    final target = _joinPath(folder, name);
    try {
      await client.ensureDirectory(folder);
      final result = await client.putFile(
        target,
        file,
        autoSequenceOnConflict: false,
      );
      return CloudFile(
        fileId: result.relativePath,
        name: result.name,
        size: result.size,
        createdAt: '',
        etag: result.etag,
      );
    } catch (e) {
      throw _mapCloudError(e, conflictName: name);
    }
  }

  @override
  Future<CloudFile> writeText({
    required String folderId,
    required String name,
    required String content,
  }) async {
    final folder = _folderPath(folderId);
    final target = _joinPath(folder, name);
    try {
      await client.ensureDirectory(folder);
      final result = await client.writeText(
        target,
        content,
        autoSequenceOnConflict: false,
      );
      return CloudFile(
        fileId: result.relativePath,
        name: result.name,
        size: result.size,
        createdAt: '',
        etag: result.etag,
      );
    } catch (e) {
      throw _mapCloudError(e, conflictName: name);
    }
  }

  @override
  Future<String?> readText({
    required String folderId,
    required String name,
  }) async {
    final file = await _findInFolder(folderId, name);
    if (file == null) return null;
    return readCloudText(file);
  }

  @override
  Future<String?> readCloudText(CloudFile file) async {
    try {
      return await client.readText(file.fileId);
    } catch (e) {
      throw _mapCloudError(e, notFoundName: file.name);
    }
  }

  @override
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) async {
    final name = _safeName('$ledgerBaseName.meta.json');
    try {
      final metaFolder = await _ensureMetaFolder();
      return await writeText(
        folderId: metaFolder,
        name: name,
        content: content,
      );
    } catch (e) {
      throw _mapCloudError(e, conflictName: name);
    }
  }

  @override
  Future<void> deleteFile(String fileId) async {
    final target = normalizeBackupRemotePath(fileId);
    try {
      await client.delete(target);
    } catch (e) {
      throw _mapCloudError(e, notFoundName: fileId);
    }
  }

  @override
  Future<List<CloudFile>> listBackupFiles() async {
    try {
      await client.ensureDirectory('');
      final resources = await client.listDirectory('');
      return <CloudFile>[
        for (final resource in resources)
          if (!resource.isDirectory &&
              !resource.name.endsWith('.meta.json') &&
              (resource.name.endsWith('.db') ||
                  resource.name.endsWith('.rstar')))
            _cloudFile(resource),
      ];
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<List<CloudFile>> listV5BackupFiles() async {
    try {
      final resources = await client.listDirectory(kBackupV5FolderName);
      return <CloudFile>[
        for (final resource in resources)
          if (!resource.isDirectory &&
              _isDirectChild(kBackupV5FolderName, resource.path) &&
              resource.name.toLowerCase().endsWith('.rstar'))
            _cloudFile(resource),
      ];
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<CloudFile?> findMeta(String ledgerBaseName) async {
    final name = _safeName('$ledgerBaseName.meta.json');
    try {
      final inMeta = await _statCloudFile('$kBackupMetaFolderName/$name');
      if (inMeta != null && !inMeta.$2.isDirectory) return inMeta.$1;
      // 兼容旧版本把 meta 放在根目录。
      final legacy = await _statCloudFile(name);
      if (legacy != null && !legacy.$2.isDirectory) return legacy.$1;
      return null;
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<List<CloudFile>> listManifestFiles() async {
    final folder = await ensurePhotosFolder();
    final files = await listFolder(folder);
    return <CloudFile>[
      for (final file in files)
        if (file.name.startsWith(photoManifestPrefix) &&
            file.name.endsWith('.json'))
          file,
    ];
  }

  @override
  Future<List<CloudFile>> listPhotoFiles() async {
    final folder = await ensurePhotosFolder();
    final files = await listFolder(folder);
    return <CloudFile>[
      for (final file in files)
        if (!file.name.startsWith(photoManifestPrefix)) file,
    ];
  }

  @override
  Future<void> download(
    CloudFile file,
    String destPath, {
    int startAt = 0,
  }) async {
    try {
      await client.download(
        file.fileId,
        destPath,
        startAt: startAt,
        expectedSize: file.size > 0 ? file.size : null,
      );
    } catch (e) {
      throw _mapCloudError(e, notFoundName: file.name);
    }
  }

  @override
  Future<bool> exists(String relativePath) async {
    try {
      return await client.exists(relativePath);
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<BackupRemoteMetadata?> stat(String relativePath) async {
    final normalized = _safeRelative(relativePath);
    try {
      WebDavResource? resource;
      try {
        resource = await client.propfind(normalized, depth: 0);
      } on WebDavException catch (e) {
        if (e.code != kWebDavErrUnsupported) rethrow;
        resource = await client.stat(normalized);
      }
      if (resource == null) return null;
      return BackupRemoteMetadata(
        path: resource.path,
        name: resource.name,
        isDirectory: resource.isDirectory,
        size: resource.size ?? 0,
        etag: resource.etag,
        lastModified: resource.lastModified,
        createdAt: resource.createdAt,
        reference: resource.path,
      );
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<CloudFile> uploadV5File({
    required File file,
    required String name,
  }) async {
    final safe = _safeName(name);
    final target = '$kBackupV5FolderName/$safe';
    try {
      await client.ensureDirectory(kBackupV5FolderName);
      final result = await client.putFile(
        target,
        file,
        autoSequenceOnConflict: true,
      );
      return CloudFile(
        fileId: result.relativePath,
        name: result.name,
        size: result.size,
        createdAt: '',
        etag: result.etag,
      );
    } catch (e) {
      throw _mapCloudError(e, conflictName: name);
    }
  }

  @override
  Future<String> ensureV5MetaFolder() async {
    const folder = '$kBackupV5FolderName/$kBackupMetaFolderName';
    try {
      await client.ensureDirectory(folder);
      return folder;
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<CloudFile> writeV5MetaText({
    required String name,
    required String content,
  }) async {
    final safe = _safeName(name);
    final folder = await ensureV5MetaFolder();
    final target = '$folder/$safe';
    try {
      final existing = await _statCloudFile(target);
      if (existing != null && !existing.$2.isDirectory) {
        await client.delete(target);
      }
      final result = await client.writeText(
        target,
        content,
        autoSequenceOnConflict: false,
      );
      return CloudFile(
        fileId: result.relativePath,
        name: result.name,
        size: result.size,
        createdAt: '',
        etag: result.etag,
      );
    } catch (e) {
      throw _mapCloudError(e, conflictName: safe);
    }
  }

  @override
  Future<String?> readV5MetaText(String name) async {
    final safe = _safeName(name);
    const folder = '$kBackupV5FolderName/$kBackupMetaFolderName';
    try {
      final file = await _findInFolder(folder, safe);
      if (file == null) return null;
      return await readCloudText(file);
    } on CloudNotFound {
      return null;
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<List<CloudFile>> listV5MetaFiles() async {
    const folder = '$kBackupV5FolderName/$kBackupMetaFolderName';
    try {
      final resources = await client.listDirectory(folder);
      return <CloudFile>[
        for (final resource in resources)
          if (!resource.isDirectory && _isDirectChild(folder, resource.path))
            _cloudFile(resource),
      ];
    } on CloudNotFound {
      return const <CloudFile>[];
    } catch (e) {
      throw _mapCloudError(e);
    }
  }

  @override
  Future<void> deleteV5MetaFile(String name) async {
    final safe = _safeName(name);
    const folder = '$kBackupV5FolderName/$kBackupMetaFolderName';
    try {
      await client.delete('$folder/$safe');
    } catch (e) {
      final mapped = _mapCloudError(e, notFoundName: safe);
      if (mapped is CloudNotFound) return;
      throw mapped;
    }
  }

  // ---- 内部映射 ----

  String _folderPath(String folderId) => _safeRelative(folderId);

  String _joinPath(String folder, String name) {
    final safe = _safeName(name);
    return folder.isEmpty ? safe : '$folder/$safe';
  }

  String _safeRelative(String value) {
    try {
      return normalizeBackupRemotePath(value);
    } on FormatException catch (e) {
      throw WebDavException(kWebDavErrProtocol, message: e.message);
    }
  }

  String _safeName(String value) {
    if (value.isEmpty ||
        value == '.' ||
        value == '..' ||
        value.contains('/') ||
        value.contains('\\') ||
        value.runes.any(
          (rune) => rune < 0x20 || (rune >= 0x7f && rune <= 0x9f),
        )) {
      throw WebDavException(kWebDavErrProtocol, message: '非法的远端文件名：$value');
    }
    return value;
  }

  bool _isDirectChild(String folder, String path) {
    if (folder.isEmpty) return !path.contains('/');
    if (!path.startsWith('$folder/')) return false;
    return !path.substring(folder.length + 1).contains('/');
  }

  CloudFile _cloudFile(WebDavResource resource) => CloudFile(
    fileId: resource.path,
    name: resource.name,
    size: resource.size ?? 0,
    createdAt: resource.createdAt.isNotEmpty
        ? resource.createdAt
        : resource.lastModified,
    etag: resource.etag,
  );

  Future<CloudFile?> _findInFolder(String folderId, String name) async {
    final folder = _folderPath(folderId);
    final files = await listFolder(folder);
    for (final file in files) {
      if (file.name == name) return file;
    }
    return null;
  }

  Future<(CloudFile, WebDavResource)?> _statCloudFile(String path) async {
    final normalized = _safeRelative(path);
    final resource = await client.stat(normalized);
    if (resource == null) return null;
    return (_cloudFile(resource), resource);
  }

  Object _mapCloudError(
    Object error, {
    String? conflictName,
    String? notFoundName,
  }) {
    if (error is WebDavException) {
      switch (error.code) {
        case kWebDavErrConflict:
          if (conflictName != null) return CloudNameConflict(conflictName);
        case kWebDavErrNotFound:
          return CloudNotFound(notFoundName ?? error.message);
        case kWebDavErrThrottled:
          return CloudThrottled(error.message);
      }
    }
    return error;
  }
}
