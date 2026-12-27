// 更新检查的本地状态：只保存在设备应用目录，不进 configs、不随备份迁移。
//
// 为什么放 support 目录而不是 configs：这里记的是「这台设备上次查了什么」，
// 换机或恢复账本后没有意义；configs 会随备份导出，混入设备本地节奏会误导新设备。
//
// 写入用临时文件 + rename，避免进程被杀时留下半截 JSON；读取失败一律回落
// 默认值——检查更新不能因为本地状态损坏而抛错。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 状态文件名（与 ledger.db 同在应用 support 目录）。
const String kUpdateStateFileName = 'update_state.json';

/// 缓存 Release 说明的最大长度。
///
/// 状态文件只服务「304 时沿用上次结论」；说明最终由 UI 清洗并截断到 800 字，
/// 这里多留一些原文余量即可，避免无界增长。
const int kMaxKnownAvailableNotesChars = 8000;

/// 更新检查本地状态。
class UpdateState {
  /// 创建状态（默认：从未检查、自动检查开启、没有跳过版本）。
  const UpdateState({
    this.lastCheckMs = 0,
    this.lastAttemptMs = 0,
    this.skippedVersion = '',
    this.pendingPromptVersion = '',
    this.autoCheck = true,
    this.etag,
    this.knownAvailableTag = '',
    this.knownAvailableSizeBytes,
    this.knownAvailableNotes,
  });

  /// 最近一次成功检查的 UTC 毫秒。
  final int lastCheckMs;

  /// 最近一次确定失败的 UTC 毫秒。
  final int lastAttemptMs;

  /// 用户选择「忽略此版本」的版本号（`X.Y.Z`）；空串表示没有。
  final String skippedVersion;

  /// 等待展示的自动提示版本号（`X.Y.Z`）；空串表示没有。
  ///
  /// 自动检查拿到新版本时写入，提示真正展示或用户选择任一动作后清空；
  /// 这样即使检查成功时正被别的弹窗/子页挡住、随后进程被杀，下次打开也能补提示，
  /// 而不是等到下一个检查点。
  final String pendingPromptVersion;

  /// 是否允许自动检查（默认开启）。
  final bool autoCheck;

  /// GitHub API 的 ETag（304 复用，不耗配额）。
  final String? etag;

  /// 最近一次确认「有新版本」的远端 tag（如 `v1.2.0`）；空串表示没有缓存。
  ///
  /// 304 只说明 API 内容没变；探针已证明远端 tag 高于本地时，必须沿用这里
  /// 记录的新版本结论，不能降级成「已是最新」。
  final String knownAvailableTag;

  /// 缓存的新版本安装包字节数；资产缺失或未知时为 null。
  final int? knownAvailableSizeBytes;

  /// 缓存的 Release 说明原文；保存时按 [kMaxKnownAvailableNotesChars] 截断。
  final String? knownAvailableNotes;

  /// 复制并覆盖字段。
  ///
  /// [resetKnownAvailable] 用于「新版本缓存整体替换/清空」：置位时三个
  /// `knownAvailable*` 字段以本次入参为准（不传即清空），否则沿用原值。
  /// 这样新增字段时只需在一处维护，避免三个写状态的方法各构造一次而漏字段。
  UpdateState copyWith({
    int? lastCheckMs,
    int? lastAttemptMs,
    String? skippedVersion,
    String? pendingPromptVersion,
    bool? autoCheck,
    String? etag,
    String? knownAvailableTag,
    int? knownAvailableSizeBytes,
    String? knownAvailableNotes,
    bool resetKnownAvailable = false,
  }) => UpdateState(
    lastCheckMs: lastCheckMs ?? this.lastCheckMs,
    lastAttemptMs: lastAttemptMs ?? this.lastAttemptMs,
    skippedVersion: skippedVersion ?? this.skippedVersion,
    pendingPromptVersion: pendingPromptVersion ?? this.pendingPromptVersion,
    autoCheck: autoCheck ?? this.autoCheck,
    etag: etag ?? this.etag,
    knownAvailableTag: resetKnownAvailable
        ? (knownAvailableTag ?? '')
        : (knownAvailableTag ?? this.knownAvailableTag),
    knownAvailableSizeBytes: resetKnownAvailable
        ? knownAvailableSizeBytes
        : (knownAvailableSizeBytes ?? this.knownAvailableSizeBytes),
    knownAvailableNotes: resetKnownAvailable
        ? knownAvailableNotes
        : (knownAvailableNotes ?? this.knownAvailableNotes),
  );

