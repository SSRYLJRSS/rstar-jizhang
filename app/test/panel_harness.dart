// 悬浮记账面板测试替身与合成 payload 工厂（仅合成数据，不走 Rust/Android）。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_app.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_gateway.dart';

/// 记录到 fake gateway 的一条 command。
class PanelCommand {
  PanelCommand({
    required this.sessionId,
    required this.requestId,
    required this.type,
    required this.body,
  });

  final int sessionId;
  final int requestId;
  final String type;
  final Map<String, Object?> body;
}

typedef PanelCommandHandler = bool Function(PanelCommand command);

/// 可观测的 fake gateway；测试通过 [emit] 模拟宿主下发消息。
class FakeRecordPanelGateway implements RecordPanelGateway {
  RecordPanelHostCallHandler? _handler;

  int attachCount = 0;
  int detachCount = 0;
  bool get attached => _handler != null;

  final List<int> overlayReadyEpochs = <int>[];
  final List<int> interactiveSessions = <int>[];
  final List<PanelCommand> commands = <PanelCommand>[];
  final List<({int sessionId, Object? backToken})> backHandled =
      <({int sessionId, Object? backToken})>[];
  final List<int> closeAcks = <int>[];

  /// 同步回执策略；缺省接受（true）。抛异常可通过 [throwOnCommand]。
  PanelCommandHandler? onCommand;
  bool throwOnCommand = false;

  @override
  void attach(RecordPanelHostCallHandler handler) {
    attachCount += 1;
    _handler = handler;
  }

  @override
  void detach() {
    detachCount += 1;
    _handler = null;
  }

  @override
  Future<void> sendOverlayReady({required int engineEpoch}) async {
    overlayReadyEpochs.add(engineEpoch);
  }

  @override
  Future<void> sendInteractive({required int sessionId}) async {
    interactiveSessions.add(sessionId);
  }

  @override
  Future<bool> sendCommand({
    required int sessionId,
    required int requestId,
    required String type,
    required Map<String, Object?> body,
  }) async {
    final command = PanelCommand(
      sessionId: sessionId,
      requestId: requestId,
      type: type,
      body: body,
    );
    commands.add(command);
    if (throwOnCommand) throw StateError('host rejected');
    return onCommand?.call(command) ?? true;
  }

  @override
  Future<void> sendBackHandled({
    required int sessionId,
    required Object? backToken,
  }) async {
    backHandled.add((sessionId: sessionId, backToken: backToken));
  }

  @override
  Future<void> sendCloseAck({required int sessionId}) async {
    closeAcks.add(sessionId);
  }

  /// 模拟宿主调用 Dart 通道方法。
  Future<void> emit(String method, Map<Object?, Object?> args) async {
    final handler = _handler;
    if (handler == null) throw StateError('gateway not attached');
    await handler(method, args);
  }

  List<PanelCommand> commandsOfType(String type) =>
      commands.where((PanelCommand c) => c.type == type).toList();

  PanelCommand? lastCommandOfType(String type) {
    for (var i = commands.length - 1; i >= 0; i--) {
      if (commands[i].type == type) return commands[i];
    }
    return null;
  }

  List<Map<String, Object?>> bodyMapsOfType(String type) =>
      <Map<String, Object?>>[
        for (final command in commands)
          if (command.type == type) command.body,
      ];
}

/// 合成账户对象。
Map<String, Object?> panelAccount(
  int id,
  String name, {
  int kind = 0,
  int balanceCents = 100000,
}) => <String, Object?>{
  'id': id,
  'name': name,
  'kind': kind,
  'balanceCents': balanceCents,
};

/// 合成分类对象。
Map<String, Object?> panelCategory(
  int id,
  String name, {
  required int groupId,
  required String groupName,
  String icon = '',
  String color = '',
}) => <String, Object?>{
  'id': id,
  'name': name,
  'groupId': groupId,
  'groupName': groupName,
  'icon': icon,
  'color': color,
};

