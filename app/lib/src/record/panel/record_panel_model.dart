// 悬浮记账面板的 payload v2 防御式反序列化与中立模型构造。
// 不依赖 bridge DTO；所有展示字段从宿主/Rust 产出的 JSON 构造。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../pages/create/category_icon.dart';
import '../model/record_kind.dart';
import '../model/record_models.dart';
import 'record_panel_gateway.dart';

/// 面板默认最多照片数（payload 未带限制时的兜底，与宿主一致）。
const int kRecordPanelDefaultPhotoLimit = 9;

/// payload 解析失败类别（决定失败态文案）。
enum RecordPanelPayloadError {
  /// JSON 结构/字段不可用。
  invalidPayload,

  /// protocol/schema 版本不符。
  versionMismatch,
}

/// payload 解析异常。
class RecordPanelPayloadException implements Exception {
  /// 创建解析异常。
  const RecordPanelPayloadException(this.kind);

  /// 失败类别。
  final RecordPanelPayloadError kind;

  @override
  String toString() => 'RecordPanelPayloadException(${kind.name})';
}

/// 一条分类记录（带所属组名，供分组构造）。
class _ParsedCategory {
  const _ParsedCategory(this.category, this.groupName);

  final RecordCategory category;
  final String groupName;
}

/// 宿主重试快照中的已选照片引用。
class RecordPanelPhotoRef {
  /// 创建照片引用。
  const RecordPanelPhotoRef({required this.photoId, required this.path});

  /// 宿主会话内唯一 photoId。
  final int photoId;

  /// 仅用于本地显示的绝对路径。
  final String path;
}

/// 面板打开时的版本化数据快照。
class RecordPanelPayload {
  /// 创建 payload 快照（通常由 [parseJson] / [fromMap] 构造）。
  const RecordPanelPayload({
    required this.protocolVersion,
    required this.schemaVersion,
    required this.quick,
    required this.draftId,
    required this.bookId,
    required this.bookName,
    required this.kind,
    required this.initialAmountCents,
    required this.timeMs,
    required this.accountId,
    required this.targetAccountId,
    required this.categoryName,
    required this.remark,
    required this.suggestedCategoryId,
    required this.suggestedCategoryName,
    required this.accounts,
    required this.categoriesByType,
    required this.treeByType,
    required this.commonByType,
    required this.commonCategoryCount,
    required this.recentRemarks,
    required this.panelOpenMs,
    required this.appearance,
    required this.photoLimit,
    required this.systemAccent,
    this.categoryId = 0,
    this.categoryExplicit = false,
    this.photos = const <RecordPanelPhotoRef>[],
  });

  /// 协议版本（Rust 产出）。
  final int protocolVersion;

  /// payload schema 版本（Rust 产出）。
  final int schemaVersion;

  /// 是否快速记账（无草稿）。
  final bool quick;

  /// 自动草稿 id（快速为 0）。
  final int draftId;

  /// 当前账本 id（自动与快速 payload 均带；旧 payload 缺省为 0）。
  final int bookId;

  /// 账本名（只读展示）。
  final String bookName;

  /// 初始记账类型（支出/收入/转账）。
  final EntryKind kind;

  /// 初始金额（分）。
  final int initialAmountCents;

  /// 草稿原时间（毫秒 UTC；<=0 时用 [panelOpenMs]）。
  final int timeMs;

  /// 默认/初始账户 id。
  final int accountId;

  /// 初始转入账户 id（仅转账）。
  final int targetAccountId;

  /// 草稿识别出的分类名（仅自动）。
  final String categoryName;

  /// 初始备注。
  final String remark;

  /// 预解析的建议分类 id（仅显示，不视为显式选择）。
  final int suggestedCategoryId;

  /// 建议分类显示名。
  final String suggestedCategoryName;

  /// 账本账户列表（含类型/余额）。
  final List<RecordAccount> accounts;

