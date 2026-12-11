// 小星六表导入的 Dart 服务门面（B3b）。
//
// 页面只依赖本接口；默认实现调用 FRB bridge 与照片存储。Widget 测试用
// 假实现替换，避免加载原生库或真实文件系统。
library;

import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'photo_store.dart';
import 'rust/api.dart';

/// 小星六表导入所需的 bridge/照片能力。
abstract class XxjzSheetImportService {
  /// 应用私有照片根（`.../rstar-photos`）。
  Future<String> photoRoot();

  /// 当前照片代名（`CURRENT` 内容；必要时创建/校验）。
  Future<String> currentGeneration();

  /// 预检。
  Future<XxjzSheetPreviewDto> inspect({
    required List<int> xlsBytes,
    Uint8List? imageZip,
    required String photoRoot,
    required String sourceFileName,
    required bool allowMissingImages,
    required int nowMs,
  });

  /// 提交。
  Future<XxjzSheetCommitDto> commit({
    required String ticket,
    required int nowMs,
  });

  /// 丢弃预检票据。
  Future<void> cancel({required String ticket});

  /// 撤销整本导入。
  Future<XxjzSheetUndoDto> undo({
    required int bookId,
    required int batchId,
    required String photoRoot,
  });
}

/// 默认实现：FRB bridge + `photo_store`。
class BridgeXxjzSheetImportService implements XxjzSheetImportService {
  /// 创建默认服务。
  const BridgeXxjzSheetImportService();

  @override
  Future<String> photoRoot() async {
    final support = await getApplicationSupportDirectory();
    return '${support.path}/$photoRootName';
  }

  @override
  Future<String> currentGeneration() async {
    final dir = await currentPhotoGeneration();
    final parts = dir.path
        .split(RegExp(r'[/\\]'))
        .where((part) => part.isNotEmpty)
        .toList();
    return parts.isEmpty ? '' : parts.last;
  }

  @override
  Future<XxjzSheetPreviewDto> inspect({
    required List<int> xlsBytes,
    Uint8List? imageZip,
    required String photoRoot,
    required String sourceFileName,
    required bool allowMissingImages,
    required int nowMs,
  }) => inspectXxjzSheetImport(
    xlsBytes: xlsBytes,
    imageZip: imageZip,
    photoRoot: photoRoot,
    sourceFileName: sourceFileName,
    allowMissingImages: allowMissingImages,
    nowMs: nowMs,
  );

  @override
  Future<XxjzSheetCommitDto> commit({
    required String ticket,
    required int nowMs,
  }) => commitXxjzSheetImport(ticket: ticket, nowMs: nowMs);

  @override
  Future<void> cancel({required String ticket}) =>
      cancelXxjzSheetImport(ticket: ticket);

  @override
  Future<XxjzSheetUndoDto> undo({
    required int bookId,
    required int batchId,
    required String photoRoot,
  }) => undoXxjzSheetImport(
    bookId: bookId,
    batchId: batchId,
    photoRoot: photoRoot,
  );
}
