// 规则目录场景显示名、方式名与版本约束摘要（ADR-0082 §3.8/§5.5）。
//
// Rust 只返回 name_key / 枚举 / 版本摘要键，中文与英文文案全部在这里经
// l10n 解析；订阅场景的 name/nameEn 是数据，按当前 locale 回退链展示。
library;

import '../../l10n.dart';
import '../../rust/api.dart';
import 'auto_app_names.dart';

/// 方式固定展示顺序（a11y → notice → ocr）。
const List<RuleModeDto> kRuleModeOrder = <RuleModeDto>[
  RuleModeDto.a11Y,
  RuleModeDto.notice,
  RuleModeDto.ocr,
];

/// 方式在覆盖文件/诊断中的稳定 token。
String ruleModeToken(RuleModeDto mode) => switch (mode) {
  RuleModeDto.a11Y => 'a11y',
  RuleModeDto.notice => 'notice',
  RuleModeDto.ocr => 'ocr',
};

/// 方式本地化名称。
String ruleModeLabel(RuleModeDto mode, RstarStrings s) => switch (mode) {
  RuleModeDto.a11Y => s.autoRulesModeA11y,
  RuleModeDto.notice => s.autoRulesModeNotice,
  RuleModeDto.ocr => s.autoRulesModeOcr,
};

/// 忽略空白与控制字符后的展示文本；全空返回 null。
String? _cleanDisplayText(String? raw) {
  if (raw == null) return null;
  final filtered = String.fromCharCodes(
    raw.runes.where((int c) => !(c < 0x20 || (c >= 0x7f && c <= 0x9f))),
  ).trim();
  return filtered.isEmpty ? null : filtered;
}

/// 内置场景 name_key → 当前语言文案；未知键返回 null。
String? builtinSceneNameForKey(String? nameKey, RstarStrings s) {
  if (nameKey == null || nameKey.isEmpty) return null;
  return switch (nameKey) {
    'autoSceneWechatPaySuccess' => s.autoSceneWechatPaySuccess,
    'autoSceneWechatReceive' => s.autoSceneWechatReceive,
    'autoSceneWechatRedPacketReceive' => s.autoSceneWechatRedPacketReceive,
    'autoSceneWechatRedPacketSend' => s.autoSceneWechatRedPacketSend,
    'autoSceneWechatTransfer' => s.autoSceneWechatTransfer,
    'autoSceneWechatBillDetail' => s.autoSceneWechatBillDetail,
    'autoSceneWechatMerchantTransfer' => s.autoSceneWechatMerchantTransfer,
    'autoSceneAlipayPaySuccess' => s.autoSceneAlipayPaySuccess,
    'autoSceneAlipayTransfer' => s.autoSceneAlipayTransfer,
    'autoSceneAlipayBillDetail' => s.autoSceneAlipayBillDetail,
    'autoSceneAlipayReceive' => s.autoSceneAlipayReceive,
    'autoSceneAlipayOcrDetail' => s.autoSceneAlipayOcrDetail,
    'autoSceneJdPaySuccess' => s.autoSceneJdPaySuccess,
    'autoSceneJdBillDetail' => s.autoSceneJdBillDetail,
    'autoSceneJdReceive' => s.autoSceneJdReceive,
    'autoSceneMeituanBillDetail' => s.autoSceneMeituanBillDetail,
    'autoSceneMeituanReceive' => s.autoSceneMeituanReceive,
    'autoSceneTaobaoPaySuccess' => s.autoSceneTaobaoPaySuccess,
    'autoSceneDouyinPaySuccess' => s.autoSceneDouyinPaySuccess,
    'autoSceneDouyinBillDetail' => s.autoSceneDouyinBillDetail,
    'autoSceneDouyinReceive' => s.autoSceneDouyinReceive,
    'autoScenePddBillDetail' => s.autoScenePddBillDetail,
    'autoSceneDcepPaySuccess' => s.autoSceneDcepPaySuccess,
    'autoSceneDcepBillDetail' => s.autoSceneDcepBillDetail,
    'autoSceneUnionpayPaySuccess' => s.autoSceneUnionpayPaySuccess,
    'autoSceneUnionpayBillDetail' => s.autoSceneUnionpayBillDetail,
    'autoSceneMybankPaySuccess' => s.autoSceneMybankPaySuccess,
    'autoSceneMybankTransfer' => s.autoSceneMybankTransfer,
    'autoSceneMybankBillDetail' => s.autoSceneMybankBillDetail,
    _ => null,
  };
}

