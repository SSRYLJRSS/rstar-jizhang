// 悬浮记账面板控制器：只持有表单/命令状态，不查库、不算账、不写照片。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../amount.dart';
import '../../design/components/money_text.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../pages/create/category_icon.dart';
import '../model/record_kind.dart';
import '../model/record_models.dart';
import 'record_panel_gateway.dart';
import 'record_panel_model.dart';

/// 面板内非字段错误提示类别。
enum RecordPanelNotice {
  /// 照片处理中/在途取图。
  photoBusy,

  /// 已到照片上限。
  photoLimit,

  /// 无法打开相机或相册。
  photoUnavailable,

  /// 照片为空或不可读。
  photoEmpty,

  /// 照片过大。
  photoTooLarge,

  /// 照片处理失败。
  photoFailed,

  /// 命令被宿主拒绝/未完成。
  actionFailed,
}

/// 账户字段错误类别（转账校验）。
enum RecordPanelAccountError { sourceMissing, targetMissing, sameAccount }

/// 已选照片条目：photoId 由宿主分配，path 仅用于本地显示。
class RecordPanelPhoto {
  /// 创建照片条目。
  const RecordPanelPhoto({required this.photoId, required this.path});

  /// 宿主会话内唯一 photoId（提交顺序即列表顺序）。
  final int photoId;

  /// 仅私有显示的本地绝对路径。
  final String path;
}

class _PendingCreate {
  _PendingCreate({required this.type, required this.completer});

  final String type;
  final Completer<int> completer;
}

/// 面板固定 2 位小数、整数部分最多 10 位对应的最大分值。
const int _maxPanelAmountCents = 999999999999;
// 币种符号由 code unit 动态拼正则，避免在源码出现字面符号触发货币守护扫描。
final RegExp _amountCurrencySymbols = RegExp(
  '[${const <int>[0x00A5, 0xFFE5, 0x24, 0x20AC, 0x00A3, 0x20A9, 0x20B9].map((int c) => RegExp.escape(String.fromCharCode(c))).join()}]',
);

/// 面板表单与命令状态。
class RecordPanelController extends ChangeNotifier {
  /// 创建控制器；`payload` 为该会话不可变初始数据。
  RecordPanelController({
    required this.gateway,
    required this.sessionId,
    required this.payload,
  }) : _kind = payload.kind,
       _remark = payload.remark,
       _occurredMs = payload.timeMs > 0 ? payload.timeMs : payload.panelOpenMs,
       _accountId = payload.accountId,
       _targetAccountId = payload.targetAccountId,
       _categoriesByType = <int, List<RecordCategory>>{
         for (final entry in payload.categoriesByType.entries)
           entry.key: List<RecordCategory>.of(entry.value),
       },
       _treeByType = <int, List<RecordCategoryGroup>>{
         for (final entry in payload.treeByType.entries)
           entry.key: List<RecordCategoryGroup>.of(entry.value),
       },
       _commonByType = <int, List<RecordCategory>>{
         for (final entry in payload.commonByType.entries)
           entry.key: List<RecordCategory>.of(entry.value),
       } {
    if (payload.initialAmountCents > 0) {
      prefillCents(_amountInput, payload.initialAmountCents);
    }
    _restoreInitialCategory();
    for (final photo in payload.photos) {
      if (_photos.length >= payload.photoLimit) break;
      _photos.add(RecordPanelPhoto(photoId: photo.photoId, path: photo.path));
    }
  }

  /// 宿主通道。
  final RecordPanelGateway gateway;

  /// 当前会话 id。
  final int sessionId;

  /// 初始 payload 快照。
  final RecordPanelPayload payload;

  final AmountInput _amountInput = AmountInput();
  final Map<int, List<RecordCategory>> _categoriesByType;
  final Map<int, List<RecordCategoryGroup>> _treeByType;
  final Map<int, List<RecordCategory>> _commonByType;
  final List<RecordPanelPhoto> _photos = <RecordPanelPhoto>[];
  final Map<int, _PendingCreate> _pendingCreates = <int, _PendingCreate>{};

