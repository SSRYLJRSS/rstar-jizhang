// 场景显示名/方式/版本摘要单测（ADR-0082 §3.8/§5.5，ADR-0084 C4）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart' show sha256Hex;
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_scene_names.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/auto_rules_fakes.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

RuleSceneDto _scene({
  String id = 'sub.scene',
  String? nameKey,
  String? name,
  String? nameEn,
  List<String> aliases = const <String>[],
  List<RuleVersionDto> versions = const <RuleVersionDto>[],
}) => RuleSceneDto(
  id: id,
  nameKey: nameKey,
  name: name,
  nameEn: nameEn,
  aliases: aliases,
  enabled: true,
  modes: const <RuleModeStateDto>[
    RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
  ],
  versions: versions,
  source: 'builtin',
);

RuleVersionDto _version({
  String ruleId = 'r1',
  RuleModeDto mode = RuleModeDto.ocr,
  String kind = 'none',
  String? prefix,
  List<String> namesAny = const <String>[],
  int? codesMin,
  int? codesMax,
  List<int> codesAny = const <int>[],
  List<int> excludeCodes = const <int>[],
  String summaryKey = 'ruleVersionNone',
  String? summaryArg,
}) => versionDto(
  ruleId: ruleId,
  mode: mode,
  kind: kind,
  prefix: prefix,
  namesAny: namesAny,
  codesMin: codesMin,
  codesMax: codesMax,
  codesAny: codesAny,
  excludeCodes: excludeCodes,
  summaryKey: summaryKey,
  summaryArg: summaryArg,
);

int _compareUtf8(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  final n = ab.length < bb.length ? ab.length : bb.length;
  for (var i = 0; i < n; i++) {
    if (ab[i] != bb[i]) return ab[i] - bb[i];
  }
  return ab.length - bb.length;
}

String _jsonEscapeMinimal(String s) =>
    s.replaceAll('\\', '\\\\').replaceAll('"', '\\"');

String _canonicalVersionConstraint({
  List<String> namesAny = const <String>[],
  String? prefix,
  List<int> codesAny = const <int>[],
  int? codesMin,
  int? codesMax,
  List<int> excludeCodes = const <int>[],
}) {
  final names = namesAny.toList()..sort(_compareUtf8);
  final codes = codesAny.toList()..sort();
  final exclude = excludeCodes.toList()..sort();
  String jstr(String s) => '"${_jsonEscapeMinimal(s)}"';
  String jlist(Iterable<String> xs) => '[${xs.join(',')}]';
  return '{"codesAny":${jlist(codes.map((e) => e.toString()))},'
      '"codesMax":${codesMax?.toString() ?? 'null'},'
      '"codesMin":${codesMin?.toString() ?? 'null'},'
      '"excludeCodes":${jlist(exclude.map((e) => e.toString()))},'
      '"namesAny":${jlist(names.map(jstr))},'
      '"prefix":${prefix == null ? 'null' : jstr(prefix)}}';
}

String _versionConstraintId({
  List<String> namesAny = const <String>[],
  String? prefix,
  List<int> codesAny = const <int>[],
  int? codesMin,
  int? codesMax,
  List<int> excludeCodes = const <int>[],
}) => sha256Hex(
  utf8.encode(
    _canonicalVersionConstraint(
      namesAny: namesAny,
      prefix: prefix,
      codesAny: codesAny,
      codesMin: codesMin,
      codesMax: codesMax,
      excludeCodes: excludeCodes,
    ),
  ),
);

