// 常用筛选方案（F1-07）：原版 CommonFilterEntity（bookId/text/filter/order）。
//
// 不新增表：按账本写入 `config` 键 `saved_filters_<bookId>` 的 JSON 数组。
// 过滤器字段与 `SearchFilterDto` 一一对应；读取脏值按空处理。

import 'dart:convert';

import 'rust/api.dart';

/// 一条已保存的筛选方案。
class SavedFilter {
  /// 创建方案。
  const SavedFilter({
    required this.id,
    required this.name,
    required this.filter,
  });

  /// 方案 id（保存时刻毫秒串）。
  final String id;

  /// 方案名称。
  final String name;

  /// 过滤器。
  final SearchFilterDto filter;
}

/// 常用筛选存储（按账本）。
class SavedFilterStore {
  /// 创建存储；[readConfig]/[writeConfig] 供测试注入内存读写（null = bridge config）。
  SavedFilterStore({this.readConfig, this.writeConfig});

  /// 测试注入的配置读取（null = bridge `getConfig`）。
  final Future<String> Function(String key)? readConfig;

  /// 测试注入的配置写入（null = bridge `setConfig`）。
  final Future<void> Function(String key, String value)? writeConfig;

  /// 读取全部方案（最近保存在前）。
  Future<List<SavedFilter>> load(int bookId) async {
    try {
      final reader = readConfig;
      final raw = reader != null
          ? await reader(_key(bookId))
          : await getConfig(key: _key(bookId));
      if (raw.trim().isEmpty) return const <SavedFilter>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <SavedFilter>[];
      final out = <SavedFilter>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        final id = item['id'];
        final name = item['name'];
        final filter = item['filter'];
        if (id is! String || name is! String || filter is! Map) continue;
        out.add(
          SavedFilter(
            id: id,
            name: name,
            filter: _filterFromJson(filter.cast<String, Object?>()),
          ),
        );
      }
      return out;
    } catch (_) {
      return const <SavedFilter>[];
    }
  }

  /// 保存方案（同名覆盖旧方案，置顶）并返回新列表。
  Future<List<SavedFilter>> save(
    int bookId,
    String name,
    SearchFilterDto filter,
  ) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return load(bookId);
    final current = await load(bookId);
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final next = <SavedFilter>[
      SavedFilter(id: id, name: trimmed, filter: normalizeFilter(filter)),
      for (final item in current)
        if (item.name != trimmed) item,
    ];
    await _write(bookId, jsonEncode(_toJson(next)));
    return next;
  }

  /// 删除一条方案并返回新列表。
  Future<List<SavedFilter>> delete(int bookId, String id) async {
    final next = <SavedFilter>[
      for (final item in await load(bookId))
        if (item.id != id) item,
    ];
    await _write(bookId, jsonEncode(_toJson(next)));
    return next;
  }

  Future<void> _write(int bookId, String value) async {
    final writer = writeConfig;
    if (writer != null) {
      await writer(_key(bookId), value);
    } else {
      await setConfig(key: _key(bookId), value: value);
    }
  }

  static String _key(int bookId) => 'saved_filters_$bookId';

  static List<Map<String, Object?>> _toJson(List<SavedFilter> items) =>
      <Map<String, Object?>>[
        for (final item in items)
          <String, Object?>{
            'id': item.id,
            'name': item.name,
            'filter': _filterToJson(item.filter),
          },
      ];

  static Map<String, Object?> _filterToJson(SearchFilterDto f) =>
      <String, Object?>{
        'minCents': f.minCents.toInt(),
        'maxCents': f.maxCents.toInt(),
        'startMs': f.startMs.toInt(),
        'endMs': f.endMs.toInt(),
        'groupId': f.groupId.toInt(),
        'categoryId': f.categoryId.toInt(),
        'accountId': f.accountId.toInt(),
        'currencyId': -1,
        'bxState': f.bxState.toInt(),
        'hasPhoto': f.hasPhoto,
        'hasRefund': f.hasRefund,
        'hasPreferential': f.hasPreferential,
        'notIncludeOnly': f.notIncludeOnly,
        'sortByAmount': f.sortByAmount.toInt(),
      };

  /// 旧/新筛选统一归一：`currencyId` 固定 `-1`（ADR-0083 单币种 identity 写入，
  /// 旧 `currencyId != 0` 会过滤掉新 identity 明细；Rust DTO/SQL 字段保留不改）。
  static SearchFilterDto normalizeFilter(SearchFilterDto f) => SearchFilterDto(
    minCents: f.minCents,
    maxCents: f.maxCents,
    startMs: f.startMs,
    endMs: f.endMs,
    groupId: f.groupId,
    categoryId: f.categoryId,
    accountId: f.accountId,
    currencyId: -1,
    bxState: f.bxState,
    hasPhoto: f.hasPhoto,
    hasRefund: f.hasRefund,
    hasPreferential: f.hasPreferential,
    notIncludeOnly: f.notIncludeOnly,
    sortByAmount: f.sortByAmount,
  );

  static SearchFilterDto _filterFromJson(Map<String, Object?> m) {
    int asInt(String key, [int fallback = 0]) {
      final v = m[key];
      return v is num ? v.toInt() : fallback;
    }

    bool asBool(String key) => m[key] == true;

    // 旧 JSON 中的 tagIds/memberIds/shopId 静默忽略（ADR-0081 退场）。
    return SearchFilterDto(
      minCents: asInt('minCents'),
      maxCents: asInt('maxCents'),
      startMs: asInt('startMs'),
      endMs: asInt('endMs'),
      groupId: asInt('groupId'),
      categoryId: asInt('categoryId'),
      accountId: asInt('accountId'),
      currencyId: -1,
      bxState: asInt('bxState', -1),
      hasPhoto: asBool('hasPhoto'),
      hasRefund: asBool('hasRefund'),
      hasPreferential: asBool('hasPreferential'),
      notIncludeOnly: asBool('notIncludeOnly'),
      sortByAmount: asInt('sortByAmount'),
    );
  }
}
