// 阿里云盘生产适配层（ADR-0068，批次 3）。
//
// 把 `PhotoCloud`（同步引擎）与 `CloudRestoreSource`（配对恢复）接到既有
// `AlipanClient`：只做协议映射、节流/退避与错误分类，不复制网络实现。
//
// 目录布局（owner 指定的扁平形式）：
//   R星记账备份/                旧根目录（只读兼容；`AlipanClient.ensureFolder`）
//   R星记账备份/v5/             新版 `.rstar` 上传目录（与旧版 App 隔离）
//   R星记账备份/photos/         照片与 manifest
//   R星记账备份/v5/meta/        v5 `<base>.meta.json` / `.lock` / `min-app-version.json`
//   R星记账备份/meta/           旧 `.db` meta（只读兼容，不进备份列表）
//
// 同名策略：照片/manifest 一律 `check_name_mode: 'refuse'`，撞名映射为
// `CloudNameConflict`，由同步引擎决定「删旧→重传」或「manifest 版本+1」；
// 适配层绝不 `auto_rename`（否则索引里的键与云端名会失配）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../network_gate.dart';
import 'alipan.dart';
import 'backup_remote_backend.dart';
import 'photo_sync.dart';

/// 发起云盘适配层网络动作前的守卫；统一转成可读的 [AlipanException]。
Future<void> _guardCloudNetwork() async {
  try {
    await NetworkGate.instance.guard();
  } on NetworkDisabledException {
    throw AlipanException('联网总开关已关闭', code: NetworkDisabledException.code);
  }
}

/// 生产 `PhotoCloud` + `CloudRestoreSource`。
class AlipanCloud implements BackupRemoteBackend {
  /// 创建。
  ///
  /// [token]/[drive]/[rootFolderId] 只用于测试注入；生产留空，按 configs 解析。
  AlipanCloud({
    AlipanTransport? transport,
    String? token,
    String? drive,
    String? rootFolder,
    Duration requestInterval = const Duration(milliseconds: 350),
    int throttleAttempts = 4,
    Duration throttleBase = const Duration(seconds: 1),
    Future<void> Function(Duration)? wait,
  }) : _tokenValue = token,
       _driveValue = drive,
       _rootFolderId = rootFolder,
       _rootInjected = rootFolder != null,
       _transport = _ThrottledTransport(
         transport ?? AlipanClient.defaultTransport,
         interval: requestInterval,
         attempts: throttleAttempts,
         base: throttleBase,
         wait: wait,
       );

  final String? _tokenValue;
  final String? _driveValue;
  final bool _rootInjected;
  final _ThrottledTransport _transport;
  String? _rootFolderId;
  String? _photosFolderId;
  String? _metaFolderId;
  String? _v5MetaFolderId;

  @override
  BackupRemoteBackendKind get backendKind => BackupRemoteBackendKind.alipan;

