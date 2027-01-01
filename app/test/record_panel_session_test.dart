// 悬浮记账面板会话/协议：失败态、首帧 interactive 门、appearanceChanged、
// 消息校验、close/abort 与 MethodChannel 适配。
// 全部合成数据 + fake/测试通道，不触碰 Rust/Android。

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/pickers/photo_source_sheet.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_gateway.dart';
import 'package:rstar_flutter/src/record/widgets/record_keypad.dart';

import 'panel_harness.dart';

const RstarStringsZh _zh = RstarStringsZh();
const RstarStringsEn _en = RstarStringsEn();

Finder _key(String key) => find.byKey(ValueKey<String>(key));

String _titleText(WidgetTester tester) =>
    tester.widget<Text>(_key('record.panel.title')).data!;

String _amountText(WidgetTester tester) => tester
    .widget<EditableText>(
      find.descendant(
        of: panelAmountField(),
        matching: find.byType(EditableText),
      ),
    )
    .controller
    .text;

void main() {
  testWidgets('失败态：无效 payload 只读可关；dismiss 命令 requestId 递增且带 sessionId', (
    tester,
  ) async {
    final gateway = FakeRecordPanelGateway()..onCommand = (_) => false;
    await pumpPanelApp(tester, gateway: gateway);
    await emitOpen(tester, gateway, payloadJson: '{bad');
    await tester.pumpAndSettle();
    expect(_key('record.panel.failure'), findsOneWidget);
    expect(_key('record.panel.full'), findsNothing);
    expect(_key('record.panel.compact'), findsNothing);
    expect(find.byType(RecordKeypad), findsNothing);
    expect(find.text(_zh.recordPanelOpenFailedTitle), findsOneWidget);
    expect(find.text(_zh.recordPanelInvalidPayload), findsOneWidget);
    final root = tester.widget<Semantics>(_key('recordPanel.root'));
    expect(root.properties.scopesRoute, isTrue);
    expect(root.properties.namesRoute, isTrue);
    expect(root.explicitChildNodes, isTrue);
    expect(root.properties.label, _zh.recordPanelOpenFailedTitle);

    // 暂未被宿主接受：失败后允许再次关闭，requestId 递增。
    await tester.tap(_key('record.panel.failureClose'));
    await tester.pumpAndSettle();
    final first = gateway.lastCommandOfType('dismiss')!;
    expect(first.sessionId, 1);
    expect(first.body, isEmpty);
    expect(first.requestId, greaterThanOrEqualTo(900001));
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(_key('record.panel.failure'), findsOneWidget);

    gateway.onCommand = null;
    await tester.tap(_key('record.panel.close'));
    await tester.pumpAndSettle();
    final second = gateway.lastCommandOfType('dismiss')!;
    expect(second.requestId, greaterThan(first.requestId));
    expect(second.sessionId, 1);
    expect(gateway.commandsOfType('dismiss').length, 2);
  });

  testWidgets('失败态：schema 不符/信封协议不符/payloadVersion 不符都显示版本不兼容', (tester) async {
    // payload schemaVersion 不符。
    final schemaBad = await openDefaultPanel(
      tester,
      payload: panelPayload(schemaVersion: kRecordPanelPayloadVersion + 1),
    );
    await tester.pumpAndSettle();
    expect(schemaBad.commands, isEmpty);
    expect(_key('record.panel.failure'), findsOneWidget);
    expect(find.text(_zh.recordPanelVersionMismatch), findsOneWidget);
    expect(find.text(_zh.recordPanelOpenFailedTitle), findsOneWidget);

    // open 信封 protocol 不符。
    var gateway = FakeRecordPanelGateway();
    await pumpPanelApp(tester, gateway: gateway);
    await emitOpen(tester, gateway, protocol: kRecordPanelProtocolVersion + 1);
    await tester.pumpAndSettle();
    expect(_key('record.panel.failure'), findsOneWidget);
    expect(find.text(_zh.recordPanelVersionMismatch), findsOneWidget);

    // open 信封 payloadVersion 不符。
    gateway = FakeRecordPanelGateway();
    await pumpPanelApp(tester, gateway: gateway);
    await emitOpen(
      tester,
      gateway,
      payloadVersion: kRecordPanelPayloadVersion + 1,
    );
    await tester.pumpAndSettle();
    expect(_key('record.panel.failure'), findsOneWidget);
    expect(find.text(_zh.recordPanelVersionMismatch), findsOneWidget);

    // 缺失 protocol/payloadVersion 字段时仅靠 payload 版本校验通过。
    gateway = FakeRecordPanelGateway();
    await pumpPanelApp(tester, gateway: gateway);
    await emitOpen(tester, gateway, protocol: null, payloadVersion: null);
    await tester.pumpAndSettle();
    expect(_key('record.panel.full'), findsOneWidget);
  });

  testWidgets(
    'overlayReady 每 engine 一次；interactive 在首张真实 raster 后每会话一次（含失败态）',
    (tester) async {
      final completer = Completer<void>();
      final gateway = FakeRecordPanelGateway();
      await pumpPanelApp(
        tester,
        gateway: gateway,
        engineEpoch: 1234,
        waitForFirstRaster: () => completer.future,
      );
      await tester.pump();
      expect(gateway.overlayReadyEpochs, <int>[1234]);
      expect(gateway.attachCount, 1);

      await emitOpen(tester, gateway, payloadJson: '{bad');
      await tester.pumpAndSettle();
      expect(_key('record.panel.failure'), findsOneWidget);
      expect(gateway.interactiveSessions, isEmpty);

      // 首帧 raster 前多次泵帧不得提前 interactive。
      await tester.pump();
      await tester.pump();
      expect(gateway.interactiveSessions, isEmpty);
      completer.complete();
      await tester.pump();
      await tester.pump();
      expect(gateway.interactiveSessions, <int>[1]);

      // 再次泵帧不重复发。
      await tester.pump();
      expect(gateway.interactiveSessions, <int>[1]);
      expect(gateway.overlayReadyEpochs, <int>[1234]);

      // 新会话复用同一 engine：每会话一次，overlayReady 仍只一次。
      final second = Completer<void>();
      final multiGateway = FakeRecordPanelGateway();
      await pumpPanelApp(
        tester,
        gateway: multiGateway,
        engineEpoch: 55,
        waitForFirstRaster: () => second.future,
      );
      await emitOpen(tester, multiGateway, sessionId: 10);
      await tester.pump();
      expect(multiGateway.interactiveSessions, isEmpty);
      second.complete();
      await tester.pump();
      await tester.pump();
      expect(multiGateway.interactiveSessions, <int>[10]);

      await emitOpen(tester, multiGateway, sessionId: 11);
      await tester.pump();
      await tester.pump();
      expect(multiGateway.interactiveSessions, <int>[10, 11]);
      expect(multiGateway.overlayReadyEpochs, <int>[55]);
    },
  );

  testWidgets('close 先于首帧 raster 到达时，raster 后不再发 interactive', (tester) async {
    final completer = Completer<void>();
    final gateway = FakeRecordPanelGateway();
    await pumpPanelApp(
      tester,
      gateway: gateway,
      closeAnimationDuration: const Duration(milliseconds: 80),
      waitForFirstRaster: () => completer.future,
    );
    await emitOpen(tester, gateway);
    await tester.pump();
    expect(gateway.interactiveSessions, isEmpty);
    await emitClose(tester, gateway, settle: false);
    await tester.pumpAndSettle();
    expect(gateway.closeAcks, <int>[1]);
    completer.complete();
    await tester.pump();
    await tester.pump();
    expect(gateway.interactiveSessions, isEmpty);
  });

  testWidgets('appearanceChanged 更新主题/字号/语言但不重建表单；旧 session/非法值忽略', (
    tester,
  ) async {
    final gateway = await openDefaultPanel(tester, size: const Size(360, 800));
    await enterPanelAmount(tester, '5');
    final before = gateway.commandsOfType('save').length;
    expect(before, 0);

    await gateway.emit('appearanceChanged', <Object?, Object?>{
      'sessionId': 1,
      'appearance': <String, Object?>{
        ...panelAppearance(
          themeMode: 'dark',
          dynamicTheme: true,
          fontScaleMode: 'fixed_l',
          lang: 'en',
        ),
        'systemAccent': 0xFF336699,
      },
    });
    await tester.pumpAndSettle();
    expect(_titleText(tester), '${_en.recordPanelAutoTitle} · 日常账本');
    expect(find.text(_zh.recordPanelAutoTitle), findsNothing);
    expect(
      Theme.of(tester.element(_key('recordPanel.root'))).brightness,
      Brightness.dark,
    );
    expect(
      MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
          .scale(10),
      closeTo(11.0, 0.01),
    );
    // 表单输入与分类/账户状态保留。
    expect(_amountText(tester), '5.00');
    expect(_key('record.groupedCategoryChip.11'), findsOneWidget);
    expect(find.text('现金'), findsOneWidget);
    expect(find.byType(RecordKeypad), findsNothing);

    // 旧 session 的 appearanceChanged 丢弃。
    await gateway.emit('appearanceChanged', <Object?, Object?>{
      'sessionId': 99,
      'appearance': panelAppearance(lang: 'zh', themeMode: 'light'),
    });
    await tester.pump();
    expect(_titleText(tester), '${_en.recordPanelAutoTitle} · 日常账本');
    expect(
      Theme.of(tester.element(_key('recordPanel.root'))).brightness,
      Brightness.dark,
    );

    // 非 map/缺失缺席忽略。
    await gateway.emit('appearanceChanged', <Object?, Object?>{
      'sessionId': 1,
      'appearance': 'bad',
    });
    await tester.pump();
    expect(_titleText(tester), '${_en.recordPanelAutoTitle} · 日常账本');

    // 保存仍走同一表单状态（金额 500 分、分类未显式 0）。
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['amountCents'], 500);
    expect(save.body['categoryId'], 0);
    expect(save.body['categoryExplicit'], false);
  });

  testWidgets(
    'appearanceChanged 在 system 模式消费 systemDark/systemFontScale，显式模式不受影响',
    (tester) async {
      final gateway = await openDefaultPanel(
        tester,
        size: const Size(360, 800),
        payload: panelPayload(
          appearance: panelAppearance(
            themeMode: 'system',
            fontScaleMode: 'system',
            systemDark: false,
            systemFontScale: 1.0,
          ),
        ),
      );
      expect(
        Theme.of(tester.element(_key('recordPanel.root'))).brightness,
        Brightness.light,
      );
      expect(
        MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
            .scale(10),
        closeTo(10.0, 0.01),
      );

      await gateway.emit('appearanceChanged', <Object?, Object?>{
        'sessionId': 1,
        'appearance': panelAppearance(
          themeMode: 'system',
          fontScaleMode: 'system',
          systemDark: true,
          systemFontScale: 1.5,
          lang: 'en',
        ),
      });
      await tester.pumpAndSettle();
      expect(_titleText(tester), '${_en.recordPanelAutoTitle} · 日常账本');
      expect(
        Theme.of(tester.element(_key('recordPanel.root'))).brightness,
        Brightness.dark,
      );
      expect(
        MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
            .scale(10),
        closeTo(15.0, 0.01),
      );

      await gateway.emit('appearanceChanged', <Object?, Object?>{
        'sessionId': 1,
        'appearance': panelAppearance(
          themeMode: 'light',
          fontScaleMode: 'fixed_m',
          systemDark: true,
          systemFontScale: 2.0,
          lang: 'zh',
        ),
      });
      await tester.pumpAndSettle();
      expect(_titleText(tester), '${_zh.recordPanelAutoTitle} · 日常账本');
      expect(
        Theme.of(tester.element(_key('recordPanel.root'))).brightness,
        Brightness.light,
      );
      expect(
        MediaQuery.textScalerOf(tester.element(_key('recordPanel.root')))
            .scale(10),
        closeTo(10.0, 0.01),
      );
    },
  );

  testWidgets('消息校验：旧 session/非法 requestId/type/code 与图片码丢弃', (tester) async {
    final gateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '5');
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(_key('record.panel.saving'), findsOneWidget);

    // 旧 session / requestId=0 / 空 type / 非数字 code 全部丢弃，仍在保存中。
    await gateway.emit('commandResult', <Object?, Object?>{
      'sessionId': 2,
      'requestId': save.requestId,
      'type': 'save',
      'code': 0,
    });
    await tester.pump();
    await gateway.emit('commandResult', <Object?, Object?>{
      'sessionId': 1,
      'requestId': 0,
      'type': 'save',
      'code': 0,
    });
    await tester.pump();
    await gateway.emit('commandResult', <Object?, Object?>{
      'sessionId': 1,
      'requestId': save.requestId,
      'type': '',
      'code': 0,
    });
    await tester.pump();
    await gateway.emit('commandResult', <Object?, Object?>{
      'sessionId': 1,
      'requestId': save.requestId,
      'type': 'save',
      'code': '0',
    });
    await tester.pump();
    expect(_key('record.panel.saving'), findsOneWidget);

    // 合法失败回执解除保存中并显示可读文案。
    await emitCommandResult(
      tester,
      gateway,
      requestId: save.requestId,
      type: 'save',
      code: 1,
    );
    expect(_key('record.panel.saving'), findsNothing);
    expect(find.text(_zh.recordPanelAutoResultFailed), findsOneWidget);

    // 照片在途时：错 requestId / 非法 code 的 photoResult 被丢弃，仍 photoBusy。
    await tapVisible(tester, find.bySemanticsLabel(_zh.recordPanelPhotoAdd));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();
    final pick = gateway.lastCommandOfType('pickPhoto')!;
    await gateway.emit('photoResult', <Object?, Object?>{
      'sessionId': 2,
      'requestId': pick.requestId,
      'code': 1,
    });
    await tester.pump();
    await gateway.emit('photoResult', <Object?, Object?>{
      'sessionId': 1,
      'requestId': pick.requestId + 3,
      'code': 1,
    });
    await tester.pump();
    await gateway.emit('photoResult', <Object?, Object?>{
      'sessionId': 1,
      'requestId': pick.requestId,
      'code': 99,
    });
    await tester.pump();
    await gateway.emit('photoResult', <Object?, Object?>{
      'sessionId': 1,
      'requestId': pick.requestId,
      'code': 'bogus',
    });
    await tester.pump();
    // 仍在途：保存只提示 photoBusy，不发命令。
    final savesBefore = gateway.commandsOfType('save').length;
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(find.text(_zh.recordPanelPhotoBusy), findsOneWidget);
    expect(gateway.commandsOfType('save').length, savesBefore);
    // 正确取消结果清除在途，提示消失。
    await emitPhotoResult(tester, gateway, requestId: pick.requestId, code: 1);
    await tester.pumpAndSettle();
    expect(find.text(_zh.recordPanelPhotoBusy), findsNothing);
    expect(tester.widget<Text>(_key('record.panel.photoCount')).data, '0/9');
  });

  testWidgets(
    'close 只对首个有效 close 回一次 closeAck；重复 close 忽略；abort 无回执且旧 session 忽略',
    (tester) async {
      final gateway = FakeRecordPanelGateway();
      await openDefaultPanel(
        tester,
        gateway: gateway,
        closeAnimationDuration: const Duration(milliseconds: 60),
      );
      await emitClose(tester, gateway, settle: false);
      await emitClose(tester, gateway, settle: false);
      await tester.pumpAndSettle();
      expect(gateway.closeAcks, <int>[1]);
      // 回执后再来的 close 仍忽略。
      await emitClose(tester, gateway, settle: false);
      await tester.pumpAndSettle();
      expect(gateway.closeAcks, <int>[1]);

      // 新会话来后 abort：立即清空，不回 closeAck；旧 session abort 不影响新会话。
      await emitOpen(tester, gateway, sessionId: 2);
      await tester.pumpAndSettle();
      expect(_key('record.panel.full'), findsOneWidget);
      await gateway.emit('abort', <Object?, Object?>{'sessionId': 1});
      await tester.pump();
      expect(_key('record.panel.full'), findsOneWidget);
      await gateway.emit('abort', <Object?, Object?>{'sessionId': 2});
      await tester.pumpAndSettle();
      expect(_key('record.panel.full'), findsNothing);
      expect(_key('recordPanel.root'), findsNothing);
      expect(gateway.closeAcks, <int>[1]);
      // 新会话未完成首帧前 abort 后，迟到的 raster 不应发 interactive（走新gateway重测）。
      final late = FakeRecordPanelGateway();
      final completer = Completer<void>();
      await pumpPanelApp(
        tester,
        gateway: late,
        waitForFirstRaster: () => completer.future,
      );
      await emitOpen(tester, late, sessionId: 8);
      await tester.pump();
      await late.emit('abort', <Object?, Object?>{'sessionId': 8});
      await tester.pump();
      completer.complete();
      await tester.pump();
      await tester.pump();
      expect(late.interactiveSessions, isEmpty);
      expect(late.closeAcks, isEmpty);
    },
  );

  testWidgets('协议解析纯函数与 MethodChannel 适配：通道名/出站参数/同步回执/入站分发', (tester) async {
    expect(parseRecordPanelCommandAccepted(true), isTrue);
    expect(parseRecordPanelCommandAccepted(false), isFalse);
    expect(
      parseRecordPanelCommandAccepted(<Object?, Object?>{'accepted': true}),
      isTrue,
    );
    expect(
      parseRecordPanelCommandAccepted(<Object?, Object?>{'accepted': false}),
      isFalse,
    );
    expect(parseRecordPanelCommandAccepted(null), isFalse);
    expect(parseRecordPanelCommandAccepted('true'), isFalse);
    expect(
      parseRecordPanelCommandAccepted(<Object?, Object?>{'ok': true}),
      isFalse,
    );

    expect(RecordPanelPhotoCode.parse(0), RecordPanelPhotoCode.picked);
    expect(RecordPanelPhotoCode.parse(1), RecordPanelPhotoCode.canceled);
    expect(RecordPanelPhotoCode.parse(2), RecordPanelPhotoCode.unavailable);
    expect(RecordPanelPhotoCode.parse(3), RecordPanelPhotoCode.empty);
    expect(RecordPanelPhotoCode.parse(4), RecordPanelPhotoCode.tooLarge);
    expect(RecordPanelPhotoCode.parse(5), RecordPanelPhotoCode.failed);
    expect(RecordPanelPhotoCode.parse('picked'), RecordPanelPhotoCode.picked);
    expect(
      RecordPanelPhotoCode.parse('CANCELLED'),
      RecordPanelPhotoCode.canceled,
    );
    expect(
      RecordPanelPhotoCode.parse('empty_photo'),
      RecordPanelPhotoCode.empty,
    );
    expect(RecordPanelPhotoCode.parse(6), isNull);
    expect(RecordPanelPhotoCode.parse(-1), isNull);
    expect(RecordPanelPhotoCode.parse('unknown'), isNull);

    final channel = const MethodChannel(kRecordPanelChannelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    Object? commandReply;
    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      calls.add(call);
      if (call.method == 'command') return commandReply;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final gateway = MethodChannelRecordPanelGateway();
    final received = <(String, Map<Object?, Object?>)>[];
    gateway.attach((String method, Map<Object?, Object?> args) async {
      received.add((method, args));
    });
    addTearDown(gateway.detach);

    await gateway.sendOverlayReady(engineEpoch: 123);
    await gateway.sendInteractive(sessionId: 4);
    commandReply = true;
    expect(
      await gateway.sendCommand(
        sessionId: 4,
        requestId: 7,
        type: RecordPanelCommandType.save,
        body: <String, Object?>{'amountCents': 250},
      ),
      isTrue,
    );
    commandReply = <Object?, Object?>{'accepted': true};
    expect(
      await gateway.sendCommand(
        sessionId: 4,
        requestId: 8,
        type: 'dismiss',
        body: <String, Object?>{},
      ),
      isTrue,
    );
    commandReply = <Object?, Object?>{'accepted': false};
    expect(
      await gateway.sendCommand(
        sessionId: 4,
        requestId: 9,
        type: 'dismiss',
        body: <String, Object?>{},
      ),
      isFalse,
    );
    await gateway.sendBackHandled(sessionId: 4, backToken: 'back-1');
    await gateway.sendCloseAck(sessionId: 4);

    expect(calls.map((MethodCall c) => c.method).toList(), <String>[
      'overlayReady',
      'interactive',
      'command',
      'command',
      'command',
      'backHandled',
      'closeAck',
    ]);
    final overlayArgs = calls[0].arguments as Map<Object?, Object?>;
    expect(overlayArgs['engineEpoch'], 123);
    final interactiveArgs = calls[1].arguments as Map<Object?, Object?>;
    expect(interactiveArgs['sessionId'], 4);
    final commandArgs = calls[2].arguments as Map<Object?, Object?>;
    expect(commandArgs['sessionId'], 4);
    expect(commandArgs['requestId'], 7);
    expect(commandArgs['type'], 'save');
    expect(commandArgs['body'], <String, Object?>{'amountCents': 250});
    final backArgs = calls[5].arguments as Map<Object?, Object?>;
    expect(backArgs['sessionId'], 4);
    expect(backArgs['backToken'], 'back-1');
    final ackArgs = calls[6].arguments as Map<Object?, Object?>;
    expect(ackArgs['sessionId'], 4);

    // 宿主 → Dart 入站分发。
    final codec = const StandardMethodCodec();
    await messenger.handlePlatformMessage(
      kRecordPanelChannelName,
      codec.encodeMethodCall(
        const MethodCall('open', <String, Object?>{
          'protocol': 1,
          'sessionId': 5,
          'payloadVersion': 2,
          'payloadJson': '{}',
        }),
      ),
      (ByteData? _) {},
    );
    expect(received.length, 1);
    expect(received.first.$1, 'open');
    expect(received.first.$2['sessionId'], 5);
    expect(received.first.$2['protocol'], 1);
    // 非 map 参数按空 map 处理，不崩。
    await messenger.handlePlatformMessage(
      kRecordPanelChannelName,
      codec.encodeMethodCall(const MethodCall('back', 'not-a-map')),
      (ByteData? _) {},
    );
    expect(received.length, 2);
    expect(received[1].$1, 'back');
    expect(received[1].$2, isEmpty);

    // detach 后不再接收入站。
    gateway.detach();
    await messenger.handlePlatformMessage(
      kRecordPanelChannelName,
      codec.encodeMethodCall(const MethodCall('abort', <String, Object?>{})),
      (ByteData? _) {},
    );
    expect(received.length, 2);
  });
}