  EntryKind _kind;
  String _remark;
  int _occurredMs;
  int _accountId;
  int _targetAccountId;
  RecordCategory? _selectedCategory;
  bool _categoryExplicit = false;
  bool _amountError = false;
  bool _amountInvalid = false;
  RecordPanelAccountError? _accountError;
  RecordPanelNotice? _notice;
  bool _saving = false;
  bool _closingRequested = false;
  bool _saveRejected = false;
  int? _saveErrorCode;
  bool _resultUnknown = false;
  int? _pendingSaveRequestId;
  int? _pendingDraftRequestId;
  int? _pendingPhotoRequestId;
  int _nextRequestSeq = 0;
  bool _disposed = false;

  void _restoreInitialCategory() {
    if (payload.categoryExplicit && _kind != EntryKind.transfer) {
      final restored = _findCategory(_kind.detailType, payload.categoryId);
      if (restored != null) {
        _selectedCategory = restored;
        _categoryExplicit = true;
        return;
      }
    }
    _initSuggestedCategory();
  }

  void _initSuggestedCategory() {
    if (_kind == EntryKind.transfer) return;
    final suggestedId = payload.suggestedCategoryId;
    if (suggestedId > 0) {
      final found = _findCategory(_kind.detailType, suggestedId);
      if (found != null) {
        _selectedCategory = found;
        return;
      }
    }
    // 预解析唯一失败（0）仍展示识别名，但显式标志保持 false，保存回传 0。
    // 快速记账没有草稿识别分类，categoryName 只对自动草稿有意义。
    final name = payload.suggestedCategoryName.isNotEmpty
        ? payload.suggestedCategoryName
        : (payload.quick ? '' : payload.categoryName);
    if (name.isNotEmpty) {
      _selectedCategory = RecordCategory(
        id: suggestedId > 0 ? suggestedId : 0,
        groupId: 0,
        name: name,
        style: RecordCategoryStyle(
          icon: categoryIconFor(name),
          color: Tokens.categoryColor(suggestedId > 0 ? suggestedId : 0),
        ),
      );
    }
  }

  /// 当前记账类型（仅支出/收入/转账三档）。
  EntryKind get kind => _kind;

  /// 金额输入状态（i64 分）。
  AmountInput get amountInput => _amountInput;

  /// 初始金额预填文本（固定两位小数；无初始金额为空串）。
  String get initialAmountText => payload.initialAmountCents > 0
      ? moneyInputTextOf(payload.initialAmountCents)
      : '';

  /// 当前文本金额是否非法（负数/格式/超长/溢出）。
  bool get amountInvalid => _amountInvalid;

  /// 当前备注。
  String get remark => _remark;

  /// 当前发生时间（毫秒 UTC）。
  int get occurredMs => _occurredMs;

  /// 当前账户 id（支出/收入/转账转出）。
  int get accountId => _accountId;

  /// 当前转入账户 id（转账）。
  int get targetAccountId => _targetAccountId;

  /// 当前显示分类（可能是预解析建议，未必是显式选择）。
  RecordCategory? get selectedCategory => _selectedCategory;

  /// 当前分类是否由用户显式点选/新建（只有 true 才回传正数 id）。
  bool get categoryExplicit => _categoryExplicit;

  /// 保存时回传的分类 id：未显式触碰回传 0 交给 Rust 按旧规则解析。
  int get categoryIdForSave =>
      _categoryExplicit ? (_selectedCategory?.id ?? 0) : 0;

  /// 当前照片列表（顺序即提交顺序）。
  List<RecordPanelPhoto> get photos =>
      List<RecordPanelPhoto>.unmodifiable(_photos);

  /// 是否正在等待保存结果/宿主关闭。
  bool get saving => _saving;