  @override
  Future<String> ensureV5Folder() async {
    await _guardCloudNetwork();
    try {
      return await AlipanClient.ensureV5Folder(
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
    } catch (e) {
      throw _mapError(e, '准备云端 v5 目录失败');
    }
  }

  @override
  Future<CloudFile> uploadV5File({
    required File file,
    required String name,
  }) async {
    await _guardCloudNetwork();
    try {
      final folder = await ensureV5Folder();
      final uploaded = await AlipanClient.uploadToFolder(
        folderId: folder,
        file: file,
        fileName: name,
        checkNameMode: 'refuse',
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      if (uploaded.name != name) {
        throw AlipanException('云端返回了非请求文件名：${uploaded.name}');
      }
      return CloudFile(
        fileId: uploaded.fileId,
        name: uploaded.name,
        size: uploaded.size,
        createdAt: uploaded.createdAt,
      );
    } catch (e) {
      if (e is AlipanException && AlipanClient.isNameConflict(e)) {
        throw CloudNameConflict(name);
      }
      throw _mapError(e, '上传备份失败：$name');
    }
  }

  @override
  Future<String> ensureV5MetaFolder() async {
    final cached = _v5MetaFolderId;
    if (cached != null) return cached;
    await _guardCloudNetwork();
    try {
      final folder = await AlipanClient.ensureV5MetaFolder(
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      return _v5MetaFolderId = folder;
    } catch (e) {
      throw _mapError(e, '准备云端 v5/meta 目录失败');
    }
  }

  @override
  Future<CloudFile> writeV5MetaText({
    required String name,
    required String content,
  }) async {
    await _guardCloudNetwork();
    try {
      final uploaded = await AlipanClient.writeV5MetaText(
        name: name,
        content: content,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      return CloudFile(
        fileId: uploaded.fileId,
        name: uploaded.name,
        size: uploaded.size,
        createdAt: uploaded.createdAt,
      );
    } catch (e) {
      throw _mapError(e, '写入云端 v5/meta 失败：$name');
    }
  }

  @override
  Future<String?> readV5MetaText(String name) async {
    await _guardCloudNetwork();
    // 只读路径不创建 v5/meta 目录：目录不存在直接返回 null。
    final List<CloudFile> files;
    try {
      files = await listV5MetaFiles();
    } on CloudNotFound {
      return null;
    }
    for (final file in files) {
      if (file.name != name) continue;
      final dir = await Directory.systemTemp.createTemp('rstar-meta-read-');
      final tmp = File('${dir.path}/payload');
      try {
        await download(file, tmp.path);
        return await tmp.readAsString();
      } finally {
        try {
          await dir.delete(recursive: true);
        } catch (_) {
          // 临时目录清理失败不影响读取结果。
        }
      }
    }
    return null;
  }

  @override
  Future<List<CloudFile>> listV5MetaFiles() async {
    await _guardCloudNetwork();
    try {
      final files = await AlipanClient.listV5MetaFiles(
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      return <CloudFile>[
        for (final file in files)
          CloudFile(
            fileId: file.fileId,
            name: file.name,
            size: file.size,
            createdAt: file.createdAt,
          ),
      ];
    } catch (e) {
      throw _mapError(e, '列出云端 v5/meta 失败');
    }
  }

  @override
  Future<void> deleteV5MetaFile(String name) async {
    await _guardCloudNetwork();
    try {
      await AlipanClient.deleteV5MetaFile(
        name,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
    } catch (e) {
      if (e is AlipanException && AlipanClient.isNotFound(e)) return;
      throw _mapError(e, '删除云端 v5/meta 失败：$name');
    }
  }

  @override
  Future<bool> exists(String relativePath) async =>
      await stat(relativePath) != null;

  @override
  Future<BackupRemoteMetadata?> stat(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    await _guardCloudNetwork();
    try {
      final path = normalized.isEmpty
          ? '/$kAlipanFolderName'
          : '/$kAlipanFolderName/$normalized';
      final got = await AlipanClient.getByPath(
        path,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      if (got == null) return null;
      return BackupRemoteMetadata(
        path: normalized,
        name: got.name,
        isDirectory: got.isFolder,
        size: got.size,
        createdAt: got.createdAt,
        reference: got.fileId,
      );
    } catch (e) {
      throw _mapError(e, '读取云端元数据失败');
    }
  }

  Future<String> _root() async {
    await _guardCloudNetwork();
    return _rootFolderId ??= await AlipanClient.ensureFolder(
      transport: _transport,
    );
  }

  @override
  Future<String> ensurePhotosFolder() async {
    final cached = _photosFolderId;
    if (cached != null) return cached;
    await _guardCloudNetwork();
    final root = await _root();
    final path = '/$kAlipanFolderName/$photoCloudFolderName';
    final got = await AlipanClient.getByPath(
      path,
      transport: _transport,
      token: _tokenValue,
      drive: _driveValue,
    );
    if (got != null && got.isFolder) return _photosFolderId = got.fileId;
    final id = await AlipanClient.ensureSubfolder(
      parentId: root,
      name: photoCloudFolderName,
      transport: _transport,
      token: _tokenValue,
      drive: _driveValue,
    );
    return _photosFolderId = id;
  }

  @override
  Future<List<CloudFile>> listFolder(String folderId) async {
    await _guardCloudNetwork();
    try {
      final items = await AlipanClient.listFolderById(
        folderId,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      return <CloudFile>[
        for (final item in items)
          CloudFile(fileId: item.fileId, name: item.name, size: item.size),
      ];
    } catch (e) {
      throw _mapError(e, '列出云端目录失败');
    }
  }

  @override
  Future<CloudFile> uploadFile({
    required String folderId,
    required String name,
    required File file,
  }) async {
    await _guardCloudNetwork();
    try {
      final uploaded = await AlipanClient.uploadToFolder(
        folderId: folderId,
        file: file,
        fileName: name,
        checkNameMode: 'refuse',
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      if (uploaded.name != name) {
        // refuse 下服务端不应改名；出现即视为契约破坏，避免索引记录错名。
        throw AlipanException('云端返回了非请求文件名：${uploaded.name}');
      }
      return CloudFile(
        fileId: uploaded.fileId,
        name: uploaded.name,
        size: uploaded.size,
      );
    } catch (e) {
      if (e is AlipanException && AlipanClient.isNameConflict(e)) {
        throw CloudNameConflict(name);
      }
      throw _mapError(e, '上传照片失败：$name');
    }
  }

  @override
  Future<CloudFile> writeText({
    required String folderId,
    required String name,
    required String content,
  }) async {
    await _guardCloudNetwork();
    final dir = await Directory.systemTemp.createTemp('rstar-cloud-write-');
    final tmp = File('${dir.path}/payload');
    try {
      await tmp.writeAsBytes(utf8.encode(content), flush: true);
      return await uploadFile(folderId: folderId, name: name, file: tmp);
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {
        // 临时文件清理失败不影响结果。
      }
    }
  }

  @override
  Future<String?> readText({
    required String folderId,
    required String name,
  }) async {
    await _guardCloudNetwork();
    try {
      final items = await AlipanClient.listFolderById(
        folderId,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      for (final item in items) {
        if (item.name != name) continue;
        final dir = await Directory.systemTemp.createTemp('rstar-cloud-read-');
        final tmp = File('${dir.path}/payload');
        try {
          await download(
            CloudFile(fileId: item.fileId, name: item.name, size: item.size),
            tmp.path,
          );
          return await tmp.readAsString();
        } finally {
          try {
            await dir.delete(recursive: true);
          } catch (_) {
            // 同上。
          }
        }
      }
      return null;
    } catch (e) {
      throw _mapError(e, '读取云端文本失败：$name');
    }
  }

  @override
  Future<String?> readCloudText(CloudFile file) async {
    await _guardCloudNetwork();
    final dir = await Directory.systemTemp.createTemp('rstar-cloud-read-');
    final tmp = File('${dir.path}/payload');
    try {
      await download(file, tmp.path);
      return await tmp.readAsString();
    } catch (e) {
      throw _mapError(e, '读取云端文本失败：${file.name}');
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {
        // 临时文件清理失败不影响结果。
      }
    }
  }

  @override
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) async {
    try {
      final folder = await _ensureMetaFolder();
      return await writeText(
        folderId: folder,
        name: '$ledgerBaseName.meta.json',
        content: content,
      );
    } catch (e) {
      throw _mapError(e, '上传 meta 失败：$ledgerBaseName');
    }
  }

  Future<String> _ensureMetaFolder() async {
    final cached = _metaFolderId;
    if (cached != null) return cached;
    await _guardCloudNetwork();
    final root = await _root();
    const folderName = 'meta';
    final path = '/$kAlipanFolderName/$folderName';
    final got = await AlipanClient.getByPath(
      path,
      transport: _transport,
      token: _tokenValue,
      drive: _driveValue,
    );
    if (got != null && got.isFolder) return _metaFolderId = got.fileId;
    final id = await AlipanClient.ensureSubfolder(
      parentId: root,
      name: folderName,
      transport: _transport,
      token: _tokenValue,
      drive: _driveValue,
    );
    return _metaFolderId = id;
  }

  @override
  Future<void> deleteFile(String fileId) async {
    await _guardCloudNetwork();
    try {
      await AlipanClient.delete(
        fileId,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
    } catch (e) {
      final mapped = _mapError(e, '删除云端文件失败');
      if (mapped is CloudNotFound) throw CloudNotFound(fileId);
      throw mapped;
    }
  }

  // ---- CloudRestoreSource ----

  @override
  Future<List<CloudFile>> listBackupFiles() async {
    await _guardCloudNetwork();
    try {
      // 生产走 `listFiles`（合并旧品牌目录）；测试注入根目录时按 id 列。
      final files = _rootInjected
          ? await AlipanClient.listFolderById(
              _rootFolderId!,
              transport: _transport,
              token: _tokenValue,
              drive: _driveValue,
            )
          : await AlipanClient.listFiles(transport: _transport);
      return <CloudFile>[
        for (final file in files)
          if (!file.name.endsWith('.meta.json') &&
              (file.name.endsWith('.db') || file.name.endsWith('.rstar')))
            CloudFile(
              fileId: file.fileId,
              name: file.name,
              size: file.size,
              createdAt: file.createdAt,
            ),
      ];
    } catch (e) {
      throw _mapError(e, '列出云端备份失败');
    }
  }

  @override
  Future<List<CloudFile>> listV5BackupFiles() async {
    await _guardCloudNetwork();
    try {
      final files = await AlipanClient.listV5Files(
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      return <CloudFile>[
        for (final file in files)
          if (file.name.toLowerCase().endsWith('.rstar'))
            CloudFile(
              fileId: file.fileId,
              name: file.name,
              size: file.size,
              createdAt: file.createdAt,
            ),
      ];
    } catch (e) {
      throw _mapError(e, '列出云端 v5 备份失败');
    }
  }

  @override
  Future<CloudFile?> findMeta(String ledgerBaseName) async {
    final name = '$ledgerBaseName.meta.json';
    await _guardCloudNetwork();
    try {
      final path = '/$kAlipanFolderName/meta/$name';
      final got = await AlipanClient.getByPath(
        path,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      if (got != null && !got.isFolder) {
        return CloudFile(fileId: got.fileId, name: got.name, size: got.size);
      }
      // 兼容旧版本落回根目录的 meta（仍不进备份列表）。
      final root = await _root();
      final items = await AlipanClient.listFolderById(
        root,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
      for (final item in items) {
        if (item.name == name) {
          return CloudFile(
            fileId: item.fileId,
            name: item.name,
            size: item.size,
          );
        }
      }
      return null;
    } catch (e) {
      throw _mapError(e, '查找 meta 失败');
    }
  }

  @override
  Future<List<CloudFile>> listManifestFiles() async {
    await _guardCloudNetwork();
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
    await _guardCloudNetwork();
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
    await _guardCloudNetwork();
    try {
      await AlipanClient.downloadRange(
        file.fileId,
        destPath,
        startAt: startAt,
        expectedSize: file.size,
        transport: _transport,
        token: _tokenValue,
        drive: _driveValue,
      );
    } catch (e) {
      throw _mapError(e, '下载云端文件失败：${file.name}');
    }
  }

  Object _mapError(Object error, String context) {
    if (error is CloudNameConflict ||
        error is CloudThrottled ||
        error is CloudNotFound) {
      return error;
    }
    if (error is AlipanException) {
      if (AlipanClient.isNotFound(error)) return CloudNotFound(context);
      if (AlipanClient.isNameConflict(error)) return CloudNameConflict(context);
      if (AlipanClient.isThrottled(error)) {
        return CloudThrottled('$context：${error.message}');
      }
    }
    return error;
  }
}

/// 全局节拍 + 429/403 指数退避；退避耗尽后抛 [CloudThrottled]。
class _ThrottledTransport implements AlipanTransport {
  _ThrottledTransport(
    this.inner, {
    required this.interval,
    required this.attempts,
    required this.base,
    Future<void> Function(Duration)? wait,
  }) : _wait = wait ?? ((duration) => Future<void>.delayed(duration));

  final AlipanTransport inner;
  final Duration interval;
  final int attempts;
  final Duration base;
  final Future<void> Function(Duration) _wait;
  DateTime? _last;

  Future<void> _gate() async {
    if (interval <= Duration.zero) return;
    final last = _last;
    if (last != null) {
      final elapsed = DateTime.now().difference(last);
      if (elapsed < interval) await _wait(interval - elapsed);
    }
    _last = DateTime.now();
  }

  Future<T> _run<T>(Future<T> Function() action) async {
    var attempt = 0;
    while (true) {
      await _gate();
      try {
        return await action();
      } on AlipanException catch (e) {
        attempt++;
        if (!AlipanClient.isThrottled(e)) rethrow;
        if (attempt >= attempts) throw CloudThrottled(e.message);
        await _wait(_backoff(attempt));
      }
    }
  }

  Duration _backoff(int attempt) {
    if (base <= Duration.zero) return Duration.zero;
    final factor = 1 << (attempt - 1).clamp(0, 20);
    return Duration(milliseconds: base.inMilliseconds * factor);
  }

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) => _run(() => inner.postJson(path, body, token: token));

  @override
  Future<void> putBytes(String url, File file, int start, int length) =>
      _run(() => inner.putBytes(url, file, start, length));
}
