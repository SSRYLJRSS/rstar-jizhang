// 订阅包导入校验测试（ADR-0082 §5.1 / ADR-0084 §2–§3）：
// 魔数/UTF-8/字符串感知 JSON5 探针/严格 JSON 共享层/v1 结构与校验顺序/共享向量。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/strict_json.dart';

Map<String, dynamic> _basePack() => <String, dynamic>{
  'schema': 1,
  'id': 'example.pack',
  'name': 'Example rules',
  'version': 2,
  'minEngine': 1,
  'author': 'Author',
  'updateUrl': 'https://example.com/rules.json',
  'checkUpdateUrl': 'check.json',
  'supportUri': 'https://example.com/support',
  'apps': <Map<String, dynamic>>[
    <String, dynamic>{
      'packageNames': <String>['com.example.app'],
      'name': 'Example',
      'scenes': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'example.pay',
          'name': '示例支付',
          'nameEn': 'Example pay',
          'aliases': <String>['alias1'],
        },
      ],
      'rules': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'r1',
          'name': 'Rule one',
          'mode': 'a11y',
          'scene': 'example.pay',
          'when': <String, dynamic>{
            'all': <Map<String, dynamic>>[
              <String, dynamic>{'text': '支付成功'},
            ],
          },
          'extract': <String, dynamic>{
            'amount': <String, dynamic>{
              'from': 'label',
              'label': '金额',
              'type': 'decimal',
            },
          },
          'emit': <String, dynamic>{'type': 'expense', 'amount': '{amount}'},
        },
      ],
    },
  ],
};

List<int> _encode(Map<String, dynamic> pack) => utf8.encode(jsonEncode(pack));

Map<String, dynamic> _app(Map<String, dynamic> p) =>
    (p['apps'] as List<dynamic>).first as Map<String, dynamic>;

Map<String, dynamic> _rule(Map<String, dynamic> p) =>
    (_app(p)['rules'] as List<dynamic>).first as Map<String, dynamic>;

Map<String, dynamic> _validApp(int i) => <String, dynamic>{
  'packageNames': <String>['com.example.app$i'],
  'scenes': <Map<String, dynamic>>[
    <String, dynamic>{'id': 'scene$i'},
  ],
  'rules': <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'rule$i',
      'mode': 'a11y',
      'scene': 'scene$i',
      'when': <String, dynamic>{},
      'emit': <String, dynamic>{'type': 'expense', 'amount': '0'},
    },
  ],
};

Map<String, dynamic> _v2Rule({
  String id = 'example.v2.r1',
  String scene = 'example.pay',
}) => <String, dynamic>{
  'id': id,
  'mode': 'a11y',
  'scene': scene,
  'when': <String, dynamic>{},
  'emit': <String, dynamic>{'type': 'expense', 'amount': '{amount}'},
};

Map<String, dynamic> _v2App(int i) => <String, dynamic>{
  'packageNames': <String>['com.example.app$i'],
  'name': 'Example $i',
  'scenes': <Map<String, dynamic>>[
    <String, dynamic>{'id': 'scene$i', 'name': '场景$i'},
  ],
  'rules': <Map<String, dynamic>>[_v2Rule(id: 'rule$i', scene: 'scene$i')],
};

Map<String, dynamic> _v2Pack() => <String, dynamic>{
  'schema': 2,
  'id': 'example.v2.minimal',
  'name': '  Example v2 pack  ',
  'version': 2,
  'minEngine': 2,
  'defs': <String, dynamic>{},
  'apps': <Map<String, dynamic>>[
    <String, dynamic>{
      'packageNames': <String>['com.example.app'],
      'name': 'Example',
      'scenes': <Map<String, dynamic>>[
        <String, dynamic>{'id': 'example.pay', 'name': '示例支付'},
      ],
      'rules': <Map<String, dynamic>>[_v2Rule()],
    },
  ],
  'updateUrl': 'https://example.invalid/rules.json',
  'checkUpdateUrl': 'check.json',
  'author': '  Rstar Example  ',
  'supportUri': 'https://example.invalid/support',
};

Matcher _throwsCode(String code, {String? field}) => throwsA(
  isA<AutoSubException>()
      .having((e) => e.code, 'code', code)
      .having((e) => field == null || e.field == field, 'field', isTrue),
);

File _vectorFile() {
  for (final path in <String>[
    '../docs/rules/test-vectors/validation-cases.json',
    'docs/rules/test-vectors/validation-cases.json',
    '../../docs/rules/test-vectors/validation-cases.json',
  ]) {
    final f = File(path);
    if (f.existsSync()) return f;
  }
  fail('validation-cases.json not found');
}

File _v2ExampleFile(String name) {
  for (final path in <String>[
    '../docs/rules/v2/examples/$name',
    'docs/rules/v2/examples/$name',
    '../../docs/rules/v2/examples/$name',
  ]) {
    final f = File(path);
    if (f.existsSync()) return f;
  }
  fail('$name not found');
}

