// `.rstar` v5 选域恢复流程（ADR-0112）：选域弹窗、迁移确认、缺图二次确认/
// `photo_missing` 重试不删票、终态清理、刷新矩阵与 ledger 提交后 rebase 明细 only。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/rstar_restore_flow.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

import 'support/network_gate_test_support.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

const AppInfo _appInfo = AppInfo(
  bookId: 1,
  bookName: 'Test',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

RstarRestorePreviewDto _v5Preview({
  String ticket = 'v5-ticket',
  List<RstarBackupDomain> domains = const <RstarBackupDomain>[
    RstarBackupDomain.ledger,
    RstarBackupDomain.settings,
    RstarBackupDomain.rules,
    RstarBackupDomain.photos,
  ],
  RstarBackupPhotosMode photosMode = RstarBackupPhotosMode.embedded,
  bool migrationRequired = false,
  MigrationPreviewDto? migrationPreview,
  String? confirmToken,
  String? externalStagingDir,
  bool externalPhotoManifestRequired = false,
}) => RstarRestorePreviewDto(
  ticket: ticket,
  sourceDigest: 'a' * 64,
  createdMs: 0,
  schemaVersion: 12,
  detailCount: 1,
  amountSumCents: 100,
  photoCount: 2,
  bookCount: 1,
  currentBookId: 1,
  targetExists: true,
  targetDetailCount: 1,
  targetBookCount: 1,
  warnings: const <String>[],
  encrypted: false,
  migrationRequired: migrationRequired,
  migrationPreview: migrationPreview,
  confirmToken: confirmToken,
  targetDigest: 'b' * 64,
  formatVersion: 5,
  rulesInBackup: domains.contains(RstarBackupDomain.rules),
  ruleOverridePresent: true,
  ruleSubscriptionCount: 1,
  rulesRestoreMode: RstarRulesRestoreMode.replace,
  domains: domains,
  photosMode: photosMode,
  photoScope: photosMode == RstarBackupPhotosMode.embedded
      ? RstarPhotoScope.detailsAndAvatars
      : RstarPhotoScope.detailsOnly,
  photoManifestVersion: photosMode == RstarBackupPhotosMode.externalSync
      ? 3
      : 0,
  photoKeySetSha256: 'c' * 64,
  deviceName: null,
  installId: null,
  externalStagingDir: externalStagingDir,
  domainSelectionSupported: true,
  externalPhotoManifestRequired: externalPhotoManifestRequired,
);

MigrationPreviewDto _migrationPreview({String token = 'confirm-token'}) =>
    MigrationPreviewDto(
      sourceSchemaVersion: 11,
      sourceDigest: 'src-digest',
      previewDigest: 'preview-digest',
      confirmToken: token,
      deletedDetails: const <DeletedDetailDto>[],
      deletedLiveCount: 0,
      deletedRecycleCount: 0,
      remainingDetailsCount: 2,
      remainingAmountSum: 200,
      sourceDetailsCount: 2,
      sourceAmountSum: 200,
      tagsRemovedCount: 1,
      shopsRemovedCount: 0,
      tagGroupsRemovedCount: 0,
      shopGroupsRemovedCount: 0,
      detailTagsRemovedCount: 0,
      detailsWithShopClearedCount: 0,
      budgetItemsCleaned: const <String>[],
      savedFiltersCleanedCount: 0,
      templatesCleanedCount: 0,
      autoMapsRemovedCount: 0,
      loanCounterpartiesNormalizedCount: 0,
      loanCounterpartiesClearedCount: 0,
      singleDefaultNormalizedCount: 0,
      comboGroupsSplitClearedCount: 0,
      deletedWithPhotosCount: 0,
      comboSplitDetails: const <ComboSplitDetailDto>[],
      cleanupItems: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          names: <String>[],
        ),
      ],
      hasChanges: true,
      announcementRequired: true,
    );

class _FlowApi implements RustLibApi {
  _FlowApi(this.preview);