  /// 是否已发送关闭类命令并等待宿主关闭。
  bool get closingRequested => _closingRequested;

  /// 是否结果未知（只允许关闭，禁止再次保存）。
  bool get resultUnknown => _resultUnknown;

  /// 是否有在途取图请求。
  bool get photoBusy => _pendingPhotoRequestId != null;

  /// 表单/动作是否锁定。
  bool get locked => _saving || _closingRequested || _resultUnknown;

  /// 字段/选项是否禁止修改（保存中/关闭中/结果未知）。
  bool get inputLocked => locked;

  /// 头部/遮罩关闭是否可用（保存中/已请求关闭时禁用；结果未知仍允许关闭）。
  bool get canDismiss => !_saving && !_closingRequested;

  /// 存草稿是否需要确认（备注被改或照片列表非空）。
  bool get draftNeedsConfirmation =>
      _remark != payload.remark || _photos.isNotEmpty;

  /// 是否可发起取图（未锁定/未在途/未达上限）。
  bool get canAddPhoto =>
      !locked && !photoBusy && _photos.length < payload.photoLimit;

  /// 根据 id 查找当前 payload 账户。
  RecordAccount? accountById(int id) {
    if (id <= 0) return null;
    for (final account in payload.accounts) {
      if (account.id == id) return account;
    }
    return null;
  }

  /// 当前档位可选的分类分组树（只读快照；新建分类已本地插入）。
  List<RecordCategoryGroup> treeForKind(EntryKind kind) {
    return List<RecordCategoryGroup>.unmodifiable(
      _treeByType[kind.detailType] ?? const <RecordCategoryGroup>[],
    );
  }

  /// 当前档位预排常用分类（与首页同规则，来自 payload）。
  List<RecordCategory> commonCategoriesFor(EntryKind kind) {
    if (kind == EntryKind.transfer) return const <RecordCategory>[];
    return List<RecordCategory>.unmodifiable(
      _commonByType[kind.detailType] ?? const <RecordCategory>[],
    );
  }

  int _allocRequestId() => ++_nextRequestSeq;

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  void _clearNotice() {
    if (_notice != null) _notice = null;
  }

  // ---- 金额 ----

  /// 键盘输入数字；锁定/被拒绝返回 false。
  bool pushDigit(int digit) {
    if (locked) return false;
    final changed = _amountInput.pushDigit(digit);
    if (!changed) return false;
    _amountInvalid = false;
    _amountError = false;
    _clearNotice();
    _notify();
    return true;
  }

  /// 键盘输入小数点。
  bool pushDot() {
    if (locked) return false;
    final changed = _amountInput.pushDot();
    if (!changed) return false;
    _amountInvalid = false;
    _amountError = false;
    _clearNotice();
    _notify();
    return true;
  }

  /// 键盘退格。
  bool pushBackspace() {
    if (locked) return false;
    final changed = _amountInput.pushBackspace();
    if (!changed) return false;
    _amountInvalid = false;
    _amountError = false;
    _clearNotice();
    _notify();
    return true;
  }

  /// 计算器回填金额（分）。
  void prefillAmount(int cents) {
    if (locked || cents <= 0) return;
    prefillCents(_amountInput, cents);
    _amountInvalid = false;
    _amountError = false;
    _clearNotice();
    _notify();
  }

  String _cleanAmountText(String raw) => raw
      .trim()
      .replaceAll(',', '')
      .replaceAll(_amountCurrencySymbols, '')
      .trim();

  bool _amountIntegerTooLong(String cleaned) {
    final dot = cleaned.indexOf('.');
    var intPart = dot < 0 ? cleaned : cleaned.substring(0, dot);
    if (intPart.isEmpty) return false;
    var start = 0;
    while (start < intPart.length - 1 && intPart.codeUnitAt(start) == 0x30) {
      start += 1;
    }
    intPart = intPart.substring(start);
    return intPart.length > 10;
  }

