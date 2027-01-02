// B4「自动备份与保留」二级页：统一设置持久化、旧键兼容读保留、备份密码管理。
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_auto_settings_page.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

const _zh = RstarStringsZh();

const MethodChannel _platformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.configs);

  final Map<String, String> configs;
  final List<(String, String)> writes = <(String, String)>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      final value = invocation.namedArguments[#value] as String;
      writes.add((key, value));
      configs[key] = value;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakePasswordStore implements BackupPasswordStore {
  bool has = false;
  String? password;

  @override
  Future<BackupPasswordStatus> status() async => BackupPasswordStatus(has: has);

  @override
  Future<String?> getPassword() async => password;

  @override
  Future<bool> setPassword(String value) async {
    password = value;
    has = true;
    return true;
  }

  @override
  Future<bool> clearPassword() async {
    password = null;
    has = false;
    return true;
  }
}

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 3400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeConfigApi api;

  setUp(() {
    api = _FakeConfigApi(<String, String>{});
    RustLib.initMock(api: api);
    BackupSettingsStore.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, (call) async {
          if (call.method == 'deviceLabel') return 'Pixel 8';
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, null);
    RustLib.dispose();
  });

  testWidgets('旧键兼容读保留：alipan_keep=3 与 instant 在新页展示且不被改写', (tester) async {
    _tall(tester);
    api.configs.addAll(<String, String>{
      kLegacyAlipanAutoKey: '1',
      kLegacyAlipanKeepKey: '3',
      kLegacyAlipanUploadModeKey: 'instant',
    });
    await tester.pumpWidget(
      _app(BackupAutoSettingsPage(passwordStore: _FakePasswordStore())),
    );
    await tester.pumpAndSettle();

    final keepChip = tester.widget<ChoiceChip>(
      find.byKey(const ValueKey<String>('backup-retention-count-3')),
    );
    expect(keepChip.selected, isTrue);
    expect(find.text(_zh.backupRetentionCountChip(3)), findsOneWidget);
    expect(find.text(_zh.backupRetentionHintCount(3)), findsOneWidget);
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey<String>('backup-interval-24')),
          )
          .selected,
      isTrue,
    );
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('backup-auto-switch')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('backup-quick-sync-switch')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('backup-wifi-only-switch')),
          )
          .value,
      isTrue,
    );
    // 仅读取不应改写旧键（保留兼容读来源）。
    expect(api.configs[kLegacyAlipanKeepKey], '3');
    expect(api.configs[kLegacyAlipanUploadModeKey], 'instant');
  });

  testWidgets('旧保留 3：无关设置保存仍写回 3，选择新选项后才归一化', (tester) async {
    _tall(tester);
    api.configs.addAll(<String, String>{
      kLegacyAlipanAutoKey: '1',
      kLegacyAlipanKeepKey: '3',
      kLegacyAlipanUploadModeKey: 'instant',
    });
    await tester.pumpWidget(
      _app(BackupAutoSettingsPage(passwordStore: _FakePasswordStore())),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey<String>('backup-retention-count-3')),
          )
          .selected,
      isTrue,
    );

    await tester.tap(find.byKey(const ValueKey<String>('backup-interval-72')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-quick-sync-switch')),
    );
    await tester.pumpAndSettle();
    expect(api.configs[kAutoBackupIntervalKey], '72');
    expect(api.configs[kBackupQuickSyncKey], '0');
    expect(api.configs[kAutoBackupKeepKey], '3');
    expect(api.configs[kLegacyAlipanKeepKey], '3');
    final reloaded = await tester.runAsync(BackupSettingsStore.load);
    expect(reloaded?.retentionCount, 3);

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-retention-count-20')),
    );
    await tester.pumpAndSettle();
    expect(api.configs[kAutoBackupKeepKey], '20');
    final selected = await tester.runAsync(BackupSettingsStore.load);
    expect(selected?.retentionCount, 20);
  });

  testWidgets('统一设置持久化：间隔/快速同步/仅Wi-Fi/保留模式/本机名直连 BackupSettingsStore', (
    tester,
  ) async {
    _tall(tester);
    api.configs.addAll(<String, String>{
      kAutoBackupKey: '1',
      kAutoBackupIntervalKey: '24',
      kBackupRetentionModeKey: 'count',
      kAutoBackupKeepKey: '10',
      kBackupRetentionDaysKey: '30',
      kBackupWifiOnlyKey: '1',
      kBackupQuickSyncKey: '0',
      kBackupDeviceNameKey: 'Pixel 7',
      kBackupInstallIdKey: 'a1b2',
    });
    await tester.pumpWidget(
      _app(BackupAutoSettingsPage(passwordStore: _FakePasswordStore())),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('backup-interval-72')));
    await tester.pumpAndSettle();
    expect(api.configs[kAutoBackupIntervalKey], '72');

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-quick-sync-switch')),
    );
    await tester.pumpAndSettle();
    expect(api.configs[kBackupQuickSyncKey], '1');
    expect(find.text(_zh.backupQuickSyncHint), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-wifi-only-switch')),
    );
    await tester.pumpAndSettle();
    expect(api.configs[kBackupWifiOnlyKey], '0');

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-retention-count-20')),
    );
    await tester.pumpAndSettle();
    expect(api.configs[kAutoBackupKeepKey], '20');

    await tester.tap(find.text(_zh.backupRetentionModeDays));
    await tester.pumpAndSettle();
    expect(api.configs[kBackupRetentionModeKey], 'days');
    expect(find.text(_zh.backupRetentionFloorHint), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('backup-retention-days-7')),
    );
    await tester.pumpAndSettle();
    expect(api.configs[kBackupRetentionDaysKey], '7');

    await tester.tap(find.byKey(const ValueKey<String>('backup-auto-switch')));
    await tester.pumpAndSettle();
    expect(api.configs[kAutoBackupKey], '0');

    await tester.tap(find.byKey(const ValueKey<String>('backup-device-name')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('backup-device-name-field')),
      'Pixel 9',
    );
    await tester.tap(find.widgetWithText(FilledButton, _zh.save));
    await tester.pumpAndSettle();
    expect(api.configs[kBackupDeviceNameKey], 'Pixel-9');
    expect(find.textContaining('Pixel-9 (a1b2)'), findsOneWidget);

    // 旧键未被删除；统一设置写入的是登记新键。
    expect(api.configs[kAutoBackupKey], '0');
    expect(api.configs[kBackupRetentionModeKey], 'days');
  });

  testWidgets('备份密码管理：设置密码、查看明文与清除确认全部走注入门面', (tester) async {
    _tall(tester);
    final store = _FakePasswordStore();
    await tester.pumpWidget(_app(BackupAutoSettingsPage(passwordStore: store)));
    await tester.pumpAndSettle();

    // 未设置密码：点管理打开设置密码弹窗。
    expect(find.text(_zh.backupPasswordNotSet), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-password-manage')),
    );
    await tester.pumpAndSettle();
    expect(find.text(_zh.backupPasswordSetTitle), findsOneWidget);
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), 'password123');
    await tester.enterText(fields.at(1), 'password123');
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, _zh.save),
      ),
    );
    await tester.pumpAndSettle();
    expect(store.password, 'password123');
    expect(store.has, isTrue);
    expect(find.text(_zh.backupPasswordSaved), findsOneWidget);
    expect(find.text(_zh.backupPasswordSetOnDevice), findsOneWidget);

    // 查看：PickerSheet 提供查看/更换/清除。
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-password-manage')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('backup-password-view')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('backup-password-change')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('backup-password-clear')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-password-view')),
    );
    await tester.pumpAndSettle();
    expect(find.text(_zh.backupPasswordViewTitle), findsOneWidget);
    expect(find.text('password123'), findsOneWidget);
    expect(find.text(_zh.backupPasswordHardHint), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, _zh.close));
    await tester.pumpAndSettle();

    // 清除：先确认再清空门面。
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-password-manage')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('backup-password-clear')),
    );
    await tester.pumpAndSettle();
    expect(find.text(_zh.backupPasswordClearConfirm), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(
          TextButton,
          _zh.backupPasswordClearAction,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(store.has, isFalse);
    expect(store.password, isNull);
    expect(find.text(_zh.backupPasswordCleared), findsOneWidget);
    expect(find.text(_zh.backupPasswordNotSet), findsOneWidget);
  });
}
