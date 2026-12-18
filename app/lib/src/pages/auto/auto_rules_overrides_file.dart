// 用户覆盖文件 `filesDir/rules/auto_overrides.ini` 的 Dart 写方（ADR-0082 §4）。
//
// 只生成规范化 schema 1 文件，仅写非默认值；不属于本次覆盖键的合法段与
// 顶层注释原样保留（orphan 段让删除订阅后重新导入同名场景可恢复设置）。
// 未知段类型/坏行只丢弃，不猜测语义；写入使用同目录临时文件 + 原子替换，
// 失败保留旧文件，超过 256 KiB 直接拒绝写。
library;

import 'dart:convert';
import 'dart:io';

import '../../rust/api.dart' show RuleModeDto;

/// 覆盖文件大小上限（256 KiB UTF-8 字节）。
const int kMaxOverridesBytes = 256 * 1024;

/// 覆盖写失败（稳定错误码）。
class AutoOverridesException implements Exception {
  /// 创建异常。
  const AutoOverridesException(this.code);

  /// 稳定错误码（`overrides_too_large` / `storage_error`）。
  final String code;

  @override
  String toString() => code;
}

/// 单个场景期望生效值：`enabled` 与禁用方式集合。
class SceneOverrideValue {
  /// 创建场景期望值。
  const SceneOverrideValue({required this.enabled, required this.modesOff});

  /// 场景是否启用。
  final bool enabled;

  /// 被禁用的方式（缺省空 = 全部声明方式允许）。
  final Set<RuleModeDto> modesOff;

  @override
  bool operator ==(Object other) =>
      other is SceneOverrideValue &&
      other.enabled == enabled &&
      other.modesOff.length == modesOff.length &&
      other.modesOff.containsAll(modesOff);

  @override
  int get hashCode => Object.hash(enabled, modesOff.length);
}

class _Section {
  _Section(this.header, this.isOrphan);
  final String header;
  final bool isOrphan;
  final List<String> body = <String>[];
}

/// 覆盖文件读写器（目录固定为 `<filesDir>/rules`）。
class AutoOverridesFile {
  /// 创建覆盖文件读写器。
  const AutoOverridesFile({required this.rulesDir});

  /// 规则目录（`filesDir/rules`）。
  final String rulesDir;

  /// 覆盖文件绝对路径。
  String get path => '$rulesDir${Platform.pathSeparator}auto_overrides.ini';