  RstarRestorePreviewDto preview;
  final Map<String, String> configs = <String, String>{};
  final List<String> configReads = <String>[];
  final List<String> configWrites = <String>[];
  final List<
    ({List<RstarBackupDomain> domains, bool allowMissing, String? confirmToken})
  >
  commits =
      <
        ({
          List<RstarBackupDomain> domains,
          bool allowMissing,
          String? confirmToken,
        })
      >[];
  final List<String> confirmedTokens = <String>[];
  int inspectCalls = 0;
  int cancelCalls = 0;
  int openDbCalls = 0;
  int scanCalls = 0;
  int externalKeyCalls = 0;
  int invalidateCalls = 0;
  int reloadSubscriptionsCalls = 0;
  List<String> externalKeys = const <String>[];
  List<PhotoRefDto> scanPhotos = const <PhotoRefDto>[];
  Future<RstarV5RestoreCommitDto> Function(
    int attempt,
    List<RstarBackupDomain> domains,
    bool allowMissing,
    String? confirmToken,
  )?
  onCommit;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configReads.add(key);
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configWrites.add(key);
      configs[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    if (name == #crateApiInspectRstarBackup) {
      inspectCalls++;
      return Future<RstarRestorePreviewDto>.value(preview);
    }
    if (name == #crateApiConfirmRstarRestore) {
      confirmedTokens.add(invocation.namedArguments[#confirmToken] as String);
      return Future<void>.value();
    }
    if (name == #crateApiCancelRstarRestore) {
      cancelCalls++;
      return Future<void>.value();
    }
    if (name == #crateApiRstarExternalPhotoKeys) {
      externalKeyCalls++;
      return Future<List<String>>.value(externalKeys);
    }
    if (name == #crateApiCommitRstarRestoreSelected) {
      final domains = (invocation.namedArguments[#domains] as List)
          .cast<RstarBackupDomain>();
      final allowMissing =
          invocation.namedArguments[#allowMissingPhotos] as bool;
      final confirmToken = invocation.namedArguments[#confirmToken] as String?;
      commits.add((
        domains: domains,
        allowMissing: allowMissing,
        confirmToken: confirmToken,
      ));
      final handler = onCommit;
      if (handler != null) {
        return handler(commits.length, domains, allowMissing, confirmToken);
      }
      return Future<RstarV5RestoreCommitDto>.value(
        RstarV5RestoreCommitDto(
          appInfo: _appInfo,
          epoch: 7,
          atMs: 1000,
          photosGeneration: 'gen-1',
          missingPhotoKeys: const <String>[],
          selectedDomains: domains,
        ),
      );
    }
    if (name == #crateApiPhotoSnapshotScan) {
      scanCalls++;
      return Future<PhotoScanDto>.value(
        PhotoScanDto(
          photos: scanPhotos,
          legacyAbsolute: const <String>[],
          keySetSha256: 'scan-keys',
          generation: 'gen-1',
        ),
      );
    }
    if (name == #crateApiOpenDb) {
      openDbCalls++;
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiInvalidateRuleCaches) {
      invalidateCalls++;
      return Future<RuleCatalogDto>.value(
        const RuleCatalogDto(
          schemaVersion: 1,
          apps: <RuleAppDto>[],
          overrides: OverridesStatusDto(loaded: true),
        ),
      );
    }
    if (name == #crateApiReloadSubscriptions) {
      reloadSubscriptionsCalls++;
      return Future<SubscriptionsReloadDto>.value(
        SubscriptionsReloadDto(
          snapshotVersion: BigInt.one,
          packCount: 0,
          watch: const <String>[],
          notice: const <String>[],
          ocr: const <String>[],
          warnings: const <String>[],
        ),
      );
    }
    return super.noSuchMethod(invocation);
  }
}

class _FlowHost extends StatefulWidget {
  const _FlowHost({
    required this.path,
    required this.name,
    this.attach,
    this.afterCommit,
  });

  final String path;
  final String name;
  final RstarExternalAttachCallback? attach;
  final Future<void> Function()? afterCommit;

  @override
  State<_FlowHost> createState() => _FlowHostState();
}

class _FlowHostState extends State<_FlowHost> {
  RstarRestoreOutcome? outcome;
  bool running = false;

  Future<void> _run() async {
    setState(() => running = true);
    final out = await commitRstarRestoreFromPath(
      context: context,
      path: widget.path,
      name: widget.name,
      encryptedHint: false,
      afterCommit: widget.afterCommit,
      attachExternalPhotos: widget.attach,
    );
    if (mounted) {
      setState(() {
        outcome = out;
        running = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: FilledButton(
        key: const Key('run-flow'),
        onPressed: running ? null : _run,
        child: const Text('RUN'),
      ),
    ),
  );
}

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

Future<void> _drive(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 60 && !done(); i++) {
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  const zh = RstarStringsZh();

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-v5-flow-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, (call) async {
          switch (call.method) {
            case 'getTemporaryDirectory':
            case 'getExternalStorageDirectory':
            case 'getApplicationSupportDirectory':
              return root.path;
          }
          return null;
        });
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() async {
    useNetworkGateForTest();
    NetworkGate.instance.configureForTest(
      readConfig: (_) async => '1',
      writeConfig: (_, _) async {},
    );
    RecoveryCoordinator.instance.resetForTest();
    for (final entry in root.listSync()) {
      try {
        entry.deleteSync(recursive: true);
      } catch (_) {}
    }
    resetInflightForTest();
  });

  tearDown(() {
    resetInflightForTest();
    RustLib.dispose();
  });

  Future<_FlowHostState> startHost(
    WidgetTester tester, {
    RstarExternalAttachCallback? attach,
    Future<void> Function()? afterCommit,
  }) async {
    await tester.pumpWidget(
      _app(
        _FlowHost(
          path: '${root.path}/backup.rstar',
          name: 'rstar-20260101-000000.rstar',
          attach: attach,
          afterCommit: afterCommit,
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('run-flow')));
    await _drive(
      tester,
      () =>
          find.text(zh.rstarSelectDomainsTitle).evaluate().isNotEmpty ||
          tester.state<_FlowHostState>(find.byType(_FlowHost)).outcome != null,
    );
    return tester.state<_FlowHostState>(find.byType(_FlowHost));
  }

  Future<void> tapDomain(WidgetTester tester, RstarBackupDomain domain) async {
    final finder = find.byKey(Key('rstar-domain-${domain.name}'));
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> confirmDomains(WidgetTester tester) async {
    await tester.tap(
      find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(FilledButton),
          )
          .last,
    );
    await tester.pump();
  }

  Future<void> waitOutcome(WidgetTester tester, _FlowHostState state) async {
    await _drive(tester, () => state.outcome != null);
  }

  testWidgets('选域取消：取消票据、不提交、不触发刷新', (tester) async {
    final api = _FlowApi(_v5Preview());
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    expect(find.text(zh.rstarSelectDomainsTitle), findsOneWidget);
    expect(find.byKey(const Key('rstar-domain-ledger')), findsOneWidget);
    expect(find.byKey(const Key('rstar-domain-settings')), findsOneWidget);
    expect(find.byKey(const Key('rstar-domain-rules')), findsOneWidget);
    expect(find.byKey(const Key('rstar-domain-photos')), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pump();
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isFalse);
    expect(api.cancelCalls, 1);
    expect(api.commits, isEmpty);
    expect(api.openDbCalls, 0);
  });

  testWidgets('四域依赖：取消账本同步取消并禁用照片；外部照片配对提示可见', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        photosMode: RstarBackupPhotosMode.externalSync,
        externalStagingDir: '${root.path}/staging',
        externalPhotoManifestRequired: true,
      ),
    );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    expect(find.text(zh.rstarPhotoExternalPairHint), findsOneWidget);
    CheckboxListTile tile(String name) =>
        tester.widget<CheckboxListTile>(find.byKey(Key('rstar-domain-$name')));
    expect(tile('ledger').value, isTrue);
    expect(tile('photos').value, isTrue);
    expect(tile('photos').onChanged, isNotNull);

    // 取消账本 → 照片自动取消且被禁用。
    await tapDomain(tester, RstarBackupDomain.ledger);
    expect(tile('ledger').value, isFalse);
    expect(tile('photos').value, isFalse);
    expect(tile('photos').onChanged, isNull);

    // 重新勾选账本：照片不会静默恢复；可再手动勾选。
    await tapDomain(tester, RstarBackupDomain.ledger);
    expect(tile('ledger').value, isTrue);
    expect(tile('photos').value, isFalse);
    expect(tile('photos').onChanged, isNotNull);
    await tapDomain(tester, RstarBackupDomain.photos);
    expect(tile('photos').value, isTrue);
    expect(tile('ledger').value, isTrue);

    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pump();
    await waitOutcome(tester, state);
    expect(api.cancelCalls, 1);
  });

  testWidgets('仅 Settings：无迁移确认、不 ensureDb/不扫照片/不 reload 规则/主题 reload', (
    tester,
  ) async {
    final api = _FlowApi(
      _v5Preview(
        migrationRequired: true,
        migrationPreview: _migrationPreview(),
        confirmToken: 'confirm-token',
      ),
    );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await tapDomain(tester, RstarBackupDomain.ledger);
    await tapDomain(tester, RstarBackupDomain.rules);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isTrue);
    expect(api.commits, hasLength(1));
    expect(api.commits.single.domains, <RstarBackupDomain>[
      RstarBackupDomain.settings,
    ]);
    expect(api.commits.single.confirmToken, isNull);
    expect(api.confirmedTokens, isEmpty);
    expect(api.scanCalls, 0);
    expect(api.externalKeyCalls, 0);
    expect(api.invalidateCalls, 0);
    expect(api.reloadSubscriptionsCalls, 0);
    expect(api.configReads, contains(ThemeController.keyThemeMode));
    expect(api.cancelCalls, 0);
    expect(
      PhotoSyncStore.forSupportDir(Directory(root.path)).indexFile.existsSync(),
      isFalse,
    );
  });

  testWidgets('仅 Rules：失效缓存 + reload_subscriptions，不重载主题/不 ensureDb', (
    tester,
  ) async {
    final api = _FlowApi(
      _v5Preview(
        migrationRequired: true,
        migrationPreview: _migrationPreview(),
        confirmToken: 'confirm-token',
      ),
    );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await tapDomain(tester, RstarBackupDomain.ledger);
    await tapDomain(tester, RstarBackupDomain.settings);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isTrue);
    expect(api.commits.single.domains, <RstarBackupDomain>[
      RstarBackupDomain.rules,
    ]);
    expect(api.commits.single.confirmToken, isNull);
    expect(api.confirmedTokens, isEmpty);
    expect(api.invalidateCalls, 1);
    expect(api.reloadSubscriptionsCalls, 1);
    expect(api.configReads, isNot(contains(ThemeController.keyThemeMode)));
    expect(api.openDbCalls, 0);
    expect(api.scanCalls, 0);
    expect(api.externalKeyCalls, 0);
  });

  testWidgets('Settings+Rules：两者都刷新、无迁移确认、不 ensureDb/不 rebase', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        migrationRequired: true,
        migrationPreview: _migrationPreview(),
        confirmToken: 'confirm-token',
      ),
    );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await tapDomain(tester, RstarBackupDomain.ledger);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isTrue);
    expect(api.commits.single.domains, <RstarBackupDomain>[
      RstarBackupDomain.settings,
      RstarBackupDomain.rules,
    ]);
    expect(api.commits.single.confirmToken, isNull);
    expect(api.confirmedTokens, isEmpty);
    expect(api.configReads, contains(ThemeController.keyThemeMode));
    expect(api.invalidateCalls, 1);
    expect(api.reloadSubscriptionsCalls, 1);
    expect(api.scanCalls, 0);
    expect(
      PhotoSyncStore.forSupportDir(Directory(root.path)).indexFile.existsSync(),
      isFalse,
    );
  });

  testWidgets('含 Ledger 且 migration_required：确认弹窗带 token 提交', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        domains: const <RstarBackupDomain>[
          RstarBackupDomain.ledger,
          RstarBackupDomain.rules,
        ],
        migrationRequired: true,
        migrationPreview: _migrationPreview(token: 'confirm-token'),
        confirmToken: 'confirm-token',
      ),
    );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await confirmDomains(tester);
    await _drive(
      tester,
      () => find.text(zh.migrationV12Title).evaluate().isNotEmpty,
    );
    expect(find.text(zh.migrationV12Title), findsOneWidget);
    expect(api.commits, isEmpty);

    await tester.tap(find.text(zh.migrationV12Confirm));
    await _drive(tester, () => state.outcome != null);

    expect(api.confirmedTokens, <String>['confirm-token']);
    expect(api.commits.single.domains, <RstarBackupDomain>[
      RstarBackupDomain.ledger,
      RstarBackupDomain.rules,
    ]);
    expect(api.commits.single.confirmToken, 'confirm-token');
    expect(api.openDbCalls, 1);
    expect(api.invalidateCalls, 1);
    expect(api.reloadSubscriptionsCalls, 1);
    expect(state.outcome!.committed, isTrue);
  });

  testWidgets('含 Ledger 迁移确认取消：取消票据、不提交', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        domains: const <RstarBackupDomain>[RstarBackupDomain.ledger],
        migrationRequired: true,
        migrationPreview: _migrationPreview(),
        confirmToken: 'confirm-token',
      ),
    );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await confirmDomains(tester);
    await _drive(
      tester,
      () => find.text(zh.migrationV12Title).evaluate().isNotEmpty,
    );
    await tester.tap(find.text(zh.migrationV12Exit));
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isFalse);
    expect(api.commits, isEmpty);
    expect(api.confirmedTokens, isEmpty);
    expect(api.cancelCalls, 1);
  });

  testWidgets(
    'ledger-only embedded 提交后 rebase 明细 only、generation/epoch 与首轮不删',
    (tester) async {
      final api =
          _FlowApi(
              _v5Preview(
                domains: const <RstarBackupDomain>[RstarBackupDomain.ledger],
              ),
            )
            ..scanPhotos = const <PhotoRefDto>[
              PhotoRefDto(
                key: 'book_1/detail.jpg',
                refCount: 2,
                path: '',
                sha256: '',
                size: 10,
                mtimeMs: 0,
                missing: false,
              ),
            ]
            ..configs['network_enabled'] = '1';
      RustLib.initMock(api: api);
      var afterCommitCalls = 0;
      final state = await startHost(
        tester,
        afterCommit: () async => afterCommitCalls++,
      );
      await confirmDomains(tester);
      await waitOutcome(tester, state);

      expect(state.outcome!.committed, isTrue);
      expect(afterCommitCalls, 1);
      expect(api.commits.single.domains, <RstarBackupDomain>[
        RstarBackupDomain.ledger,
      ]);
      expect(api.openDbCalls, 1);
      expect(api.scanCalls, 1);
      // ledger 但未选 rules：不 reload 规则；未选 settings：不重载主题。
      expect(api.invalidateCalls, 0);
      expect(api.reloadSubscriptionsCalls, 0);
      expect(api.configReads, isNot(contains(ThemeController.keyThemeMode)));

      final index = await tester.runAsync(
        () => PhotoSyncStore.forSupportDir(Directory(root.path)).loadIndex(),
      );
      expect(index, isNotNull);
      expect(index!.dbEpoch, 7);
      expect(index.generation, 'gen-1');
      expect(index.suppressDeletes, isTrue);
      expect(index.deletesAllowedThisRound(), isFalse);
      expect(index.photos.keys, contains('book_1/detail.jpg'));
      expect(index.photos.keys.any((k) => k.contains('member')), isFalse);
    },
  );

  testWidgets('ledger-only 当前代缺图 photo_missing：不删票、确认后 allow_missing 重试成功', (
    tester,
  ) async {
    final api = _FlowApi(
      _v5Preview(
        domains: const <RstarBackupDomain>[
          RstarBackupDomain.ledger,
          RstarBackupDomain.photos,
        ],
      ),
    );
    api.onCommit = (attempt, domains, allowMissing, confirmToken) async {
      if (attempt == 1) {
        throw const BridgeError(
          message: 'photo_missing: 缺少引用照片; missing_photo_keys=book_1/a.jpg,book_1/b%3Bc%25d',
        );
      }
      return RstarV5RestoreCommitDto(
        appInfo: _appInfo,
        epoch: 7,
        atMs: 1000,
        photosGeneration: 'gen-1',
        missingPhotoKeys: const <String>['book_1/a.jpg', 'book_1/b;c%d'],
        selectedDomains: domains,
      );
    };
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    // 取消选 Photos，仅恢复 Ledger。
    await tapDomain(tester, RstarBackupDomain.photos);
    await confirmDomains(tester);

    await _drive(
      tester,
      () => find.text(zh.rstarPhotoMissingTitle).evaluate().isNotEmpty,
    );
    expect(find.textContaining('book_1/a.jpg'), findsWidgets);
    expect(api.cancelCalls, 0);
    expect(api.commits, hasLength(1));
    expect(api.commits.first.allowMissing, isFalse);

    await tester.tap(find.text(zh.rstarPhotoMissingAllow));
    await _drive(tester, () => state.outcome != null);

    expect(api.cancelCalls, 0);
    expect(api.commits, hasLength(2));
    expect(api.commits.last.allowMissing, isTrue);
    expect(api.commits.last.domains, <RstarBackupDomain>[
      RstarBackupDomain.ledger,
    ]);
    expect(state.outcome!.committed, isTrue);
    expect(state.outcome!.missingPhotoKeys, <String>[
      'book_1/a.jpg',
      'book_1/b;c%d',
    ]);
  });

  testWidgets('ledger-only photo_missing 可改选 Photos 重试且不删票', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        domains: const <RstarBackupDomain>[
          RstarBackupDomain.ledger,
          RstarBackupDomain.photos,
        ],
      ),
    );
    api.onCommit = (attempt, domains, allowMissing, confirmToken) async {
      if (attempt == 1) {
        throw const BridgeError(
          message: 'photo_missing: missing_photo_keys=book_1/missing.jpg',
        );
      }
      return RstarV5RestoreCommitDto(
        appInfo: _appInfo,
        epoch: 7,
        atMs: 1000,
        photosGeneration: 'gen-1',
        missingPhotoKeys: const <String>[],
        selectedDomains: domains,
      );
    };
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await tapDomain(tester, RstarBackupDomain.photos);
    await confirmDomains(tester);
    await _drive(
      tester,
      () => find.text(zh.rstarPhotoMissingTitle).evaluate().isNotEmpty,
    );
    expect(find.text(zh.rstarPhotoMissingSelectPhotos), findsOneWidget);
    await tester.tap(find.text(zh.rstarPhotoMissingSelectPhotos));
    await _drive(tester, () => state.outcome != null);

    expect(api.cancelCalls, 0);
    expect(api.commits, hasLength(2));
    expect(api.commits.last.domains, <RstarBackupDomain>[
      RstarBackupDomain.ledger,
      RstarBackupDomain.photos,
    ]);
    expect(api.commits.last.allowMissing, isFalse);
    expect(state.outcome!.committed, isTrue);
  });

  testWidgets('终态失败 invalid_domain_selection：清理票据并映射本地化错误', (tester) async {
    final api = _FlowApi(_v5Preview());
    api.onCommit = (attempt, domains, allowMissing, confirmToken) =>
        Future<RstarV5RestoreCommitDto>.error(
          const BridgeError(message: 'invalid_domain_selection: 非法选域'),
        );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isFalse);
    expect(state.outcome!.error, zh.backupErrorInvalidDomainSelection);
    expect(api.cancelCalls, 1);
    expect(api.openDbCalls, 0);
  });

  testWidgets('终态失败 invalid_manifest：清理票据并映射本地化错误', (tester) async {
    final api = _FlowApi(_v5Preview());
    api.onCommit = (attempt, domains, allowMissing, confirmToken) =>
        Future<RstarV5RestoreCommitDto>.error(
          const BridgeError(message: 'invalid_manifest: 包内清单不合法'),
        );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isFalse);
    expect(state.outcome!.error, zh.backupErrorInvalidManifest);
    expect(api.cancelCalls, 1);
    expect(api.openDbCalls, 0);
  });

  testWidgets('attach 校验失败 invalid_photo_manifest：保留票据不取消', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        photosMode: RstarBackupPhotosMode.externalSync,
        externalStagingDir: '${root.path}/staging',
        externalPhotoManifestRequired: true,
      ),
    );
    RustLib.initMock(api: api);
    final attachCalls = <bool>[];
    final state = await startHost(
      tester,
      attach:
          ({
            required ticket,
            required preview,
            required allowMissingPhotos,
          }) async {
            attachCalls.add(allowMissingPhotos);
            throw const BridgeError(message: 'invalid_photo_manifest: 清单畸形');
          },
    );
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(attachCalls, <bool>[false]);
    expect(api.commits, isEmpty);
    expect(api.cancelCalls, 0);
    expect(state.outcome!.committed, isFalse);
    expect(state.outcome!.error, zh.backupErrorInvalidPhotoManifest);
  });

  testWidgets('settings_restore_no_target：保留票据并映射本地化错误', (tester) async {
    final api = _FlowApi(_v5Preview());
    api.onCommit = (attempt, domains, allowMissing, confirmToken) =>
        Future<RstarV5RestoreCommitDto>.error(
          const BridgeError(message: 'settings_restore_no_target: 目标库缺失'),
        );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isFalse);
    expect(state.outcome!.error, zh.backupErrorSettingsRestoreNoTarget);
    expect(api.cancelCalls, 0);
    expect(api.openDbCalls, 0);
  });

  testWidgets('retryable rollback_incomplete：保留票据不取消并映射阻断文案', (tester) async {
    final api = _FlowApi(_v5Preview());
    api.onCommit = (attempt, domains, allowMissing, confirmToken) =>
        Future<RstarV5RestoreCommitDto>.error(
          const BridgeError(message: 'rollback_incomplete: 存在未收敛的恢复日志，请先启动恢复'),
        );
    RustLib.initMock(api: api);
    final state = await startHost(tester);
    await confirmDomains(tester);
    await waitOutcome(tester, state);

    expect(state.outcome!.committed, isFalse);
    expect(state.outcome!.error, isNotEmpty);
    expect(api.cancelCalls, 0);
    expect(api.openDbCalls, 0);
  });

  testWidgets('external_sync：attach 缺图二次确认默认取消 → 清理票据、不提交', (tester) async {
    final api = _FlowApi(
      _v5Preview(
        photosMode: RstarBackupPhotosMode.externalSync,
        externalStagingDir: '${root.path}/staging',
        externalPhotoManifestRequired: true,
      ),
    );
    RustLib.initMock(api: api);
    final attachCalls = <bool>[];
    final state = await startHost(
      tester,
      attach:
          ({
            required ticket,
            required preview,
            required allowMissingPhotos,
          }) async {
            attachCalls.add(allowMissingPhotos);
            throw const BridgeError(
              message: 'photo_missing: missing_photo_keys=book_1/missing.jpg',
            );
          },
    );
    await confirmDomains(tester);
    await _drive(
      tester,
      () => find.text(zh.rstarPhotoMissingTitle).evaluate().isNotEmpty,
    );
    expect(find.text(zh.rstarPhotoMissingAllow), findsOneWidget);
    expect(find.text(zh.rstarPhotoMissingSelectPhotos), findsNothing);

    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await waitOutcome(tester, state);

    expect(attachCalls, <bool>[false]);
    expect(api.commits, isEmpty);
    expect(api.cancelCalls, 1);
    expect(state.outcome!.committed, isFalse);
  });

  testWidgets(
    'external_sync：attach 缺图确认后 allow_missing 重试，提交带缺失键并 rebase 明细 only',
    (tester) async {
      final api =
          _FlowApi(
              _v5Preview(
                photosMode: RstarBackupPhotosMode.externalSync,
                externalStagingDir: '${root.path}/staging',
                externalPhotoManifestRequired: true,
              ),
            )
            ..externalKeys = const <String>['book_1/ext-detail.jpg']
            ..configs['network_enabled'] = '1';
      RustLib.initMock(api: api);
      final attachCalls = <bool>[];
      final state = await startHost(
        tester,
        attach:
            ({
              required ticket,
              required preview,
              required allowMissingPhotos,
            }) async {
              attachCalls.add(allowMissingPhotos);
              if (!allowMissingPhotos) {
                throw const BridgeError(
                  message: 'photo_missing: missing_photo_keys=book_1/ext-missing.jpg',
                );
              }
              return const RstarExternalAttachDto(
                matchedCount: 0,
                missingPhotoKeys: <String>['book_1/ext-missing.jpg'],
                photoKeySetSha256: 'keyset',
              );
            },
      );
      await confirmDomains(tester);
      await _drive(
        tester,
        () => find.text(zh.rstarPhotoMissingTitle).evaluate().isNotEmpty,
      );
      await tester.tap(find.text(zh.rstarPhotoMissingAllow));
      await _drive(tester, () => state.outcome != null);

      expect(attachCalls, <bool>[false, true]);
      expect(api.cancelCalls, 0);
      expect(api.commits, hasLength(1));
      expect(api.commits.single.allowMissing, isTrue);
      expect(api.commits.single.domains, <RstarBackupDomain>[
        RstarBackupDomain.ledger,
        RstarBackupDomain.settings,
        RstarBackupDomain.rules,
        RstarBackupDomain.photos,
      ]);
      expect(api.externalKeyCalls, 1);
      expect(state.outcome!.committed, isTrue);
      final index = await tester.runAsync(
        () => PhotoSyncStore.forSupportDir(Directory(root.path)).loadIndex(),
      );
      expect(index, isNotNull);
      expect(index!.photos.keys, <String>['book_1/ext-detail.jpg']);
      expect(index.suppressDeletes, isTrue);
      expect(index.deletesAllowedThisRound(), isFalse);
      expect(index.generation, 'gen-1');
      expect(index.dbEpoch, 7);
    },
  );

  testWidgets('external_sync 仅 Ledger（未选 Photos）：不 attach，缺图确认后重试', (
    tester,
  ) async {
    final api =
        _FlowApi(
            _v5Preview(
              domains: const <RstarBackupDomain>[
                RstarBackupDomain.ledger,
                RstarBackupDomain.photos,
              ],
              photosMode: RstarBackupPhotosMode.externalSync,
              externalStagingDir: '${root.path}/staging',
              externalPhotoManifestRequired: true,
            ),
          )
          ..externalKeys = const <String>['book_1/ext-detail.jpg']
          ..scanPhotos = const <PhotoRefDto>[
            PhotoRefDto(
              key: 'book_1/ext-detail.jpg',
              refCount: 1,
              path: '',
              sha256: '',
              size: 1,
              mtimeMs: 0,
              missing: false,
            ),
          ];
    api.onCommit = (attempt, domains, allowMissing, confirmToken) async {
      if (attempt == 1) {
        throw const BridgeError(
          message: 'photo_missing: missing_photo_keys=book_1/ext-detail.jpg',
        );
      }
      return RstarV5RestoreCommitDto(
        appInfo: _appInfo,
        epoch: 9,
        atMs: 2000,
        photosGeneration: 'gen-2',
        missingPhotoKeys: const <String>['book_1/ext-detail.jpg'],
        selectedDomains: domains,
      );
    };
    RustLib.initMock(api: api);
    final attachCalls = <bool>[];
    final state = await startHost(
      tester,
      attach:
          ({
            required ticket,
            required preview,
            required allowMissingPhotos,
          }) async {
            attachCalls.add(allowMissingPhotos);
            return const RstarExternalAttachDto(
              matchedCount: 0,
              missingPhotoKeys: <String>[],
              photoKeySetSha256: '',
            );
          },
    );
    await tapDomain(tester, RstarBackupDomain.photos);
    await confirmDomains(tester);
    await _drive(
      tester,
      () => find.text(zh.rstarPhotoMissingTitle).evaluate().isNotEmpty,
    );
    // 未选 photos 时允许「改选照片」或「允许缺失」。
    expect(find.text(zh.rstarPhotoMissingSelectPhotos), findsOneWidget);
    await tester.tap(find.text(zh.rstarPhotoMissingAllow));
    await _drive(tester, () => state.outcome != null);

    expect(attachCalls, isEmpty);
    expect(api.cancelCalls, 0);
    expect(api.commits, hasLength(2));
    expect(api.commits.first.domains, <RstarBackupDomain>[
      RstarBackupDomain.ledger,
    ]);
    expect(api.commits.last.allowMissing, isTrue);
    expect(api.externalKeyCalls, 2);
    final index = await tester.runAsync(
      () => PhotoSyncStore.forSupportDir(Directory(root.path)).loadIndex(),
    );
    expect(index, isNotNull);
    expect(index!.dbEpoch, 9);
    expect(index.generation, 'gen-2');
    expect(index.suppressDeletes, isTrue);
    expect(index.photos.keys, <String>['book_1/ext-detail.jpg']);
  });

  test('missingPhotoKeysFromError 解码 %25/%2C/%3B 与污染防护', () {
    final keys = missingPhotoKeysFromError(
      const BridgeError(
        message: 'photo_missing: x; missing_photo_keys=book_1/a%2Cb%3Bc%25d.jpg,book_2/普通.webp; 其它',
      ),
    );
    expect(keys, <String>['book_1/a,b;c%d.jpg', 'book_2/普通.webp']);
    expect(
      rstarV5ErrorCode(
        const BridgeError(message: '非法数据: invalid_domain_selection: x'),
      ),
      isNull,
    );
    expect(
      rstarV5ErrorCode(
        const BridgeError(message: 'invalid_domain_selection: x'),
      ),
      'invalid_domain_selection',
    );
  });
}