List<Map<String, Object?>> defaultExpenseCategories() => <Map<String, Object?>>[
  panelCategory(11, '早餐', groupId: 1, groupName: '餐饮'),
  panelCategory(12, '午餐', groupId: 1, groupName: '餐饮'),
  panelCategory(21, '地铁', groupId: 2, groupName: '交通'),
];

List<Map<String, Object?>> defaultIncomeCategories() => <Map<String, Object?>>[
  panelCategory(31, '工资', groupId: 3, groupName: '收入'),
];

List<Map<String, Object?>> defaultAccountList() => <Map<String, Object?>>[
  panelAccount(1, '现金', kind: 0, balanceCents: 100000),
  panelAccount(2, '储蓄卡', kind: 1, balanceCents: 2050),
  panelAccount(3, '信用卡', kind: 2, balanceCents: -500),
];

Map<String, Object?> panelAppearance({
  String themeMode = 'light',
  bool dynamicTheme = false,
  int seedColor = 0,
  bool amountColorSwap = true,
  String fontScaleMode = 'fixed_m',
  String lang = 'zh',
  String appLanguage = 'zh',
  bool? systemDark,
  double? systemFontScale,
}) => <String, Object?>{
  'themeMode': themeMode,
  'dynamicTheme': dynamicTheme,
  'seedColor': seedColor,
  'amountColorSwap': amountColorSwap,
  'fontScaleMode': fontScaleMode,
  'lang': lang,
  'appLanguage': appLanguage,
  'systemDark': ?systemDark,
  'systemFontScale': ?systemFontScale,
};

/// 合成 payload v2（自动/快速共用）。
Map<String, Object?> panelPayload({
  bool quick = false,
  int? draftId,
  int? bookId,
  String bookName = '日常账本',
  int kind = 0,
  int amountCents = 0,
  int timeMs = 0,
  int panelOpenMs = 1760000100000,
  int accountId = 1,
  int targetAccountId = 0,
  String categoryName = '早餐',
  String remark = '',
  int? suggestedCategoryId,
  String? suggestedCategoryName,
  List<Map<String, Object?>>? accounts,
  List<Map<String, Object?>>? expenseCategories,
  List<Map<String, Object?>>? incomeCategories,
  Map<String, List<Map<String, Object?>>>? commonCategories,
  List<String> recentRemarks = const <String>['加餐', '早餐'],
  Map<String, Object?>? appearance,
  int commonCategoryCount = 8,
  int? photoLimit,
  int? systemAccent,
  int protocolVersion = kRecordPanelProtocolVersion,
  int schemaVersion = kRecordPanelPayloadVersion,
  int? categoryId,
  bool? categoryExplicit,
  List<Object?>? photos,
}) {
  final autoDraft = draftId ?? (quick ? 0 : 101);
  final effectiveSuggestedId = suggestedCategoryId ?? (quick ? 0 : 11);
  final effectiveSuggestedName = suggestedCategoryName ?? (quick ? '' : '早餐');
  final expense = expenseCategories ?? defaultExpenseCategories();
  final income = incomeCategories ?? defaultIncomeCategories();
  final common =
      commonCategories ??
      <String, List<Map<String, Object?>>>{
        '0': expense.take(3).toList(),
        '1': income.take(3).toList(),
      };
  final payload = <String, Object?>{
    'protocolVersion': protocolVersion,
    'schemaVersion': schemaVersion,
    'panelOpenMs': panelOpenMs,
    'commonCategoryCount': commonCategoryCount,
    'commonCategories': <String, Object?>{
      for (final entry in common.entries) entry.key: entry.value,
    },
    'recentRemarks': recentRemarks,
    'appearance': appearance ?? panelAppearance(),
    'bookName': bookName,
    'kind': kind,
    'amountCents': amountCents,
    'timeMs': timeMs,
    'accountId': accountId,
    'targetAccountId': targetAccountId,
    'categoryName': categoryName,
    'remark': remark,
    'suggestedCategoryId': effectiveSuggestedId,
    'suggestedCategoryName': effectiveSuggestedName,
    'accounts': accounts ?? defaultAccountList(),
    'categories': <String, Object?>{
      '0': expense,
      '1': income,
      '2': <Map<String, Object?>>[
        panelCategory(41, '转账', groupId: 4, groupName: '转账'),
      ],
      '3': <Map<String, Object?>>[],
    },
    if (quick) 'quick': true,
    'draftId': autoDraft,
    if (quick) 'bookId': bookId ?? 7,
    if (!quick && bookId != null) 'bookId': bookId,
    'photoLimit': ?photoLimit,
    'systemAccent': ?systemAccent,
    'categoryId': ?categoryId,
    'categoryExplicit': ?categoryExplicit,
    'photos': ?photos,
  };
  return payload;
}