  /// 纯函数：基于现有文件内容生成新文件文本。
  ///
  /// `appKey == null` 不管理任何 `[version:]` 段；`versionGroup == null` 原样保留
  /// 目标 `[version:<appKey>]` 段（含重复段/注释/空白/行尾）；`"auto"` 删除目标段；
  /// 合法 64 位小写 hex 删除目标段后在受管 `[app:]`/scene 段后追加规范段。
  static String buildContent({
    required String existing,
    required List<String> overrideKeys,
    required bool ignoreVersion,
    required Map<String, SceneOverrideValue> scenes,
    String? appKey,
    String? versionGroup,
  }) {
    if (appKey != null && !_validAppKey(appKey)) {
      throw const AutoOverridesException('invalid_value');
    }
    if (appKey == null) {
      versionGroup = null;
    } else if (versionGroup != null &&
        versionGroup != 'auto' &&
        !_validGroupId(versionGroup)) {
      throw const AutoOverridesException('invalid_value');
    }
    final keys = overrideKeys.toSet();
    final sceneIds = scenes.keys.toSet();

    // 解析现有文件：保留顶层注释、合法 orphan 段与未受管/保留的 version 段。
    final preserved = <List<String>>[];
    List<String>? exactChunk;
    _Section? current;
    var droppingTarget = false;
    var droppingUnknown = false;
    final lines = existing.split('\n');
    for (var lineIndex = 0; lineIndex < lines.length; lineIndex++) {
      final rawLine = lines[lineIndex];
      // split('\n') 在文件以换行结尾时产生末尾空串；它只是终止符，不重复输出。
      if (lineIndex == lines.length - 1 && rawLine.isEmpty) {
        continue;
      }
      final trimmed = rawLine.trim();
      final isHeader = trimmed.startsWith('[') && trimmed.endsWith(']');
      if (isHeader) {
        _flushExact(preserved, exactChunk);
        exactChunk = null;
        droppingTarget = false;
        droppingUnknown = false;
        if (current != null) {
          _finishSection(preserved, current);
          current = null;
        }
        final parsed = _parseHeader(trimmed);
        if (parsed == null) {
          droppingUnknown = true;
          continue;
        }
        final keyword = parsed.$1;
        final spec = parsed.$2;
        final sceneId = parsed.$3;
        if (keyword == 'version') {
          if (appKey != null && spec == appKey) {
            if (versionGroup == null) {
              // 目标段逐字节保留。
              exactChunk = <String>[rawLine];
            } else {
              // auto/hex：删除全部目标段（不写替代，hex 在末尾写规范段）。
              droppingTarget = true;
            }
          } else {
            // 其它 appKey 或 appKey==null：逐字节保留。
            exactChunk = <String>[rawLine];
          }
          continue;
        }
        if (keyword == 'meta') {
          // [meta] 始终由写方重建。
          continue;
        }
        final managed = keyword == 'app'
            ? keys.contains(spec)
            : keys.contains(spec) && sceneIds.contains(sceneId);
        if (managed) continue;
        current = _Section(trimmed, true);
        continue;
      }
      if (droppingTarget) continue;
      if (exactChunk != null) {
        exactChunk.add(rawLine);
        continue;
      }
      if (droppingUnknown) continue;
      if (current != null) {
        current.body.add(rawLine);
        continue;
      }
      // 段外：保留注释；空行与其它坏行丢弃（下次读回由 Rust 报 warning）。
      if (trimmed.startsWith('#')) {
        preserved.add(<String>[rawLine.trimRight()]);
      }
    }
    _flushExact(preserved, exactChunk);
    if (current != null) _finishSection(preserved, current);

    // 生成受管段（只写非默认值）。
    final generated = <String>[];
    for (final key in keys) {
      if (ignoreVersion) {
        generated.add('[app:$key]\nignore_version = 1');
      }
      final sortedSceneIds = sceneIds.toList()..sort();
      for (final sceneId in sortedSceneIds) {
        final value = scenes[sceneId]!;
        final offs = <String>[
          for (final mode in const <RuleModeDto>[
            RuleModeDto.a11Y,
            RuleModeDto.notice,
            RuleModeDto.ocr,
          ])
            if (value.modesOff.contains(mode)) _modeToken(mode),
        ];
        if (value.enabled && offs.isEmpty) continue;
        final body = <String>[
          if (!value.enabled) 'enabled = 0',
          if (offs.isNotEmpty) 'modes_off = ${offs.join(', ')}',
        ];
        generated.add('[scene:$key:$sceneId]\n${body.join('\n')}');
      }
    }
    if (appKey != null && versionGroup != null && versionGroup != 'auto') {
      generated.add('[version:$appKey]\nversion_group = $versionGroup');
    }

    final buffer = StringBuffer('[meta]\nschema = 1\n');
    final preservedLines = <String>[for (final chunk in preserved) ...chunk];
    if (preservedLines.isNotEmpty) {
      buffer
        ..write('\n')
        ..write(preservedLines.join('\n'))
        ..write('\n');
    }
    if (generated.isNotEmpty) {
      buffer
        ..write('\n')
        ..write(generated.join('\n\n'))
        ..write('\n');
    }
    return buffer.toString();
  }

  static void _flushExact(List<List<String>> preserved, List<String>? chunk) {
    if (chunk == null) return;
    preserved.add(List<String>.of(chunk));
  }

  static bool _validAppKey(String key) =>
      RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(key);

  static bool _validGroupId(String id) =>
      RegExp(r'^[0-9a-f]{64}$').hasMatch(id);

  static void _finishSection(List<List<String>> preserved, _Section section) {
    // 去掉段尾空行，保持原始段内容。
    while (section.body.isNotEmpty && section.body.last.trim().isEmpty) {
      section.body.removeLast();
    }
    if (!section.isOrphan) return;
    final chunk = <String>[section.header, ...section.body];
    preserved.add(chunk);
  }

  static String _modeToken(RuleModeDto mode) => switch (mode) {
    RuleModeDto.a11Y => 'a11y',
    RuleModeDto.notice => 'notice',
    RuleModeDto.ocr => 'ocr',
  };