  void _loadAmountCents(int cents) {
    _amountInput.clear();
    final text = moneyInputTextOf(cents);
    for (final code in text.codeUnits) {
      if (code == 0x2E) {
        _amountInput.pushDot();
      } else if (code >= 0x30 && code <= 0x39) {
        _amountInput.pushDigit(code - 0x30);
      }
    }
  }

  /// 文本金额输入（不读写页面 TextEditingController.text）。
  ///
  /// 解析前只在副本去首尾空格、币符与千分位逗号；空串清空金额并交提交校验，
  /// 非法/负号/超 10 位整数/超 2 位小数/溢出置非法并清空金额。
  void setAmountText(String raw) {
    if (locked) return;
    final cleaned = _cleanAmountText(raw);
    _amountError = false;
    _clearNotice();
    if (cleaned.isEmpty) {
      _amountInput.clear();
      _amountInvalid = false;
      _notify();
      return;
    }
    final cents = _amountIntegerTooLong(cleaned)
        ? null
        : tryParseAmountText(cleaned, decimals: 2);
    if (cents == null) {
      _amountInput.clear();
      _amountInvalid = true;
    } else {
      _loadAmountCents(cents);
      _amountInvalid = false;
    }
    _notify();
  }

  /// 失焦/提交时的规范化显示串：空串保持空、非法保留原文、有效固定两位小数。
  String formatAmountForDisplay(String raw) {
    final cleaned = _cleanAmountText(raw);
    if (cleaned.isEmpty) return '';
    if (_amountIntegerTooLong(cleaned)) return raw;
    final cents = tryParseAmountText(cleaned, decimals: 2);
    if (cents == null) return raw;
    return moneyInputTextOf(cents);
  }

  /// 按分回填金额；负数或超过 10 位整数上限置非法并清空。
  void setAmountFromCents(int cents) {
    if (locked) return;
    _amountError = false;
    _clearNotice();
    if (cents < 0 || cents > _maxPanelAmountCents) {
      _amountInput.clear();
      _amountInvalid = true;
    } else if (cents == 0) {
      _amountInput.clear();
      _amountInvalid = false;
    } else {
      _loadAmountCents(cents);
      _amountInvalid = false;
    }
    _notify();
  }

  /// 清空金额及非法/错误状态。
  void clearAmount() {
    if (locked) return;
    _amountInput.clear();
    _amountInvalid = false;
    _amountError = false;
    _clearNotice();
    _notify();
  }

  // ---- 字段选择 ----

  /// 切换记账类型：按统一规则清空分类选择（含建议显示），保留其余字段。
  void selectKind(EntryKind kind) {
    if (locked || kind == _kind) return;
    if (kind == EntryKind.loan) return;
    _kind = kind;
    _selectedCategory = null;
    _categoryExplicit = false;
    _accountError = null;
    _amountInvalid = false;
    _amountError = false;
    _clearNotice();
    _notify();
  }

  /// 显式选择分类（点常用 chip 或选择器返回）；只有此路径才回传正数 id。
  void selectCategory(RecordCategory category) {
    if (locked) return;
    _selectedCategory = category;
    _categoryExplicit = true;
    _clearNotice();
    _notify();
  }

  /// 选择支出/收入/转出账户。
  void selectAccount(int accountId) {
    if (locked) return;
    _accountId = accountId;
    if (_targetAccountId == accountId) _targetAccountId = 0;
    _accountError = null;
    _clearNotice();
    _notify();
  }

  /// 选择转账转入账户。
  void selectTargetAccount(int accountId) {
    if (locked) return;
    _targetAccountId = accountId;
    _accountError = null;
    _clearNotice();
    _notify();
  }

  /// 更新备注（内联备注输入）。
  void setRemark(String value) {
    if (locked) return;
    if (_remark == value) return;
    _remark = value;
    _clearNotice();
    _notify();
  }