void main() {
  test('内置 name_key 在 zh/en 都有文案且内置名优先于订阅名', () {
    expect(builtinSceneNameForKey('autoSceneWechatPaySuccess', zh), '支付成功');
    expect(
      builtinSceneNameForKey('autoSceneWechatPaySuccess', en),
      'Payment success',
    );
    expect(
      builtinSceneNameForKey('autoSceneAlipayOcrDetail', zh),
      '账单详情 / 支付成功（截图）',
    );
    expect(builtinSceneNameForKey('unknownKey', zh), isNull);
    final scene = _scene(
      id: 'wechat.pay_success',
      nameKey: 'autoSceneWechatPaySuccess',
      name: '订阅覆盖名',
      nameEn: 'Sub name',
    );
    expect(sceneDisplayName(scene, zh, 'zh-CN'), '支付成功');
    expect(sceneDisplayName(scene, en, 'en-US'), 'Payment success');
  });

  test('订阅场景回退链按 locale：zh name→nameEn→id；en nameEn→name→id', () {
    final both = _scene(name: '支付成功页', nameEn: 'Payment page');
    expect(sceneDisplayName(both, zh, 'zh'), '支付成功页');
    expect(sceneDisplayName(both, en, 'en'), 'Payment page');

    final onlyEn = _scene(name: '  \u0001 ', nameEn: 'English only');
    expect(sceneDisplayName(onlyEn, zh, 'zh-CN'), 'English only');
    expect(sceneDisplayName(onlyEn, en, 'en-US'), 'English only');

    final onlyZh = _scene(name: '仅中文');
    expect(sceneDisplayName(onlyZh, zh, 'zh'), '仅中文');
    expect(sceneDisplayName(onlyZh, en, 'en'), '仅中文');

    final none = _scene(id: 'sub.empty', name: '   ', nameEn: '\u0007');
    expect(sceneDisplayName(none, zh, 'zh'), 'sub.empty');
    expect(sceneDisplayName(none, en, 'en'), 'sub.empty');
  });

  test('方式名与 token 固定顺序', () {
    expect(ruleModeToken(RuleModeDto.a11Y), 'a11y');
    expect(ruleModeToken(RuleModeDto.notice), 'notice');
    expect(ruleModeToken(RuleModeDto.ocr), 'ocr');
    expect(ruleModeLabel(RuleModeDto.a11Y, zh), '无障碍');
    expect(ruleModeLabel(RuleModeDto.notice, en), 'Notification');
    expect(ruleModeLabel(RuleModeDto.ocr, zh), '截图 OCR');
    expect(kRuleModeOrder, <RuleModeDto>[
      RuleModeDto.a11Y,
      RuleModeDto.notice,
      RuleModeDto.ocr,
    ]);
  });

  test('版本约束摘要：prefix 末尾映射 .*、none/names/codes', () {
    expect(
      versionConstraintText(
        _version(
          kind: 'prefix',
          prefix: '8.0.',
          summaryKey: 'ruleVersionPrefix',
          summaryArg: '8.0.',
        ),
        zh,
      ),
      '8.0.*',
    );
    expect(
      versionConstraintText(_version(summaryKey: 'ruleVersionNone'), zh),
      '无版本限制',
    );
    expect(
      versionConstraintText(
        _version(
          kind: 'names',
          namesAny: const <String>['A', 'B'],
          summaryKey: 'ruleVersionNames',
          summaryArg: 'A, B',
        ),
        zh,
      ),
      'A, B',
    );
    expect(
      versionConstraintText(
        _version(
          kind: 'codes',
          codesMin: 100,
          codesMax: 200,
          summaryKey: 'ruleVersionCodes',
        ),
        zh,
      ),
      '版本码 100–200',
    );
    // summary_key 未知时按 kind 回退。
    expect(
      versionConstraintText(
        _version(kind: 'prefix', prefix: '9.1.', summaryKey: 'futureKey'),
        zh,
      ),
      '9.1.*',
    );
  });

  test('旧 RuleVersionDto 混合约束摘要复用组 helper 并覆盖全部结构化部分', () {
    final full = _version(
      kind: 'prefix',
      prefix: '8.0.',
      namesAny: const <String>['8.0.50', '', '😀'],
      codesMin: 100,
      codesMax: 200,
      codesAny: const <int>[100, 101],
      excludeCodes: const <int>[150],
      summaryKey: 'ruleVersionPrefix',
      summaryArg: '8.0.',
    );
    final fullGroup = versionGroupDto(
      kind: 'prefix',
      prefix: '8.0.',
      namesAny: const <String>['8.0.50', '', '😀'],
      codesMin: 100,
      codesMax: 200,
      codesAny: const <int>[100, 101],
      excludeCodes: const <int>[150],
    );
    expect(versionConstraintText(full, zh), versionGroupSummary(fullGroup, zh));
    expect(
      versionConstraintText(full, zh),
      '8.0.50, , 😀 · 8.0.* · 版本码 100–200 · 版本码 100, 101 · '
      '排除版本码 150',
    );
    expect(versionConstraintText(full, en), versionGroupSummary(fullGroup, en));
    expect(
      versionConstraintText(full, en),
      '8.0.50, , 😀 · 8.0.* · Version codes 100–200 · '
      'Version codes 100, 101 · Exclude codes 150',
    );

    final namesOnlyMixed = _version(
      kind: 'names',
      namesAny: const <String>['A', 'B'],
      codesAny: const <int>[100, 101],
      excludeCodes: const <int>[150],
      summaryKey: 'ruleVersionNames',
      summaryArg: 'A, B',
    );
    expect(
      versionConstraintText(namesOnlyMixed, zh),
      'A, B · 版本码 100, 101 · 排除版本码 150',
    );

    final app = RuleAppDto(
      key: 'wechat',
      packages: const <String>['com.tencent.mm'],
      probePackages: const <String>['com.tencent.mm'],
      overrideKeys: const <String>['com.tencent.mm'],
      watched: true,
      visibleInAppTab: true,
      activeModes: const <RuleModeDto>[RuleModeDto.a11Y],
      hasVersionConstraints: true,
      ignoreVersion: false,
      builtin: true,
      versionGroups: const <RuleVersionGroupDto>[],
      versionGroupFallback: false,
      scenes: <RuleSceneDto>[
        _scene(id: 'wechat.pay_success', versions: <RuleVersionDto>[full]),
      ],
    );
    expect(
      ignoreVersionConstraintText(app, zh),
      '8.0.50, , 😀 · 8.0.* · 版本码 100–200 · 版本码 100, 101 · '
      '排除版本码 150',
    );
  });

  test('忽略版本约束摘要去重并按场景顺序', () {
    final app = RuleAppDto(
      key: 'wechat',
      packages: const <String>['com.tencent.mm'],
      probePackages: const <String>['com.tencent.mm'],
      overrideKeys: const <String>['com.tencent.mm'],
      watched: true,
      visibleInAppTab: true,
      activeModes: const <RuleModeDto>[RuleModeDto.a11Y],
      hasVersionConstraints: true,
      ignoreVersion: false,
      builtin: true,
      versionGroups: const <RuleVersionGroupDto>[],
      versionGroupFallback: false,
      scenes: <RuleSceneDto>[
        _scene(
          id: 'wechat.pay_success',
          nameKey: 'autoSceneWechatPaySuccess',
          versions: <RuleVersionDto>[
            _version(
              ruleId: 'wechat.ocr.pay_detail',
              kind: 'prefix',
              prefix: '8.0.',
              summaryKey: 'ruleVersionPrefix',
              summaryArg: '8.0.',
            ),
            _version(
              ruleId: 'wechat.ocr.pay_detail_en',
              kind: 'prefix',
              prefix: '8.0.',
              summaryKey: 'ruleVersionPrefix',
              summaryArg: '8.0.',
            ),
          ],
        ),
        _scene(
          id: 'wechat.bill_detail',
          nameKey: 'autoSceneWechatBillDetail',
          versions: <RuleVersionDto>[
            _version(
              ruleId: 'wechat.ocr.bill_detail',
              kind: 'prefix',
              prefix: '8.1.',
              summaryKey: 'ruleVersionPrefix',
              summaryArg: '8.1.',
            ),
          ],
        ),
      ],
    );
    expect(ignoreVersionConstraintText(app, zh), '8.0.*, 8.1.*');
  });
  test('固定 canonical/SHA 向量：逐字节 canonical 与独立 sha256 校验', () {
    // 五组固定向量（C0 §5.1 / r5 §6.2）：输入约束由 canonical 组装函数排序并计算哈希。
    final noneCanonical =
        '{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],'
        '"namesAny":[],"prefix":null}';
    const noneId =
        '022bf45c5e27afde9ba2a15fe5261f234b55b746ab829e77e85fc314b26e4899';
    expect(_canonicalVersionConstraint(), noneCanonical);
    expect(_versionConstraintId(), noneId);

    final namesCanonical =
        '{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],'
        '"namesAny":["8.0.50"],"prefix":null}';
    const namesId =
        '6ba7eb454e251305216f447b233bae14fd07b2b6e7aea77b44c57620112057a0';
    expect(
      _canonicalVersionConstraint(namesAny: const <String>['8.0.50']),
      namesCanonical,
    );
    expect(_versionConstraintId(namesAny: const <String>['8.0.50']), namesId);

    final prefixCanonical =
        '{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],'
        '"namesAny":[],"prefix":"8.0."}';
    const prefixId =
        'af9ce7acf48c831c9bc6c1d3f88abe52b4f9a73f05c08bbe7130065543d52128';
    expect(_canonicalVersionConstraint(prefix: '8.0.'), prefixCanonical);
    expect(_versionConstraintId(prefix: '8.0.'), prefixId);

    final mixedCanonical =
        '{"codesAny":[100,101],"codesMax":200,"codesMin":100,'
        '"excludeCodes":[150],"namesAny":[],"prefix":"8.0."}';
    const mixedId =
        'd0fd57e1b09ca55c7091856325de1cc9e8bba5bbfe3297dc73e45c84c7b39825';
    // 输入故意乱序：数值升序后再拼 canonical。
    expect(
      _canonicalVersionConstraint(
        prefix: '8.0.',
        codesMin: 100,
        codesMax: 200,
        codesAny: const <int>[101, 100],
        excludeCodes: const <int>[150],
      ),
      mixedCanonical,
    );
    expect(
      _versionConstraintId(
        prefix: '8.0.',
        codesMin: 100,
        codesMax: 200,
        codesAny: const <int>[101, 100],
        excludeCodes: const <int>[150],
      ),
      mixedId,
    );

    final nonBmpCanonical =
        '{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],'
        '"namesAny":["","😀"],"prefix":null}';
    const nonBmpId =
        'd1df8475dbad84e395603ee9633e24f93cfff06597ea3b1aec19d8b59a981294';
    // UTF-8 字节序：U+E000 (EE 80 80) < 😀 (F0 9F 98 80)；UTF-16 compareTo 相反。
    expect(_compareUtf8('', '😀'), lessThan(0));
    expect(''.compareTo('😀'), greaterThan(0));
    expect(
      _canonicalVersionConstraint(namesAny: const <String>['😀', '']),
      nonBmpCanonical,
    );
    expect(_versionConstraintId(namesAny: const <String>['😀', '']), nonBmpId);

    // 用约束生成的哈希与固定 id 构造 DTO，再与固定向量 id 比对。
    final generated = versionGroupDto(
      id: _versionConstraintId(namesAny: const <String>['😀', '']),
      kind: 'names',
      namesAny: const <String>['', '😀'],
    );
    expect(generated.id, nonBmpId);
    expect(versionGroupSummary(generated, zh), ', 😀');
  });

  test('版本组摘要覆盖 none/names/prefix/mixed/非 BMP 与单边界', () {
    final none = versionGroupDto();
    expect(versionGroupSummary(none, zh), zh.ruleVersionNone);
    expect(versionGroupSummary(none, en), en.ruleVersionNone);

    final names = versionGroupDto(
      kind: 'names',
      namesAny: const <String>['8.0.50'],
    );
    expect(versionGroupSummary(names, zh), '8.0.50');

    final prefix = versionGroupDto(kind: 'prefix', prefix: '8.0.');
    expect(versionGroupSummary(prefix, zh), '8.0.*');
    expect(versionGroupSummary(prefix, en), '8.0.*');

    final mixed = versionGroupDto(
      kind: 'prefix',
      prefix: '8.0.',
      codesMin: 100,
      codesMax: 200,
      codesAny: const <int>[100, 101],
      excludeCodes: const <int>[150],
    );
    expect(
      versionGroupSummary(mixed, zh),
      '8.0.* · 版本码 100–200 · 版本码 100, 101 · 排除版本码 150',
    );
    expect(
      versionGroupSummary(mixed, en),
      '8.0.* · Version codes 100–200 · Version codes 100, 101 · '
      'Exclude codes 150',
    );

    final nonBmp = versionGroupDto(
      kind: 'names',
      namesAny: const <String>['', '😀'],
    );
    expect(versionGroupSummary(nonBmp, zh), ', 😀');

    expect(
      versionGroupSummary(versionGroupDto(kind: 'codes', codesMin: 100), zh),
      '版本码 ≥100',
    );
    expect(
      versionGroupSummary(versionGroupDto(kind: 'codes', codesMax: 200), zh),
      '版本码 ≤200',
    );
  });
}