  /// 解析段头：返回 `(keywordLower, pkgSpec, sceneIdOrEmpty)`；非法/未知段返回 null。
  static (String, String, String)? _parseHeader(String header) {
    final inner = header.substring(1, header.length - 1).trim();
    final colon = inner.indexOf(':');
    final keyword = (colon < 0 ? inner : inner.substring(0, colon))
        .toLowerCase();
    if (keyword == 'meta') {
      return colon < 0 ? ('meta', '', '') : null;
    }
    if (keyword == 'app') {
      final spec = inner.substring(colon + 1);
      if (!_validPkgSpec(spec)) return null;
      return ('app', spec, '');
    }
    if (keyword == 'scene') {
      final rest = inner.substring(colon + 1);
      final sep = rest.indexOf(':');
      if (sep <= 0) return null;
      final spec = rest.substring(0, sep);
      final sceneId = rest.substring(sep + 1);
      if (!_validPkgSpec(spec) || !_validSceneId(sceneId)) return null;
      return ('scene', spec, sceneId);
    }
    if (keyword == 'version') {
      if (colon < 0) return null;
      final key = inner.substring(colon + 1);
      if (!_validAppKey(key)) return null;
      return ('version', key, '');
    }
    return null;
  }

  static bool _validPkgSpec(String spec) {
    if (spec.isEmpty || spec.length > 128) return false;
    if (spec.startsWith('.') || spec.contains('..')) return false;
    return RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(spec);
  }

  static bool _validSceneId(String id) {
    if (id.isEmpty || id.length > 128) return false;
    return RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(id);
  }

  /// 读取现有文件文本；不存在返回空串。
  Future<String> readExisting() async {
    final file = File(path);
    if (!await file.exists()) return '';
    return utf8.decode(await file.readAsBytes(), allowMalformed: true);
  }

  /// 写入期望值（原子替换；超限/替换失败保留旧文件并抛 [AutoOverridesException]）。
  Future<void> write({
    required List<String> overrideKeys,
    required bool ignoreVersion,
    required Map<String, SceneOverrideValue> scenes,
    String? appKey,
    String? versionGroup,
  }) async {
    final existing = await readExisting();
    final content = buildContent(
      existing: existing,
      overrideKeys: overrideKeys,
      ignoreVersion: ignoreVersion,
      scenes: scenes,
      appKey: appKey,
      versionGroup: versionGroup,
    );
    final bytes = utf8.encode(content);
    if (bytes.length > kMaxOverridesBytes) {
      throw const AutoOverridesException('overrides_too_large');
    }
    await writeRawBytes(bytes);
  }

  /// 以原子替换方式写入原始字节（网关回滚也复用它）。
  Future<void> writeRawBytes(List<int> bytes) async {
    if (bytes.length > kMaxOverridesBytes) {
      throw const AutoOverridesException('overrides_too_large');
    }
    final dir = Directory(rulesDir);
    try {
      await dir.create(recursive: true);
    } on FileSystemException {
      throw const AutoOverridesException('storage_error');
    }
    final target = File(path);
    final tmp = File(
      '$rulesDir${Platform.pathSeparator}.auto_overrides.ini.tmp',
    );
    final bak = File(
      '$rulesDir${Platform.pathSeparator}.auto_overrides.ini.bak',
    );
    try {
      await tmp.writeAsBytes(bytes, flush: true);
    } on FileSystemException {
      await _deleteQuiet(tmp);
      throw const AutoOverridesException('storage_error');
    }
    final hadOld = await target.exists();
    try {
      if (hadOld) {
        await _deleteQuiet(bak);
        await target.rename(bak.path);
        try {
          await tmp.rename(target.path);
        } on FileSystemException {
          // 第二次 rename 失败：恢复旧文件，保留旧状态。
          try {
            await bak.rename(target.path);
          } on FileSystemException {
            // 恢复也失败时旧文件仍在 bak，至少不丢数据。
          }
          await _deleteQuiet(tmp);
          throw const AutoOverridesException('storage_error');
        }
        await _deleteQuiet(bak);
      } else {
        await tmp.rename(target.path);
      }
    } on AutoOverridesException {
      rethrow;
    } on FileSystemException {
      await _deleteQuiet(tmp);
      throw const AutoOverridesException('storage_error');
    }
  }

  static Future<void> _deleteQuiet(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // 清理失败不掩盖主错误。
    }
  }
}
