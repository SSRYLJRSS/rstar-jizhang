// 订阅包导入校验测试（ADR-0082 §5.1）：魔数/UTF-8/字符串感知探针/v1 结构。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';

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
          'emit': <String, dynamic>{'type': 'expense', 'amount': 'amount'},
        },
      ],
    },
  ],
};

List<int> _encode(Map<String, dynamic> pack) => utf8.encode(jsonEncode(pack));

Matcher _throwsCode(String code) =>
    throwsA(isA<AutoSubException>().having((e) => e.code, 'code', code));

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

  test('BOM 去除、合法 HTTPS 字符串里的 // 与 /* 不误判为 JSON5', () {
    final pack = _basePack()
      ..['description'] = 'http://not-a-comment globalGroups'
      ..['updateUrl'] = 'https://example.com/a/*b*/';
    final bytes = <int>[0xef, 0xbb, 0xbf, ..._encode(pack)];
    final parsed = parseSubscriptionPack(bytes);
    expect(parsed.updateUrl, 'https://example.com/a/*b*/');
    expect(parsed.raw['description'], 'http://not-a-comment globalGroups');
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
  });

  test('GKD 探针：globalGroups 或 groups+matches/action（顶层无 schema）', () {
    expect(
      () => parseSubscriptionPack(utf8.encode('{globalGroups: [], rules: []}')),
      _throwsCode('gkd_unsupported'),
    );
    expect(
      () =>
          parseSubscriptionPack(utf8.encode("{'groups': [1], 'matches': [2]}")),
      _throwsCode('gkd_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(
        utf8.encode('{"groups": [], "action": "click", }'),
      ),
      _throwsCode('gkd_unsupported'),
    );
    // 顶层有 schema 时不是 GKD（按 JSON5 处理）。
    expect(
      () => parseSubscriptionPack(
        utf8.encode('{"schema": 1, "globalGroups": [],}'),
      ),
      _throwsCode('json5_unsupported'),
    );
    // 单引号字符串值里出现 globalGroups 不算对象 key。
    expect(
      () => parseSubscriptionPack(
        utf8.encode("{schema: 1, description: 'globalGroups'}"),
      ),
      _throwsCode('json5_unsupported'),
    );
  });

  test('非 GKD JSON5：注释/单引号/无引号键/尾逗号', () {
    expect(
      () => parseSubscriptionPack(utf8.encode('// c\n{"schema":1}')),
      _throwsCode('json5_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('/* c */ {"schema":1}')),
      _throwsCode('json5_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('{"schema":1,}')),
      _throwsCode('json5_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode("{'schema': 1}")),
      _throwsCode('json5_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('{schema: 1}')),
      _throwsCode('json5_unsupported'),
    );
    expect(
      () => parseSubscriptionPack(utf8.encode('{"schema":1, "x": [1,]}')),
      _throwsCode('json5_unsupported'),
    );
  });

  test('v1 顶层与数量校验', () {
    Map<String, dynamic> pack() => _basePack();
    expect(
      () => parseSubscriptionPack(_encode(pack()..['schema'] = 2)),
      _throwsCode('unsupported_schema'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['minEngine'] = 2)),
      _throwsCode('min_engine_too_new'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['id'] = '_bad')),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['name'] = '   ')),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['version'] = -1)),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['apps'] = <Object>[])),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          pack()
            ..['apps'] = List<Object>.generate(
              51,
              (_) => <String, dynamic>{
                'packageNames': <String>['a.b'],
              },
            ),
        ),
      ),
      _throwsCode('too_many_rules'),
    );
    expect(
      () => parseSubscriptionPack(_encode(pack()..['updateUrl'] = 123)),
      _throwsCode('invalid_json'),
    );
    // checkUpdateUrl 跨 host/绝对 URL 在导入校验阶段不拒绝。
    final cross = _basePack()
      ..['checkUpdateUrl'] = 'https://other.example/check.json';
    expect(parseSubscriptionPack(_encode(cross)).checkUpdateUrl, isNotNull);
  });

  test('v1 应用/场景/规则结构校验', () {
    Map<String, dynamic> pack() => _basePack();
    Map<String, dynamic> app(Map<String, dynamic> p) =>
        (p['apps'] as List<dynamic>).first as Map<String, dynamic>;
    Map<String, dynamic> rule(Map<String, dynamic> p) =>
        (app(p)['rules'] as List<dynamic>).first as Map<String, dynamic>;

    expect(
      () => parseSubscriptionPack(
        _encode(
          pack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['.bad'],
              },
            ],
        ),
      ),
      _throwsCode('invalid_json'),
    );
    // 无场景且 rules 为空的 app 合法（Rust 侧同样允许）。
    final noScenes = parseSubscriptionPack(
      _encode(
        pack()
          ..['apps'] = <Map<String, dynamic>>[
            <String, dynamic>{
              'packageNames': <String>['com.a'],
              'rules': <Object>[],
            },
          ],
      ),
    );
    expect(noScenes.ruleCount, 0);
    expect(noScenes.appCount, 1);
    expect(
      () => parseSubscriptionPack(
        _encode(
          pack()
            ..['apps'] = <Map<String, dynamic>>[
              <String, dynamic>{
                'packageNames': <String>['com.a'],
                'scenes': <Map<String, dynamic>>[
                  <String, dynamic>{'id': 's1'},
                  <String, dynamic>{'id': 's1'},
                ],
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
          pack()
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
                    'emit': <String, dynamic>{'type': 'expense', 'amount': 'a'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
    final p = pack();
    final r = rule(p);
    r['when'] = <String, dynamic>{
      'all': <Map<String, dynamic>>[
        <String, dynamic>{'text': 'ok'},
      ],
    };
    expect(
      () => parseSubscriptionPack(
        _encode(
          pack()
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
                    'scene': 's1',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': 'a'},
                  },
                  <String, dynamic>{
                    'id': 'r1',
                    'mode': 'a11y',
                    'scene': 's1',
                    'when': <String, dynamic>{},
                    'emit': <String, dynamic>{'type': 'expense', 'amount': 'a'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_json'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          pack()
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
                    'emit': <String, dynamic>{'type': 'expense', 'amount': 'a'},
                  },
                ],
              },
            ],
        ),
      ),
      _throwsCode('invalid_scene'),
    );
  });

  test('未实现特性以 unsupported_rule_feature 拒绝整包', () {
    Map<String, dynamic> packWith(
      void Function(Map<String, dynamic> rule) edit,
    ) {
      final p = _basePack();
      final app = (p['apps'] as List<dynamic>).first as Map<String, dynamic>;
      final rule =
          (app['rules'] as List<dynamic>).first as Map<String, dynamic>;
      edit(rule);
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
      _throwsCode('unsupported_rule_feature'),
    );
    expect(
      () => parseSubscriptionPack(
        _encode(
          packWith((r) {
            r['emit'] = <String, dynamic>{
              'type': 'expense',
              'amount': 'a',
              'x': 'y',
            };
          }),
        ),
      ),
      _throwsCode('unsupported_rule_feature'),
    );
  });

  test('内置 scene_id 可被订阅规则引用，未被引用场景通过校验', () {
    final p = _basePack();
    final app = (p['apps'] as List<dynamic>).first as Map<String, dynamic>;
    app['scenes'] = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'wechat.pay_success', 'name': '覆盖名'},
      <String, dynamic>{'id': 'unused.scene', 'name': 'Unused'},
    ];
    final rule = (app['rules'] as List<dynamic>).first as Map<String, dynamic>;
    rule['scene'] = 'wechat.pay_success';
    final parsed = parseSubscriptionPack(_encode(p));
    expect(parsed.ruleCount, 1);
  });

  test('重复标量数字与合法非 ASCII 名称', () {
    // 非 ASCII 名称原样保留（校验不做中文限制）。
    final p = _basePack()..['name'] = '我的规则包';
    expect(parseSubscriptionPack(_encode(p)).name, '我的规则包');
    // 非 Uint8List 输入同样工作。
    final bytes = Uint8List.fromList(_encode(p));
    expect(parseSubscriptionPack(bytes).id, 'example.pack');
  });
}
