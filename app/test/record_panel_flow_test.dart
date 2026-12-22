// 悬浮记账面板流程测试：自动/快速、分类、账户、保存/草稿、照片、时间、返回与关闭。
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/pickers/photo_source_sheet.dart';
import 'package:rstar_flutter/src/record/widgets/record_keypad.dart';
import 'package:rstar_flutter/src/record/widgets/record_time_row.dart';

import 'panel_harness.dart';

const RstarStringsZh _zh = RstarStringsZh();

Future<int> _addPhoto(
  WidgetTester tester,
  FakeRecordPanelGateway gateway, {
  String source = 'gallery',
  int photoId = 100,
  String path = '/tmp/synthetic-panel-photo.jpg',
  String? code,
}) async {
  final before = gateway.commandsOfType('pickPhoto').length;
  final add = find.byIcon(Icons.add_a_photo_outlined);
  await tester.ensureVisible(add);
  await tester.pumpAndSettle();
  await tester.tap(add);
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(
      source == 'camera' ? photoSourceCameraKey : photoSourceGalleryKey,
    ),
  );
  await tester.pumpAndSettle();
  final commands = gateway.commandsOfType('pickPhoto');
  expect(commands.length, before + 1);
  final command = commands.last;
  expect(command.body['source'], source);
  await emitPhotoResult(
    tester,
    gateway,
    requestId: command.requestId,
    code: code ?? 'picked',
    photoId: photoId,
    path: path,
  );
  await tester.pumpAndSettle();
  return command.requestId;
}