/// 场景显示名（写死回退链）：
/// 1. 内置 name_key 命中 l10n → 当前 locale 对应文案；
/// 2. 订阅场景：中文 locale `name` → `nameEn` → `scene_id`；
///    非中文 locale `nameEn` → `name` → `scene_id`。
String sceneDisplayName(RuleSceneDto scene, RstarStrings s, String locale) {
  final builtin = builtinSceneNameForKey(scene.nameKey, s);
  if (builtin != null) return builtin;
  final isZh = locale.trim().toLowerCase().startsWith('zh');
  final primary = isZh ? scene.name : scene.nameEn;
  final secondary = isZh ? scene.nameEn : scene.name;
  return _cleanDisplayText(primary) ?? _cleanDisplayText(secondary) ?? scene.id;
}

/// 显示用应用名：内置走 l10n，订阅用包内展示名，回退稳定 key。
String ruleAppDisplayName(RuleAppDto app, RstarStrings s) {
  if (app.builtin) return autoAppName(app.key, s);
  final name = _cleanDisplayText(app.displayName);
  return name ?? app.key;
}

/// 版本前缀展示：末尾 `.` 映射为 `.*`（`8.0.` → `8.0.*`）。
String versionPrefixText(String? prefix) {
  final p = (prefix ?? '').trim();
  if (p.isEmpty) return '';
  return p.endsWith('.') ? '$p*' : p;
}

/// 单条规则版本约束摘要（summary_key 由 Rust 返回，UI 只选模板）。
String versionConstraintText(RuleVersionDto v, RstarStrings s) {
  final key = v.summaryKey.trim();
  switch (key) {
    case 'ruleVersionNone':
      return s.ruleVersionNone;
    case 'ruleVersionPrefix':
      final text = versionPrefixText(v.summaryArg ?? v.prefix);
      return text.isEmpty ? s.ruleVersionNone : text;
    case 'ruleVersionNames':
      final arg = (v.summaryArg ?? '').trim();
      return arg.isEmpty ? s.ruleVersionNone : arg;
    case 'ruleVersionCodes':
      return s.ruleVersionCodes;
  }
  if (v.kind == 'none') return s.ruleVersionNone;
  if (v.kind == 'prefix') {
    final text = versionPrefixText(v.prefix ?? v.summaryArg);
    return text.isEmpty ? s.ruleVersionNone : text;
  }
  final arg = (v.summaryArg ?? '').trim();
  return arg.isNotEmpty ? arg : s.ruleVersionCodes;
}

/// 版本组摘要（§5.4）：`names.any`、prefix、codes 范围/列表、排除版本码以 ` · ` 连接；
/// 无任何条件时显示 `ruleVersionNone`。
String versionGroupSummary(RuleVersionGroupDto group, RstarStrings s) {
  final parts = <String>[];
  if (group.namesAny.isNotEmpty) {
    parts.add(group.namesAny.join(', '));
  }
  final prefix = versionPrefixText(group.prefix);
  if (prefix.isNotEmpty) parts.add(prefix);
  final int? codesMin = group.codesMin?.toInt();
  final int? codesMax = group.codesMax?.toInt();
  if (codesMin != null || codesMax != null) {
    parts.add(s.autoRulesVersionGroupCodesRange(codesMin, codesMax));
  }
  if (group.codesAny.isNotEmpty) {
    parts.add(
      s.autoRulesVersionGroupCodesAny(
        group.codesAny.map((v) => v.toString()).join(', '),
      ),
    );
  }
  if (group.excludeCodes.isNotEmpty) {
    parts.add(
      s.autoRulesVersionGroupExcludeCodes(
        group.excludeCodes.map((v) => v.toString()).join(', '),
      ),
    );
  }
  return parts.isEmpty ? s.ruleVersionNone : parts.join(' · ');
}

/// 应用级忽略版本副标题里的约束摘要（去重、场景顺序）。
String ignoreVersionConstraintText(RuleAppDto app, RstarStrings s) {
  final out = <String>[];
  for (final scene in app.scenes) {
    for (final v in scene.versions) {
      if (v.kind == 'none') continue;
      final text = versionConstraintText(v, s);
      if (text.isNotEmpty && !out.contains(text)) out.add(text);
    }
  }
  return out.join(', ');
}
