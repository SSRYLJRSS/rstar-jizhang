// 备份/账单包轻量嗅探：只读文件头与 ZIP 中央目录，不解析照片或解压内容。
//
// 备份页与账单导入页共用，用于识别误选的标准账单包/整机备份包并一键跳转。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 用户所选文件的用途分类。
enum BackupFileKind {
  /// `.rstar` v3/v4/v5 整机备份包。
  rstar,

  /// 旧版 `.db` 账本快照。
  legacyDb,

  /// 标准单账本导出包（`ledger-package-v1` / `photo-package-v1`）。
  ledgerPackage,

  /// 无法识别。
  unknown,
}

/// 只读 ZIP 中央目录的文件嗅探器。
class BackupFileSniffer {
  BackupFileSniffer._();

  static const int _eocdSignature = 0x06054b50;
  static const int _zip64LocatorSignature = 0x07064b50;
  static const int _zip64EocdSignature = 0x06064b50;
  static const int _centralSignature = 0x02014b50;
  static const int _maxTailBytes = 65557 + 22;
  static const int _maxCentralDirectoryBytes = 8 * 1024 * 1024;
  static const int _maxEntries = 20000;

  /// 嗅探 [path]（可传显示名 [name] 补扩展名判断）。
  ///
  /// 任何 IO/格式异常都回落 [BackupFileKind.unknown]，由调用方提示无效文件。
  static BackupFileKind sniff(String path, {String? name}) {
    final lowerName = (name ?? '').toLowerCase();
    final lowerPath = path.toLowerCase();
    bool hasExt(String ext) =>
        lowerName.endsWith(ext) || lowerPath.endsWith(ext);
    final entries = _zipEntryNames(path);
    if (entries != null) {
      final zipKind = _classifyZip(entries);
      if (zipKind != BackupFileKind.unknown) return zipKind;
    }
    if (hasExt('.rstar')) return BackupFileKind.rstar;
    if (hasExt('.db')) return BackupFileKind.legacyDb;
    return BackupFileKind.unknown;
  }

  static BackupFileKind _classifyZip(Set<String> entries) {
    if (entries.contains('ledger.csv') ||
        entries.contains('ledger.xlsx') ||
        entries.contains('accounts.csv')) {
      return BackupFileKind.ledgerPackage;
    }
    final manifest = entries.contains('manifest.json');
    if (manifest &&
        (entries.contains('ledger/db.sqlite') ||
            entries.contains('settings/prefs.json') ||
            entries.contains('rules/auto_overrides.ini') ||
            entries.contains('db.sqlite') ||
            entries.any((e) => e.startsWith('photos/')))) {
      return BackupFileKind.rstar;
    }
    return BackupFileKind.unknown;
  }

  static Set<String>? _zipEntryNames(String path) {
    RandomAccessFile? raf;
    try {
      final file = File(path);
      final length = file.lengthSync();
      if (length < 22) return null;
      raf = file.openSync();
      final head = raf.readSync(4);
      final isZip =
          head.length == 4 &&
          head[0] == 0x50 &&
          head[1] == 0x4b &&
          (head[2] == 0x03 || head[2] == 0x05 || head[2] == 0x07) &&
          (head[3] == 0x04 || head[3] == 0x06 || head[3] == 0x08);
      if (!isZip) return null;
      final tailLength = length < _maxTailBytes ? length : _maxTailBytes;
      raf.setPositionSync(length - tailLength);
      final tail = raf.readSync(tailLength);
      final eocdIndex = _findEocd(tail);
      if (eocdIndex < 0) return null;
      var totalEntries = _u16(tail, eocdIndex + 10);
      var cdSize = _u32(tail, eocdIndex + 12);
      var cdOffset = _u32(tail, eocdIndex + 16);
      // ZIP64 扩展目录：按 locator 定位并读取 64 位计数。
      if (eocdIndex >= 20 &&
          _u32(tail, eocdIndex - 20) == _zip64LocatorSignature) {
        final zip64Offset = _u64(tail, eocdIndex - 12);
        if (zip64Offset >= 0 && zip64Offset + 56 <= length) {
          raf.setPositionSync(zip64Offset);
          final z = raf.readSync(56);
          if (_u32(z, 0) == _zip64EocdSignature) {
            totalEntries = _u64(z, 32);
            cdSize = _u64(z, 40);
            cdOffset = _u64(z, 48);
          }
        }
      }
      if (totalEntries <= 0 || totalEntries > _maxEntries) return null;
      if (cdSize < 0 || cdSize > _maxCentralDirectoryBytes) return null;
      if (cdOffset < 0 || cdOffset + cdSize > length) {
        // 自解压/前置数据包：从文件尾部反查中央目录签名。
        final fallback = _locateCentralDirectory(raf, tail, length);
        if (fallback == null) return null;
        cdOffset = fallback.$1;
        cdSize = fallback.$2;
      }
      if (cdSize <= 0 || cdOffset + cdSize > length) return null;
      raf.setPositionSync(cdOffset);
      final central = raf.readSync(cdSize);
      final entries = <String>{};
      var offset = 0;
      for (var i = 0; i < totalEntries; i++) {
        if (offset + 46 > central.length) break;
        if (_u32(central, offset) != _centralSignature) break;
        final nameLen = _u16(central, offset + 28);
        final extraLen = _u16(central, offset + 30);
        final commentLen = _u16(central, offset + 32);
        final start = offset + 46;
        final end = start + nameLen;
        if (end > central.length) break;
        final rawName = central.sublist(start, end);
        final decoded = utf8.decode(rawName, allowMalformed: true);
        final normalized = decoded.replaceAll('\\', '/').toLowerCase();
        if (normalized.isNotEmpty) entries.add(normalized);
        offset = end + extraLen + commentLen;
      }
      return entries.isEmpty ? null : entries;
    } catch (_) {
      return null;
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {
        // 只读嗅探，关闭失败不影响调用方。
      }
    }
  }

  static int _findEocd(Uint8List tail) {
    for (var i = tail.length - 22; i >= 0; i--) {
      if (_u32(tail, i) == _eocdSignature) return i;
    }
    return -1;
  }

  static (int, int)? _locateCentralDirectory(
    RandomAccessFile raf,
    Uint8List tail,
    int length,
  ) {
    // 只在尾部窗口内搜索中央目录起点；读取窗口不超过 64 KiB。
    for (var i = 0; i <= tail.length - 46; i += 1) {
      if (_u32(tail, i) == _centralSignature) {
        final offset = length - tail.length + i;
        // 中央目录大小可由后续条目连续推导，交给解析循环按 total 读取
        // 失败时再退回；这里返回剩余长度以覆盖整段目录。
        final size = length - offset;
        if (size > 0 && size <= _maxCentralDirectoryBytes) {
          return (offset, size);
        }
      }
    }
    return null;
  }

  static int _u16(Uint8List data, int offset) {
    if (offset < 0 || offset + 2 > data.length) return -1;
    return data[offset] | (data[offset + 1] << 8);
  }

  static int _u32(Uint8List data, int offset) {
    if (offset < 0 || offset + 4 > data.length) return -1;
    return (data[offset] |
            (data[offset + 1] << 8) |
            (data[offset + 2] << 16) |
            (data[offset + 3] << 24)) &
        0xFFFFFFFF;
  }

  static int _u64(Uint8List data, int offset) {
    final lo = _u32(data, offset);
    final hi = _u32(data, offset + 4);
    if (lo < 0 || hi < 0) return -1;
    final value = (hi << 32) | lo;
    if (value > 0x7FFFFFFFFFFFFFFF) return -1;
    return value;
  }
}