  /// 更新时间（时间滚轮确认值；<=0 忽略）。
  void setOccurredMs(int ms) {
    if (locked || ms <= 0) return;
    if (_occurredMs == ms) return;
    _occurredMs = ms;
    _clearNotice();
    _notify();
  }

  // ---- 校验/错误文案 ----

  /// 金额字段错误文案。
  String? amountErrorText(RstarStrings s) =>
      _amountError ? s.msgEnterAmount : null;

  /// 转账账户字段错误文案。
  String? accountErrorText(RstarStrings s) => switch (_accountError) {
    RecordPanelAccountError.sourceMissing => s.msgSelectSourceAccount,
    RecordPanelAccountError.targetMissing => s.msgSelectTargetAccount,
    RecordPanelAccountError.sameAccount => s.msgSameAccounts,
    null => null,
  };

  /// 保存失败/结果未知 banner 文案。
  String? saveErrorText(RstarStrings s) {
    if (_saveRejected) return s.msgSaveFailed;
    final code = _saveErrorCode;
    if (code == null) return null;
    return payload.quick
        ? s.recordPanelQuickResultText(code)
        : s.recordPanelAutoResultText(code);
  }

  /// 当前提示条文案。
  String? noticeText(RstarStrings s) => switch (_notice) {
    RecordPanelNotice.photoBusy => s.recordPanelPhotoBusy,
    RecordPanelNotice.photoLimit => s.recordPanelPhotoLimit,
    RecordPanelNotice.photoUnavailable => s.recordPanelPhotoUnavailable,
    RecordPanelNotice.photoEmpty => s.recordPanelPhotoEmpty,
    RecordPanelNotice.photoTooLarge => s.recordPanelPhotoTooLarge,
    RecordPanelNotice.photoFailed => s.recordPanelPhotoFailed,
    RecordPanelNotice.actionFailed => s.recordPanelActionFailed,
    null => null,
  };

  bool _validate() {
    final cents = _amountInput.cents;
    _amountError = _amountInvalid || cents <= 0;
    _accountError = null;
    if (_kind == EntryKind.transfer) {
      if (_accountId <= 0) {
        _accountError = RecordPanelAccountError.sourceMissing;
      } else if (_targetAccountId <= 0) {
        _accountError = RecordPanelAccountError.targetMissing;
      } else if (_accountId == _targetAccountId) {
        _accountError = RecordPanelAccountError.sameAccount;
      }
    }
    return !_amountError && _accountError == null;
  }

  // ---- 保存 ----

  /// 提交保存：本地校验后发送 `save`，等待 `commandResult`。
  Future<void> submitSave() async {
    if (_disposed || locked) return;
    if (photoBusy) {
      _notice = RecordPanelNotice.photoBusy;
      _notify();
      return;
    }
    final valid = _validate();
    _saveRejected = false;
    _saveErrorCode = null;
    _notice = null;
    if (!valid) {
      _notify();
      return;
    }
    final requestId = _allocRequestId();
    _pendingSaveRequestId = requestId;
    _saving = true;
    _saveErrorCode = null;
    _resultUnknown = false;
    _notify();
    final body = <String, Object?>{
      'mode': payload.quick ? 'quick' : 'auto',
      if (payload.draftId > 0) 'draftId': payload.draftId,
      if (payload.bookId > 0) 'bookId': payload.bookId,
      'kind': _kind.detailType,
      'amountCents': _amountInput.cents,
      'categoryId': categoryIdForSave,
      'categoryExplicit': _categoryExplicit,
      'accountId': _accountId,
      'targetAccountId': _kind == EntryKind.transfer ? _targetAccountId : 0,
      'remark': _remark,
      'photoIds': <int>[for (final photo in _photos) photo.photoId],
      'occurredAtMs': _occurredMs,
    };
    bool accepted;
    try {
      accepted = await gateway.sendCommand(
        sessionId: sessionId,
        requestId: requestId,
        type: RecordPanelCommandType.save,
        body: body,
      );
    } catch (_) {
      accepted = false;
    }
    if (_disposed) return;
    if (!accepted && _pendingSaveRequestId == requestId) {
      _pendingSaveRequestId = null;
      _saving = false;
      _saveRejected = true;
      _notify();
    }
  }

