// bridge 会话辅助：确保 ledger.db 已打开（WP-12）。
//
// `open_db` 语义上幂等：重复调用返回同一连接上的 AppInfo。
// 但"幂等"只在库已建好之后成立——首次建库时若多个页面同时发起 ensureDb，
// Rust 侧会各自 `open + migrate`，后到者会撞上 "table books already exists"，
// 表现为新装首次启动首页直接报错（UI-13 装机走查发现）。
//
// 因此这里对**进行中**的打开请求做合并：并发调用共享同一个 Future；
// 完成后立即清除缓存，保证 `switchBook` 之后再次调用仍能读到新的当前账本。
library;

import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'currency.dart';
import 'photo_store.dart';
import 'rust/api.dart';

/// 进行中的打开请求（仅用于合并并发首开，不缓存已完成结果）。
Future<AppInfo>? _inflight;

/// 最近一次 ensureDb 使用的数据目录（根迁移闸门/恢复确认复用）。
String? _currentDir;

/// 当前数据目录（尚未打开时为 null）。
String? get currentDbDir => _currentDir;

/// 解析当前数据目录；确保目录 provider 与 ensureDb 一致。
Future<String> resolveDbDir() async =>
    _currentDir ?? await _directoryProvider();

/// 实际取目录的实现（测试可替换）。
Future<String> Function() _directoryProvider = _defaultDirectory;

/// 实际打开库的实现（测试可替换）。
Future<AppInfo> Function(String dir) _opener = _defaultOpen;

Future<String> _defaultDirectory() async =>
    (await getApplicationSupportDirectory()).path;

Future<AppInfo> _defaultOpen(String dir) => openDb(dir: dir);

/// 打开（或复用）账本库，返回默认账本信息。
///
/// Android 上 `getApplicationSupportDirectory` = 应用 files 目录（ledger.db 所在）。
/// 并发调用会合并为一次真实打开，避免首次建库竞态。
Future<AppInfo> ensureDb() {
  final pending = _inflight;
  if (pending != null) return pending;
  late final Future<AppInfo> future;
  future = _openOnce().whenComplete(() {
    // 只清理自己这一次，避免误清新请求。
    if (identical(_inflight, future)) _inflight = null;
  });
  _inflight = future;
  return future;
}

Future<AppInfo> _openOnce() async {
  final dir = await _directoryProvider();
  _currentDir = dir;
  final info = await _opener(dir);
  syncCurrencySession(info);
  // 库打开后刷新照片代缓存：`.rstar` 恢复切代后，下一次 ensureDb 就能对齐；
  // 刷新自身吞掉 IO 失败，不影响账本打开。
  await refreshPhotoPathCache(supportDir: Directory(dir));
  return info;
}

/// 测试用：替换目录实现并返回原实现。
///
/// 生产代码不要调用。
Future<String> Function() replaceDirectoryProviderForTest(
  Future<String> Function() provider,
) {
  final previous = _directoryProvider;
  _directoryProvider = provider;
  return previous;
}

/// 测试用：替换打开实现并返回原实现。
///
/// 生产代码不要调用。
Future<AppInfo> Function(String dir) replaceOpenerForTest(
  Future<AppInfo> Function(String dir) opener,
) {
  final previous = _opener;
  _opener = opener;
  return previous;
}

/// 测试用：清空进行中请求。
void resetInflightForTest() {
  _inflight = null;
}