  /// 宽容解析：字段缺失/类型不对都回落默认值，坏 JSON 由调用方兜底。
  static UpdateState fromJson(Object? raw) {
    if (raw is! Map) return const UpdateState();
    int asInt(Object? value) {
      if (value is int) return value;
      if (value is num) return value.toInt();
      return int.tryParse(value?.toString() ?? '') ?? 0;
    }

    final skipped = raw['skipped_version'];
    final pending = raw['pending_prompt_version'];
    final etag = raw['etag'];
    final auto = raw['auto_check'];
    final knownTag = raw['known_available_tag'];
    final knownSize = raw['known_available_size'];
    final knownNotes = raw['known_available_notes'];
    final notes = knownNotes is String && knownNotes.isNotEmpty
        ? _clipNotes(knownNotes)
        : null;
    return UpdateState(
      lastCheckMs: asInt(raw['last_check_ms']),
      lastAttemptMs: asInt(raw['last_attempt_ms']),
      skippedVersion: skipped is String ? skipped : '',
      pendingPromptVersion: pending is String ? pending : '',
      autoCheck: auto is bool ? auto : true,
      etag: etag is String && etag.isNotEmpty ? etag : null,
      knownAvailableTag: knownTag is String ? knownTag : '',
      knownAvailableSizeBytes: knownSize is num && knownSize > 0
          ? knownSize.toInt()
          : null,
      knownAvailableNotes: notes,
    );
  }

  /// 序列化为 JSON 对象。
  Map<String, Object?> toJson() => <String, Object?>{
    'last_check_ms': lastCheckMs,
    'last_attempt_ms': lastAttemptMs,
    'skipped_version': skippedVersion,
    'pending_prompt_version': pendingPromptVersion,
    'auto_check': autoCheck,
    'etag': etag,
    'known_available_tag': knownAvailableTag,
    'known_available_size': knownAvailableSizeBytes,
    'known_available_notes': _clipNotes(knownAvailableNotes),
  };

  static String? _clipNotes(String? notes) {
    if (notes == null || notes.isEmpty) return null;
    return notes.length > kMaxKnownAvailableNotesChars
        ? notes.substring(0, kMaxKnownAvailableNotesChars)
        : notes;
  }
}

/// 状态文件读写；目录可注入以便测试。
class UpdateStateStore {
  /// 创建读写器。[directoryProvider] 默认取应用 support 目录。
  UpdateStateStore({Future<Directory> Function()? directoryProvider})
    : _directoryProvider = directoryProvider ?? _defaultDirectory;

  final Future<Directory> Function() _directoryProvider;

  static Future<Directory> _defaultDirectory() =>
      getApplicationSupportDirectory();

  Future<File> _file() async {
    final dir = await _directoryProvider();
    return File('${dir.path}/$kUpdateStateFileName');
  }

  /// 读取状态；缺失、损坏、IO 失败都返回默认值。
  Future<UpdateState> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return const UpdateState();
      return UpdateState.fromJson(jsonDecode(await file.readAsString()));
    } catch (_) {
      return const UpdateState();
    }
  }

  /// 原子写入状态；失败静默（本地节奏不该改变界面结果）。
  Future<void> save(UpdateState state) async {
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      final tmp = File(
        '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
      );
      await tmp.writeAsString(jsonEncode(state.toJson()), flush: true);
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        // Windows 不允许 rename 覆盖已存在文件（单测在宿主跑）；先删再改名。
        // Android 的 POSIX rename 直接覆盖，走不到这里。
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
      }
    } catch (_) {
      // 写失败只影响下次检查的节流，不影响本次结果。
    }
  }
}
