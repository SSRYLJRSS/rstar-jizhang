// 悬浮记账面板流程测试：自动/快速、分类、账户、保存/草稿、照片、时间、返回与关闭。
library;

import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/pickers/photo_source_sheet.dart';
import 'package:rstar_flutter/src/record/widgets/record_keypad.dart';
import 'package:rstar_flutter/src/record/widgets/record_time_row.dart';

import 'panel_harness.dart';

const RstarStringsZh _zh = RstarStringsZh();

Finder _key(String key) => find.byKey(ValueKey<String>(key));

String _panelTitle(WidgetTester tester) =>
    tester.widget<Text>(_key('record.panel.title')).data!;

String _fieldText(WidgetTester tester, Finder field) => tester
    .widget<EditableText>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    )
    .controller
    .text;

String _amountText(WidgetTester tester) =>
    _fieldText(tester, panelAmountField());

String _remarkText(WidgetTester tester) =>
    _fieldText(tester, panelRemarkField());

Finder _accountChipIn(String stripKey, int accountId) => find.descendant(
  of: _key(stripKey),
  matching: find.byKey(ValueKey<String>('record.accountChip.$accountId')),
);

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

  testWidgets('自动面板：字段、两按钮无存草稿、系统金额输入，保存命令与关闭回执', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(remark: '旧备注'),
    );

    expect(_key('record.panel.full'), findsOne);
    expect(_panelTitle(tester), '${_zh.recordPanelAutoTitle} · 日常账本');
    expect(find.text(_zh.kindExpense), findsOneWidget);
    expect(find.text(_zh.kindIncome), findsOneWidget);
    expect(find.text(_zh.kindTransfer), findsOneWidget);
    expect(find.text('借款'), findsNothing);
    expect(_key('record.groupedCategoryGroupChip.1'), findsOne);
    expect(_key('record.groupedCategoryGroupChip.2'), findsOne);
    expect(_key('record.groupedCategoryChip.11'), findsOne);
    expect(_key('record.panel.allCategories'), findsOne);
    expect(find.text('现金'), findsOneWidget);
    expect(_remarkText(tester), '旧备注');
    expect(tester.widget<Text>(_key('record.panel.photoCount')).data, '0/9');

    // 首页额外字段不渲染。
    expect(find.text(_zh.paid), findsNothing);
    expect(find.text(_zh.received), findsNothing);
    expect(find.text(_zh.reimburseTitle), findsNothing);
    expect(find.text(_zh.includeInBudgetLabel), findsNothing);
    // 自动模式也不再显示存草稿入口，不挂载自绘键盘。
    expect(find.text(_zh.saveDraft), findsNothing);
    expect(_key('record.action.saveDraft'), findsNothing);
    expect(find.byType(RecordKeypad), findsNothing);

    // 每个动作恰好一个入口。
    expect(_key('record.action.cancel'), findsOne);
    expect(_key('record.action.save'), findsOne);

    await enterPanelAmount(tester, '12');
    expect(_amountText(tester), '12.00');
    await tester.tap(_key('record.action.save'));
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

  testWidgets('快速面板：两按钮无存草稿，保存命令带 bookId，取消只 dismiss', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true, bookId: 7, accountId: 2),
    );
    expect(_panelTitle(tester), '${_zh.recordPanelQuickTitle} · 日常账本');
    expect(find.text(_zh.saveDraft), findsNothing);
    expect(_key('record.action.saveDraft'), findsNothing);
    expect(_key('record.action.cancel'), findsOne);
    expect(_key('record.action.save'), findsOne);
    expect(find.byType(RecordKeypad), findsNothing);
    // 快速未显式选分类：网格可见但无选中分类。
    expect(_key('record.groupedCategoryChip.11'), findsOne);
    final handle = tester.ensureSemantics();
    expect(
      tester
          .getSemantics(_key('record.groupedCategoryChip.11'))
          .getSemanticsData()
          .flagsCollection
          .isSelected,
      isNot(Tristate.isTrue),
    );
    handle.dispose();

    await enterPanelAmount(tester, '5');
    await tester.tap(_key('record.action.save'));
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
    await enterPanelAmount(tester, '8');

    // 未触碰：回传 categoryId=0 且 categoryExplicit=false。
    await tester.tap(_key('record.action.save'));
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

    // 点分组网格分类 chip：显式选择。
    await tester.tap(_key('record.groupedCategoryChip.12'));
    await tester.pump();
    await tester.tap(_key('record.action.save'));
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

    // 切到收入：分类清空（回到 0/false），分组网格换成收入分组。
    await tester.tap(find.text(_zh.kindIncome));
    await tester.pump();
    expect(_key('record.groupedCategoryGroupChip.3'), findsOne);
    expect(_key('record.groupedCategoryChip.31'), findsOne);
    expect(_key('record.groupedCategoryChip.12'), findsNothing);
    await tester.tap(_key('record.action.save'));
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
    expect(_amountText(tester), '8.00');
  });

  testWidgets('分类选择器：全部分类收键盘、选择与新建经宿主命令、负码转可读错误', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '9');

    // 点金额框弹系统键盘；打开全部分类前先收键盘。
    await tester.tap(panelAmountField());
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    await tapVisible(tester, _key('record.panel.allCategories'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(find.byType(RecordKeypad), findsNothing);
    expect(_key('categoryPicker.add'), findsOne);

    // 关闭选择器（遮罩）焦点回到全部分类入口。
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    await tester.pump();
    expect(_key('categoryPicker.add'), findsNothing);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'record.panel.category',
    );

    // 重新打开并选择「地铁」（跨一级组）：选择器项在双列列表内。
    await tapVisible(tester, _key('record.panel.allCategories'));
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
    expect(_key('categoryPicker.add'), findsNothing);
    expect(_key('record.groupedCategoryChip.21'), findsOne);
    expect(
      tester
          .getSemantics(_key('record.groupedCategoryChip.21'))
          .getSemanticsData()
          .flagsCollection
          .isSelected,
      Tristate.isTrue,
    );

    // 新建二级分类：负错误码 -1..-4 均显示可读错误，不显示原始码。
    await tapVisible(tester, _key('record.panel.allCategories'));
    await tester.pumpAndSettle();
    await tester.tap(_key('categoryPicker.add'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_zh.newCategoryUnder('交通')));
    await tester.pumpAndSettle();
    await tester.enterText(_key('categoryPicker.nameField'), '咖啡');
    for (final code in <int>[-1, -2, -3, -4]) {
      await tester.tap(_key('categoryPicker.nameSave'));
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
    await tester.tap(_key('categoryPicker.nameSave'));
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
    expect(_key('categoryPicker.add'), findsNothing);
    expect(_key('record.groupedCategoryChip.51'), findsOne);
    expect(find.text('咖啡'), findsOneWidget);
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['categoryId'], 51);
    expect(save.body['categoryExplicit'], true);
    handle.dispose();
  });

  testWidgets('账户与转账：chip 单选、转账两端不同校验与保存字段', (tester) async {
    final gateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '3');

    // 单选账户：点储蓄卡 chip。
    await tapVisible(tester, _key('record.accountChip.2'));
    expect(find.text('储蓄卡'), findsOneWidget);

    // 切到转账：分类区隐藏，显示转出/转入双端 chips。
    await tapVisible(tester, find.text(_zh.kindTransfer));
    expect(_key('record.panel.categorySection'), findsNothing);
    expect(_key('record.panel.transferSection'), findsOne);
    expect(_key('record.panel.transferFrom'), findsOne);
    expect(_key('record.panel.transferTo'), findsOne);
    // 初始转出=2（继承单选），转入=0。
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.text(_zh.msgSelectTargetAccount), findsOneWidget);

    // 选择与转出相同的账户：本地报同账户错误。
    await tapVisible(tester, _accountChipIn('record.panel.transferTo', 2));
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.text(_zh.msgSameAccounts), findsOneWidget);

    // 改选转入=现金（id 1），保存成功。
    await tapVisible(tester, _accountChipIn('record.panel.transferTo', 1));
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['kind'], 2);
    expect(save.body['accountId'], 2);
    expect(save.body['targetAccountId'], 1);
    expect(save.body['categoryId'], 0);
    expect(save.body['categoryExplicit'], false);
  });

  testWidgets('自动取消直接 discardAndClose（含备注改动）；无存草稿与确认对话框', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(remark: '原备注'),
    );
    expect(_key('record.action.saveDraft'), findsNothing);
    await enterPanelRemark(tester, '新备注');
    await enterPanelAmount(tester, '6');
    await tester.tap(_key('record.action.cancel'));
    await tester.pump();
    final discard = gateway.lastCommandOfType('discardAndClose')!;
    expect(discard.body['draftId'], 101);
    expect(gateway.commandsOfType('dismiss'), isEmpty);
    expect(gateway.commandsOfType('saveDraftClose'), isEmpty);
    expect(_key('record.panel.draftDialog'), findsNothing);
    await emitClose(tester, gateway, sessionId: 1);
    expect(gateway.closeAcks, <int>[1]);
  });

  testWidgets('照片在途：保存/自动取消显示 photoBusy 且不发命令；取消回执后恢复', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '5');

    // 先发起取图但不回结果 → photoBusy。
    await tapVisible(tester, find.byIcon(Icons.add_a_photo_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(photoSourceGalleryKey));
    await tester.pumpAndSettle();
    final pick = gateway.lastCommandOfType('pickPhoto')!;
    expect(pick.body['source'], 'gallery');

    // 照片忙期间：保存/自动取消只提示 photoBusy，不发命令。
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoBusy), findsOne);
    await tester.tap(_key('record.action.cancel'));
    await tester.pump();
    expect(gateway.commandsOfType('discardAndClose'), isEmpty);
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoBusy), findsOne);

    // 取消取图：不新增照片，提示清除。
    await emitPhotoResult(tester, gateway, requestId: pick.requestId, code: 1);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(_zh.recordPanelPhotoBusy), findsNothing);
    expect(tester.widget<Text>(_key('record.panel.photoCount')).data, '0/9');

    // 加一张照片后自动取消：直接 discardAndClose，不弹确认。
    await _addPhoto(tester, gateway, source: 'camera', photoId: 7);
    expect(tester.widget<Text>(_key('record.panel.photoCount')).data, '1/9');
    await tester.tap(_key('record.action.cancel'));
    await tester.pump();
    final discard = gateway.lastCommandOfType('discardAndClose')!;
    expect(discard.body['draftId'], 101);
    expect(gateway.commandsOfType('saveDraftClose'), isEmpty);
    expect(_key('record.panel.draftDialog'), findsNothing);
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
    expect(tester.widget<Text>(_key('record.panel.photoCount')).data, '0/9');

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

    await enterPanelAmount(tester, '6');
    expect(find.bySemanticsLabel(_zh.msgEnterAmount), findsNothing);

    // 转账同账户。
    await tapVisible(tester, find.text(_zh.kindTransfer));
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.msgSelectTargetAccount), findsOne);

    await tapVisible(tester, _accountChipIn('record.panel.transferTo', 1));
    await tester.tap(_key('record.action.save'));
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
    await enterPanelAmount(tester, '4');
    await tester.tap(_key('record.action.save'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(_zh.msgSaveFailed), findsOne);
    expect(rejected.commandsOfType('save').length, 1);
    expect(_amountText(tester), '4.00');

    // 明确失败（自动 code 2）后允许重试，requestId 递增。
    rejected.onCommand = null;
    await tester.tap(_key('record.action.save'));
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
    expect(_amountText(tester), '4.00');

    // 未知码：只允许关闭，保存/取消禁用，头部 ✕ 仍可 dismiss。
    await tester.tap(_key('record.action.save'));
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
      tester.widget<FilledButton>(_key('record.action.save')).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(_key('record.action.cancel')).onPressed,
      isNull,
    );
    expect(_key('record.action.saveDraft'), findsNothing);
    final savesBefore = rejected.commandsOfType('save').length;
    await tester.tap(_key('record.action.save'), warnIfMissed: false);
    await tester.pump();
    expect(rejected.commandsOfType('save').length, savesBefore);
    await tester.tap(_key('record.panel.close'));
    await tester.pump();
    expect(rejected.commandsOfType('dismiss').length, 1);

    // 快速结果码 1..7 文案映射（界面示例 code 5，其余由 l10n parity 覆盖）。
    final quick = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true),
    );
    await enterPanelAmount(tester, '2');
    await tester.tap(_key('record.action.save'));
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

  testWidgets('保存中：输入/关闭/返回锁定；失败后恢复', (tester) async {
    final gateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '7');
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;

    expect(_key('record.panel.saving'), findsOne);
    expect(
      tester.widget<FilledButton>(_key('record.action.save')).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(_key('record.action.cancel')).onPressed,
      isNull,
    );
    expect(_key('record.action.saveDraft'), findsNothing);
    final closeButton = tester.widget<IconButton>(_key('record.panel.close'));
    expect(closeButton.onPressed, isNull);
    // 表单与金额框在保存中被 IgnorePointer 锁定。
    expect(
      tester
          .widgetList<IgnorePointer>(
            find.ancestor(
              of: panelAmountField(),
              matching: find.byType(IgnorePointer),
            ),
          )
          .any((IgnorePointer p) => p.ignoring),
      isTrue,
    );
    expect(_amountText(tester), '7.00');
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
    expect(_key('record.panel.saving'), findsNothing);
    expect(find.bySemanticsLabel(_zh.recordPanelAutoResultFailed), findsOne);
    expect(
      tester.widget<FilledButton>(_key('record.action.save')).onPressed,
      isNotNull,
    );
  });

  testWidgets('快速记账：失败码 1..7 全部映射可读文案，输入保留后可再保存', (tester) async {
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(quick: true),
      closeAnimationDuration: Duration.zero,
    );
    await enterPanelAmount(tester, '2');
    final requestIds = <int>[];
    for (var code = 1; code <= 7; code++) {
      await tester.tap(_key('record.action.save'));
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
      expect(_amountText(tester), '2.00');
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
    await enterPanelAmount(tester, '5');
    // 点金额框弹系统键盘；打开时间滚轮前先收键盘。
    await tester.tap(panelAmountField());
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);

    // 打开时间滚轮：键盘隐藏。
    await tapVisible(
      tester,
      find.byKey(const ValueKey<String>('record.panel.timeRow')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('dateTimeWheel.sheet')), findsOne);
    expect(tester.testTextInput.isVisible, isFalse);
    expect(find.byType(RecordKeypad), findsNothing);

    // 旋转（尺寸/方向变化）：route 取消返回 null，面板字段与时间旧值保留。
    tester.view.physicalSize = const Size(800, 400);
    await tester.pumpAndSettle();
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
      zhLabel,
    );
    expect(
      find.byKey(const ValueKey<String>('record.panel.compact')),
      findsOne,
    );
    expect(_amountText(tester), '5.00');
    await tester.tap(_key('record.action.save'));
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
    await enterPanelAmount(tester, '3');
    await tapVisible(
      tester,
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
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = openTime.lastCommandOfType('save')!;
    expect(save.body['occurredAtMs'], isNot(panelOpen));
    expect(save.body['occurredAtMs'], greaterThan(0));
  });

  testWidgets('返回：内部 sheet 先 pop 并回 backHandled；根改发 dismiss；迟到 session 忽略', (
    tester,
  ) async {
    final gateway = await openDefaultPanel(tester);
    await enterPanelAmount(tester, '1');

    // 打开全部分类选择器（内部 route）。
    await tapVisible(tester, _key('record.panel.allCategories'));
    await tester.pumpAndSettle();
    expect(_key('categoryPicker.add'), findsOne);
    expect(find.byType(RecordKeypad), findsNothing);

    // 内部返回：pop sheet + backHandled(token)。
    await gateway.emit('back', <Object?, Object?>{
      'sessionId': 1,
      'backToken': 'back-1',
    });
    await tester.pumpAndSettle();
    expect(_key('categoryPicker.add'), findsNothing);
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
    await enterPanelAmount(tester, '6');

    // 时间滚轮打开时收到 close：取消 route（不改值），再退场并 closeAck 一次。
    await tapVisible(
      tester,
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
      await enterPanelAmount(tester, '1');
      await tester.tap(_key('record.action.save'));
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
      expect(_remarkText(tester), '新会话');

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
      expect(_remarkText(tester), '新会话');
      expect(gateway.commandsOfType('dismiss'), isEmpty);
      expect(_panelTitle(tester), '${_zh.recordPanelAutoTitle} · 日常账本');
    },
  );

  testWidgets('金额：自动预填 36.00、清空/非法拦截保存、失焦规范化、非法保留原文', (tester) async {
    final handle = tester.ensureSemantics();
    final gateway = await openDefaultPanel(
      tester,
      payload: panelPayload(amountCents: 3600),
    );
    expect(_amountText(tester), '36.00');

    // 清空后保存被拦截并显示 liveRegion 错误。
    await enterPanelAmount(tester, '');
    expect(_amountText(tester), '');
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.msgEnterAmount), findsOneWidget);

    // 非法负数：保留原文并拦截保存。
    await enterPanelAmount(tester, '-5');
    expect(_amountText(tester), '-5');
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(find.bySemanticsLabel(_zh.msgEnterAmount), findsOneWidget);

    // 失焦规范化：36 → 36.00；12. → 12.00。
    await enterPanelAmount(tester, '36');
    expect(_amountText(tester), '36.00');
    await enterPanelAmount(tester, '12.');
    expect(_amountText(tester), '12.00');
    await tester.tap(_key('record.action.save'));
    await tester.pump();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['amountCents'], 1200);
    handle.dispose();
  });

  testWidgets('分组切换与窄屏 3 列退化', (tester) async {
    final categories = <Map<String, Object?>>[
      panelCategory(11, '早餐', groupId: 1, groupName: '餐饮'),
      panelCategory(12, '午餐', groupId: 1, groupName: '餐饮'),
      panelCategory(13, '晚餐', groupId: 1, groupName: '餐饮'),
      panelCategory(14, '夜宵', groupId: 1, groupName: '餐饮'),
      panelCategory(21, '地铁', groupId: 2, groupName: '交通'),
    ];
    await openDefaultPanel(
      tester,
      size: const Size(400, 800),
      payload: panelPayload(expenseCategories: categories),
    );
    // 400 宽 4 列：同组四个 chip 同一行。
    final y11 = tester.getCenter(_key('record.groupedCategoryChip.11')).dy;
    expect(
      tester.getCenter(_key('record.groupedCategoryChip.12')).dy,
      closeTo(y11, 0.5),
    );
    expect(
      tester.getCenter(_key('record.groupedCategoryChip.13')).dy,
      closeTo(y11, 0.5),
    );
    expect(
      tester.getCenter(_key('record.groupedCategoryChip.14')).dy,
      closeTo(y11, 0.5),
    );

    // 切组：显示交通组地铁，餐饮组 chip 消失。
    await tester.tap(_key('record.groupedCategoryGroupChip.2'));
    await tester.pump();
    expect(_key('record.groupedCategoryChip.21'), findsOne);
    expect(_key('record.groupedCategoryChip.11'), findsNothing);

    // 320 宽退化为 3 列：前三同一行，第四个换行。
    await openDefaultPanel(
      tester,
      size: const Size(320, 800),
      payload: panelPayload(expenseCategories: categories),
    );
    final n11 = tester.getCenter(_key('record.groupedCategoryChip.11')).dy;
    expect(
      tester.getCenter(_key('record.groupedCategoryChip.12')).dy,
      closeTo(n11, 0.5),
    );
    expect(
      tester.getCenter(_key('record.groupedCategoryChip.13')).dy,
      closeTo(n11, 0.5),
    );
    expect(
      tester.getCenter(_key('record.groupedCategoryChip.14')).dy,
      greaterThan(n11 + 1),
    );
    expect(tester.takeException(), isNull);
  });
}