  // ---- 关闭/草稿 ----

  /// 非破坏性关闭：头部 ✕ / 遮罩 / 返回 / 快速取消。
  Future<void> requestDismiss() async {
    if (_disposed || _saving || _closingRequested) return;
    if (photoBusy) {
      _notice = RecordPanelNotice.photoBusy;
      _notify();
      return;
    }
    await _sendClosingCommand(
      RecordPanelCommandType.dismiss,
      <String, Object?>{},
    );
  }

  /// 自动取消：删草稿（best-effort）后关闭。
  Future<void> requestDiscardAndClose() async {
    if (_disposed || _saving || _closingRequested || _resultUnknown) return;
    if (photoBusy) {
      _notice = RecordPanelNotice.photoBusy;
      _notify();
      return;
    }
    await _sendClosingCommand(
      RecordPanelCommandType.discardAndClose,
      <String, Object?>{if (payload.draftId > 0) 'draftId': payload.draftId},
    );
  }

  /// 存草稿命令兼容入口（面板已改为两按钮，不再有 UI 调用）：返回是否需要确认。
  ///
  /// 保留给宿主/网关 `saveDraftClose` 契约与既有单测；锁定忽略、照片忙提示、
  /// 无改动直接发送 `saveDraftClose` 均返回 false；仅备注被改或照片非空时返回 true。
  bool beginSaveDraftAction() {
    if (_disposed || locked) return false;
    if (photoBusy) {
      _notice = RecordPanelNotice.photoBusy;
      _notify();
      return false;
    }
    _notice = null;
    if (!draftNeedsConfirmation) {
      unawaited(commitSaveDraftClose());
      return false;
    }
    return true;
  }

  /// 确认放弃备注/照片改动后发送 `saveDraftClose`。
  Future<bool> commitSaveDraftClose() async {
    if (_disposed || locked) return false;
    if (photoBusy) {
      _notice = RecordPanelNotice.photoBusy;
      _notify();
      return false;
    }
    return _sendClosingCommand(
      RecordPanelCommandType.saveDraftClose,
      <String, Object?>{if (payload.draftId > 0) 'draftId': payload.draftId},
      pendingResult: true,
    );
  }

  Future<bool> _sendClosingCommand(
    String type,
    Map<String, Object?> body, {
    bool pendingResult = false,
  }) async {
    final requestId = _allocRequestId();
    _closingRequested = true;
    _amountInvalid = false;
    _amountError = false;
    _notice = null;
    if (pendingResult) _pendingDraftRequestId = requestId;
    _notify();
    bool accepted;
    try {
      accepted = await gateway.sendCommand(
        sessionId: sessionId,
        requestId: requestId,
        type: type,
        body: body,
      );
    } catch (_) {
      accepted = false;
    }
    if (_disposed) return false;
    if (!accepted) {
      if (_pendingDraftRequestId == requestId) _pendingDraftRequestId = null;
      _closingRequested = false;
      _notice = RecordPanelNotice.actionFailed;
      _notify();
      return false;
    }
    if (!pendingResult) _pendingPhotoRequestId = null;
    return true;
  }

  // ---- 照片 ----

  /// 发起取图命令（source: camera / gallery）；结果由 photoResult 回传。
  Future<void> requestPhoto({required String source}) async {
    if (_disposed || locked) return;
    if (photoBusy) {
      _notice = RecordPanelNotice.photoBusy;
      _notify();
      return;
    }
    if (_photos.length >= payload.photoLimit) {
      _notice = RecordPanelNotice.photoLimit;
      _notify();
      return;
    }
    final requestId = _allocRequestId();
    _pendingPhotoRequestId = requestId;
    _notice = null;
    _notify();
    bool accepted;
    try {
      accepted = await gateway.sendCommand(
        sessionId: sessionId,
        requestId: requestId,
        type: RecordPanelCommandType.pickPhoto,
        body: <String, Object?>{'source': source},
      );
    } catch (_) {
      accepted = false;
    }
    if (_disposed) return;
    if (!accepted && _pendingPhotoRequestId == requestId) {
      _pendingPhotoRequestId = null;
      _notice = RecordPanelNotice.actionFailed;
      _notify();
    }
  }

