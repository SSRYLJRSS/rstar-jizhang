// 搜索历史 / 常用筛选的本地持久化（F1-07）。
//
// 原版用 ObjectBox 的 SearchHistoryEntity / CommonFilterEntity；本移植不新增表，
// 统一走已有 `config` 键（JSON 文本，按账本隔离），与主题/备份偏好同一存储面。
// 读取失败（脏值/旧格式）按空处理，不影响搜索本身。

import 'dart:convert';

import 'rust/api.dart';

/// 搜索历史（按账本，最多 [maxEntries] 条，最近在前）。
class SearchHistoryStore {
  SearchHistoryStore({this.maxEntries = 20});

  /// 保留条数上限。
  final int maxEntries;

  static String _key(int bookId) => 'search_history_$bookId';

  /// 读取历史；脏值返回空列表。
  Future<List<String>> load(int bookId) async {
    try {
      final raw = await getConfig(key: _key(bookId));
      if (raw.trim().isEmpty) return const <String>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>[];
      return <String>[
        for (final item in decoded)
          if (item is String && item.trim().isNotEmpty) item,
      ];
    } catch (_) {
      return const <String>[];
    }
  }

  /// 记录一次搜索并返回新的历史列表（去重置顶）。
  Future<List<String>> add(int bookId, String text) async {
    final keyword = text.trim();
    if (keyword.isEmpty) return load(bookId);
    final current = await load(bookId);
    final next = <String>[
      keyword,
      for (final item in current)
        if (item != keyword) item,
    ];
    final capped = next.take(maxEntries).toList();
    await setConfig(key: _key(bookId), value: jsonEncode(capped));
    return capped;
  }

  /// 清空历史。
  Future<void> clear(int bookId) =>
      setConfig(key: _key(bookId), value: jsonEncode(const <String>[]));
}
