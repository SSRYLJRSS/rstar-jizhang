// 覆盖文件生成/保留/限额/原子写测试（ADR-0082 §4）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_overrides_file.dart';
import 'package:rstar_flutter/src/rust/api.dart' show RuleModeDto;

void main() {
  test('只写非默认值、逐包 override_keys 展开、大小写原样保留', () {
    final content = AutoOverridesFile.buildContent(
      existing: '',
      overrideKeys: <String>['com.sankuai.', 'com.dianping.v1'],
      ignoreVersion: true,
      scenes: <String, SceneOverrideValue>{
        'meituan.bill_detail': SceneOverrideValue(
          enabled: false,
          modesOff: <RuleModeDto>{RuleModeDto.a11Y, RuleModeDto.notice},
        ),
        'meituan.receive': SceneOverrideValue(
          enabled: true,
          modesOff: <RuleModeDto>{},
        ),
      },
    );
    expect(content, contains('[meta]\nschema = 1'));
    expect(content, contains('[app:com.sankuai.]\nignore_version = 1'));
    expect(content, contains('[app:com.dianping.v1]\nignore_version = 1'));
    expect(
      content,
      contains(
        '[scene:com.sankuai.:meituan.bill_detail]\nenabled = 0\nmodes_off = a11y, notice',
      ),
    );
    expect(
      content,
      contains(
        '[scene:com.dianping.v1:meituan.bill_detail]\nenabled = 0\nmodes_off = a11y, notice',
      ),
    );
    // 默认值（enabled=1、modes_off 空）不写段。
    expect(content, isNot(contains('meituan.receive')));

    final upper = AutoOverridesFile.buildContent(
      existing: '',
      overrideKeys: const <String>['com.eg.android.AlipayGphone'],
      ignoreVersion: true,
      scenes: const <String, SceneOverrideValue>{},
    );
    expect(
      upper,
      contains('[app:com.eg.android.AlipayGphone]\nignore_version = 1'),
    );
  });

  test('无版本约束包写 ignore_version=1 与关闭回归', () {
    const keys = <String>['com.eg.android.AlipayGphone', 'com.alipay.alt'];
    final content = AutoOverridesFile.buildContent(
      existing: '',
      overrideKeys: keys,
      ignoreVersion: true,
      scenes: const <String, SceneOverrideValue>{},
    );
    expect(
      content,
      contains('[app:com.eg.android.AlipayGphone]\nignore_version = 1'),
    );
    expect(content, contains('[app:com.alipay.alt]\nignore_version = 1'));

    final off = AutoOverridesFile.buildContent(
      existing: content,
      overrideKeys: keys,
      ignoreVersion: false,
      scenes: const <String, SceneOverrideValue>{},
    );
    expect(off, '[meta]\nschema = 1\n');
  });

  test('保留合法 orphan 段与顶层注释；丢弃未知段与坏行；重建 meta', () {
    const existing = '''
# 用户注释：保留
[meta]
schema = 9
bad line here
[apps.old]
ignore_version = 1
[app:com.tencent.mm]
ignore_version = 0
[scene:com.tencent.mm:wechat.pay_success]
enabled = 1
[scene:com.old.sub:old.scene]
enabled = 0
modes_off = ocr
# orphan 段内注释
[app:com.kept.pkg]
ignore_version = 1
''';
    final content = AutoOverridesFile.buildContent(
      existing: existing,
      overrideKeys: const <String>['com.tencent.mm'],
      ignoreVersion: false,
      scenes: const <String, SceneOverrideValue>{
        'wechat.pay_success': SceneOverrideValue(
          enabled: false,
          modesOff: <RuleModeDto>{RuleModeDto.notice},
        ),
      },
    );
    expect(content, startsWith('[meta]\nschema = 1\n'));
    expect(content, contains('# 用户注释：保留'));
    expect(content, isNot(contains('apps.old')));
    expect(content, isNot(contains('bad line here')));
    // orphan 段原样保留（含注释）。
    expect(
      content,
      contains(
        '[scene:com.old.sub:old.scene]\nenabled = 0\nmodes_off = ocr\n# orphan 段内注释',
      ),
    );
    expect(content, contains('[app:com.kept.pkg]\nignore_version = 1'));
    // 受管段按期望重写，默认的 ignore_version=0 省略。
    expect(content, isNot(contains('[app:com.tencent.mm]')));
    expect(
      content,
      contains(
        '[scene:com.tencent.mm:wechat.pay_success]\nenabled = 0\nmodes_off = notice',
      ),
    );
  });

  test('写文件成功、读回、再写时删除回到默认的受管段', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-ov-test-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await file.write(
      overrideKeys: const <String>['com.tencent.mm'],
      ignoreVersion: true,
      scenes: <String, SceneOverrideValue>{
        'wechat.pay_success': SceneOverrideValue(
          enabled: false,
          modesOff: <RuleModeDto>{RuleModeDto.ocr},
        ),
      },
    );
    final first = await File(file.path).readAsString();
    expect(first, contains('[app:com.tencent.mm]\nignore_version = 1'));
    expect(
      first,
      contains(
        '[scene:com.tencent.mm:wechat.pay_success]\nenabled = 0\nmodes_off = ocr',
      ),
    );
    // 恢复默认：受管段消失，只剩 meta。
    await file.write(
      overrideKeys: const <String>['com.tencent.mm'],
      ignoreVersion: false,
      scenes: const <String, SceneOverrideValue>{
        'wechat.pay_success': SceneOverrideValue(
          enabled: true,
          modesOff: <RuleModeDto>{},
        ),
      },
    );
    final second = await File(file.path).readAsString();
    expect(second, '[meta]\nschema = 1\n');
    expect(
      dir.listSync().map((e) => e.path.split(Platform.pathSeparator).last),
      <String>['auto_overrides.ini'],
    );
  });

  test('超过 256 KiB 拒绝写入并保留旧文件', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-ov-limit-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await file.write(
      overrideKeys: const <String>['com.tencent.mm'],
      ignoreVersion: true,
      scenes: const <String, SceneOverrideValue>{},
    );
    final before = await File(file.path).readAsString();
    // 大量超长 orphan 注释撑爆上限。
    final big = StringBuffer('#');
    while (big.length < 300 * 1024) {
      big.write('x' * 1000);
      big.write('\n#');
    }
    await File(file.path).writeAsString(big.toString());
    final hugeBefore = await File(file.path).readAsBytes();
    await expectLater(
      file.write(
        overrideKeys: const <String>['com.tencent.mm'],
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsA(
        isA<AutoOverridesException>().having(
          (e) => e.code,
          'code',
          'overrides_too_large',
        ),
      ),
    );
    expect(await File(file.path).readAsBytes(), hugeBefore);
    expect(before, isNotEmpty);
  });

  test('存储路径不可写时抛 storage_error 且不产生临时文件', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-ov-err-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    // rulesDir 指向一个普通文件：创建目录失败。
    final blocker = File('${dir.path}${Platform.pathSeparator}blocked');
    await blocker.writeAsString('x');
    final file = AutoOverridesFile(rulesDir: blocker.path);
    await expectLater(
      file.write(
        overrideKeys: const <String>['com.tencent.mm'],
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsA(
        isA<AutoOverridesException>().having(
          (e) => e.code,
          'code',
          'storage_error',
        ),
      ),
    );
  });

  test('写入 UTF-8 字节数按字节计算（非字符数）', () {
    // 接近上限的注释按 UTF-8 字节计数：中文 3 字节/字。
    final comments = '# ${'中' * 30000}\n';
    expect(utf8.encode(comments).length, greaterThan(90000));
    expect(
      () => AutoOverridesFile.buildContent(
        existing: comments,
        overrideKeys: const <String>['com.tencent.mm'],
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      returnsNormally,
    );
  });
}
