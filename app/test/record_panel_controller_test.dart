// 悬浮记账面板控制器：分类预解析/竞态、命令回执校验、存草稿与照片状态机。
// 直接驱动 RecordPanelController + fake gateway，不构建 UI。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/record/model/record_kind.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_controller.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_gateway.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_model.dart';

import 'panel_harness.dart';

const RstarStringsZh _zh = RstarStringsZh();

RecordPanelPayload _payload(Map<String, Object?> raw) =>
    RecordPanelPayload.fromMap(raw);

RecordPanelController _controller(
  FakeRecordPanelGateway gateway, {
  Map<String, Object?>? payload,
  int sessionId = 1,
}) => RecordPanelController(
  gateway: gateway,
  sessionId: sessionId,
  payload: _payload(payload ?? panelPayload()),
);

void main() {
  test('分类预解析：建议只显示不当显式；改名/删除/重名竞态未触碰仍回传 0', () async {
    final gateway = FakeRecordPanelGateway();
    // 重名/歧义：suggestedCategoryId=0，仍显示识别名但不显式。
    final ambiguous = _controller(
      gateway,
      payload: panelPayload(
        suggestedCategoryId: 0,
        suggestedCategoryName: '早餐',
        categoryName: '早餐',
      ),
    );
    expect(ambiguous.selectedCategory?.name, '早餐');
    expect(ambiguous.categoryExplicit, isFalse);
    expect(ambiguous.categoryIdForSave, 0);
    ambiguous.pushDigit(3);
    await ambiguous.submitSave();
    final saved = gateway.lastCommandOfType('save')!;
    expect(saved.body['categoryId'], 0);
    expect(saved.body['categoryExplicit'], false);
    ambiguous.dispose();

    // 改名竞态：按 id 取当前树中的新名，仍非显式。
    final renamed = _controller(
      gateway,
      payload: panelPayload(
        suggestedCategoryId: 11,
        suggestedCategoryName: '早餐',
        expenseCategories: <Map<String, Object?>>[
          panelCategory(11, '餐食', groupId: 1, groupName: '餐饮'),
        ],
      ),
    );
    expect(renamed.selectedCategory?.name, '餐食');
    expect(renamed.categoryExplicit, isFalse);
    expect(renamed.categoryIdForSave, 0);
    // 显式点选后按正 id 语义（改名不影响原 id）。
    renamed.selectCategory(renamed.selectedCategory!);
    expect(renamed.categoryExplicit, isTrue);
    expect(renamed.categoryIdForSave, 11);
    renamed.dispose();

    // 删除竞态：建议 id 已不在树中，回退显示建议名且仍非显式。
    final deleted = _controller(
      gateway,
      payload: panelPayload(
        suggestedCategoryId: 11,
        suggestedCategoryName: '早餐',
        expenseCategories: <Map<String, Object?>>[
          panelCategory(12, '午餐', groupId: 1, groupName: '餐饮'),
        ],
      ),
    );
    expect(deleted.selectedCategory?.name, '早餐');
    expect(deleted.categoryExplicit, isFalse);
    expect(deleted.categoryIdForSave, 0);
    deleted.dispose();
  });

  test('切换类型清空分类与显式标志；转账选同源账户清目标', () {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway, payload: panelPayload(amountCents: 500));
    expect(c.selectedCategory?.id, 11);
    c.selectCategory(c.selectedCategory!);
    expect(c.categoryExplicit, isTrue);
    c.selectKind(EntryKind.income);
    expect(c.selectedCategory, isNull);
    expect(c.categoryExplicit, isFalse);
    expect(c.categoryIdForSave, 0);
    c.selectKind(EntryKind.expense);
    expect(c.selectedCategory, isNull);
    expect(c.categoryIdForSave, 0);

    c.selectKind(EntryKind.transfer);
    c.selectTargetAccount(2);
    c.selectAccount(2);
    expect(c.targetAccountId, 0);
    c.dispose();
  });

  test('保存回执只认当前 requestId；迟到旧回执丢弃；新请求覆盖旧状态', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway, payload: panelPayload(amountCents: 500));
    await c.submitSave();
    final first = gateway.lastCommandOfType('save')!;
    expect(c.saving, isTrue);
    // 旧请求失败后允许重试。
    c.handleCommandResult(
      requestId: first.requestId,
      type: RecordPanelCommandType.save,
      code: 1,
    );
    await pumpEventQueue();
    expect(c.saving, isFalse);
    await c.submitSave();
    final second = gateway.lastCommandOfType('save')!;
    expect(second.requestId, greaterThan(first.requestId));
    expect(c.saving, isTrue);
    // 迟到的旧请求结果（即使 code 0）不影响当前请求。
    c.handleCommandResult(
      requestId: first.requestId,
      type: RecordPanelCommandType.save,
      code: 0,
    );
    expect(c.saving, isTrue);
    // 错误 type 也忽略。
    c.handleCommandResult(
      requestId: second.requestId,
      type: 'unknown',
      code: 0,
    );
    expect(c.saving, isTrue);
    // 当前成功：保持 saving 等宿主 close。
    c.handleCommandResult(
      requestId: second.requestId,
      type: RecordPanelCommandType.save,
      code: 0,
    );
    expect(c.saving, isTrue);
    expect(c.saveErrorText(_zh), isNull);
    c.dispose();
  });

  test('未知结果码只允许关闭；锁定期间字段/保存/取消/存草稿被忽略', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway, payload: panelPayload(amountCents: 500));
    await c.submitSave();
    final cmd = gateway.lastCommandOfType('save')!;
    c.handleCommandResult(
      requestId: cmd.requestId,
      type: RecordPanelCommandType.save,
      code: 99,
    );
    expect(c.resultUnknown, isTrue);
    expect(c.locked, isTrue);
    expect(c.canDismiss, isTrue);
    expect(c.pushDigit(9), isFalse);
    c.selectKind(EntryKind.income);
    expect(c.kind, EntryKind.expense);
    expect(c.beginSaveDraftAction(), isFalse);
    await c.submitSave();
    expect(gateway.commandsOfType('save').length, 1);
    final requestsBefore = gateway.commands.length;
    await c.requestDiscardAndClose();
    expect(gateway.commands.length, requestsBefore);
    await c.requestDismiss();
    expect(gateway.lastCommandOfType('dismiss'), isNotNull);
    expect(c.closingRequested, isTrue);
    c.dispose();
  });

  test('分类新建：只接受匹配 requestId/type；负码/非法数据映射不泄露；本地插入', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway);
    final failing = c.createCategory(1, '咖啡');
    final cmd = gateway.lastCommandOfType('createCategory')!;
    expect(cmd.body['groupId'], 1);
    expect(cmd.body['detailType'], 0);
    expect(cmd.body['kind'], 0);
    // 错 requestId/错 type 不完成原 Future。
    c.handleCommandResult(
      requestId: cmd.requestId + 10,
      type: RecordPanelCommandType.createCategory,
      code: 51,
    );
    c.handleCommandResult(
      requestId: cmd.requestId,
      type: RecordPanelCommandType.createGroup,
      code: 51,
    );
    var resolved = false;
    unawaited(failing.then((_) => resolved = true));
    await pumpEventQueue();
    expect(resolved, isFalse);
    c.handleCommandResult(
      requestId: cmd.requestId,
      type: RecordPanelCommandType.createCategory,
      code: -2,
    );
    expect(await failing, -2);
    expect(
      c
          .treeForKind(EntryKind.expense)
          .expand((g) => g.categories)
          .any((category) => category.name == '咖啡'),
      isFalse,
    );
    // 迟到重复结果忽略。
    c.handleCommandResult(
      requestId: cmd.requestId,
      type: RecordPanelCommandType.createCategory,
      code: 51,
    );
    // code=0 且 data.id 非法 → -4。
    final invalid = c.createCategory(1, '茶');
    final invalidCmd = gateway.lastCommandOfType('createCategory')!;
    c.handleCommandResult(
      requestId: invalidCmd.requestId,
      type: RecordPanelCommandType.createCategory,
      code: 0,
      data: <String, Object?>{'id': 0},
    );
    expect(await invalid, -4);
    // 成功正 id（code=0 + data.id）本地插入树并可按 id 找到。
    final ok = c.createCategory(1, '咖啡');
    final okCmd = gateway.lastCommandOfType('createCategory')!;
    c.handleCommandResult(
      requestId: okCmd.requestId,
      type: RecordPanelCommandType.createCategory,
      code: 0,
      data: <String, Object?>{'id': 88},
    );
    expect(await ok, 88);
    expect(c.categoryByIdForKind(EntryKind.expense, 88)?.name, '咖啡');
    // 新建一级组。
    final group = c.createGroup('饮品');
    final groupCmd = gateway.lastCommandOfType('createGroup')!;
    c.handleCommandResult(
      requestId: groupCmd.requestId,
      type: RecordPanelCommandType.createGroup,
      code: 77,
    );
    expect(await group, 77);
    expect(
      c.treeForKind(EntryKind.expense).any((g) => g.id == 77 && g.name == '饮品'),
      isTrue,
    );
    c.dispose();
  });

  test('同步拒绝新建回 -4；控制器释放时挂起新建完成 -4', () async {
    final gateway = FakeRecordPanelGateway();
    gateway.onCommand = (_) => false;
    final c = _controller(gateway);
    expect(await c.createGroup('新组'), -4);
    gateway.onCommand = null;
    final pending = c.createCategory(1, '迟到');
    c.dispose();
    expect(await pending, -4);
  });

  test('存草稿：无改动直接发；照片忙只提示；拒绝恢复可重试', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway, payload: panelPayload(remark: '原备注'));
    expect(c.beginSaveDraftAction(), isFalse);
    await pumpEventQueue();
    expect(c.closingRequested, isTrue);
    final draftCmd = gateway.lastCommandOfType('saveDraftClose');
    expect(draftCmd?.body['draftId'], 101);
    c.dispose();

    final rejected = FakeRecordPanelGateway()..onCommand = (_) => false;
    final r = _controller(rejected, payload: panelPayload(remark: '原备注'));
    expect(r.beginSaveDraftAction(), isFalse);
    await pumpEventQueue();
    // 拒绝后恢复未关闭并可再次发起。
    expect(r.closingRequested, isFalse);
    expect(r.noticeText(_zh), _zh.recordPanelActionFailed);
    rejected.onCommand = null;
    // 备注改动 → 需要确认。
    r.setRemark('新备注');
    expect(r.beginSaveDraftAction(), isTrue);
    expect(rejected.commandsOfType('saveDraftClose').length, 1);
    await r.commitSaveDraftClose();
    expect(rejected.commandsOfType('saveDraftClose').length, 2);
    expect(r.closingRequested, isTrue);
    r.dispose();

    // 照片在途：存草稿、保存与关闭类命令都只提示 photoBusy。
    final busy = FakeRecordPanelGateway();
    final b = _controller(busy, payload: panelPayload(amountCents: 100));
    await b.requestPhoto(source: 'gallery');
    expect(b.photoBusy, isTrue);
    expect(b.beginSaveDraftAction(), isFalse);
    expect(b.noticeText(_zh), _zh.recordPanelPhotoBusy);
    expect(busy.commandsOfType('saveDraftClose'), isEmpty);
    expect(await b.commitSaveDraftClose(), isFalse);
    expect(busy.commandsOfType('saveDraftClose'), isEmpty);
    expect(b.noticeText(_zh), _zh.recordPanelPhotoBusy);
    await b.submitSave();
    expect(busy.commandsOfType('save'), isEmpty);
    await b.requestDismiss();
    expect(busy.commandsOfType('dismiss'), isEmpty);
    expect(b.closingRequested, isFalse);
    expect(b.noticeText(_zh), _zh.recordPanelPhotoBusy);
    await b.requestDiscardAndClose();
    expect(busy.commandsOfType('discardAndClose'), isEmpty);
    expect(b.closingRequested, isFalse);
    expect(b.noticeText(_zh), _zh.recordPanelPhotoBusy);
    // 忙中再取图也只提示，不发第二个命令。
    await b.requestPhoto(source: 'camera');
    expect(busy.commandsOfType('pickPhoto').length, 1);
    b.dispose();
  });

  test('保存失败重试快照：恢复显式分类与照片，非法项过滤，缺字段回落', () async {
    final gateway = FakeRecordPanelGateway();
    final restored = _controller(
      gateway,
      payload: panelPayload(
        amountCents: 1200,
        photoLimit: 2,
        categoryId: 21,
        categoryExplicit: true,
        photos: <Object?>[
          <String, Object?>{'photoId': 5, 'path': '/tmp/p5.jpg'},
          <String, Object?>{'photoId': 0, 'path': '/tmp/bad-id.jpg'},
          <String, Object?>{'photoId': 6, 'path': ' '},
          <String, Object?>{'photoId': 5, 'path': '/tmp/dup.jpg'},
          'bad',
          <String, Object?>{'photoId': 7, 'path': '/tmp/p7.jpg'},
          <String, Object?>{'photoId': 8, 'path': '/tmp/over-limit.jpg'},
        ],
      ),
    );
    expect(restored.selectedCategory?.id, 21);
    expect(restored.categoryExplicit, isTrue);
    expect(restored.categoryIdForSave, 21);
    expect(restored.photos.map((p) => p.photoId), <int>[5, 7]);
    expect(restored.photos.first.path, '/tmp/p5.jpg');
    await restored.submitSave();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['categoryId'], 21);
    expect(save.body['categoryExplicit'], true);
    expect(save.body['photoIds'], <int>[5, 7]);
    restored.dispose();

    // 未显式：忽略快照 categoryId，沿用建议分类且保存回传 0。
    final suggested = _controller(
      gateway,
      payload: panelPayload(categoryId: 21, categoryExplicit: false),
    );
    expect(suggested.categoryExplicit, isFalse);
    expect(suggested.selectedCategory?.id, 11);
    expect(suggested.categoryIdForSave, 0);
    expect(suggested.photos, isEmpty);
    suggested.dispose();

    // 显式 id 不在当前分类树：回落建议且保持非显式。
    final invalidId = _controller(
      gateway,
      payload: panelPayload(categoryId: 999, categoryExplicit: true),
    );
    expect(invalidId.categoryExplicit, isFalse);
    expect(invalidId.selectedCategory?.id, 11);
    expect(invalidId.categoryIdForSave, 0);
    invalidId.dispose();

    // 缺少重试字段（普通打开）：不恢复分类/照片，建议语义不变。
    final missing = _controller(gateway, payload: panelPayload());
    expect(missing.categoryExplicit, isFalse);
    expect(missing.selectedCategory?.id, 11);
    expect(missing.photos, isEmpty);
    missing.dispose();
  });

  test('存草稿结果失败恢复可重试；进行中锁定输入', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway, payload: panelPayload(remark: '原备注'));
    c.setRemark('改');
    await c.commitSaveDraftClose();
    final cmd = gateway.lastCommandOfType('saveDraftClose')!;
    expect(c.locked, isTrue);
    expect(c.canDismiss, isFalse);
    c.handleCommandResult(
      requestId: cmd.requestId,
      type: RecordPanelCommandType.saveDraftClose,
      code: 1,
    );
    expect(c.closingRequested, isFalse);
    expect(c.locked, isFalse);
    expect(c.canDismiss, isTrue);
    // 失败提示可读。
    expect(c.noticeText(_zh), _zh.recordPanelActionFailed);
    c.dispose();
  });

  test('照片结果：错 requestId/非法 picked 忽略或失败提示，上限拦截', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway, payload: panelPayload(photoLimit: 2));
    await c.requestPhoto(source: 'gallery');
    final first = gateway.lastCommandOfType('pickPhoto')!;
    // 错 requestId 不影响在途状态。
    c.handlePhotoResult(requestId: first.requestId + 1, code: 1);
    expect(c.photoBusy, isTrue);
    // picked 缺 photoId/path → photoFailed，不新增。
    c.handlePhotoResult(
      requestId: first.requestId,
      code: RecordPanelPhotoCode.picked,
      photoId: null,
      path: '/tmp/synthetic.jpg',
    );
    expect(c.photoBusy, isFalse);
    expect(c.photos, isEmpty);
    expect(c.noticeText(_zh), _zh.recordPanelPhotoFailed);
    // 取消不提示不增删。
    await c.requestPhoto(source: 'camera');
    final second = gateway.lastCommandOfType('pickPhoto')!;
    c.handlePhotoResult(requestId: second.requestId, code: 1);
    expect(c.photos, isEmpty);
    expect(c.noticeText(_zh), isNull);
    // 两张成功后达到上限；再取图只提示且不发命令。
    for (var i = 0; i < 2; i++) {
      await c.requestPhoto(source: 'gallery');
      final cmd = gateway.lastCommandOfType('pickPhoto')!;
      c.handlePhotoResult(
        requestId: cmd.requestId,
        code: RecordPanelPhotoCode.picked,
        photoId: 200 + i,
        path: '/tmp/synthetic-$i.jpg',
      );
    }
    expect(c.photos.map((p) => p.photoId), <int>[200, 201]);
    expect(c.canAddPhoto, isFalse);
    final before = gateway.commandsOfType('pickPhoto').length;
    await c.requestPhoto(source: 'camera');
    expect(gateway.commandsOfType('pickPhoto').length, before);
    expect(c.noticeText(_zh), _zh.recordPanelPhotoLimit);
    // 删除越界忽略，删除中间项动态生效。
    c.removePhotoAt(5);
    expect(c.photos.length, 2);
    c.removePhotoAt(0);
    expect(c.photos.map((p) => p.photoId), <int>[201]);
    c.dispose();
  });

  test('金额文本 API：initialAmountText、粘贴/尾点/零/空/非法/超长/溢出与显示规范化', () async {
    final gateway = FakeRecordPanelGateway();
    expect(
      _controller(
        gateway,
        payload: panelPayload(amountCents: 3600),
      ).initialAmountText,
      '36.00',
    );
    expect(
      _controller(
        gateway,
        payload: panelPayload(amountCents: 5),
      ).initialAmountText,
      '0.05',
    );
    expect(_controller(gateway).initialAmountText, '');

    final c = _controller(gateway);
    c.setAmountText('36');
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 3600);
    expect(c.amountInput.display, '36.00');
    c.setAmountText('12.');
    expect(c.amountInput.cents, 1200);
    expect(c.formatAmountForDisplay('12.'), '12.00');
    c.setAmountText('¥1,234.56');
    expect(c.amountInput.cents, 123456);
    c.setAmountText(' ￥ 1,234.5 ');
    expect(c.amountInput.cents, 123450);
    expect(c.formatAmountForDisplay(' ￥ 1,234.5 '), '1234.50');
    c.setAmountText('9999999999.99');
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 999999999999);
    c.setAmountText('0');
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 0);
    c.setAmountText('');
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 0);

    for (final raw in <String>[
      '-5',
      '12.345',
      '12345678901',
      '99999999999.99',
      '99999999999999999999.99',
      'abc',
      '1 2',
    ]) {
      c.setAmountText(raw);
      expect(c.amountInvalid, isTrue, reason: raw);
      expect(c.amountInput.cents, 0, reason: raw);
      expect(c.formatAmountForDisplay(raw), raw, reason: raw);
    }
    expect(c.formatAmountForDisplay('36'), '36.00');
    expect(c.formatAmountForDisplay('0.5'), '0.50');
    expect(c.formatAmountForDisplay(''), '');
    expect(c.formatAmountForDisplay('   '), '');

    // 非法/空金额：submitSave 被拦且显示错误。
    final blocked = _controller(gateway);
    blocked.setAmountText('12.345');
    await blocked.submitSave();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(blocked.amountErrorText(_zh), _zh.msgEnterAmount);
    blocked.setAmountText('');
    await blocked.submitSave();
    expect(gateway.commandsOfType('save'), isEmpty);
    expect(blocked.amountErrorText(_zh), _zh.msgEnterAmount);
    blocked.setAmountText('0');
    await blocked.submitSave();
    expect(gateway.commandsOfType('save'), isEmpty);
    // 重新输入合法金额清除非法并保存实际分值。
    blocked.setAmountText('¥36');
    expect(blocked.amountInvalid, isFalse);
    expect(blocked.amountErrorText(_zh), isNull);
    await blocked.submitSave();
    final save = gateway.lastCommandOfType('save')!;
    expect(save.body['amountCents'], 3600);
    blocked.handleCommandResult(
      requestId: save.requestId,
      type: RecordPanelCommandType.save,
      code: 0,
    );
    expect(blocked.amountInvalid, isFalse);
    expect(blocked.amountErrorText(_zh), isNull);
    blocked.dispose();
    c.dispose();
  });

  test('金额文本 API：setAmountFromCents/clear/复位规则/锁定与旧键盘兼容', () async {
    final gateway = FakeRecordPanelGateway();
    final c = _controller(gateway);
    c.setAmountFromCents(3600);
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 3600);
    expect(c.amountInput.display, '36.00');
    c.setAmountFromCents(999999999999);
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 999999999999);
    expect(c.amountInput.display, '9999999999.99');
    c.setAmountFromCents(0);
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.isEmpty, isTrue);
    for (final bad in <int>[-1, 1000000000000, 9223372036854775807]) {
      c.setAmountFromCents(bad);
      expect(c.amountInvalid, isTrue, reason: '$bad');
      expect(c.amountInput.cents, 0);
      expect(c.amountErrorText(_zh), isNull);
    }
    c.clearAmount();
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.isEmpty, isTrue);

    // 切换类型复位非法与错误。
    c.setAmountText('-1');
    await c.submitSave();
    expect(c.amountErrorText(_zh), _zh.msgEnterAmount);
    c.selectKind(EntryKind.income);
    expect(c.amountInvalid, isFalse);
    expect(c.amountErrorText(_zh), isNull);

    // prefillAmount 复位非法。
    c.setAmountText('abc');
    expect(c.amountInvalid, isTrue);
    c.prefillAmount(500);
    expect(c.amountInvalid, isFalse);
    expect(c.amountInput.cents, 500);

    // 取消关闭复位非法与错误。
    c.setAmountText('abc');
    await c.submitSave();
    expect(c.amountErrorText(_zh), _zh.msgEnterAmount);
    await c.requestDismiss();
    expect(c.amountInvalid, isFalse);
    expect(c.amountErrorText(_zh), isNull);
    c.dispose();

    // 旧键盘 API 仍可用且清除非法标记。
    final keyboard = _controller(gateway);
    keyboard.setAmountText('-9');
    expect(keyboard.amountInvalid, isTrue);
    expect(keyboard.pushDigit(5), isTrue);
    expect(keyboard.amountInvalid, isFalse);
    expect(keyboard.amountInput.cents, 500);
    expect(keyboard.pushDot(), isTrue);
    expect(keyboard.pushBackspace(), isTrue);
    keyboard.dispose();

    // 锁定期间新 API 全部忽略。
    final locked = _controller(
      gateway,
      payload: panelPayload(amountCents: 1200),
    );
    await locked.submitSave();
    expect(locked.locked, isTrue);
    locked.setAmountText('99');
    locked.setAmountFromCents(9900);
    locked.clearAmount();
    expect(locked.amountInput.cents, 1200);
    locked.dispose();
  });
}