void main() {
  test('合法 v1 包：摘要、元数据、原始字节', () {
    final bytes = _encode(_basePack());
    final parsed = parseSubscriptionPack(bytes);
    expect(parsed.id, 'example.pack');
    expect(parsed.name, 'Example rules');
    expect(parsed.version, 2);
    expect(parsed.minEngine, 1);
    expect(parsed.appCount, 1);
    expect(parsed.ruleCount, 1);
    expect(parsed.author, 'Author');
    expect(parsed.updateUrl, 'https://example.com/rules.json');
    expect(parsed.checkUpdateUrl, 'check.json');
    expect(parsed.supportUri, 'https://example.com/support');
    expect(parsed.rawBytes, bytes);
  });

  test('BOM 单个开头可剥；字符串值里的 //、/* 与旧式字样不误判', () {
    final pack = _basePack()
      ..['name'] = 'globalGroups http://not-a-comment /* x */ matches'
      ..['updateUrl'] = 'https://example.com/a/*b*/';
    final bytes = <int>[0xef, 0xbb, 0xbf, ..._encode(pack)];
    final parsed = parseSubscriptionPack(bytes);
    expect(parsed.updateUrl, 'https://example.com/a/*b*/');
    expect(parsed.name, 'globalGroups http://not-a-comment /* x */ matches');
    // 第二个 BOM（非开头唯一）非法。
    final doubleBom = <int>[
      0xef,
      0xbb,
      0xbf,
      0xef,
      0xbb,
      0xbf,
      ..._encode(pack),
    ];
    expect(() => parseSubscriptionPack(doubleBom), _throwsCode('invalid_json'));
  });

  test('魔数：gzip/zip 与读取前大小上限', () {
    expect(
      () => parseSubscriptionPack(<int>[0x1f, 0x8b, 0x08, 0x00]),
      _throwsCode('zip_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(<int>[0x50, 0x4b, 0x03, 0x04, 0x00]),
      _throwsCode('zip_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(List<int>.filled(kMaxPackBytes + 1, 0x20)),
      _throwsCode('file_too_large'),
    );
  });

  test('严格 UTF-8 与严格 JSON', () {
    expect(
      () => parseSubscriptionPack(<int>[0xff, 0xfe, 0xfd]),
      _throwsCode('invalid_utf8'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('{')),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('{"schema":1,"schema":1}')),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('[]')),
      _throwsCode('invalid_json'),
    );
    // 严格 JSON 缺 schema/必填字段走 invalid_json。
    expect(
      () => parseSubscriptionPack(
        utf8.encode(
          '{"id":"a","name":"n","version":1,"minEngine":1,"apps":[]}',
        ),
      ),
      _throwsCode('invalid_json'),
    );
    // 重复键按解码后键判定。
    expect(
      () => parseSubscriptionPack(
        utf8.encode('{"schema":1,"id":"a","\\u0069d":"b"}'),
      ),
      _throwsCode('invalid_json'),
    );
    // 指数/前导零/加号/小数非整数/孤立代理/尾垃圾。
    for (final raw in <String>[
      '{"version":1e3}',
      '{"version":01}',
      '{"version":-01}',
      '{"version":+1}',
      '{"version":.5}',
      '{"version":1.}',
      '{"version":1.5}',
      '{"name":"\\ud800"}',
      '{"schema":1} tail',
    ]) {
      expect(
        () => parseSubscriptionPack(utf8.encode(raw)),
        _throwsCode('invalid_json'),
        reason: raw,
      );
    }
  });

  test('严格空白仅 RFC 8259 四字符：VT/FF 首尾与 token 间均 invalid_json', () {
    final baseText = utf8.decode(_encode(_basePack()));
    final cases = <List<int>>[
      <int>[0x0b, ..._encode(_basePack())],
      <int>[0x0c, ..._encode(_basePack())],
      <int>[..._encode(_basePack()), 0x0b],
      <int>[..._encode(_basePack()), 0x0c],
      utf8.encode(baseText.replaceFirst('"version":2', '"version":\u000b2')),
      utf8.encode(baseText.replaceFirst('"version":2', '"version":\u000c2')),
      utf8.encode(baseText.replaceFirst('"when":{', '"when":\u000b{')),
      utf8.encode(baseText.replaceFirst('"when":{', '"when":\u000c{')),
    ];
    for (var i = 0; i < cases.length; i++) {
      expect(
        () => parseSubscriptionPack(cases[i]),
        _throwsCode('invalid_json'),
        reason: 'case $i',
      );
    }
    expect(
      () => decodeStrictJsonBytes(utf8.encode('\u000b1')),
      throwsA(isA<StrictJsonException>()),
    );
    expect(
      () => decodeStrictJsonBytes(utf8.encode('[1,\u000c2]')),
      throwsA(isA<StrictJsonException>()),
    );
  });

  test('JSON5 探针：注释/单引号/无引号键/尾逗号 → json5_unsupported', () {
    for (final raw in <String>[
      '// c\n{"schema":1}',
      '/* c */ {"schema":1}',
      "{\"schema\":1,}",
      "{'schema': 1}",
      '{schema: 1}',
      '{"schema":1, "x": [1,]}',
    ]) {
      expect(
        () => parseSubscriptionPack(utf8.encode(raw)),
        _throwsCode('json5_unsupported'),
        reason: raw,
      );
    }
    // 字符串值内出现单引号/注释/无引号键字样不误判。
    final pack = _basePack()
      ..['name'] = "https://example.com/x '{schema: 1}' // not comment";
    expect(parseSubscriptionPack(_encode(pack)).id, 'example.pack');
  });

  test('严格 JSON 共享层限额：深度/字符串/集合/数字（显式栈不溢出）', () {
    final depth32 = '${'[' * 32}1${']' * 32}';
    expect(decodeStrictJsonBytes(utf8.encode(depth32)), isA<List<dynamic>>());
    expect(
      () => decodeStrictJsonBytes(utf8.encode('${'[' * 33}1${']' * 33}')),
      throwsA(
        isA<StrictJsonException>().having(
          (e) => e.code,
          'code',
          'invalid_json',
        ),
      ),
    );
    // 32 层空容器同样按容器层数计；33 层拒绝。
    expect(
      () => decodeStrictJsonBytes(utf8.encode('${'{"a":' * 33}1${'}' * 33}')),
      throwsA(isA<StrictJsonException>()),
    );
    // 极深输入迭代拒绝而非 StackOverflow。
    expect(
      () => decodeStrictJsonBytes(utf8.encode('${'[' * 5000}1${']' * 5000}')),
      throwsA(
        isA<StrictJsonException>().having(
          (e) => e.code,
          'code',
          'invalid_json',
        ),
      ),
    );
    final s4096 = '"${'a' * 4096}"';
    expect(decodeStrictJsonBytes(utf8.encode(s4096)), isA<String>());
    expect(
      () => decodeStrictJsonBytes(utf8.encode('"${'a' * 4097}"')),
      throwsA(isA<StrictJsonException>()),
    );
    final cjk4095 = '"${'你' * 1365}"';
    expect(decodeStrictJsonBytes(utf8.encode(cjk4095)), isA<String>());
    expect(
      () => decodeStrictJsonBytes(utf8.encode('"${'你' * 1366}"')),
      throwsA(isA<StrictJsonException>()),
    );
    final arr2000 = '[${List<String>.filled(2000, '0').join(',')}]';
    expect(decodeStrictJsonBytes(utf8.encode(arr2000)), isA<List<dynamic>>());
    final arr2001 = '[${List<String>.filled(2001, '0').join(',')}]';
    expect(
      () => decodeStrictJsonBytes(utf8.encode(arr2001)),
      throwsA(isA<StrictJsonException>()),
    );
    final obj2001 =
        '{${List<String>.generate(2001, (i) => '"k$i":0').join(',')}}';
    expect(
      () => decodeStrictJsonBytes(utf8.encode(obj2001)),
      throwsA(isA<StrictJsonException>()),
    );
    // 数字按数学值解释：-0=0、1.0=1；非整数保留标记。
    final nums =
        decodeStrictJsonBytes(utf8.encode('[-0,1.0,2.00,1.5]')) as List;
    expect(nums[0], 0);
    expect(nums[1], 1);
    expect(nums[2], 2);
    expect(nums[3], isA<StrictJsonNumber>());
    // 数字 token ≤64 字节。
    final okToken = '1${'0' * 63}';
    expect(
      decodeStrictJsonBytes(utf8.encode(okToken)),
      isA<StrictJsonNumber>(),
    );
    expect(
      () => decodeStrictJsonBytes(utf8.encode('1${'0' * 64}')),
      throwsA(isA<StrictJsonException>()),
    );
  });

  test('schema 数学整数边界：1.0 合法，越界 invalid_json，schema2 走 v2 分派', () {
    final base = jsonEncode(_basePack());
    expect(
      parseSubscriptionPack(
        utf8.encode(base.replaceFirst('"schema":1', '"schema":1.0')),
      ).id,
      'example.pack',
    );
    // schema:2 走 v2 最小封套：该包 minEngine=1，在 minEngine 位置报 min_engine_required
    //（旧 v1 拒码由 parseSubscriptionPackV1Legacy 单独锁定）。
    expect(
      () => parseSubscriptionPack(
        utf8.encode(base.replaceFirst('"schema":1', '"schema":2')),
      ),
      _throwsCode('min_engine_required', field: 'minEngine'),
    );
    for (final raw in <String>[
      '"schema":9223372036854775808',
      '"schema":1.5',
      '"schema":-9223372036854775809',
    ]) {
      expect(
        () => parseSubscriptionPack(
          utf8.encode(base.replaceFirst('"schema":1', raw)),
        ),
        _throwsCode('invalid_json', field: 'schema'),
        reason: raw,
      );
    }
  });

  test('v1 顶层与数量校验', () {
    Map<String, dynamic> pack() => _basePack();
    // schema:2 走 v2 分派（minEngine=1 → min_engine_required），不再报 unsupported_schema。
    expect(
      () => parseSubscriptionPack(_encode(pack()..['schema'] = 2)),
      _throwsCode('min_engine_required', field: 'minEngine'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['minEngine'] = 2)),
      _throwsCode('min_engine_too_new', field: 'minEngine'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['id'] = '_bad')),
      _throwsCode('invalid_json', field: 'id'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['name'] = '   ')),
      _throwsCode('invalid_json', field: 'name'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['version'] = -1)),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['apps'] = <Object>[])),
      _throwsCode('invalid_json'),
    );
    // 51 个合法 App：第 51 个越界触发 too_many_rules。
    final tooMany = _basePack()
      ..['apps'] = List<Map<String, dynamic>>.generate(51, _validApp);
    expect(
      () => parseSubscriptionPack(_encode(tooMany)),
      _throwsCode('too_many_rules', field: 'apps[50]'),
    );
    // 201 条规则在越界元素处拒绝。
    final app = _validApp(0);
    final rule0 = (app['rules'] as List).first as Map<String, dynamic>;
    app['rules'] = List<Map<String, dynamic>>.generate(201, (i) {
      final r = Map<String, dynamic>.from(rule0);
      r['id'] = 'rule$i';
      return r;
    });
    final tooManyRules = _basePack()..['apps'] = <Map<String, dynamic>>[app];
    expect(
      () => parseSubscriptionPack(_encode(tooManyRules)),
      _throwsCode('too_many_rules'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['updateUrl'] = 123)),
      _throwsCode('invalid_json'),
    );
    // 元数据 null 不允许。
    expect(
      () => parseSubscriptionPack(_encode(pack()..['updateUrl'] = null)),
      _throwsCode('invalid_json'),
    );
    // checkUpdateUrl 跨 host/绝对 URL 在导入校验阶段不拒绝。
    final cross = _basePack()
      ..['checkUpdateUrl'] = 'https://other.example/check.json';
    expect(parseSubscriptionPack(_encode(cross)).checkUpdateUrl, isNotNull);
  });

  test('v1 应用/场景/规则结构校验', () {
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['.bad'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{'id': 's1'},
                ],
                'rules': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'r1',
                    'mode': 'a11y',
                    'scene': 's1',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': '0'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_json'),
    );
    // scenes 与 rules 均必填且 rules 非空（空数组 invalid_json）。
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'rules': <Object>[],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{'id': 's1'},
                ],
                'rules': <Object>[],
              },
            ],
        ),
      ),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{'id': 's1'},
                  <String, dynamic>{'id': 's1'},
                ],
                'rules': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'r1',
                    'mode': 'a11y',
                    'scene': 's1',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': '0'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{'id': 's1'},
                ],
                'rules': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'r1',
                    'mode': 'a11y',
                    'scene': 'missing',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': '0'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
    final p = _basePack();
    final r = _rule(p);
    expect(r['mode'], 'a11y');
    // 重复 rule id。
    final dup = _basePack();
    (_app(dup)['rules'] as List).add(Map<String, dynamic>.from(_rule(dup)));
    expect(
      () => parseSubscriptionPack(_encode(dup)),
      _throwsCode('invalid_json'),
    );
    // aliases 超 10 / 重复 / 空串。
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 's1',
                    'aliases': List<String>.filled(11, 'a'),
                  },
                ],
                'rules': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'r1',
                    'mode': 'a11y',
                    'scene': 's1',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': '0'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _basePack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 's1',
                    'aliases': <String>['a', ' a '],
                  },
                ],
                'rules': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'r1',
                    'mode': 'a11y',
                    'scene': 's1',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': '0'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
  });

  test('未实现/已删除特性按未知键或字段错误拒绝', () {
    Map<String, dynamic> packWith(
      void Function(Map<String, dynamic> rule) edit,
    ) {
      final p = _basePack();
      edit(_rule(p));
      return p;
    }

    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['version'] = <String, dynamic>{
              'names': <String, dynamic>{'regex': '.*'},
            };
          }),
        ),
      ),
      _throwsCode('unsupported_rule_feature'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['when'] = <String, dynamic>{'engine': 'builtin'};
          }),
        ),
      ),
      _throwsCode('unsupported_rule_feature'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['extract'] = <String, dynamic>{
              'amount': <String, dynamic>{'from': 'unknown'},
            };
          }),
        ),
      ),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['emit'] = <String, dynamic>{
              'type': 'expense',
              'amount': '0',
              'x': 'y',
            };
          }),
        ),
      ),
      _throwsCode('unsupported_rule_feature'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['modes'] = <String>['a11y'];
          }),
        ),
      ),
      _throwsCode('unsupported_rule_feature'),
    );
    // emit.type 必须是字面量；模板变量必须已声明。
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['emit'] = <String, dynamic>{'type': '{amount}', 'amount': '1'};
          }),
        ),
      ),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['emit'] = <String, dynamic>{
              'type': 'expense',
              'amount': '{merchant}',
            };
          }),
        ),
      ),
      _throwsCode('invalid_json'),
    );
  });

  test('内置 scene_id 必须由同一 App 声明；未引用场景校验后丢弃', () {
    final p = _basePack();
    final app = _app(p);
    app['scenes'] = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'wechat.pay_success', 'name': '覆盖名'},
      <String, dynamic>{'id': 'unused.scene', 'name': 'Unused'},
    ];
    _rule(p)['scene'] = 'wechat.pay_success';
    final parsed = parseSubscriptionPack(_encode(p));
    expect(parsed.ruleCount, 1);
    // 未声明的内置 scene 仍非法。
    final undeclared = _basePack();
    _rule(undeclared)['scene'] = 'wechat.pay_success';
    expect(
      () => parseSubscriptionPack(_encode(undeclared)),
      _throwsCode('invalid_scene'),
    );
  });

  test('重复标量数字与合法非 ASCII 名称；数字数学值', () {
    final p = _basePack()..['name'] = '我的规则包';
    expect(parseSubscriptionPack(_encode(p)).name, '我的规则包');
    final bytes = Uint8List.fromList(_encode(p));
    expect(parseSubscriptionPack(bytes).id, 'example.pack');
  });

  test('validation-cases 共享向量：信封/必需 id/全部 case 断言', () {
    // depth-32-ok/string-4096-ok/collection-2000-ok 用未知顶层键 probe 承载边界值，
    // expect 为 unsupported_rule_feature；"-ok" 指共享严格层接受该边界值，随后未知键
    // 校验拒绝，不代表整包合法（合法 v1 字段深度/字符串/数组上限远低于共享层边界）。
    // 冻结 v1 向量锁定旧解析器拒码（对齐 Rust 测试走 compile_pack_v1_legacy）；新引擎按
    // schema 分派后，schema:2 的 3 条旧探针按 v2 规范换码，无 schema 的 3 条未知键探针
    // 先在 schema 处报 invalid_json（schema 分派先于未知键），均单独在 dispatchOverrides 锁定。
    final rawBytes = _vectorFile().readAsBytesSync();
    final rootRaw = decodeStrictJsonFixtureBytes(rawBytes);
    final root = Map<String, dynamic>.from(rootRaw as Map);
    expect(root['vectorSchema'], 1);
    expect(root['suite'], 'validation');
    expect(root['spec'], 'rule-pack-v1');
    final cases = root['cases'] as List;
    expect(cases.length, greaterThanOrEqualTo(80));
    final required = <String>[
      'valid-minimal',
      'valid-full',
      'valid-multi-version',
      'valid-builtin-scene-declared',
      'json5-comment',
      'json5-single-quote',
      'json5-unquoted-key',
      'json5-trailing-comma',
      'zip-gzip-magic',
      'zip-magic',
      'invalid-utf8',
      'depth-32-ok',
      'depth-33-reject',
      'string-4096-ok',
      'string-4097-reject',
      'collection-2000-ok',
      'collection-2001-reject',
      'exponent-reject',
      'duplicate-key',
      'duplicate-key-unicode-escape',
      'lone-surrogate-reject',
      'unknown-top',
      'unknown-app',
      'unknown-scene',
      'unknown-rule',
      'unknown-version',
      'unknown-when',
      'unknown-condition',
      'unknown-pair',
      'unknown-extract-field',
      'unknown-extract-prop',
      'unknown-emit',
      'unknown-examples-item',
      'removed-app-modes',
      'removed-app-icon',
      'removed-rule-modes',
      'removed-emit-item',
      'removed-emit-channel',
      'unsupported-schema',
      'min-engine-too-new',
      'too-many-apps',
      'too-many-rules',
      'empty-rules',
      'duplicate-rule-id-pack',
      'duplicate-scene-id',
      'rule-scene-unresolved-builtin-without-declaration',
      'rule-scene-wrong-app',
      'version-null-reject',
      'version-empty-object-reject',
      'version-negative-code-reject',
      'version-min-gt-max-reject',
      'when-empty-object-ok',
      'pagekind-invalid-reject',
      'condition-text-and-pair-reject',
      'extract-take-invalid-enum',
      'extract-take-non-string',
      'extract-label-non-string',
      'extract-now-take-forbidden',
      'extract-null-reject',
      'emit-type-dynamic-reject',
      'emit-type-literal-ok',
      'emit-template-unclosed',
      'emit-template-unknown-var',
      'emit-template-var-without-extract',
      'emit-template-whitespace-reject',
      'emit-template-optional-var',
      'emit-template-now-optional-reject',
      'emit-template-extra-close',
      'emit-template-literal-spaces-ok',
      'examples-object-ok',
      'examples-unknown-field-reject',
      'control-char-any-string-reject',
      'overlong-name-reject-no-truncate',
      'url-outer-space-reject',
      'label-trim-store',
      'order-unknown-before-schema',
      'order-schema-before-missing-id',
      'order-app0-before-app1',
      'order-unknown-before-missing-required',
      'number-leading-zero-reject',
      'number-negative-leading-zero-reject',
      'number-negative-zero-ok',
      'number-plus-reject',
      'number-1-0-ok',
      'order-top-author-before-supporturi',
      'emit-template-empty-string-reject',
    ];
    final dispatchOverrides = <String, ({String code, String? field})>{
      'unsupported-schema': (code: 'min_engine_required', field: 'minEngine'),
      'order-schema-before-missing-id': (code: 'invalid_json', field: 'id'),
      'schema-integer-2-reject': (
        code: 'min_engine_required',
        field: 'minEngine',
      ),
      'depth-32-ok': (code: 'invalid_json', field: 'schema'),
      'string-4096-ok': (code: 'invalid_json', field: 'schema'),
      'collection-2000-ok': (code: 'invalid_json', field: 'schema'),
    };
    ({bool ok, String? code, String? field}) run(
      ParsedPack Function(List<int>) parse,
      List<int> input,
    ) {
      try {
        parse(input);
        return (ok: true, code: null, field: null);
      } on AutoSubException catch (e) {
        return (ok: false, code: e.code, field: e.field);
      }
    }

    final seen = <String>{};
    for (var i = 0; i < cases.length; i++) {
      final c = Map<String, dynamic>.from(cases[i] as Map);
      final id = c['id'];
      expect(id, isA<String>());
      final idStr = id as String;
      expect(
        RegExp(r'^[a-z0-9]+(-[a-z0-9]+)*$').hasMatch(idStr),
        isTrue,
        reason: '$idStr kebab-case',
      );
      expect(seen.add(idStr), isTrue, reason: '$idStr unique');
      final input = base64Decode(c['inputBase64'] as String);
      final expectMap = Map<String, dynamic>.from(c['expect'] as Map);
      final expectOk = expectMap['ok'] as bool;
      final expectCode = expectMap['code'] as String?;
      final expectField = expectMap['field'] as String?;
      final legacy = run(parseSubscriptionPackV1Legacy, input);
      if (expectOk) {
        expect(
          legacy.ok,
          isTrue,
          reason: '$idStr should be valid (got ${legacy.code})',
        );
        expect(expectCode, isNull, reason: '$idStr ok expects null code');
      } else {
        expect(legacy.ok, isFalse, reason: '$idStr should be rejected');
        expect(legacy.code, expectCode, reason: '$idStr code');
        if (expectField != null) {
          expect(legacy.field, expectField, reason: '$idStr field');
        }
      }
      final dispatched = run(parseSubscriptionPack, input);
      final override = dispatchOverrides[idStr];
      if (override != null) {
        expect(dispatched.ok, isFalse, reason: '$idStr dispatch rejected');
        expect(dispatched.code, override.code, reason: '$idStr dispatch code');
        expect(
          dispatched.field,
          override.field,
          reason: '$idStr dispatch field',
        );
      } else {
        expect(
          dispatched,
          legacy,
          reason: '$idStr dispatch must match legacy v1 result',
        );
      }
    }
    for (final id in required) {
      expect(seen.contains(id), isTrue, reason: 'missing required id $id');
    }
  });

  test('v2 最小封套：合法示例通过并提取摘要元数据', () {
    final pack = _v2Pack();
    final bytes = _encode(pack);
    final parsed = parseSubscriptionPack(bytes);
    expect(parsed.id, 'example.v2.minimal');
    expect(parsed.name, 'Example v2 pack');
    expect(parsed.version, 2);
    expect(parsed.minEngine, 2);
    expect(parsed.appCount, 1);
    expect(parsed.ruleCount, 1);
    expect(parsed.updateUrl, 'https://example.invalid/rules.json');
    expect(parsed.checkUpdateUrl, 'check.json');
    expect(parsed.author, 'Rstar Example');
    expect(parsed.supportUri, 'https://example.invalid/support');
    expect(parsed.raw['schema'], 2);
    expect(parsed.rawBytes, bytes);

    // 多 App / 多规则计数；schema 2.0 数学整数同样进入 v2 封套；
    // defs 仅做对象形状检查（深层 DAG/键留 Rust compile_pack）。
    final multi = _v2Pack()
      ..['apps'] = <Map<String, dynamic>>[
        <String, dynamic>{
          ..._v2App(0),
          'rules': <Map<String, dynamic>>[
            _v2Rule(id: 'rule0a', scene: 'scene0'),
            _v2Rule(id: 'rule0b', scene: 'scene0'),
          ],
        },
        _v2App(1),
      ];
    final multiParsed = parseSubscriptionPack(
      utf8.encode(jsonEncode(multi).replaceFirst('"schema":2', '"schema":2.0')),
    );
    expect(multiParsed.appCount, 2);
    expect(multiParsed.ruleCount, 3);
    expect(multiParsed.minEngine, 2);

    // defs 可为任意对象（内容由 Rust 校验）。
    final withDefs = _v2Pack()..['defs'] = <String, dynamic>{'tables': 1};
    expect(parseSubscriptionPack(_encode(withDefs)).id, 'example.v2.minimal');
  });

  test('v2 分派：schema 3/0、minEngine 与 v1 混入 v2 键的稳定码', () {
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['schema'] = 3)),
      _throwsCode('unsupported_schema', field: 'schema'),
    );
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['schema'] = 0)),
      _throwsCode('unsupported_schema', field: 'schema'),
    );
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..remove('minEngine'))),
      _throwsCode('min_engine_required', field: 'minEngine'),
    );
    for (final value in <Object?>[0, 1]) {
      expect(
        () => parseSubscriptionPack(_encode(_v2Pack()..['minEngine'] = value)),
        _throwsCode('min_engine_required', field: 'minEngine'),
        reason: 'minEngine=$value',
      );
    }
    for (final value in <Object?>[-1, '2', 1.5, null]) {
      expect(
        () => parseSubscriptionPack(_encode(_v2Pack()..['minEngine'] = value)),
        _throwsCode('invalid_json', field: 'minEngine'),
        reason: 'minEngine=$value',
      );
    }
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['minEngine'] = 3)),
      _throwsCode('min_engine_too_new', field: 'minEngine'),
    );

    // schema:1 混入 v2 顶层键/规则键 → v1 白名单按首个未知键报 unsupported_rule_feature。
    final v1WithDefs = _basePack()..['defs'] = <String, dynamic>{};
    expect(
      () => parseSubscriptionPack(_encode(v1WithDefs)),
      _throwsCode('unsupported_rule_feature', field: 'defs'),
    );
    final v1WithSteps = _basePack();
    _rule(v1WithSteps)['steps'] = <Object>[];
    expect(
      () => parseSubscriptionPack(_encode(v1WithSteps)),
      _throwsCode('unsupported_rule_feature', field: 'apps[0].rules[0].steps'),
    );

    // 缺 schema / 非整数 schema 沿用 v1 顺序（无未知键时 invalid_json@schema）。
    expect(
      () => parseSubscriptionPack(
        utf8.encode('{"id":"a","name":"n","version":1,"apps":[]}'),
      ),
      _throwsCode('invalid_json', field: 'schema'),
    );
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['schema'] = '2')),
      _throwsCode('invalid_json', field: 'schema'),
    );
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['schema'] = 1.5)),
      _throwsCode('invalid_json', field: 'schema'),
    );
  });

  test('v2 顶层未知键先于字段校验；固定字段顺序短路首错', () {
    // 未知键扫描先于字段校验：缺 id + 未知键 → 报未知键。
    final unknownFirst = _v2Pack()
      ..remove('id')
      ..['bogus'] = 1;
    expect(
      () => parseSubscriptionPack(_encode(unknownFirst)),
      _throwsCode('unsupported_rule_feature', field: 'bogus'),
    );
    // 文档序首个未知键。
    final twoUnknown = _v2Pack()
      ..['first'] = 1
      ..['second'] = 2;
    expect(
      () => parseSubscriptionPack(_encode(twoUnknown)),
      _throwsCode('unsupported_rule_feature', field: 'first'),
    );

    // id → name → version → minEngine → defs → apps → 元数据。
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..remove('id')
            ..['version'] = -1,
        ),
      ),
      _throwsCode('invalid_json', field: 'id'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['id'] = '_bad'
            ..remove('name'),
        ),
      ),
      _throwsCode('invalid_json', field: 'id'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..remove('name')
            ..['version'] = -1,
        ),
      ),
      _throwsCode('invalid_json', field: 'name'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['version'] = -1
            ..['minEngine'] = 3,
        ),
      ),
      _throwsCode('invalid_json', field: 'version'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['minEngine'] = 3
            ..['apps'] = <Object>[],
        ),
      ),
      _throwsCode('min_engine_too_new', field: 'minEngine'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['minEngine'] = 1
            ..['defs'] = <Object>[],
        ),
      ),
      _throwsCode('min_engine_required', field: 'minEngine'),
    );
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['defs'] = <Object>[])),
      _throwsCode('invalid_json', field: 'defs'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Object>[]
            ..['updateUrl'] = 123,
        ),
      ),
      _throwsCode('invalid_json', field: 'apps'),
    );

    // updateUrl → checkUpdateUrl → author → supportUri。
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['updateUrl'] = ' https://example.invalid/rules.json'
            ..['checkUpdateUrl'] = 1,
        ),
      ),
      _throwsCode('invalid_json', field: 'updateUrl'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['checkUpdateUrl'] = 'check.json '
            ..['author'] = '   ',
        ),
      ),
      _throwsCode('invalid_json', field: 'checkUpdateUrl'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['author'] = 'a' * 101
            ..['supportUri'] = 1,
        ),
      ),
      _throwsCode('invalid_json', field: 'author'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(_v2Pack()..['supportUri'] = 'https://example.invalid/support '),
      ),
      _throwsCode('invalid_json', field: 'supportUri'),
    );
  });

  test('v2 apps/scenes/rules 形状级校验与数量上限', () {
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['apps'] = <Object>[])),
      _throwsCode('invalid_json', field: 'apps'),
    );
    expect(
      () => parseSubscriptionPack(_encode(_v2Pack()..['apps'] = 'apps')),
      _throwsCode('invalid_json', field: 'apps'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(_v2Pack()..['apps'] = <Object>['not-an-object']),
      ),
      _throwsCode('invalid_json', field: 'apps[0]'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..remove('packageNames'),
            ],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].packageNames'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..['packageNames'] = <Object>[],
            ],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].packageNames'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)
                ..['packageNames'] = List<String>.generate(21, (i) => 'p$i'),
            ],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].packageNames'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..['packageNames'] = <Object>[1],
            ],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].packageNames'),
    );

    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[_v2App(0)..remove('scenes')],
        ),
      ),
      _throwsCode('invalid_scene', field: 'apps[0].scenes'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..['scenes'] = <Object>[],
            ],
        ),
      ),
      _throwsCode('invalid_scene', field: 'apps[0].scenes'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)
                ..['scenes'] = List<Map<String, dynamic>>.generate(
                  101,
                  (i) => <String, dynamic>{'id': 's$i'},
                ),
            ],
        ),
      ),
      _throwsCode('invalid_scene', field: 'apps[0].scenes'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..['scenes'] = <Object>['not-an-object'],
            ],
        ),
      ),
      _throwsCode('invalid_scene', field: 'apps[0].scenes[0]'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)
                ..['scenes'] = <Map<String, dynamic>>[
                  <String, dynamic>{'name': 'missing id'},
                ],
            ],
        ),
      ),
      _throwsCode('invalid_scene', field: 'apps[0].scenes[0].id'),
    );

    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[_v2App(0)..remove('rules')],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].rules'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..['rules'] = <Object>[],
            ],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].rules'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          _v2Pack()
            ..['apps'] = <Map<String, dynamic>>[
              _v2App(0)..['rules'] = <Object>['not-an-object'],
            ],
        ),
      ),
      _throwsCode('invalid_json', field: 'apps[0].rules[0]'),
    );
    for (final key in <String>['id', 'mode', 'scene', 'when', 'emit']) {
      final badRule = _v2Rule()..remove(key);
      expect(
        () => parseSubscriptionPack(
          _encode(
            _v2Pack()
              ..['apps'] = <Map<String, dynamic>>[
                _v2App(0)..['rules'] = <Map<String, dynamic>>[badRule],
              ],
          ),
        ),
        _throwsCode('invalid_json', field: 'apps[0].rules[0].$key'),
        reason: 'missing rule.$key',
      );
    }

    // 50 App 合法；第 51 个在越界元素处 too_many_rules。
    final fiftyApps = _v2Pack()
      ..['apps'] = List<Map<String, dynamic>>.generate(50, _v2App);
    expect(parseSubscriptionPack(_encode(fiftyApps)).appCount, 50);
    final fiftyOneApps = _v2Pack()
      ..['apps'] = List<Map<String, dynamic>>.generate(51, _v2App);
    expect(
      () => parseSubscriptionPack(_encode(fiftyOneApps)),
      _throwsCode('too_many_rules', field: 'apps[50]'),
    );

    // 总规则 200 合法；第 201 条在越界元素处 too_many_rules。
    Map<String, dynamic> packWithRules(int count) {
      final app = _v2App(0);
      app['rules'] = List<Map<String, dynamic>>.generate(
        count,
        (i) => _v2Rule(id: 'rule$i', scene: 'scene0'),
      );
      return _v2Pack()..['apps'] = <Map<String, dynamic>>[app];
    }

    expect(parseSubscriptionPack(_encode(packWithRules(200))).ruleCount, 200);
    expect(
      () => parseSubscriptionPack(_encode(packWithRules(201))),
      _throwsCode('too_many_rules', field: 'apps[0].rules[200]'),
    );
  });

  test('v2 仍走共享严格 JSON 与 1 MiB 上限', () {
    expect(
      () => parseSubscriptionPack(List<int>.filled(kMaxPackBytes + 1, 0x20)),
      _throwsCode('file_too_large'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('{"schema":2,')),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('[]')),
      _throwsCode('invalid_json'),
    );
    // 控制字符先于未知键/字段校验。
    final control = _v2Pack()
      ..remove('id')
      ..['bogus'] = 1
      ..['name'] = 'bad\u0001name';
    expect(
      () => parseSubscriptionPack(_encode(control)),
      _throwsCode('invalid_json', field: 'name'),
    );
  });

  test('v2 冻结合成示例：minimal 与 full-features 通过最小封套', () {
    final minimal = parseSubscriptionPack(
      _v2ExampleFile('minimal.json').readAsBytesSync(),
    );
    expect(minimal.id, 'example.v2.minimal');
    expect(minimal.version, 2);
    expect(minimal.minEngine, 2);
    expect(minimal.appCount, 1);
    expect(minimal.ruleCount, 1);
    expect(minimal.author, 'Rstar Example');
    expect(minimal.supportUri, 'https://example.invalid/support');
    expect(minimal.rawBytes, isNotEmpty);

    final full = parseSubscriptionPack(
      _v2ExampleFile('full-features.json').readAsBytesSync(),
    );
    expect(full.id, isNotEmpty);
    expect(full.version, greaterThanOrEqualTo(0));
    expect(full.minEngine, 2);
    expect(full.appCount, 3);
    expect(full.ruleCount, 4);
  });
}