  /// 按 detailType（0..3）分类的扁平分类列表。
  final Map<int, List<RecordCategory>> categoriesByType;

  /// 按 detailType（0..3）分类的分组树（组序/组内序保留 payload 顺序）。
  final Map<int, List<RecordCategoryGroup>> treeByType;

  /// 支出/收入预排常用分类（可空）。
  final Map<int, List<RecordCategory>> commonByType;

  /// 常用分类数量（4..12）。
  final int commonCategoryCount;

  /// 最近备注（与首页同源）。
  final List<String> recentRemarks;

  /// 面板打开时刻（截断到分钟，毫秒 UTC）。
  final int panelOpenMs;

  /// 外观与语言快照。
  final ThemeAppearance appearance;

  /// 照片上限（默认 9）。
  final int photoLimit;

  /// 可选宿主/系统主色（ARGB）；无则 null。
  final int? systemAccent;

  /// 重试快照恢复的显式分类 id；无/未显式为 0。
  final int categoryId;

  /// 重试快照中的分类是否为用户显式选择。
  final bool categoryExplicit;

  /// 重试快照恢复的已选照片（已过滤非法/重复项）。
  final List<RecordPanelPhotoRef> photos;

  /// 解析 payload JSON 字符串。
  static RecordPanelPayload parseJson(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      throw const RecordPanelPayloadException(
        RecordPanelPayloadError.invalidPayload,
      );
    }
    if (decoded is! Map) {
      throw const RecordPanelPayloadException(
        RecordPanelPayloadError.invalidPayload,
      );
    }
    return fromMap(decoded);
  }

  /// 从已解码的 JSON map 构造；字段缺失按默认，版本不符抛异常。
  static RecordPanelPayload fromMap(Map<Object?, Object?> raw) {
    final protocol = _asInt(raw['protocolVersion'], fallback: 1);
    final schema = _asInt(raw['schemaVersion'], fallback: 2);
    if (protocol != kRecordPanelProtocolVersion ||
        schema != kRecordPanelPayloadVersion) {
      throw const RecordPanelPayloadException(
        RecordPanelPayloadError.versionMismatch,
      );
    }
    final kindRaw = _asInt(raw['kind']);
    final kind = switch (kindRaw) {
      1 => EntryKind.income,
      2 => EntryKind.transfer,
      _ => EntryKind.expense,
    };
    final accounts = <RecordAccount>[];
    final accountsRaw = raw['accounts'];
    if (accountsRaw is List) {
      for (final item in accountsRaw) {
        if (item is! Map) continue;
        final id = _asInt(item['id']);
        if (id <= 0) continue;
        accounts.add(
          RecordAccount(
            id: id,
            name: _asString(item['name']),
            kind: _asInt(item['kind']),
            balanceCents: _asInt(item['balanceCents']),
          ),
        );
      }
    }
    final categoriesByType = <int, List<RecordCategory>>{};
    final treeByType = <int, List<RecordCategoryGroup>>{};
    final categoriesRaw = raw['categories'];
    if (categoriesRaw is Map) {
      for (final entry in categoriesRaw.entries) {
        final type = int.tryParse('${entry.key}');
        if (type == null) continue;
        final parsed = _parseCategoryList(entry.value);
        categoriesByType[type] = List<RecordCategory>.unmodifiable(
          parsed.map((e) => e.category),
        );
        treeByType[type] = List<RecordCategoryGroup>.unmodifiable(
          _buildGroups(parsed),
        );
      }
    }
    final count = _asInt(
      raw['commonCategoryCount'],
      fallback: 8,
    ).clamp(4, 12).toInt();
    final commonByType = <int, List<RecordCategory>>{};
    final commonRaw = raw['commonCategories'];
    if (commonRaw is Map) {
      for (final entry in commonRaw.entries) {
        final type = int.tryParse('${entry.key}');
        if (type == null) continue;
        final list = _parseCategoryList(entry.value);
        commonByType[type] = List<RecordCategory>.unmodifiable(
          list.take(count).map((e) => e.category),
        );
      }
    } else if (commonRaw is List) {
      commonByType[0] = List<RecordCategory>.unmodifiable(
        _parseCategoryList(commonRaw).take(count).map((e) => e.category),
      );
    }
    for (final type in <int>[0, 1]) {
      commonByType.putIfAbsent(
        type,
        () => List<RecordCategory>.unmodifiable(
          (categoriesByType[type] ?? const <RecordCategory>[]).take(count),
        ),
      );
    }
    final recentRemarks = <String>[];
    final remarksRaw = raw['recentRemarks'];
    if (remarksRaw is List) {
      for (final item in remarksRaw) {
        if (item is! String) continue;
        if (item.trim().isEmpty) continue;
        recentRemarks.add(item);
      }
    }
    final appearanceRaw = raw['appearance'];
    final appearance = appearanceRaw is Map
        ? ThemeAppearance.fromJson(Map<String, Object?>.from(appearanceRaw))
        : const ThemeAppearance();
    final photoLimitRaw = raw['photoLimit'] ?? raw['photo_limit'];
    final photoLimit =
        (photoLimitRaw is num
                ? photoLimitRaw.toInt()
                : kRecordPanelDefaultPhotoLimit)
            .clamp(1, kRecordPanelDefaultPhotoLimit)
            .toInt();
    final systemAccentRaw =
        raw['systemAccent'] ??
        (appearanceRaw is Map ? appearanceRaw['systemAccent'] : null);
    final retryPhotos = <RecordPanelPhotoRef>[];
    final seenPhotoIds = <int>{};
    final photosRaw = raw['photos'];
    if (photosRaw is List) {
      for (final item in photosRaw) {
        if (retryPhotos.length >= photoLimit) break;
        if (item is! Map) continue;
        final photoId = _asInt(item['photoId']);
        final path = _asString(item['path']);
        if (photoId <= 0 || path.trim().isEmpty) continue;
        if (!seenPhotoIds.add(photoId)) continue;
        retryPhotos.add(RecordPanelPhotoRef(photoId: photoId, path: path));
      }
    }
    return RecordPanelPayload(
      protocolVersion: protocol,
      schemaVersion: schema,
      quick: raw['quick'] == true,
      draftId: _asInt(raw['draftId']),
      bookId: _asInt(raw['bookId']),
      bookName: _asString(raw['bookName']),
      kind: kind,
      initialAmountCents: _asInt(raw['amountCents']),
      timeMs: _asInt(raw['timeMs']),
      accountId: _asInt(raw['accountId']),
      targetAccountId: _asInt(raw['targetAccountId']),
      categoryName: _asString(raw['categoryName']),
      remark: _asString(raw['remark']),
      suggestedCategoryId: _asInt(raw['suggestedCategoryId']),
      suggestedCategoryName: _asString(raw['suggestedCategoryName']),
      accounts: List<RecordAccount>.unmodifiable(accounts),
      categoriesByType: Map<int, List<RecordCategory>>.unmodifiable(
        categoriesByType,
      ),
      treeByType: Map<int, List<RecordCategoryGroup>>.unmodifiable(treeByType),
      commonByType: Map<int, List<RecordCategory>>.unmodifiable(commonByType),
      commonCategoryCount: count,
      recentRemarks: List<String>.unmodifiable(recentRemarks),
      panelOpenMs: _asInt(raw['panelOpenMs']),
      appearance: appearance,
      photoLimit: photoLimit,
      systemAccent: systemAccentRaw is num ? systemAccentRaw.toInt() : null,
      categoryId: _asInt(raw['categoryId']),
      categoryExplicit: raw['categoryExplicit'] == true,
      photos: List<RecordPanelPhotoRef>.unmodifiable(retryPhotos),
    );
  }

  /// 防御式读取 payload JSON 中的外观（失败时回落默认）。
  static ThemeAppearance readAppearance(Object? rawPayload) {
    Object? decoded = rawPayload;
    if (decoded is String) {
      try {
        decoded = jsonDecode(decoded);
      } catch (_) {
        return const ThemeAppearance();
      }
    }
    if (decoded is! Map) return const ThemeAppearance();
    final appearance = decoded['appearance'];
    if (appearance is! Map) return const ThemeAppearance();
    return ThemeAppearance.fromJson(Map<String, Object?>.from(appearance));
  }

  /// 防御式读取外观中的 systemAccent。
  static int? readSystemAccent(Object? rawPayload) {
    Object? decoded = rawPayload;
    if (decoded is String) {
      try {
        decoded = jsonDecode(decoded);
      } catch (_) {
        return null;
      }
    }
    if (decoded is! Map) return null;
    final appearance = decoded['appearance'];
    final value =
        decoded['systemAccent'] ??
        (appearance is Map ? appearance['systemAccent'] : null);
    return value is num ? value.toInt() : null;
  }

  static List<_ParsedCategory> _parseCategoryList(Object? raw) {
    if (raw is! List) return const <_ParsedCategory>[];
    final out = <_ParsedCategory>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id <= 0) continue;
      final name = _asString(item['name']);
      final groupId = _asInt(item['groupId']);
      final groupName = _asString(item['groupName']);
      out.add(
        _ParsedCategory(
          RecordCategory(
            id: id,
            groupId: groupId,
            name: name,
            style: RecordCategoryStyle(
              icon: _categoryIcon(_asString(item['icon']), name),
              color: _categoryColor(_asString(item['color']), id),
            ),
          ),
          groupName,
        ),
      );
    }
    return out;
  }

  static List<RecordCategoryGroup> _buildGroups(List<_ParsedCategory> items) {
    final order = <int>[];
    final groups = <int, List<RecordCategory>>{};
    final names = <int, String>{};
    for (final item in items) {
      final category = item.category;
      final gid = category.groupId;
      if (!groups.containsKey(gid)) {
        order.add(gid);
        groups[gid] = <RecordCategory>[];
      }
      if (item.groupName.isNotEmpty &&
          (names[gid] == null || names[gid]!.isEmpty)) {
        names[gid] = item.groupName;
      }
      groups[gid]!.add(category);
    }
    return <RecordCategoryGroup>[
      for (final gid in order)
        RecordCategoryGroup(
          id: gid,
          name: names[gid] ?? '',
          categories: List<RecordCategory>.unmodifiable(groups[gid]!),
        ),
    ];
  }

  static IconData _categoryIcon(String raw, String name) {
    final text = raw.trim();
    if (text.isNotEmpty) {
      final direct = int.tryParse(text);
      final digits = RegExp(r'(\d+)$').firstMatch(text)?.group(1);
      final index = direct ?? (digits == null ? null : int.tryParse(digits));
      if (index != null && categoryIconChoices.isNotEmpty) {
        return categoryIconChoices[index.abs() % categoryIconChoices.length];
      }
    }
    return categoryIconFor(name);
  }

  static Color _categoryColor(String raw, int id) {
    final text = raw.trim().replaceFirst('#', '');
    if (text.isEmpty) return Tokens.categoryColor(id);
    final parsed = int.tryParse(text, radix: 16);
    if (parsed == null) return Tokens.categoryColor(id);
    final argb = text.length <= 6 ? (0xFF000000 | parsed) : parsed;
    for (final color in Tokens.categoryPalette) {
      if (color.toARGB32() == argb) return color;
    }
    return Tokens.categoryColor(id);
  }

  static int _asInt(Object? value, {int fallback = 0}) =>
      value is num ? value.toInt() : fallback;

  static String _asString(Object? value) => value is String ? value : '';
}
