import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/auto_rules_fakes.dart';

List<int> _wrapper(Map<String, Object?> pack) =>
    utf8.encode(jsonEncode(<String, Object?>{'pack': pack}));

void main() {
  test('SubscriptionPackMeta.appNamesByIndex 六态解析', () {
    final valid = packMetaFromWrapperBytes(
      _wrapper(<String, Object?>{
        'name': 'Fallback name',
        'apps': <Object?>[
          <String, Object?>{'name': '  First  '},
          <String, Object?>{'name': ''},
          <String, Object?>{'name': 42},
          'not-a-map',
          <String, Object?>{},
          <String, Object?>{'name': 'Sixth'},
        ],
      }),
    );
    expect(valid.appNamesByIndex, <String?>[
      'First',
      null,
      null,
      null,
      null,
      'Sixth',
    ]);
    expect(() => valid.appNamesByIndex.add('x'), throwsUnsupportedError);

    final missing = packMetaFromWrapperBytes(
      _wrapper(<String, Object?>{'name': 'No apps'}),
    );
    expect(missing.appNamesByIndex, isEmpty);

    final nonList = packMetaFromWrapperBytes(
      _wrapper(<String, Object?>{'name': 'Bad apps', 'apps': 'not-a-list'}),
    );
    expect(nonList.appNamesByIndex, isEmpty);

    final nullEntries = packMetaFromWrapperBytes(
      _wrapper(<String, Object?>{
        'name': 'Bad entries',
        'apps': <Object?>[
          null,
          1,
          <String, Object?>{'name': '  '},
        ],
      }),
    );
    expect(nullEntries.appNamesByIndex, <String?>[null, null, null]);
    expect(nullEntries.appNamesByIndex, isNot(contains('Bad entries')));

    expect(
      packMetaFromWrapperBytes(utf8.encode('{bad json')).appNamesByIndex,
      isEmpty,
    );
    expect(
      packMetaFromWrapperBytes(
        utf8.encode(jsonEncode(<String, Object?>{'notPack': true})),
      ).appNamesByIndex,
      isEmpty,
    );
  });

  test('installedVersionAvailableForApp 透传 singlePackageVersionKnown', () {
    final constrained = ruleAppDto(
      key: 'sub:p:0',
      packages: const <String>['com.example.app'],
      overrideKeys: const <String>['com.example.app'],
      hasVersionConstraints: true,
      builtin: false,
      subscriptionId: 'p',
      scenes: <RuleSceneDto>[
        sceneDto(
          id: 'pay',
          versions: <RuleVersionDto>[
            versionDto(
              kind: 'names',
              namesAny: const <String>['8.0.5'],
              summaryKey: 'ruleVersionNames',
            ),
          ],
        ),
      ],
    );

    expect(
      installedVersionAvailableForApp(
        constrained,
        installed: false,
        versionName: '9.0.0',
        versionCode: 90000,
      ),
      isNull,
    );
    expect(
      installedVersionAvailableForApp(
        constrained,
        installed: true,
        versionName: '9.0.0',
        versionCode: 90000,
        singlePackageVersionKnown: false,
      ),
      isNull,
    );
    expect(
      installedVersionAvailableForApp(
        constrained,
        installed: true,
        versionName: '9.0.0',
        versionCode: 90000,
      ),
      isFalse,
    );
    expect(
      installedVersionAvailableForApp(
        constrained,
        installed: true,
        versionName: '8.0.5',
        versionCode: 80005,
      ),
      isTrue,
    );
    expect(
      installedVersionAvailableForApp(
        constrained,
        installed: true,
        versionName: '9.0.0',
        versionCode: 90000,
        singlePackageVersionKnown: true,
      ),
      isFalse,
    );
  });
}