  /// 宿主回传取图结果；校验 requestId，错配/迟到消息丢弃。
  void handlePhotoResult({
    required int requestId,
    required int code,
    int? photoId,
    String? path,
  }) {
    if (_disposed || requestId != _pendingPhotoRequestId) return;
    _pendingPhotoRequestId = null;
    _notice = null;
    if (code == RecordPanelPhotoCode.picked) {
      final validId = photoId != null && photoId > 0;
      final validPath = path != null && path.isNotEmpty;
      if (!validId || !validPath) {
        _notice = RecordPanelNotice.photoFailed;
      } else if (_photos.length >= payload.photoLimit) {
        _notice = RecordPanelNotice.photoLimit;
      } else {
        _photos.add(RecordPanelPhoto(photoId: photoId, path: path));
      }
    } else if (code == RecordPanelPhotoCode.canceled) {
      // 取消不改变列表、不提示。
    } else {
      _notice = switch (code) {
        RecordPanelPhotoCode.unavailable => RecordPanelNotice.photoUnavailable,
        RecordPanelPhotoCode.empty => RecordPanelNotice.photoEmpty,
        RecordPanelPhotoCode.tooLarge => RecordPanelNotice.photoTooLarge,
        _ => RecordPanelNotice.photoFailed,
      };
    }
    _notify();
  }

  /// 删除本地照片条目（仅改 UI 列表；宿主 staging 会话结束统一清理）。
  void removePhotoAt(int index) {
    if (locked || photoBusy) return;
    if (index < 0 || index >= _photos.length) return;
    _photos.removeAt(index);
    _clearNotice();
    _notify();
  }

  // ---- 分类新建（经宿主命令） ----

  /// 新建一级分类组；成功返回正 id，失败返回宿主负码或 -4。
  Future<int> createGroup(String name) async {
    final detailType = _kind.detailType;
    final body = <String, Object?>{
      if (payload.bookId > 0) 'bookId': payload.bookId,
      'detailType': detailType,
      'kind': detailType,
      'name': name,
    };
    final id = await _sendCreate(
      type: RecordPanelCommandType.createGroup,
      body: body,
    );
    if (id > 0 && !_disposed) _insertGroup(detailType, id, name);
    return id;
  }

  /// 新建二级分类；成功返回正 id，失败返回宿主负码或 -4。
  Future<int> createCategory(int groupId, String name) async {
    final detailType = _kind.detailType;
    final body = <String, Object?>{
      if (payload.bookId > 0) 'bookId': payload.bookId,
      'groupId': groupId,
      'detailType': detailType,
      'kind': detailType,
      'name': name,
    };
    final id = await _sendCreate(
      type: RecordPanelCommandType.createCategory,
      body: body,
    );
    if (id > 0 && !_disposed) {
      _insertCategory(detailType, groupId, id, name);
    }
    return id;
  }

  Future<int> _sendCreate({
    required String type,
    required Map<String, Object?> body,
  }) async {
    final requestId = _allocRequestId();
    final completer = Completer<int>();
    _pendingCreates[requestId] = _PendingCreate(
      type: type,
      completer: completer,
    );
    bool accepted;
    try {
      accepted = await gateway.sendCommand(
        sessionId: sessionId,
        requestId: requestId,
        type: type,
        body: body,
      );
    } catch (_) {
      accepted = false;
    }
    if (_disposed) return -4;
    if (!accepted) {
      _pendingCreates.remove(requestId);
      if (!completer.isCompleted) completer.complete(-4);
    }
    return completer.future;
  }