/// 启动 RecordPanelApp（不发送 open）；返回后可经 [emitOpen] 打开会话。
Future<void> pumpPanelApp(
  WidgetTester tester, {
  required FakeRecordPanelGateway gateway,
  Size size = const Size(400, 800),
  double devicePixelRatio = 1.0,
  int engineEpoch = 77,
  Future<void> Function()? waitForFirstRaster,
  Duration closeAnimationDuration = const Duration(milliseconds: 160),
  Duration entranceAnimationDuration = Duration.zero,
  double textScale = 1.0,
  double topPadding = 0.0,
}) async {
  tester.view.physicalSize = size * devicePixelRatio;
  tester.view.devicePixelRatio = devicePixelRatio;
  final padding = topPadding > 0
      ? FakeViewPadding(top: topPadding * devicePixelRatio)
      : FakeViewPadding.zero;
  tester.view.padding = padding;
  tester.view.viewPadding = padding;
  tester.view.viewInsets = FakeViewPadding.zero;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(() {
    tester.view.reset();
    tester.platformDispatcher.clearTextScaleFactorTestValue();
  });
  await tester.pumpWidget(
    RecordPanelApp(
      key: UniqueKey(),
      gateway: gateway,
      engineEpoch: engineEpoch,
      waitForFirstRaster: waitForFirstRaster ?? () async {},
      closeAnimationDuration: closeAnimationDuration,
      entranceAnimationDuration: entranceAnimationDuration,
    ),
  );
  await tester.pump();
}

/// 发送 open 消息并构建首帧。
Future<void> emitOpen(
  WidgetTester tester,
  FakeRecordPanelGateway gateway, {
  int sessionId = 1,
  Map<String, Object?>? payload,
  String? payloadJson,
  Object? protocol = kRecordPanelProtocolVersion,
  Object? payloadVersion = kRecordPanelPayloadVersion,
  double? displayHeightDp,
  bool pump = true,
}) async {
  final json = payloadJson ?? jsonEncode(payload ?? panelPayload());
  await gateway.emit('open', <Object?, Object?>{
    'protocol': protocol,
    'sessionId': sessionId,
    'payloadVersion': payloadVersion,
    'payloadJson': json,
    'displayHeightDp': ?displayHeightDp,
  });
  if (pump) await tester.pump();
}

/// 常用启动 + 打开组合，默认 full 尺寸（400×800）。
Future<FakeRecordPanelGateway> openDefaultPanel(
  WidgetTester tester, {
  Map<String, Object?>? payload,
  Size size = const Size(400, 800),
  double devicePixelRatio = 1.0,
  int sessionId = 1,
  int engineEpoch = 77,
  Future<void> Function()? waitForFirstRaster,
  Duration closeAnimationDuration = const Duration(milliseconds: 160),
  Duration entranceAnimationDuration = Duration.zero,
  double? displayHeightDp,
  double textScale = 1.0,
  double topPadding = 0.0,
  FakeRecordPanelGateway? gateway,
}) async {
  final fake = gateway ?? FakeRecordPanelGateway();
  await pumpPanelApp(
    tester,
    gateway: fake,
    size: size,
    devicePixelRatio: devicePixelRatio,
    engineEpoch: engineEpoch,
    waitForFirstRaster: waitForFirstRaster,
    closeAnimationDuration: closeAnimationDuration,
    entranceAnimationDuration: entranceAnimationDuration,
    textScale: textScale,
    topPadding: topPadding,
  );
  await emitOpen(
    tester,
    fake,
    sessionId: sessionId,
    payload: payload,
    displayHeightDp: displayHeightDp,
  );
  return fake;
}