void main() {
  testWidgets('overlayReady 每 engine 一次，interactive 只在首帧 raster 后每会话一次', (
    tester,
  ) async {
    final gateway = FakeRecordPanelGateway();
    final rasters = <Completer<void>>[];
    Future<void> waitForRaster() {
      final completer = Completer<void>();
      rasters.add(completer);
      return completer.future;
    }

    await pumpPanelApp(
      tester,
      gateway: gateway,
      waitForFirstRaster: waitForRaster,
    );
    expect(gateway.overlayReadyEpochs, <int>[77]);
    expect(gateway.interactiveSessions, isEmpty);
    expect(gateway.attachCount, 1);

    await emitOpen(tester, gateway, sessionId: 1);
    expect(rasters.length, 1);
    expect(gateway.interactiveSessions, isEmpty);

    rasters.first.complete();
    await tester.pump();
    expect(gateway.interactiveSessions, <int>[1]);
    await tester.pump();

    // 新会话：overlayReady 不再重发，interactive 重新按本会话 raster 门控。
    await emitOpen(
      tester,
      gateway,
      sessionId: 2,
      payload: panelPayload(quick: true),
    );
    expect(gateway.overlayReadyEpochs, <int>[77]);
    expect(rasters.length, 2);
    expect(gateway.interactiveSessions, <int>[1]);
    rasters[1].complete();
    await tester.pump();
    expect(gateway.interactiveSessions, <int>[1, 2]);
    await tester.pump();
  });

  testWidgets('自动面板：字段、唯一操作栏、无键盘保存键，保存命令与关闭回执', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(remark: '旧备注'),
    );

    expect(find.byKey(const ValueKey<String>('record.panel.full')), findsOne);
    expect(find.text(_zh.recordPanelAutoTitle), findsOneWidget);
    expect(find.text('日常账本'), findsOneWidget);
    expect(find.text(_zh.kindExpense), findsOneWidget);
    expect(find.text(_zh.kindIncome), findsOneWidget);
    expect(find.text(_zh.kindTransfer), findsOneWidget);
    expect(find.text('借款'), findsNothing);
    expect(find.text(_zh.commonCategories), findsOneWidget);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.categoryRowValue')),
          )
          .data,
      '早餐',
    );
    expect(find.text('现金'), findsOneWidget);
    expect(find.text('旧备注'), findsOneWidget);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '0/9',
    );

    // 首页额外字段不渲染。
    expect(find.text(_zh.paid), findsNothing);
    expect(find.text(_zh.received), findsNothing);
    expect(find.text(_zh.reimburseTitle), findsNothing);
    expect(find.text(_zh.includeInBudgetLabel), findsNothing);
    expect(find.text(_zh.saveDraft), findsOneWidget);

    // 每个动作恰好一个入口；金额键盘不含保存/草稿/取消键。
    expect(
      find.byKey(const ValueKey<String>('record.action.cancel')),
      findsOne,
    );
    expect(find.byKey(const ValueKey<String>('record.action.save')), findsOne);
    expect(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
      findsOne,
    );
    final keypad = find.byType(RecordKeypad);
    expect(keypad, findsOneWidget);
    for (final key in <String>[
      'record.action.cancel',
      'record.action.save',
      'record.action.saveDraft',
    ]) {
      expect(
        find.descendant(
          of: keypad,
          matching: find.byKey(ValueKey<String>(key)),
        ),
        findsNothing,
      );
    }

    await tapKeypadDigit(tester, 1);
    await tapKeypadDigit(tester, 2);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('record.panel.amount')),
        matching: find.text('12'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();

    final save = gateway.lastCommandOfType('save')!;
    expect(save.sessionId, 1);
    expect(save.requestId, greaterThan(0));
    expect(save.body['mode'], 'auto');
    expect(save.body['draftId'], 101);
    expect(save.body.containsKey('bookId'), isFalse);
    expect(save.body['kind'], 0);
    expect(save.body['amountCents'], 1200);
    expect(save.body['categoryId'], 0);
    expect(save.body['categoryExplicit'], false);
    expect(save.body['accountId'], 1);
    expect(save.body['targetAccountId'], 0);
    expect(save.body['remark'], '旧备注');
    expect(save.body['photoIds'], <int>[]);
    expect(save.body['occurredAtMs'], 1760000100000);

    // 保存中状态可读但非 liveRegion；输入保留。
    expect(find.byKey(const ValueKey<String>('record.panel.saving')), findsOne);
    expect(find.text(_zh.recordPanelSaving), findsOneWidget);

    await emitCommandResult(
      tester,
      gateway,
      requestId: save.requestId,
      type: 'save',
      code: 0,
    );
    await emitClose(tester, gateway, sessionId: 1);
    expect(gateway.closeAcks, <int>[1]);

    // 重复 close 只接受第一次。
    await emitClose(tester, gateway, sessionId: 1, settle: false);
    await tester.pumpAndSettle();
    expect(gateway.closeAcks, <int>[1]);
  });

  testWidgets('快速面板：无存草稿键，保存命令带 bookId，取消只 dismiss', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true, bookId: 7, accountId: 2),
    );
    expect(find.text(_zh.recordPanelQuickTitle), findsOneWidget);
    expect(find.text(_zh.saveDraft), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('record.action.cancel')),
      findsOne,
    );
    expect(find.byKey(const ValueKey<String>('record.action.save')), findsOne);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.categoryRowValue')),
          )
          .data,
      _zh.recordPanelQuickChooseCategory,
    );

    await tapKeypadDigit(tester, 5);
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['mode'], 'quick');
    expect(save.body.containsKey('draftId'), isFalse);
    expect(save.body['bookId'], 7);
    expect(save.body['amountCents'], 500);
    expect(save.body['categoryId'], 0);
    expect(save.body['categoryExplicit'], false);
    expect(save.body['accountId'], 2);
    expect(save.body['kind'], 0);
    await emitCommandResult(
      tester,
      gateway,
      requestId: save.requestId,
      type: 'save',
      code: 0,
    );
    await emitClose(tester, gateway, sessionId: 1);
    expect(gateway.closeAcks, <int>[1]);
  });

  testWidgets('快速取消发送 dismiss；自动头部关闭与遮罩只 dismiss 保留草稿', (tester) async {
    // 快速取消。
    final quickGateway = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.cancel')),
    );
    await tester.pump();
    expect(quickGateway.commandsOfType('dismiss').length, 1);
    expect(quickGateway.commandsOfType('discardAndClose'), isEmpty);
    expect(quickGateway.commandsOfType('dismiss').single.body, isEmpty);
    await emitClose(tester, quickGateway, sessionId: 1);
    expect(quickGateway.closeAcks, <int>[1]);

    // 自动头部 ✕：dismiss 保留草稿。
    final closeGateway = await openDefaultPanel(tester);
    await tester.tap(find.byKey(const ValueKey<String>('record.panel.close')));
    await tester.pump();
    expect(closeGateway.commandsOfType('dismiss').length, 1);
    expect(closeGateway.commandsOfType('dismiss').single.body, isEmpty);
    expect(closeGateway.commandsOfType('discardAndClose'), isEmpty);
    await emitClose(tester, closeGateway, sessionId: 1);

    // 自动遮罩点击：同样 dismiss。
    final barrierGateway = await openDefaultPanel(tester);
    await tester.tapAt(const Offset(4, 4));
    await tester.pump();
    expect(barrierGateway.commandsOfType('dismiss').length, 1);
    expect(barrierGateway.commandsOfType('discardAndClose'), isEmpty);
    await emitClose(tester, barrierGateway, sessionId: 1);

    // 自动操作栏取消：discardAndClose 带 draftId。
    final cancelGateway = await openDefaultPanel(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.cancel')),
    );
    await tester.pump();
    final discard = cancelGateway.lastCommandOfType('discardAndClose')!;
    expect(discard.body['draftId'], 101);
    expect(cancelGateway.commandsOfType('dismiss'), isEmpty);
    await emitClose(tester, cancelGateway, sessionId: 1);
    expect(cancelGateway.closeAcks, <int>[1]);
  });

  testWidgets('分类：suggested 只显示，显式选择/新建才回传正数，切类型清空', (tester) async {
    final gateway = await openDefaultPanel(tester);
    await tapKeypadDigit(tester, 8);

    // 未触碰：回传 categoryId=0 且 categoryExplicit=false。
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final first = gateway.lastCommandOfType('save')!;
    expect(first.body['categoryId'], 0);
    expect(first.body['categoryExplicit'], false);
    await emitCommandResult(
      tester,
      gateway,
      requestId: first.requestId,
      type: 'save',
      code: 1,
    );
    await tester.pump();
    expect(find.text(_zh.recordPanelAutoResultFailed), findsOneWidget);

    // 点常用分类 chip：显式选择。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.categoryChip.12')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final second = gateway.lastCommandOfType('save')!;
    expect(second.requestId, greaterThan(first.requestId));
    expect(second.body['categoryId'], 12);
    expect(second.body['categoryExplicit'], true);
    await emitCommandResult(
      tester,
      gateway,
      requestId: second.requestId,
      type: 'save',
      code: 2,
    );
    await tester.pump();
    expect(
      find.text(_zh.recordPanelAutoResultBookCurrencyMismatch),
      findsOneWidget,
    );

    // 切到收入：分类清空（回到 0/false），常用网格换成收入常用。
    await tester.tap(find.text(_zh.kindIncome));
    await tester.pump();
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.categoryRowValue')),
          )
          .data,
      _zh.recordPanelAutoChooseCategory,
    );
    expect(
      find.byKey(const ValueKey<String>('record.categoryChip.31')),
      findsOne,
    );
    expect(
      find.byKey(const ValueKey<String>('record.categoryChip.12')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final third = gateway.lastCommandOfType('save')!;
    expect(third.body['kind'], 1);
    expect(third.body['categoryId'], 0);
    expect(third.body['categoryExplicit'], false);
    await emitCommandResult(
      tester,
      gateway,
      requestId: third.requestId,
      type: 'save',
      code: 3,
    );
    await tester.pump();
    expect(
      find.text(_zh.recordPanelAutoResultCurrencyUnavailable),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('record.panel.amount')),
        matching: find.text('8'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('分类选择器：键盘互斥、选择与新建经宿主命令、负码转可读错误', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);
    await tapKeypadDigit(tester, 9);

    // 打开分类选择器：键盘隐藏。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.categoryRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsNothing);
    expect(find.byKey(const ValueKey<String>('categoryPicker.add')), findsOne);

    // 关闭选择器（遮罩）恢复键盘与焦点。
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOne);

    // 重新打开并选择「地铁」（跨一级组）：选择器项在双列列表内。
    await tapVisible(
      tester,
      find.byKey(const ValueKey<String>('record.panel.categoryRow')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(DualPanePicker.groupListKey),
        matching: find.text('交通'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(DualPanePicker.itemListKey),
        matching: find.text('地铁'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOne);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.categoryRowValue')),
          )
          .data,
      '地铁',
    );

    // 新建二级分类：负错误码 -1..-4 均显示可读错误，不显示原始码。
    await tapVisible(
      tester,
      find.byKey(const ValueKey<String>('record.panel.categoryRow')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('categoryPicker.add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_zh.newCategoryUnder('交通')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('categoryPicker.nameField')),
      '咖啡',
    );
    for (final code in <int>[-1, -2, -3, -4]) {
      await tester.tap(
        find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
      );
      await tester.pump();
      final cmd = gateway.lastCommandOfType('createCategory')!;
      expect(cmd.body['groupId'], 2);
      expect(cmd.body['detailType'], 0);
      expect(cmd.body['name'], '咖啡');
      expect(cmd.body.containsKey('bookId'), isFalse);
      await emitCommandResult(
        tester,
        gateway,
        requestId: cmd.requestId,
        type: 'createCategory',
        code: code,
      );
      await tester.pumpAndSettle();
      final expected = code == -1
          ? _zh.enterName
          : code == -2
          ? _zh.duplicateCategoryName
          : _zh.msgSaveFailed;
      expect(find.text(expected), findsOneWidget);
      expect(find.textContaining('-$code'), findsNothing);
    }
    // 成功新建：宿主返回正 id，选择器本地插入并回填显式分类。
    await tester.tap(
      find.byKey(const ValueKey<String>('categoryPicker.nameSave')),
    );
    await tester.pump();
    final successCmd = gateway.lastCommandOfType('createCategory')!;
    await emitCommandResult(
      tester,
      gateway,
      requestId: successCmd.requestId,
      type: 'createCategory',
      code: 51,
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOne);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.categoryRowValue')),
          )
          .data,
      '咖啡',
    );
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['categoryId'], 51);
    expect(save.body['categoryExplicit'], true);
    handle.dispose();
  });

  testWidgets('账户与转账：选择器回填、转账两端不同校验与保存字段', (tester) async {
    final gateway = await openDefaultPanel(tester);
    await tapKeypadDigit(tester, 3);

    // 单选账户：切到储蓄卡。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.accountRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsNothing);
    await tester.tap(find.text('储蓄卡').last);
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOne);
    expect(find.text('储蓄卡'), findsOneWidget);

    // 切到转账：分类行消失，显示转出/转入。
    await tester.tap(find.text(_zh.kindTransfer));
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('record.panel.categoryRow')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('record.panel.transferRow')),
      findsOne,
    );
    // 初始转出=2（继承单选），转入=0。
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.text(_zh.msgSelectTargetAccount), findsOneWidget);

    // 选择与转出相同的账户：本地报同账户错误。
    final transfer = find.byKey(
      const ValueKey<String>('record.panel.transferRow'),
    );
    final fromSpot = tester.getCenter(transfer).translate(-60, 0);
    final toSpot = tester.getCenter(transfer).translate(60, 0);
    await tester.tapAt(toSpot);
    await tester.pumpAndSettle();
    await tester.tap(find.text('储蓄卡').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.text(_zh.msgSameAccounts), findsOneWidget);

    // 改选转入=现金（id 1），保存成功。
    await tester.tapAt(toSpot);
    await tester.pumpAndSettle();
    await tester.tap(find.text('现金').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['kind'], 2);
    expect(save.body['accountId'], 2);
    expect(save.body['targetAccountId'], 1);
    expect(save.body['categoryId'], 0);
    expect(save.body['categoryExplicit'], false);
    expect(fromSpot, isNotNull);
  });

  testWidgets('存草稿：无改动直接发送并关闭；改备注需确认，取消留面板', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(remark: '原备注'),
    );

    // 无改动无照片：不弹确认，直接发送 saveDraftClose。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('record.panel.draftDialog')),
      findsNothing,
    );
    final direct = gateway.lastCommandOfType('saveDraftClose')!;
    expect(direct.body['draftId'], 101);
    await emitCommandResult(
      tester,
      gateway,
      requestId: direct.requestId,
      type: 'saveDraftClose',
      code: 0,
    );
    await emitClose(tester, gateway, sessionId: 1);
    expect(gateway.closeAcks, <int>[1]);

    // 备注改动：弹确认；取消不发送命令。
    final changedGateway = await openDefaultPanel(
      tester,
      payload: panelPayload(remark: '原备注'),
    );
    await tapVisible(
      tester,
      find.byKey(const ValueKey<String>('record.panel.remarkRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsNothing);
    await tester.enterText(find.byType(TextField), '新备注');
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text(_zh.save),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOne);
    expect(find.text('新备注'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('record.panel.draftDialog')),
      findsOne,
    );
    expect(find.text(_zh.recordPanelSaveDraftConfirm), findsOneWidget);
    expect(find.byType(RecordKeypad), findsNothing);
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.draftCancel')),
    );
    await tester.pumpAndSettle();
    expect(changedGateway.commandsOfType('saveDraftClose'), isEmpty);
    expect(find.byType(RecordKeypad), findsOne);

    // 再次点存草稿并确认：发送 saveDraftClose；宿主回 0 后 Toast+close。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.draftConfirm')),
    );
    await tester.pumpAndSettle();
    final confirm = changedGateway.lastCommandOfType('saveDraftClose')!;
    expect(confirm.body['draftId'], 101);
    await emitCommandResult(
      tester,
      changedGateway,
      requestId: confirm.requestId,
      type: 'saveDraftClose',
      code: 0,
    );
    await emitClose(tester, changedGateway, sessionId: 1);
    expect(changedGateway.closeAcks, <int>[1]);
  });

  testWidgets('存草稿：照片非空需确认；照片在途显示 photoBusy 且不弹框不发命令', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);

    // 先发起取图但不回结果 → photoBusy。
    await tapVisible(tester, find.byIcon(Icons.add_a_photo_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();
    final pick = gateway.lastCommandOfType('pickPhoto')!;
    expect(pick.body['source'], 'gallery');

    // 照片忙期间：存草稿只提示 photoBusy，不弹确认也不发命令。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('record.panel.draftDialog')),
      findsNothing,
    );
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoBusy), findsOneWidget);
    expect(gateway.commandsOfType('saveDraftClose'), isEmpty);

    // 照片忙期间点保存：同样只提示，不发送 save。
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoBusy), findsOne);

    // 取消取图：不新增照片，提示清除。
    await emitPhotoResult(tester, gateway, requestId: pick.requestId, code: 1);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoBusy), findsNothing);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '0/9',
    );

    // 加一张照片后：备注未改但照片非空 → 必须确认。
    await _addPhoto(tester, gateway, source: 'camera', photoId: 7);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '1/9',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.saveDraft')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('record.panel.draftDialog')),
      findsOne,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.draftConfirm')),
    );
    await tester.pumpAndSettle();
    final draft = gateway.lastCommandOfType('saveDraftClose')!;
    expect(draft.body['draftId'], 101);
    await emitCommandResult(
      tester,
      gateway,
      requestId: draft.requestId,
      type: 'saveDraftClose',
      code: 0,
    );
    await emitClose(tester, gateway, sessionId: 1);
    expect(gateway.closeAcks, <int>[1]);
    handle.dispose();
  });

  testWidgets('照片：来源、删除、取消/错误码提示、上限 9 与删除后列表', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '0/9',
    );

    // 相册取图成功。
    await _addPhoto(tester, gateway, source: 'gallery', photoId: 11);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '1/9',
    );
    final deleteFinder = find.bySemanticsLabel(_zh.recordPanelPhotoDelete);
    expect(deleteFinder, findsOneWidget);
    await tapVisible(tester, deleteFinder);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '0/9',
    );

    // 错误码映射为可读 liveRegion 提示；取消不改变列表不提示。
    final codes = <String, String>{
      'unavailable': _zh.recordPanelPhotoUnavailable,
      'empty': _zh.recordPanelPhotoEmpty,
      'too_large': _zh.recordPanelPhotoTooLarge,
      'failed': _zh.recordPanelPhotoFailed,
    };
    for (final entry in codes.entries) {
      await _addPhoto(tester, gateway, code: entry.key);
      expect(find.bySemanticsLabel(entry.value), findsOne);
    }
    await _addPhoto(tester, gateway, code: 'canceled');
    expect(find.byType(RecordKeypad), findsOne);

    // 上传到 9 张后再点添加：提示上限且不发 pickPhoto。
    for (var i = 1; i <= 9; i++) {
      final before = gateway.commandsOfType('pickPhoto').length;
      await tapVisible(tester, find.byIcon(Icons.add_a_photo_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(photoSourceGalleryKey));
      await tester.pump();
      final commands = gateway.commandsOfType('pickPhoto');
      expect(commands.length, before + 1);
      await emitPhotoResult(
        tester,
        gateway,
        requestId: commands.last.requestId,
        code: 0,
        photoId: 1000 + i,
        path: '/tmp/synthetic-$i.jpg',
      );
      await tester.pumpAndSettle();
    }
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.photoCount')),
          )
          .data,
      '9/9',
    );
    final beforeLimit = gateway.commandsOfType('pickPhoto').length;
    final addFinder = find.byIcon(Icons.add_a_photo_outlined);
    await tester.ensureVisible(addFinder);
    await tester.pumpAndSettle();
    await tester.tap(addFinder);
    await tester.pumpAndSettle();
    expect(gateway.commandsOfType('pickPhoto').length, beforeLimit);
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoLimit), findsOne);
    expect(find.byKey(photoSourceGalleryKey), findsNothing);
    handle.dispose();
  });

  testWidgets('保存校验：空金额/转账同账户本地拦截，错误 liveRegion 贴近字段', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);

    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.msgEnterAmount), findsOneWidget);
    expect(
      tester
          .getSemantics(find.bySemanticsLabel(_zh.msgEnterAmount))
          .getSemanticsData()
          .flagsCollection
          .isLiveRegion,
      isTrue,
    );

    await tapKeypadDigit(tester, 6);
    expect(find.bySemanticsLabel(_zh.msgEnterAmount), findsNothing);

    // 转账同账户。
    await tester.tap(find.text(_zh.kindTransfer));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.msgSelectTargetAccount), findsOne);

    final toAccount = find.byKey(
      const ValueKey<String>('record.panel.transferTo'),
    );
    await tapVisible(tester, toAccount);
    await tester.pumpAndSettle();
    await tester.tap(find.text('现金').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.msgSameAccounts), findsOne);
    handle.dispose();
  });

  testWidgets('保存失败保留输入并可重试；同步拒绝显示保存失败；未知码只允许关闭', (tester) async {
    final handle = tester.ensureSemantics();

    // 同步拒绝。
    final rejected = await openDefaultPanel(tester);
    rejected.onCommand = (PanelCommand command) => false;
    await tapKeypadDigit(tester, 4);
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(_zh.msgSaveFailed), findsOne);
    expect(rejected.commandsOfType('save').length, 1);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('record.panel.amount')),
        matching: find.text('4'),
      ),
      findsOneWidget,
    );

    // 明确失败（自动 code 2）后允许重试，requestId 递增。
    rejected.onCommand = null;
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final retry = rejected.lastCommandOfType('save')!;
    expect(
      retry.requestId,
      greaterThan(rejected.commandsOfType('save').first.requestId),
    );
    await emitCommandResult(
      tester,
      rejected,
      requestId: retry.requestId,
      type: 'save',
      code: 2,
    );
    await tester.pump();
    expect(
      find.bySemanticsLabel(_zh.recordPanelAutoResultBookCurrencyMismatch),
      findsOne,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('record.panel.amount')),
        matching: find.text('4'),
      ),
      findsOneWidget,
    );

    // 未知码：只允许关闭，保存/取消/存草稿禁用，头部 ✕ 仍可 dismiss。
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final unknown = rejected.lastCommandOfType('save')!;
    await emitCommandResult(
      tester,
      rejected,
      requestId: unknown.requestId,
      type: 'save',
      code: 99,
    );
    await tester.pump();
    expect(find.bySemanticsLabel(_zh.recordPanelResultUnknown), findsOne);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('record.action.save')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey<String>('record.action.cancel')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('record.action.saveDraft')),
          )
          .onPressed,
      isNull,
    );
    final savesBefore = rejected.commandsOfType('save').length;
    await tester.tap(
      find.byKey(const ValueKey<String>('record.action.save')),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(rejected.commandsOfType('save').length, savesBefore);
    await tester.tap(find.byKey(const ValueKey<String>('record.panel.close')));
    await tester.pump();
    expect(rejected.commandsOfType('dismiss').length, 1);

    // 快速结果码 1..7 文案映射（界面示例 code 5，其余由 l10n parity 覆盖）。
    final quick = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true),
    );
    await tapKeypadDigit(tester, 2);
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final quickSave = quick.lastCommandOfType('save')!;
    await emitCommandResult(
      tester,
      quick,
      requestId: quickSave.requestId,
      type: 'save',
      code: 5,
    );
    await tester.pump();
    expect(find.bySemanticsLabel(_zh.recordPanelQuickResultTransfer), findsOne);
    expect(find.text(_zh.recordPanelQuickResultTransfer), findsOneWidget);
    handle.dispose();
  });

  testWidgets('保存中：输入/关闭/返回锁定，取消存草稿忽略；失败后恢复', (tester) async {
    final gateway = await openDefaultPanel(tester);
    await tapKeypadDigit(tester, 7);
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;

    expect(find.byKey(const ValueKey<String>('record.panel.saving')), findsOne);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('record.action.save')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('record.action.saveDraft')),
          )
          .onPressed,
      isNull,
    );
    final closeButton = tester.widget<IconButton>(
      find.byKey(const ValueKey<String>('record.panel.close')),
    );
    expect(closeButton.onPressed, isNull);
    // 键盘禁用：点数字不改变金额。
    await tester.tap(
      find.descendant(of: find.byType(RecordKeypad), matching: find.text('9')),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('record.panel.amount')),
        matching: find.text('79'),
      ),
      findsNothing,
    );
    // 返回在保存中被忽略，也不发 dismiss。
    await gateway.emit('back', <Object?, Object?>{
      'sessionId': 1,
      'backToken': 't1',
    });
    await tester.pump();
    expect(gateway.commandsOfType('dismiss'), isEmpty);
    expect(gateway.backHandled, isEmpty);

    await emitCommandResult(
      tester,
      gateway,
      requestId: save.requestId,
      type: 'save',
      code: 1,
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('record.panel.saving')),
      findsNothing,
    );
    expect(find.bySemanticsLabel(_zh.recordPanelAutoResultFailed), findsOne);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('record.action.save')),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('快速记账：失败码 1..7 全部映射可读文案，输入保留后可再保存', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true),
      closeAnimationDuration: Duration.zero,
    );
    await tapKeypadDigit(tester, 2);
    final requestIds = <int>[];
    for (var code = 1; code <= 7; code++) {
      await tester.tap(
        find.byKey(const ValueKey<String>('record.action.save')),
      );
      await tester.pump();
      final command = gateway.lastCommandOfType('save')!;
      requestIds.add(command.requestId);
      await emitCommandResult(
        tester,
        gateway,
        requestId: command.requestId,
        type: 'save',
        code: code,
      );
      await tester.pump();
      expect(
        find.bySemanticsLabel(_zh.recordPanelQuickResultText(code)),
        findsOne,
      );
      expect(
        tester
            .widget<Text>(
              find.descendant(
                of: find.byKey(const ValueKey<String>('record.panel.amount')),
                matching: find.text('2'),
              ),
            )
            .data,
        '2',
      );
    }
    expect(requestIds.toSet().length, 7);
    expect(gateway.commandsOfType('save').length, 7);
  });

  testWidgets('时间：初始用 timeMs>0 或 panelOpenMs；旋转只取消时间 route 且保留字段与旧值', (
    tester,
  ) async {
    const legacyTime = 1750000000000;
    const panelOpen = 1760000100000;
    final zhLabel = recordOccurredLabel(legacyTime, _zh);
    final openLabel = recordOccurredLabel(panelOpen, _zh);

    // timeMs > 0 用旧值。
    final withTime = await openDefaultPanel(
      tester,
      payload: panelPayload(timeMs: legacyTime, panelOpenMs: panelOpen),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.timeValue')),
          )
          .data,
      zhLabel,
    );
    await tapKeypadDigit(tester, 5);

    // 打开时间滚轮：键盘隐藏。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.timeRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('dateTimeWheel.sheet')), findsOne);
    expect(find.byType(RecordKeypad), findsNothing);

    // 旋转（尺寸/方向变化）：route 取消返回 null，面板字段与时间旧值保留。
    tester.view.physicalSize = const Size(800, 400);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.byType(RecordKeypad), findsOne);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.timeValue')),
          )
          .data,
      zhLabel,
    );
    expect(
      find.byKey(const ValueKey<String>('record.panel.compact')),
      findsOne,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('record.panel.amount')),
        matching: find.text('5'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    expect(
      withTime.lastCommandOfType('save')!.body['occurredAtMs'],
      legacyTime,
    );

    // timeMs <= 0 用 panelOpenMs；确认滚轮后更新为所见值。
    final openTime = await openDefaultPanel(
      tester,
      payload: panelPayload(timeMs: 0, panelOpenMs: panelOpen),
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.timeValue')),
          )
          .data,
      openLabel,
    );
    await tapKeypadDigit(tester, 3);
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.timeRow')),
    );
    await tester.pumpAndSettle();
    final hour = tester.widget<Semantics>(
      find.byKey(const ValueKey<String>('dateTimeWheel.column.hour')),
    );
    hour.properties.onIncrease!.call();
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    final changedLabel = tester
        .widget<Text>(
          find.byKey(const ValueKey<String>('record.panel.timeValue')),
        )
        .data;
    expect(changedLabel, isNotNull);
    expect(changedLabel, isNot(openLabel));
    await tester.tap(find.byKey(const ValueKey<String>('record.action.save')));
    await tester.pump();
    final save = openTime.lastCommandOfType('save')!;
    expect(save.body['occurredAtMs'], isNot(panelOpen));
    expect(save.body['occurredAtMs'], greaterThan(0));
  });

  testWidgets('返回：内部 sheet 先 pop 并回 backHandled；根改发 dismiss；迟到 session 忽略', (
    tester,
  ) async {
    final gateway = await openDefaultPanel(tester);
    await tapKeypadDigit(tester, 1);

    // 打开账户选择器（内部 route）。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.accountRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsNothing);

    // 内部返回：pop sheet + backHandled(token)。
    await gateway.emit('back', <Object?, Object?>{
      'sessionId': 1,
      'backToken': 'back-1',
    });
    await tester.pumpAndSettle();
    expect(find.byType(RecordKeypad), findsOne);
    expect(gateway.backHandled.length, 1);
    expect(gateway.backHandled.single.backToken, 'back-1');
    expect(gateway.commandsOfType('dismiss'), isEmpty);

    // 根返回：发 dismiss 命令，不发 backHandled。
    await gateway.emit('back', <Object?, Object?>{
      'sessionId': 1,
      'backToken': 'back-2',
    });
    await tester.pump();
    expect(gateway.commandsOfType('dismiss').length, 1);
    expect(gateway.backHandled.length, 1);
    await emitClose(tester, gateway, sessionId: 1);
    expect(gateway.closeAcks, <int>[1]);
  });

  testWidgets('关闭：弹层打开时先收内部 route 再播退场；abort 单向清理不回应', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(timeMs: 1750000000000),
      closeAnimationDuration: const Duration(milliseconds: 160),
    );
    final oldLabel = tester
        .widget<Text>(
          find.byKey(const ValueKey<String>('record.panel.timeValue')),
        )
        .data;
    await tapKeypadDigit(tester, 6);

    // 时间滚轮打开时收到 close：取消 route（不改值），再退场并 closeAck 一次。
    await tester.tap(
      find.byKey(const ValueKey<String>('record.panel.timeRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('dateTimeWheel.sheet')), findsOne);

    await gateway.emit('close', <Object?, Object?>{
      'sessionId': 1,
      'reason': 'saved',
    });
    // 动画尚未走完时不应提前 ack。
    await tester.pump();
    expect(gateway.closeAcks, isEmpty);
    await tester.pumpAndSettle();
    expect(gateway.closeAcks, <int>[1]);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('record.panel.timeValue')),
          )
          .data,
      oldLabel,
    );

    // 新会话：abort 立即清空，不发任何回执；迟到消息忽略。
    final raster = Completer<void>();
    final second = await openDefaultPanel(
      tester,
      sessionId: 9,
      waitForFirstRaster: () => raster.future,
      closeAnimationDuration: const Duration(milliseconds: 160),
    );
    expect(second.overlayReadyEpochs, <int>[77]);
    expect(find.byKey(const ValueKey<String>('record.panel.full')), findsOne);
    await second.emit('abort', <Object?, Object?>{'sessionId': 9});
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('record.panel.full')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('record.panel.compact')),
      findsNothing,
    );
    // 迟到 raster、close、旧 session 消息都不产生副作用。
    raster.complete();
    await tester.pump();
    expect(second.interactiveSessions, isEmpty);
    await second.emit('close', <Object?, Object?>{'sessionId': 9});
    await tester.pumpAndSettle();
    expect(second.closeAcks, isEmpty);
    await second.emit('close', <Object?, Object?>{'sessionId': 1});
    await tester.pumpAndSettle();
    expect(second.closeAcks, isEmpty);
  });

  testWidgets(
    '会话校验：旧 session 的 commandResult/photoResult/back/insets/close 全部丢弃',
    (tester) async {
      final gateway = await openDefaultPanel(tester, sessionId: 1);
      await tapKeypadDigit(tester, 1);
      await tester.tap(
        find.byKey(const ValueKey<String>('record.action.save')),
      );
      await tester.pump();
      final oldSave = gateway.lastCommandOfType('save')!;

      // 新会话替换旧会话。
      await emitOpen(
        tester,
        gateway,
        sessionId: 2,
        payload: panelPayload(amountCents: 0, remark: '新会话'),
      );
      await tester.pumpAndSettle();
      expect(find.text('新会话'), findsOneWidget);

      // 旧会话迟到消息不生效。
      await emitCommandResult(
        tester,
        gateway,
        sessionId: 1,
        requestId: oldSave.requestId,
        type: 'save',
        code: 0,
      );
      await gateway.emit('photoResult', <Object?, Object?>{
        'sessionId': 1,
        'requestId': 1,
        'code': 0,
        'photoId': 3,
        'path': '/tmp/old.jpg',
      });
      await gateway.emit('back', <Object?, Object?>{
        'sessionId': 1,
        'backToken': 'old',
      });
      await gateway.emit('close', <Object?, Object?>{'sessionId': 1});
      await gateway.emit('appearanceChanged', <Object?, Object?>{
        'sessionId': 1,
        'appearance': panelAppearance(lang: 'en', themeMode: 'dark'),
      });
      await gateway.emit('insets', <Object?, Object?>{
        'sessionId': 1,
        'imeBottomPx': 300,
      });
      await tester.pumpAndSettle();
      expect(gateway.closeAcks, isEmpty);
      expect(gateway.backHandled, isEmpty);
      expect(find.text('新会话'), findsOneWidget);
      expect(gateway.commandsOfType('dismiss'), isEmpty);
      expect(find.text(_zh.recordPanelAutoTitle), findsOneWidget);
    },
  );
}