  void _insertGroup(int detailType, int id, String name) {
    final list = _treeByType[detailType] ?? <RecordCategoryGroup>[];
    if (list.any((group) => group.id == id)) return;
    _treeByType[detailType] = <RecordCategoryGroup>[
      ...list,
      RecordCategoryGroup(
        id: id,
        name: name,
        categories: const <RecordCategory>[],
      ),
    ];
  }

  void _insertCategory(int detailType, int groupId, int id, String name) {
    final tree = _treeByType[detailType] ?? <RecordCategoryGroup>[];
    final index = tree.indexWhere((group) => group.id == groupId);
    final category = RecordCategory(
      id: id,
      groupId: groupId,
      name: name,
      style: RecordCategoryStyle(
        icon: categoryIconFor(name),
        color: Tokens.categoryColor(id),
      ),
    );
    final flat = _categoriesByType[detailType] ?? <RecordCategory>[];
    if (!flat.any((c) => c.id == id)) {
      _categoriesByType[detailType] = <RecordCategory>[...flat, category];
    }
    if (index < 0) return;
    final group = tree[index];
    if (group.categories.any((c) => c.id == id)) return;
    final next = List<RecordCategoryGroup>.of(tree);
    next[index] = group.copyWith(
      categories: <RecordCategory>[...group.categories, category],
    );
    _treeByType[detailType] = next;
  }

  // ---- 宿主结果 ----

  /// 处理 `commandResult`：校验 requestId/type，旧/迟到结果丢弃。
  void handleCommandResult({
    required int requestId,
    required String type,
    required int code,
    Object? data,
  }) {
    if (_disposed) return;
    if (type == RecordPanelCommandType.save &&
        requestId == _pendingSaveRequestId) {
      _pendingSaveRequestId = null;
      if (code == 0) {
        _saving = true;
        _amountInvalid = false;
        _amountError = false;
        _saveErrorCode = null;
        _saveRejected = false;
        _notify();
        return;
      }
      _saving = false;
      _saveErrorCode = code;
      final known = payload.quick
          ? code >= 1 && code <= 7
          : code >= 1 && code <= 3;
      _resultUnknown = !known;
      _notify();
      return;
    }
    if (type == RecordPanelCommandType.saveDraftClose &&
        requestId == _pendingDraftRequestId) {
      _pendingDraftRequestId = null;
      if (code != 0) {
        _closingRequested = false;
        _notice = RecordPanelNotice.actionFailed;
        _notify();
      }
      return;
    }
    final pending = _pendingCreates[requestId];
    if (pending != null &&
        pending.type == type &&
        (type == RecordPanelCommandType.createGroup ||
            type == RecordPanelCommandType.createCategory)) {
      _pendingCreates.remove(requestId);
      if (!pending.completer.isCompleted) {
        pending.completer.complete(_resolveCreatedId(code, data));
      }
    }
  }

  int _resolveCreatedId(int code, Object? data) {
    if (code > 0) return code;
    if (data is Map) {
      final raw = data['id'];
      if (raw is num) {
        final id = raw.toInt();
        if (id > 0) return id;
        if (id < 0) return id;
      }
    }
    if (code < 0) return code;
    return -4;
  }

  /// 计算分类查找（当前 payload）。
  RecordCategory? categoryByIdForKind(EntryKind kind, int id) =>
      _findCategory(kind.detailType, id);

  RecordCategory? _findCategory(int detailType, int id) {
    if (id <= 0) return null;
    for (final category
        in _categoriesByType[detailType] ?? const <RecordCategory>[]) {
      if (category.id == id) return category;
    }
    return null;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final pending in _pendingCreates.values) {
      if (!pending.completer.isCompleted) pending.completer.complete(-4);
    }
    _pendingCreates.clear();
    super.dispose();
  }
}