/// 模拟宿主下发 commandResult。
Future<void> emitCommandResult(
  WidgetTester tester,
  FakeRecordPanelGateway gateway, {
  int sessionId = 1,
  required int requestId,
  required String type,
  required int code,
  Object? data,
  bool pump = true,
}) async {
  await gateway.emit('commandResult', <Object?, Object?>{
    'sessionId': sessionId,
    'requestId': requestId,
    'type': type,
    'code': code,
    'data': ?data,
  });
  if (pump) await tester.pump();
}

Future<void> emitPhotoResult(
  WidgetTester tester,
  FakeRecordPanelGateway gateway, {
  int sessionId = 1,
  required int requestId,
  required Object? code,
  int? photoId,
  String? path,
  bool pump = true,
}) async {
  await gateway.emit('photoResult', <Object?, Object?>{
    'sessionId': sessionId,
    'requestId': requestId,
    'code': code,
    'photoId': ?photoId,
    'path': ?path,
  });
  if (pump) await tester.pump();
}

/// 模拟宿主下发 close 并等待退场动画完成。
Future<void> emitClose(
  WidgetTester tester,
  FakeRecordPanelGateway gateway, {
  int sessionId = 1,
  String reason = 'dismiss',
  bool settle = true,
}) async {
  await gateway.emit('close', <Object?, Object?>{
    'sessionId': sessionId,
    'reason': reason,
  });
  if (settle) {
    await tester.pumpAndSettle();
    await tester.pump();
  }
}

/// 保证控件滚入视口后点击并泵一帧。
Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pump();
}

/// 设置逻辑 IME 底部高度（dp）；内部按当前 dpr 换算成物理像素。
Future<void> setPanelIme(
  WidgetTester tester,
  double imeBottomDp, {
  bool settle = true,
}) async {
  final dpr = tester.view.devicePixelRatio;
  tester.view.viewInsets = imeBottomDp <= 0
      ? FakeViewPadding.zero
      : FakeViewPadding(bottom: imeBottomDp * dpr);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

Finder _key(String key) => find.byKey(ValueKey<String>(key));

/// 当前面板内金额输入框（普通表单金额卡或 IME 极矮聚焦条内）。
Finder panelAmountField() {
  final amountBlock = _key('record.panel.amount');
  if (amountBlock.evaluate().isNotEmpty) {
    return find.descendant(of: amountBlock, matching: find.byType(TextField));
  }
  final bar = _key('record.panel.imeInputBar');
  if (bar.evaluate().isNotEmpty) {
    return find.descendant(of: bar, matching: find.byType(TextField));
  }
  return find.byType(TextField);
}

/// 当前面板内备注输入框（普通表单备注行或 IME 极矮聚焦条内）。
Finder panelRemarkField() {
  final remarkRow = _key('record.panel.remarkRow');
  if (remarkRow.evaluate().isNotEmpty) {
    return find.descendant(of: remarkRow, matching: find.byType(TextField));
  }
  final bar = _key('record.panel.imeInputBar');
  if (bar.evaluate().isNotEmpty) {
    return find.descendant(of: bar, matching: find.byType(TextField));
  }
  return find.byType(TextField);
}

/// 向面板内联金额 TextField 填字（触发 onChanged）并提交/失焦规范化。
Future<void> enterPanelAmount(WidgetTester tester, String text) async {
  final field = panelAmountField();
  expect(field, findsOneWidget);
  await tester.enterText(field, text);
  await tester.pump();
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pump();
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
}

/// 向面板内联备注 TextField 填字并失焦。
Future<void> enterPanelRemark(WidgetTester tester, String text) async {
  final field = panelRemarkField();
  expect(field, findsOneWidget);
  await tester.enterText(field, text);
  await tester.pump();
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
}
