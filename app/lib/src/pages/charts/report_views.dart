// 报表命名视图（ADR-0052）：把当前卡片显隐/图表偏好存成可复用视图。
//
// 只存展示偏好 JSON，不新增表、不影响账务口径；读取失败回退空列表。
library;

import 'dart:convert';

import '../../rust/api.dart';
import 'report_preferences.dart';

/// 配置键。
const String kReportViewsKey = 'ui_report_views';

/// 一个命名视图。
class ReportView {
  /// 创建视图。
  const ReportView({required this.name, required this.values});

  /// 视图名。
  final String name;

  /// `ReportPreferences.toValues()` 的原始键值。
  final Map<String, String> values;

  /// 转为 JSON。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'prefs': values,
  };

  /// 从 JSON 解析；非法返回 null。
  static ReportView? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name']?.toString().trim() ?? '';
    final prefs = raw['prefs'];
    if (name.isEmpty || prefs is! Map) return null;
    return ReportView(
      name: name.length > 24 ? name.substring(0, 24) : name,
      values: <String, String>{
        for (final e in prefs.entries)
          if (e.value is String) e.key.toString(): e.value as String,
      },
    );
  }

  /// 还原为偏好。
  ReportPreferences toPreferences() => ReportPreferences.fromValues(values);
}

/// 读取命名视图。
Future<List<ReportView>> loadReportViews() async {
  final raw = await getConfig(key: kReportViewsKey);
  if (raw.isEmpty) return const <ReportView>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <ReportView>[];
    return <ReportView>[
      for (final item in decoded) ?ReportView.fromJson(item),
    ];
  } catch (_) {
    return const <ReportView>[];
  }
}

/// 保存命名视图。
Future<void> saveReportViews(List<ReportView> views) async {
  await setConfig(
    key: kReportViewsKey,
    value: jsonEncode(<Map<String, Object?>>[
      for (final view in views) view.toJson(),
    ]),
  );
}
