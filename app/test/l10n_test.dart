// 文案表单测（WP-12）：中英两套字段齐全 + 语言分派对齐 Rust Lang::from_tag。
// 另覆盖 ADR-0081 的成员/迁移/CSV 稳定错误码映射与 l10n key 收口。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/rust/api.dart';

/// 抽象类声明的全部 getter 名（反射式遍历用 const 构造逐项断言）。
const zh = RstarStringsZh();
const en = RstarStringsEn();

String _l10nSource() {
  for (final path in <String>[
    'lib/src/l10n.dart',
    '../app/lib/src/l10n.dart',
  ]) {
    final file = File(path);
    if (file.existsSync()) return file.readAsStringSync();
  }
  throw StateError('l10n.dart not found from ${Directory.current.path}');
}

String _sourceText(String relative) {
  for (final path in <String>[relative, '../app/$relative']) {
    final file = File(path);
    if (file.existsSync()) return file.readAsStringSync();
  }
  throw StateError('$relative not found from ${Directory.current.path}');
}

void main() {
  test('中英两套均非空且互不相同', () {
    // 抽查关键字段（编译期已保证字段齐全：两个 const 实现少一个 getter 都过不了编译）
    for (final s in [zh, en]) {
      expect(s.appName, isNotEmpty);
      expect(s.createTitle, isNotEmpty);
      expect(s.msgEnterAmount, isNotEmpty);
      expect(s.weekday(0), isNotEmpty);
      expect(s.weekday(6), isNotEmpty);
    }
    expect(zh.createTitle, '记一笔');
    expect(en.createTitle, 'New entry');
    expect(zh.weekday(5), '周六');
    expect(en.weekday(5), 'Sat');
  });

  test('ADR-0091 联网总开关文案 key 中英齐全且非空', () {
    for (final s in <RstarStrings>[zh, en]) {
      for (final text in <String>[
        s.networkDisabledGeneric,
        s.alipanErrorNetworkDisabled,
        s.updateReasonNetworkDisabled,
        s.fxErrorNetworkDisabled,
        s.fxNetworkDisabledBanner,
        s.fxMasterDisabled,
        s.externalLinkNetworkDisabled,
        s.networkControlTitle,
        s.networkControlEntrySubtitle,
        s.networkDisabledGo,
        s.holidayNetworkDisabledReason,
      ]) {
        expect(text.trim(), isNotEmpty);
      }
    }
    expect(zh.networkDisabledGeneric, contains('联网控制'));
    expect(zh.alipanErrorNetworkDisabled, contains('阿里云盘'));
    expect(zh.updateReasonNetworkDisabled, contains('联网控制'));
    expect(zh.fxErrorNetworkDisabled, contains('联网控制'));
    expect(zh.externalLinkNetworkDisabled, contains('联网控制'));
    expect(zh.networkControlTitle, '联网控制');
    expect(en.networkDisabledGeneric, contains('Network controls'));
    expect(en.alipanErrorNetworkDisabled, contains('Aliyun Drive'));
    expect(en.updateReasonNetworkDisabled, contains('Network controls'));
    expect(en.fxErrorNetworkDisabled, contains('Network controls'));
    expect(en.externalLinkNetworkDisabled, contains('Network controls'));
    expect(en.networkControlTitle, 'Network controls');
  });

  test('fromTag 语言分派（zh* → 中文，其它 → 英文；对齐 i18n.rs Lang::from_tag）', () {
    expect(RstarStrings.fromTag('zh'), isA<RstarStringsZh>());
    expect(RstarStrings.fromTag('zh-CN'), isA<RstarStringsZh>());
    expect(RstarStrings.fromTag('ZH'), isA<RstarStringsZh>());
    expect(RstarStrings.fromTag('en'), isA<RstarStringsEn>());
    expect(RstarStrings.fromTag(''), isA<RstarStringsZh>()); // 空 → 默认中文
    // 未知标记 → 英文（与修正后的 fromTag 注释一致）。
    expect(RstarStrings.fromTag('fr'), isA<RstarStringsEn>());
    expect(RstarStrings.fromTag('xx-YY'), isA<RstarStringsEn>());
  });

  test('Item 73 日期时间滚轮标题与五列单位中英精确值、复用 ok/cancel 且不借图表/预算 key', () {
    expect(zh.dateTimePickerTitle, '选择日期时间');
    expect(en.dateTimePickerTitle, 'Select date & time');
    expect(zh.dateTimeYearUnit, '年');
    expect(en.dateTimeYearUnit, 'Year');
    expect(zh.dateTimeMonthUnit, '月');
    expect(en.dateTimeMonthUnit, 'Month');
    expect(zh.dateTimeDayUnit, '日');
    expect(en.dateTimeDayUnit, 'Day');
    expect(zh.dateTimeHourUnit, '时');
    expect(en.dateTimeHourUnit, 'Hour');
    expect(zh.dateTimeMinuteUnit, '分');
    expect(en.dateTimeMinuteUnit, 'Minute');

    // 按钮复用既有 ok / cancel，不新增 dateTimeConfirm。
    expect(zh.cancel, '取消');
    expect(zh.ok, '确定');
    expect(en.cancel, 'Cancel');
    expect(en.ok, 'OK');
    expect(_l10nSource().contains('dateTimeConfirm'), isFalse);

    // 滚轮只用独立 key，不借用图表页签/月份/预算周期或通用日期时间标签。
    final pickerSource = _sourceText(
      'lib/src/widgets/date_time_wheel_picker.dart',
    );
    for (final forbidden in <String>[
      'chartYearTab',
      'chartMonthTab',
      'monthUnit',
      'budgetPeriodYear',
      'budgetPeriodMonth',
      'budgetPeriodDay',
      'dateLabel',
      'timeLabel',
    ]) {
      expect(
        pickerSource.contains(forbidden),
        isFalse,
        reason: '滚轮不应借用 $forbidden',
      );
    }
  });

  test('联网汇率同意文案中英非空并限定只发送币种代码', () {
    for (final s in <RstarStrings>[zh, en]) {
      expect(s.fxConsentTitle.trim(), isNotEmpty);
      expect(s.fxConsentBody.trim(), isNotEmpty);
      expect(s.fxConsentAgree.trim(), isNotEmpty);
    }
    expect(zh.fxConsentBody, contains('仅向汇率源发送所选币种代码'));
    expect(en.fxConsentBody, contains('only send selected currency codes'));
  });

  test('ADR-0081 新增文案 key 中英非空', () {
    final getters = <String, String Function(RstarStrings)>{
      'detailAddress': (s) => s.detailAddress,
      'settingsMembersSubtitle': (s) => s.settingsMembersSubtitle,
      'membersEmpty': (s) => s.membersEmpty,
      'memberPickerTitle': (s) => s.memberPickerTitle,
      'membersPageHint': (s) => s.membersPageHint,
      'editMember': (s) => s.editMember,
      'memberPickerEmpty': (s) => s.memberPickerEmpty,
      'memberDeletedFallback': (s) => s.memberDeletedFallback,
      'defaultMember': (s) => s.defaultMember,
      'msgSelectCounterpartyMember': (s) => s.msgSelectCounterpartyMember,
      'counterpartyRequired': (s) => s.counterpartyRequired,
      'counterpartyDeleted': (s) => s.counterpartyDeleted,
      'counterpartyInvalid': (s) => s.counterpartyInvalid,
      'counterpartyNotAllowed': (s) => s.counterpartyNotAllowed,
      'counterpartyPresent': (s) => s.counterpartyPresent,
      'comboLoanNotAllowed': (s) => s.comboLoanNotAllowed,
      'transferCounterpartyRequired': (s) => s.transferCounterpartyRequired,
      'transferMember': (s) => s.transferMember,
      'memberErrGeneric': (s) => s.memberErrGeneric,
      'csvErrGeneric': (s) => s.csvErrGeneric,
      'csvLegacyRemovedColumns': (s) => s.csvLegacyRemovedColumns,
      'csvV3Unsupported': (s) => s.csvV3Unsupported,
      'importSkippedMemberSplit': (s) => s.importSkippedMemberSplit,
      'importDroppedTagsShops': (s) => s.importDroppedTagsShops,
      'migrationErrPending': (s) => s.migrationErrPending,
      'migrationErrConfirmationRequired': (s) =>
          s.migrationErrConfirmationRequired,
      'migrationErrPreviewChanged': (s) => s.migrationErrPreviewChanged,
      'migrationErrNotPending': (s) => s.migrationErrNotPending,
      'migrationErrFutureVersion': (s) => s.migrationErrFutureVersion,
      'migrationErrInvalidTarget': (s) => s.migrationErrInvalidTarget,
      'migrationErrGeneric': (s) => s.migrationErrGeneric,
      'migrationV12Title': (s) => s.migrationV12Title,
      'migrationV12Intro': (s) => s.migrationV12Intro,
      'migrationV12IntroWithDelete': (s) => s.migrationV12IntroWithDelete(2),
      'migrationV12NoDeleteHeadline': (s) => s.migrationV12NoDeleteHeadline,
      'migrationV12DeletedHint': (s) => s.migrationV12DeletedHint,
      'migrationV12CleanupNoDeleteTitle': (s) =>
          s.migrationV12CleanupNoDeleteTitle,
      'migrationV12CleanupNoDeleteNote': (s) =>
          s.migrationV12CleanupNoDeleteNote,
      'migrationV12CleanupKeepTitle': (s) => s.migrationV12CleanupKeepTitle,
      'migrationV12CleanupKeepNote': (s) => s.migrationV12CleanupKeepNote,
      'migrationV12ShareSummaryMembers': (s) =>
          s.migrationV12ShareSummaryMembers,
      'migrationV12ReasonLegacySplit': (s) => s.migrationV12ReasonLegacySplit,
      'migrationV12ReasonCorruptShare': (s) => s.migrationV12ReasonCorruptShare,
      'migrationV12ReasonComboCascade': (s) => s.migrationV12ReasonComboCascade,
      'migrationV12ReasonRefundCascade': (s) =>
          s.migrationV12ReasonRefundCascade,
      'migrationV12TagShopTitle': (s) => s.migrationV12TagShopTitle,
      'migrationV12TagShopBody': (s) => s.migrationV12TagShopBody,
      'migrationV12BudgetTitle': (s) => s.migrationV12BudgetTitle,
      'migrationV12BudgetBody': (s) => s.migrationV12BudgetBody,
      'migrationV12CleanupMemberSplit': (s) => s.migrationV12CleanupMemberSplit,
      'migrationV12CleanupLoanCounterparty': (s) =>
          s.migrationV12CleanupLoanCounterparty,
      'migrationV12CleanupComboSplit': (s) => s.migrationV12CleanupComboSplit,
      'migrationV12CleanupSavedFilters': (s) =>
          s.migrationV12CleanupSavedFilters,
      'migrationV12CleanupTemplates': (s) => s.migrationV12CleanupTemplates,
      'migrationV12CleanupAutoMaps': (s) => s.migrationV12CleanupAutoMaps,
      'migrationV12Confirm': (s) => s.migrationV12Confirm,
      'migrationV12Exit': (s) => s.migrationV12Exit,
      'migrationV12Retry': (s) => s.migrationV12Retry,
      'migrationV12Failed': (s) => s.migrationV12Failed,
    };
    for (final entry in getters.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        expect(
          entry.value(s).trim(),
          isNotEmpty,
          reason: '${entry.key} / ${s.runtimeType}',
        );
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(s.migrationV12DeletedTitle(2).trim(), isNotEmpty);
      expect(
        s
            .migrationV12CleanupCount('member_split_links_cleaned', 3, '标签A')
            .trim(),
        isNotEmpty,
      );
      expect(
        s.migrationV12CleanupCount('member_split_links_cleaned', 3, '').trim(),
        isNotEmpty,
      );
      expect(
        s.migrationV12CleanupCount('tags_removed', 3, '标签A').trim(),
        isNotEmpty,
      );
      expect(
        s.migrationV12CleanupCount('tags_removed', 3, '').trim(),
        isNotEmpty,
      );
      for (final reason in <String>[
        'legacy_split',
        'corrupt_share',
        'combo_cascade',
        'refund_cascade',
      ]) {
        expect(s.migrationDeletedReasonText(reason).trim(), isNotEmpty);
      }
      for (final kind in <String>[
        'non_borrow_split_records_deleted',
        'member_split_links_cleaned',
        'loan_counterparties_cleared',
        'tags_removed',
        'tag_groups_removed',
        'detail_tag_links_removed',
        'shops_removed',
        'shop_groups_removed',
        'detail_shop_fields_cleared',
        'budget_items_scope_cleaned',
        'saved_filter_fields_cleaned',
        'template_fields_cleaned',
        'auto_maps_removed',
        'combo_groups_split_cleared',
      ]) {
        expect(s.migrationCleanupKindText(kind).trim(), isNotEmpty);
      }
    }
  });

  test('ADR-0082 规则管理/订阅文案 key 中英齐全且非空', () {
    final getters = <String, String Function(RstarStrings)>{
      'autoSystemStatusTitle': (s) => s.autoSystemStatusTitle,
      'autoRulesEntry': (s) => s.autoRulesEntry,
      'autoRulesTitle': (s) => s.autoRulesTitle,
      'autoRulesTabApps': (s) => s.autoRulesTabApps,
      'autoRulesTabSubscriptions': (s) => s.autoRulesTabSubscriptions,
      'autoRulesInstalledSection': (s) => s.autoRulesInstalledSection,
      'autoRulesNotInstalledSection': (s) => s.autoRulesNotInstalledSection,
      'autoRulesNotInstalledTag': (s) => s.autoRulesNotInstalledTag,
      'autoRulesInstalledCheckFailed': (s) => s.autoRulesInstalledCheckFailed,
      'autoRulesAppsTruncated': (s) => s.autoRulesAppsTruncated,
      'autoRulesEmpty': (s) => s.autoRulesEmpty,
      'autoRulesNoneAvailable': (s) => s.autoRulesNoneAvailable,
      'autoRulesNoneAvailableDetail': (s) => s.autoRulesNoneAvailableDetail,
      'autoRulesNoRuleSummary': (s) => s.autoRulesNoRuleSummary,
      'autoRulesOpenSubscriptions': (s) => s.autoRulesOpenSubscriptions,
      'autoRulesOverridesWriteFailed': (s) => s.autoRulesOverridesWriteFailed,
      'autoRulesOverridesTooLarge': (s) => s.autoRulesOverridesTooLarge,
      'autoRulesScenesTitle': (s) => s.autoRulesScenesTitle,
      'autoRulesAppDisabledHint': (s) => s.autoRulesAppDisabledHint,
      'autoRulesGoEnable': (s) => s.autoRulesGoEnable,
      'autoRulesIgnoreVersion': (s) => s.autoRulesIgnoreVersion,
      'autoRulesIgnoreVersionHintNone': (s) => s.autoRulesIgnoreVersionHintNone,
      'autoRulesVersionIgnored': (s) => s.autoRulesVersionIgnored,
      'autoRulesModeA11y': (s) => s.autoRulesModeA11y,
      'autoRulesModeNotice': (s) => s.autoRulesModeNotice,
      'autoRulesModeOcr': (s) => s.autoRulesModeOcr,
      'ruleVersionNone': (s) => s.ruleVersionNone,
      'ruleVersionCodes': (s) => s.ruleVersionCodes,
      'autoSceneWechatPaySuccess': (s) => s.autoSceneWechatPaySuccess,
      'autoSceneWechatReceive': (s) => s.autoSceneWechatReceive,
      'autoSceneWechatRedPacketReceive': (s) =>
          s.autoSceneWechatRedPacketReceive,
      'autoSceneWechatRedPacketSend': (s) => s.autoSceneWechatRedPacketSend,
      'autoSceneWechatTransfer': (s) => s.autoSceneWechatTransfer,
      'autoSceneWechatBillDetail': (s) => s.autoSceneWechatBillDetail,
      'autoSceneWechatMerchantTransfer': (s) =>
          s.autoSceneWechatMerchantTransfer,
      'autoSceneAlipayPaySuccess': (s) => s.autoSceneAlipayPaySuccess,
      'autoSceneAlipayTransfer': (s) => s.autoSceneAlipayTransfer,
      'autoSceneAlipayBillDetail': (s) => s.autoSceneAlipayBillDetail,
      'autoSceneAlipayReceive': (s) => s.autoSceneAlipayReceive,
      'autoSceneAlipayOcrDetail': (s) => s.autoSceneAlipayOcrDetail,
      'autoSceneJdPaySuccess': (s) => s.autoSceneJdPaySuccess,
      'autoSceneJdBillDetail': (s) => s.autoSceneJdBillDetail,
      'autoSceneJdReceive': (s) => s.autoSceneJdReceive,
      'autoSceneMeituanBillDetail': (s) => s.autoSceneMeituanBillDetail,
      'autoSceneMeituanReceive': (s) => s.autoSceneMeituanReceive,
      'autoSceneTaobaoPaySuccess': (s) => s.autoSceneTaobaoPaySuccess,
      'autoSceneDouyinPaySuccess': (s) => s.autoSceneDouyinPaySuccess,
      'autoSceneDouyinBillDetail': (s) => s.autoSceneDouyinBillDetail,
      'autoSceneDouyinReceive': (s) => s.autoSceneDouyinReceive,
      'autoScenePddBillDetail': (s) => s.autoScenePddBillDetail,
      'autoSceneDcepPaySuccess': (s) => s.autoSceneDcepPaySuccess,
      'autoSceneDcepBillDetail': (s) => s.autoSceneDcepBillDetail,
      'autoSceneUnionpayPaySuccess': (s) => s.autoSceneUnionpayPaySuccess,
      'autoSceneUnionpayBillDetail': (s) => s.autoSceneUnionpayBillDetail,
      'autoSceneMybankPaySuccess': (s) => s.autoSceneMybankPaySuccess,
      'autoSceneMybankTransfer': (s) => s.autoSceneMybankTransfer,
      'autoSceneMybankBillDetail': (s) => s.autoSceneMybankBillDetail,
      'autoSubImportFile': (s) => s.autoSubImportFile,
      'autoSubImportLink': (s) => s.autoSubImportLink,
      'autoSubEmpty': (s) => s.autoSubEmpty,
      'autoSubSectionImported': (s) => s.autoSubSectionImported,
      'autoSubStatusEnabled': (s) => s.autoSubStatusEnabled,
      'autoSubStatusDisabled': (s) => s.autoSubStatusDisabled,
      'autoSubStatusUpdating': (s) => s.autoSubStatusUpdating,
      'autoSubOriginFile': (s) => s.autoSubOriginFile,
      'autoSubMenuCheckUpdate': (s) => s.autoSubMenuCheckUpdate,
      'autoSubMenuRename': (s) => s.autoSubMenuRename,
      'autoSubMenuDelete': (s) => s.autoSubMenuDelete,
      'autoSubRenameTitle': (s) => s.autoSubRenameTitle,
      'autoSubNameLabel': (s) => s.autoSubNameLabel,
      'autoSubNameHint': (s) => s.autoSubNameHint,
      'autoSubLinkNameLabel': (s) => s.autoSubLinkNameLabel,
      'autoSubLinkNameHint': (s) => s.autoSubLinkNameHint,
      'autoSubLinkUrlLabel': (s) => s.autoSubLinkUrlLabel,
      'autoSubLinkUrlHint': (s) => s.autoSubLinkUrlHint,
      'autoSubInvalidUrl': (s) => s.autoSubInvalidUrl,
      'autoSubInvalidName': (s) => s.autoSubInvalidName,
      'autoSubDuplicateTitle': (s) => s.autoSubDuplicateTitle,
      'autoSubImportAction': (s) => s.autoSubImportAction,
      'autoSubImporting': (s) => s.autoSubImporting,
      'autoSubDeleteTitle': (s) => s.autoSubDeleteTitle,
      'autoSubDeleteConfirm': (s) => s.autoSubDeleteConfirm,
      'autoSubCorruptDeleteConfirm': (s) => s.autoSubCorruptDeleteConfirm,
      'autoSubCorrupt': (s) => s.autoSubCorrupt,
      'autoSubCorruptHint': (s) => s.autoSubCorruptHint,
      'autoSubCheckUpdateUpToDate': (s) => s.autoSubCheckUpdateUpToDate,
      'autoSubImported': (s) => s.autoSubImported,
      'autoSubUpdated': (s) => s.autoSubUpdated,
      'autoSubUpdateFailed': (s) => s.autoSubUpdateFailed,
      'autoSubFileUpdateConfirmTitle': (s) => s.autoSubFileUpdateConfirmTitle,
      'autoSubAnchorChangeTitle': (s) => s.autoSubAnchorChangeTitle,
      'autoSubUpdateInvalidUrl': (s) => s.autoSubUpdateInvalidUrl,
      'autoSubCopyRedacted': (s) => s.autoSubCopyRedacted,
      'autoSubCopied': (s) => s.autoSubCopied,
      'autoSubErrorFileTooLarge': (s) => s.autoSubErrorFileTooLarge,
      'autoSubErrorTooMany': (s) => s.autoSubErrorTooMany,
      'autoSubErrorStorageLimit': (s) => s.autoSubErrorStorageLimit,
      'autoSubErrorNetwork': (s) => s.autoSubErrorNetwork,
      'autoSubErrorTimeout': (s) => s.autoSubErrorTimeout,
      'autoSubErrorInvalidUtf8': (s) => s.autoSubErrorInvalidUtf8,
      'autoSubErrorInvalidJson': (s) => s.autoSubErrorInvalidJson,
      'autoSubErrorJson5': (s) => s.autoSubErrorJson5,
      'autoSubErrorZip': (s) => s.autoSubErrorZip,
      'autoSubErrorUnsupportedSchema': (s) => s.autoSubErrorUnsupportedSchema,
      'autoSubErrorMinEngine': (s) => s.autoSubErrorMinEngine,
      'autoSubErrorDuplicateId': (s) => s.autoSubErrorDuplicateId,
      'autoSubErrorVersionNotAdvanced': (s) => s.autoSubErrorVersionNotAdvanced,
      'autoSubErrorStorage': (s) => s.autoSubErrorStorage,
      'autoSubErrorConflict': (s) => s.autoSubErrorConflict,
      'autoSubErrorUnsupportedFeature': (s) => s.autoSubErrorUnsupportedFeature,
      'autoSubErrorInvalidScene': (s) => s.autoSubErrorInvalidScene,
      'autoSubErrorTooManyRules': (s) => s.autoSubErrorTooManyRules,
      'autoSubErrorIdMismatch': (s) => s.autoSubErrorIdMismatch,
      'autoSubErrorInvalidName': (s) => s.autoSubErrorInvalidName,
      'autoSubErrorNotFound': (s) => s.autoSubErrorNotFound,
      'autoSubErrorGeneric': (s) => s.autoSubErrorGeneric,
    };
    for (final entry in getters.entries) {
      expect(entry.value(zh).trim(), isNotEmpty, reason: '${entry.key} / zh');
      expect(entry.value(en).trim(), isNotEmpty, reason: '${entry.key} / en');
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(s.autoRulesSceneSummary(2, 1).trim(), isNotEmpty);
      expect(s.autoRulesOverridesWarning('2:bad').trim(), isNotEmpty);
      expect(
        s.autoRulesIgnoreVersionHint('8.0.*', '8.0.50').trim(),
        isNotEmpty,
      );
      expect(s.autoRulesIgnoreVersionHintUnknown('8.0.*').trim(), isNotEmpty);
      expect(s.autoRulesIgnoreVersionHintNone.trim(), isNotEmpty);
      expect(s.autoRulesVersionLine('r1', '8.0.*').trim(), isNotEmpty);
      expect(s.autoRulesAliases('a, b').trim(), isNotEmpty);
      expect(s.autoSubStatusLastError('x').trim(), isNotEmpty);
      expect(s.autoSubSourceFile('a.json').trim(), isNotEmpty);
      expect(s.autoSubVersion('2').trim(), isNotEmpty);
      expect(s.autoSubSummaryLine('2', 1, 2).trim(), isNotEmpty);
      expect(s.autoSubDuplicateConfirm(2).trim(), isNotEmpty);
      expect(s.autoSubFileUpdateConfirmBody('example.com').trim(), isNotEmpty);
      expect(
        s.autoSubAnchorChangeBody('a.example', 'b.example').trim(),
        isNotEmpty,
      );
      expect(s.autoSubWarnings('w').trim(), isNotEmpty);
      expect(s.autoSubAuthor('Alice').trim(), isNotEmpty);
      expect(s.autoSubSupport('https://example.com').trim(), isNotEmpty);
    }
    // C1 精简后的精确文案。
    expect(zh.autoRulesNotInstalledTag, '未检测');
    expect(en.autoRulesNotInstalledTag, 'Not detected');
    expect(zh.autoRulesAppDisabledHint, '已关闭该应用的自动记账，以下规则暂不生效');
    expect(
      en.autoRulesAppDisabledHint,
      'Auto bookkeeping is off for this app; the rules below are inactive for now',
    );
    expect(zh.autoRulesIgnoreVersionHintNone, '当前规则无版本限制');
    expect(
      en.autoRulesIgnoreVersionHintNone,
      'Current rules have no version limit',
    );
    expect(zh.autoRulesNoneAvailable, '当前没有可用规则，不会自动生成账单');
    expect(
      en.autoRulesNoneAvailable,
      'No rules are available; entries will not be generated automatically',
    );
    // 精确删除确认文案（任务验收）。
    expect(
      zh.autoSubDeleteConfirm,
      '删除这个订阅会移除它提供的规则；你为场景保存的开关设置会保留。系统采集开关和自定义覆盖不会生成规则。',
    );
    expect(
      en.autoSubDeleteConfirm,
      'Deleting this subscription removes the rules it provides. Your per-scene switches are kept. System capture switches and custom overrides do not generate rules.',
    );
  });

  test('事项 110 Batch 2 聚合页与 App 详情新增文案键中英齐全', () {
    final getters = <String, String Function(RstarStrings)>{
      'autoAppPdd': (s) => s.autoAppPdd,
      'autoAppDcep': (s) => s.autoAppDcep,
      'autoAppUnionpay': (s) => s.autoAppUnionpay,
      'autoAppDouyin': (s) => s.autoAppDouyin,
      'autoAppMybank': (s) => s.autoAppMybank,
      'autoRulesUndetectedHint': (s) => s.autoRulesUndetectedHint,
      'autoRulesAppPausedNoRules': (s) => s.autoRulesAppPausedNoRules,
      'autoRulesAppPartialDisabled': (s) => s.autoRulesAppPartialDisabled,
      'autoRulesPartialDisabledDetail': (s) => s.autoRulesPartialDisabledDetail,
      'autoRulesNoRuleDetailEmpty': (s) => s.autoRulesNoRuleDetailEmpty,
      'autoRulesGoSubscriptions': (s) => s.autoRulesGoSubscriptions,
      'autoRulesViewSubscription': (s) => s.autoRulesViewSubscription,
      'autoRulesPriorityFallbackNote': (s) => s.autoRulesPriorityFallbackNote,
      'autoRulesSourceUnavailableUnknown': (s) =>
          s.autoRulesSourceUnavailableUnknown,
      'autoRulesSourceVersionMatched': (s) => s.autoRulesSourceVersionMatched,
      'autoRulesSourceVersionPending': (s) => s.autoRulesSourceVersionPending,
      'autoRulesSourceVersionIncompatibleHint': (s) =>
          s.autoRulesSourceVersionIncompatibleHint,
      'autoRulesClearShadowing': (s) => s.autoRulesClearShadowing,
      'autoRulesClearStaleShadowing': (s) => s.autoRulesClearStaleShadowing,
      'autoRulesVersionUnverifiedNoRef': (s) =>
          s.autoRulesVersionUnverifiedNoRef,
      'autoClientTaobao': (s) => s.autoClientTaobao,
      'autoClientTmall': (s) => s.autoClientTmall,
      'autoClientMeituan': (s) => s.autoClientMeituan,
      'autoClientDianping': (s) => s.autoClientDianping,
      'autoClientMeituanOther': (s) => s.autoClientMeituanOther,
      'autoClientJdJr': (s) => s.autoClientJdJr,
      'autoClientJdWaimai': (s) => s.autoClientJdWaimai,
      'autoClientDouyinOther': (s) => s.autoClientDouyinOther,
    };
    for (final entry in getters.entries) {
      expect(entry.value(zh).trim(), isNotEmpty, reason: '${entry.key} / zh');
      expect(entry.value(en).trim(), isNotEmpty, reason: '${entry.key} / en');
    }
    expect(zh.autoRulesSourceUnavailableUnknown, '此前选择的优先来源当前不可用，已改用其他来源');
    expect(
      en.autoRulesSourceUnavailableUnknown,
      'The previously preferred source is unavailable; another source is in use',
    );
    for (final s in <RstarStrings>[zh, en]) {
      for (final text in <String>[
        s.autoRulesNoActiveBannerDisabled(2),
        s.autoRulesAllScenesDisabled('Example'),
        s.autoRulesAppPaused('2 sources'),
        s.autoRulesSingleSourceSummary(3, 1, 'Example'),
        s.autoRulesMultiSourceSummary(2, 4),
        s.autoRulesSourceUnavailableFallback('Example'),
        s.autoRulesSourceShadowedValid('Client', 'Example'),
        s.autoRulesSourceShadowedStale('Client'),
        s.autoRulesVersionUnverified('8.0.50'),
        s.autoClientOtherApps('Example'),
      ]) {
        expect(text.trim(), isNotEmpty);
      }
    }
  });

  test('ADR-0082 M5 备份规则文案键中英齐全、静态无占位', () {
    final getters = <String, String Function(RstarStrings)>{
      'rstarPreviewRules': (s) => s.rstarPreviewRules,
      'rstarPreviewOverridePresent': (s) => s.rstarPreviewOverridePresent,
      'rstarPreviewOverrideAbsent': (s) => s.rstarPreviewOverrideAbsent,
      'rstarPreviewSubscriptionCount': (s) => s.rstarPreviewSubscriptionCount,
      'rstarPreviewReplaceNote': (s) => s.rstarPreviewReplaceNote,
      'rstarPreviewRulesLegacy': (s) => s.rstarPreviewRulesLegacy,
      'rstarRestoreConfirmWithRules': (s) => s.rstarRestoreConfirmWithRules,
      'rstarRestoreConfirmLegacy': (s) => s.rstarRestoreConfirmLegacy,
      'backupAutoNeedsPasswordForRules': (s) =>
          s.backupAutoNeedsPasswordForRules,
      'backupRulesErrorTooLarge': (s) => s.backupRulesErrorTooLarge,
      'backupRulesErrorTooMany': (s) => s.backupRulesErrorTooMany,
      'backupRulesErrorEntryInvalid': (s) => s.backupRulesErrorEntryInvalid,
      'backupRulesErrorCorrupt': (s) => s.backupRulesErrorCorrupt,
      'backupRulesErrorTargetChanged': (s) => s.backupRulesErrorTargetChanged,
      'backupPlainWarning': (s) => s.backupPlainWarning,
      'backupUpgradeNotice': (s) => s.backupUpgradeNotice,
      'backupRestoreConfirm': (s) => s.backupRestoreConfirm,
    };
    for (final entry in getters.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        final value = entry.value(s).trim();
        expect(value, isNotEmpty, reason: '${entry.key} / ${s.runtimeType}');
        expect(
          value.contains('{') || value.contains('}') || value.contains('%'),
          isFalse,
          reason: '${entry.key} 不应含占位符',
        );
        expect(
          value.contains(r'$'),
          isFalse,
          reason: '${entry.key} 不应含 \$ 占位符',
        );
      }
    }
    expect(zh.rstarPreviewRules, '规则与订阅');
    expect(en.rstarPreviewRules, 'Rules and subscriptions');
    expect(zh.rstarPreviewOverridePresent, '覆盖项：有');
    expect(en.rstarPreviewOverridePresent, 'Override: included');
    expect(zh.rstarPreviewOverrideAbsent, '覆盖项：无');
    expect(en.rstarPreviewOverrideAbsent, 'Override: none');
    expect(zh.rstarPreviewSubscriptionCount, '订阅数');
    expect(en.rstarPreviewSubscriptionCount, 'Subscriptions');
    expect(zh.rstarPreviewReplaceNote, '（将整体替换本机规则设置）');
    expect(en.rstarPreviewReplaceNote, ' (replaces local rule settings)');
    expect(zh.rstarPreviewRulesLegacy, contains('此旧版备份不含规则与订阅'));
    expect(
      en.rstarPreviewRulesLegacy,
      contains('older backup does not include'),
    );
    expect(zh.rstarRestoreConfirmWithRules, contains('规则与订阅也会一起恢复'));
    expect(zh.rstarRestoreConfirmWithRules, contains('整体替换'));
    expect(zh.rstarRestoreConfirmWithRules, contains('不会合并'));
    expect(zh.rstarRestoreConfirmWithRules, contains('auto_rules.ini'));
    expect(
      en.rstarRestoreConfirmWithRules,
      contains('rules and subscriptions'),
    );
    expect(zh.rstarRestoreConfirmLegacy, contains('本机规则设置保持不变'));
    expect(
      en.rstarRestoreConfirmLegacy,
      contains('local rule settings stay unchanged'),
    );
    expect(zh.backupPlainWarning, contains('规则覆盖与订阅'));
    expect(zh.backupPlainWarning, contains('URL'));
    expect(zh.backupPlainWarning, contains('自动备份'));
    expect(en.backupPlainWarning, contains('rule overrides and subscriptions'));
  });

  test('backupRulesErrorText 稳定错误码映射与未知码回退原文', () {
    final expected = <String, String Function(RstarStrings)>{
      'rules_backup_too_large': (s) => s.backupRulesErrorTooLarge,
      'rules_backup_too_many': (s) => s.backupRulesErrorTooMany,
      'rules_backup_entry_invalid': (s) => s.backupRulesErrorEntryInvalid,
      'rules_backup_corrupt': (s) => s.backupRulesErrorCorrupt,
      'rules_target_changed': (s) => s.backupRulesErrorTargetChanged,
    };
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          entry.key,
          '非法数据: ${entry.key}',
          '${entry.key}: detail',
        ]) {
          expect(
            backupRulesErrorText(message, s),
            entry.value(s),
            reason: '$message / ${s.runtimeType}',
          );
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        backupRulesErrorText('some_unknown_error: x', s),
        'some_unknown_error: x',
      );
    }
  });

  test('已退场文案 key 不再存在', () {
    final source = _l10nSource();
    for (final key in <String>[
      'msgSelectCounterparty',
      'memberSplitTitle',
      'splitShareTotal',
      'msgSplitSumMismatch',
      'msgSelectMemberShare',
      'msgComboNoMemberSplit',
      'tagPickerTitle',
      'shopPickerTitle',
      'budgetScopeMember',
      'budgetScopeShop',
      'budgetScopeTag',
      'reportNoTag',
      'reportEmptyMember',
      'reportEmptyShop',
      'settingsTagsShopsSubtitle',
      'csvColShop',
      'manageTagsShops',
      'tagColor',
      'addTag',
      'addShop',
      'manageGroups',
      'addGroup',
      'groupName',
      'ungrouped',
      'tagsEmpty',
      'shopsEmpty',
      'groupsEmpty',
      'quickTagsShops',
      'quickMembers',
      'noMember',
      'noTag',
      'noShop',
      'filterTag',
      'filterMember',
      'filterShop',
      'batchAddTags',
      'dimTag',
      'dimMember',
      'dimShop',
      'autoRulesEntryHint',
      'autoRulesNotInstalledHint',
      'autoRulesFooter',
      'autoRulesModesNote',
      'autoRulesAtLeastOneMode',
      'autoRulesInvariantsNote',
      'autoSubIntro',
      'autoSubEmptyHint',
      'autoSubEmptySettingsLink',
      'autoSubDetailNetworkSection',
      'autoSubDetailConsentOpen',
      'autoSubDetailConsentWithdrawn',
      'autoSubDetailConsentReagree',
      'autoSubDetailWithdraw',
      'autoSubDetailConsentStatusOff',
      'autoSubDetailConsentStatusOn',
      'autoSubDetailWithdrawConfirmTitle',
      'autoSubDetailWithdrawConfirmBody',
      'autoSubDetailWithdrawConfirmAction',
      'rulesOfficialGlobalAutoUpdate',
      'rulesOfficialGlobalAutoUpdateSubtitle',
      'rulesOfficialManualDisabledOffline',
      'rulesWithdrawInFlight',
      'rulesReagreeKeepSwitches',
      'rulesOfficialConsentOpen',
      'rulesOfficialWithdraw',
      'rulesOfficialWithdrawnStatus',
      'rulesOfficialReagree',
      'rulesConsentTitle',
      'rulesConsentSummary',
      'rulesConsentThirdPartyNotice',
      'rulesConsentDecline',
      'rulesConsentAgree',
      'rulesConsentRequiredForNetwork',
      'rulesStopSemantics',
      'rulesOfficialManualDisabledWithdrawn',
    ]) {
      expect(
        source.contains('String get $key;'),
        isFalse,
        reason: 'l10n 声明仍含已退场 key: $key',
      );
    }
  });

  test('memberDeletedLabel 参数化：中英已删除文案，空名回退', () {
    expect(zh.memberDeletedLabel('张三'), '张三（已删除）');
    expect(en.memberDeletedLabel('张三'), '张三 (deleted)');
    expect(zh.memberDeletedLabel(''), zh.memberDeletedFallback);
    expect(zh.memberDeletedLabel('   '), zh.memberDeletedFallback);
    expect(en.memberDeletedLabel(''), en.memberDeletedFallback);
    expect(zh.memberDeletedLabel('Old').trim(), isNotEmpty);
    expect(en.memberDeletedLabel('Old').trim(), isNotEmpty);
  });

  test('复制分类失败/跳过文案中英齐全且带目标账本名与数量', () {
    for (final s in <RstarStrings>[zh, en]) {
      expect(s.copyCategoriesSkipped(3).trim(), isNotEmpty);
      expect(s.copyCategoriesSkipped(3), contains('3'));
      expect(s.copyCategoriesFailed('测试账本').trim(), isNotEmpty);
      expect(s.copyCategoriesFailed('测试账本'), contains('测试账本'));
      expect(
        s.copyCategoriesFailed('测试账本'),
        isNot(contains('非法数据')),
        reason: '${s.runtimeType}',
      );
    }
    expect(zh.copyCategoriesSkipped(3), '已跳过 3 项重名或空白分类');
    expect(zh.copyCategoriesFailed('测试账本'), contains('可重试'));
    expect(en.copyCategoriesSkipped(3), contains('3'));
    expect(en.copyCategoriesFailed('测试账本'), contains('retry'));
  });

  test('detailEditable：0..3 可编辑，系统行 4 不可', () {
    for (final t in <int>[0, 1, 2, 3]) {
      expect(detailEditable(t), isTrue, reason: 'detailType=$t');
    }
    expect(detailEditable(4), isFalse);
    expect(detailEditable(-1), isFalse);
  });

  test('memberErrorText 全码映射（含「非法数据: 」前缀）与未知码回退', () {
    final expected = <String, String Function(RstarStrings)>{
      'counterparty_required': (s) => s.counterpartyRequired,
      'counterparty_deleted': (s) => s.counterpartyDeleted,
      'counterparty_invalid': (s) => s.counterpartyInvalid,
      'counterparty_not_allowed': (s) => s.counterpartyNotAllowed,
      'counterparty_present': (s) => s.counterpartyPresent,
      'combo_loan_not_allowed': (s) => s.comboLoanNotAllowed,
    };
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'MEMBER_ERR:${entry.key}: secret detail 1',
          '非法数据: MEMBER_ERR:${entry.key}: secret detail 1',
        ]) {
          final text = memberErrorText(BridgeError(message: message), s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains('MEMBER_ERR')));
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        memberErrorText(
          const BridgeError(message: '非法数据: MEMBER_ERR:unsupported_member: x'),
          s,
        ),
        s.memberErrGeneric,
        reason: 'unsupported_member 只由 TRANSFER_ERR 承载',
      );
      expect(
        memberErrorText(
          const BridgeError(message: 'MEMBER_ERR:future_code: x'),
          s,
        ),
        s.memberErrGeneric,
      );
      expect(
        memberErrorText(BridgeError(message: '数据库错误: disk I/O'), s),
        s.memberErrGeneric,
      );
    }
  });

  test('migrationErrorText 全码映射（含「非法数据: 」前缀）与未知码回退', () {
    final expected = <String, String Function(RstarStrings)>{
      'pending': (s) => s.migrationErrPending,
      'confirmation_required': (s) => s.migrationErrConfirmationRequired,
      'preview_changed': (s) => s.migrationErrPreviewChanged,
      'not_pending': (s) => s.migrationErrNotPending,
      'future_version': (s) => s.migrationErrFutureVersion,
      'invalid_target': (s) => s.migrationErrInvalidTarget,
    };
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'MIGRATION_ERR:${entry.key}: secret detail 2',
          '非法数据: MIGRATION_ERR:${entry.key}: secret detail 2',
        ]) {
          final text = migrationErrorText(BridgeError(message: message), s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains('MIGRATION_ERR')));
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        migrationErrorText(
          const BridgeError(message: 'MIGRATION_ERR:future_code: x'),
          s,
        ),
        s.migrationErrGeneric,
      );
      expect(
        migrationErrorText(const BridgeError(message: 'MIGRATION_ERR:'), s),
        s.migrationErrGeneric,
      );
    }
  });

  test('csvErrorText 全码映射（含「非法数据: 」前缀）与未知码回退', () {
    final expected = <String, String Function(RstarStrings)>{
      'legacy_removed_columns': (s) => s.csvLegacyRemovedColumns,
      'v3_unsupported': (s) => s.csvV3Unsupported,
    };
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'CSV_ERR:${entry.key}: secret detail 3',
          '非法数据: CSV_ERR:${entry.key}: secret detail 3',
        ]) {
          final text = csvErrorText(BridgeError(message: message), s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains('CSV_ERR')));
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        csvErrorText(const BridgeError(message: 'CSV_ERR:unknown: x'), s),
        s.csvErrGeneric,
      );
    }
  });

  test('ADR-0083 单币种显示文案：新 key 中英成对、owner 原句、提示不含「币种」', () {
    expect(zh.singleCurrencyNoticeTitle, '提示');
    expect(en.singleCurrencyNoticeTitle, 'Notice');
    expect(zh.singleCurrencyNoticeBody, '虽然现在支持多个货币，但一个账本只能用一个货币');
    expect(
      en.singleCurrencyNoticeBody,
      'Although multiple currencies are supported, each book can use only one currency.',
    );
    expect(zh.singleCurrencyNoticeAction, '知道了');
    expect(en.singleCurrencyNoticeAction, 'Got it');
    expect(zh.legacyForeignTemplateHint, '旧外币模板，需重新保存');
    expect(
      en.legacyForeignTemplateHint,
      'Legacy foreign-currency template; save it again',
    );
    expect(zh.legacyForeignTemplateApplied, '旧外币模板的金额不再沿用，请按当前账本金额重新填写');
    expect(
      en.legacyForeignTemplateApplied,
      'Amount from a legacy foreign-currency template was not applied; enter it in the current book currency.',
    );
    expect(zh.reportCompareMixedCurrencyNotice, '所选账本口径不同，数字不可直接比较');
    expect(zh.reportCompareMixedCurrencyNotice, isNot(contains('币种')));
    expect(
      en.reportCompareMixedCurrencyNotice,
      'Selected books use different accounting bases; amounts are not directly comparable.',
    );
    expect(zh.reportCompareBooksHint, '选择账本后按各自口径分别展示（不跨账本相加）');
    expect(zh.reportCompareBooksHint, isNot(contains('币种')));
    expect(
      en.reportCompareBooksHint,
      'Choose books to display each on its own basis (not added across books).',
    );
    expect(zh.importStandardTitle, '导入标准账单（CSV / XLSX）');
    expect(en.importStandardTitle, 'Import standard entries (CSV / XLSX)');
  });
  test('C4 版本规则卡文案中英成对，无旧格式残留', () {
    expect(zh.autoRulesVersionGroupTitle, '版本规则');
    expect(en.autoRulesVersionGroupTitle, 'Version rules');
    expect(zh.autoRulesVersionGroupAuto, '自动选择');
    expect(en.autoRulesVersionGroupAuto, 'Auto');
    expect(zh.autoRulesVersionGroupFallback, '手动选择已失效，当前按自动匹配');
    expect(
      en.autoRulesVersionGroupFallback,
      'Manual selection is stale; using auto',
    );
    expect(zh.autoRulesVersionGroupIgnoreNote, '已忽略应用版本限制，版本规则不生效');
    expect(
      en.autoRulesVersionGroupIgnoreNote,
      'App version limit ignored; version rules are inactive',
    );
    expect(zh.autoRulesVersionGroupUnknownHint, '未检测到应用版本，手动选择的规则仍跳过版本校验');
    expect(
      en.autoRulesVersionGroupUnknownHint,
      'App version unknown; manually selected rules still skip version checks',
    );
    expect(zh.autoRulesVersionGroupCodesRange(100, 200), '版本码 100–200');
    expect(
      en.autoRulesVersionGroupCodesRange(100, 200),
      'Version codes 100–200',
    );
    expect(zh.autoRulesVersionGroupCodesRange(100, null), '版本码 ≥100');
    expect(en.autoRulesVersionGroupCodesRange(100, null), 'Version codes ≥100');
    expect(zh.autoRulesVersionGroupCodesRange(null, 200), '版本码 ≤200');
    expect(en.autoRulesVersionGroupCodesRange(null, 200), 'Version codes ≤200');
    expect(zh.autoRulesVersionGroupCodesRange(null, null), '版本码');
    expect(en.autoRulesVersionGroupCodesRange(null, null), 'Version codes');
    expect(zh.autoRulesVersionGroupCodesAny('100, 101'), '版本码 100, 101');
    expect(
      en.autoRulesVersionGroupCodesAny('100, 101'),
      'Version codes 100, 101',
    );
    expect(zh.autoRulesVersionGroupExcludeCodes('150'), '排除版本码 150');
    expect(en.autoRulesVersionGroupExcludeCodes('150'), 'Exclude codes 150');
  });

  test('导出与帮助文案已切换至 18 列标准单表，无旧 14 列/六表残留', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();
    for (final text in <String>[
      zh.exportXlsxTitle,
      zh.exportXlsxHint,
      en.exportXlsxTitle,
      en.exportXlsxHint,
    ]) {
      expect(text, isNot(contains('六表')));
      expect(text, isNot(contains('六张表')));
      expect(text, isNot(contains('six sheets')));
      expect(text, isNot(contains('14 列')));
      expect(text, isNot(contains('14-column')));
    }
    expect(zh.exportXlsxTitle, contains('标准'));
    expect(zh.exportXlsxHint, contains('18 列'));
    expect(en.exportXlsxHint, contains('18-column'));
    expect(zh.helpImportBody, contains('18 列'));
    expect(zh.helpImportBody, contains('账单'));
    expect(en.helpImportBody, contains('18-column'));
  });

  test('导入导出短说明与 Skill 链接占位文案中英成对', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();
    expect(zh.importStandardHint, '18 列 CSV / XLSX，可重新导入');
    expect(en.importStandardHint, '18-column CSV/XLSX; re-importable');
    expect(zh.importCsvUnsupported, '微信、支付宝、旧版账单请先转换');
    expect(
      en.importCsvUnsupported,
      'Convert WeChat, Alipay, or legacy exports first',
    );
    expect(zh.importFormatDetailsSubtitle, '字段清单与不随表导出的内容');
    expect(en.importFormatDetailsSubtitle, 'Fields and items not included');
    expect(zh.photoImportHint, isNot(contains('photo-package-v1')));
    expect(en.photoImportHint, isNot(contains('photo-package-v1')));
    expect(zh.photoExportPackageHint, '账单和图片，可再次导入');
    expect(en.photoExportPackageHint, 'Entries and photos; can be re-imported');

    expect(zh.skillDownloadTitle, '账单转换助手');
    expect(en.skillDownloadTitle, 'Entry conversion helper');
    expect(zh.skillLedgerConverterTitle, '账单转换 Skill');
    expect(en.skillLedgerConverterTitle, 'Bookkeeping conversion Skill');
    expect(zh.skillLedgerConverterHint, '用 AI 助手把其他软件导出的账单和图片整理成一键导入 ZIP 包');
    expect(
      en.skillLedgerConverterHint,
      'Use an AI assistant to turn exports from other apps and photos into a one-step ZIP package',
    );
    expect(zh.skillSourcePreparing('GitHub'), 'GitHub 链接准备中');
    expect(en.skillSourcePreparing('GitHub'), 'GitHub link coming soon');
    expect(zh.skillCopySource('GitHub'), '复制 GitHub 链接');
    expect(en.skillCopySource('GitHub'), 'Copy GitHub link');
    expect(zh.skillLinkCopied, '链接已复制');
    expect(en.skillLinkCopied, 'Link copied');
    expect(zh.skillLinkCopyFailed, '复制失败，请重试');
    expect(en.skillLinkCopyFailed, 'Could not copy. Please try again.');
  });

  test('WP-15 B03 语言选择与英文审校文案成对、占位一致', () {
    expect(zh.settingsLanguageTitle, '语言');
    expect(en.settingsLanguageTitle, 'Language');
    expect(zh.languageOptionSystem, '跟随系统');
    expect(en.languageOptionSystem, 'Follow system');
    expect(zh.languageOptionChinese, '简体中文');
    expect(en.languageOptionChinese, 'Chinese (Simplified)');
    expect(zh.languageOptionEnglish, '英文');
    expect(en.languageOptionEnglish, 'English');
    expect(zh.appLanguageLabel('zh'), zh.languageOptionChinese);
    expect(en.appLanguageLabel('en'), en.languageOptionEnglish);
    expect(zh.appLanguageLabel('system'), zh.languageOptionSystem);
    expect(en.appLanguageLabel('unknown'), en.languageOptionSystem);
    expect(zh.settingsLanguageHint, contains('Android 13'));
    expect(en.settingsLanguageHint, contains('Android 13'));
    expect(en.settingsLanguageHint, contains('system language'));

    // 参数化新 key：中英占位一一对应，英文单复数与千位缩写正确。
    expect(zh.chartAxisAmount(9999), '9999');
    expect(en.chartAxisAmount(9999), '9999');
    expect(zh.chartAxisAmount(123456), '12.3万');
    expect(en.chartAxisAmount(123456), '123.5k');
    expect(zh.chartAxisAmount(-123456), '-12.3万');
    expect(en.chartAxisAmount(-123456), '-123.5k');
    expect(zh.budgetPeriodCustomDays('自定义', 3), '自定义 3 天');
    expect(en.budgetPeriodCustomDays('Custom', 3), 'Custom · 3 days');
    expect(en.budgetPeriodCustomDays('Custom', 1), 'Custom · 1 day');
    expect(
      zh.preConfirmAmountWithTotal('¥1.00', '合计 ¥2.00'),
      '¥1.00（合计 ¥2.00）',
    );
    expect(
      en.preConfirmAmountWithTotal(r'¥1.00', 'Total ¥2.00'),
      r'¥1.00 (Total ¥2.00)',
    );

    // 英文审校修正：术语统一（book/entry/note/auto bookkeeping/Aliyun Drive）。
    expect(en.cloudLogoutConfirmBody, contains('Aliyun Drive'));
    expect(en.cloudLogoutConfirmBody, isNot(contains('Alipan')));
    expect(en.quickReimburse, 'Reimbursement');
    expect(en.editTitle, 'Edit entry');
    expect(en.addRemark, 'Add note');
    expect(en.commonRemarks, 'Common notes');
    expect(en.recentRemarkTitle, 'Common notes');
    expect(en.noRecentRemark, 'No common notes');
    expect(en.themeDetailStyle, 'Entry list style');
    expect(en.themeDetailStyleHint, 'Choose how entry rows look');
    expect(en.settingsSectionLedger, 'Books & bookkeeping');
    expect(en.autoRulesTitle, 'Auto bookkeeping rules');
    expect(
      en.autoRulesAppDisabledHint,
      'Auto bookkeeping is off for this app; the rules below are inactive for now',
    );
    expect(en.migrationV12NoDeleteHeadline, 'No entries will be deleted');
    expect(
      en.migrationV12CleanupKeepTitle,
      'Other link cleanup (no entries deleted)',
    );
    expect(en.exportXlsxHint, contains('18-column'));
    expect(en.helpImportBody, contains('18-column'));
  });

  test('RstarStringsEn 文案不含中文残留', () {
    final source = _l10nSource();
    final start = source.indexOf('class RstarStringsEn');
    expect(start, greaterThanOrEqualTo(0));
    final body = source
        .substring(start)
        .split('\n')
        .where((String line) => !line.trimLeft().startsWith('//'))
        .map((String line) => line.replaceFirst(RegExp(r'//.*$'), ''))
        .join('\n');
    expect(RegExp(r'[一-鿿]').hasMatch(body), isFalse);
  });

  test(
    'RstarStringsEn 术语守卫：book/entry/note/Auto bookkeeping/Aliyun Drive 单一口径',
    () {
      final source = _l10nSource();
      final start = source.indexOf('class RstarStringsEn');
      expect(start, greaterThanOrEqualTo(0));
      final body = source
          .substring(start)
          .split('\n')
          .where((String line) => !line.trimLeft().startsWith('//'))
          .map((String line) => line.replaceFirst(RegExp(r'//.*$'), ''))
          .join('\n');
      final literal = RegExp(
        r"'((?:\\.|[^'\\])*)'"
        r'|"((?:\\.|[^"\\])*)"',
      );
      final strings = <String>[
        for (final match in literal.allMatches(body))
          if ((match.group(1) ?? match.group(2)) case final String text) text,
      ];
      expect(strings.length, greaterThan(100));
      const allowedPhrases = <String>['Remind me to record at a fixed time'];
      for (final phrase in allowedPhrases) {
        expect(
          strings.any((String text) => text.contains(phrase)),
          isTrue,
          reason: phrase,
        );
      }
      // owner 冻结的完整英文句（规划 §0.1 / photo-package-v1）。只对整句
      // 精确匹配豁免；其他任何 ledger/record 用法仍按下面的规则扫描。
      const frozenPhotoSentences = <String>{
        r'$conflictRows rows already have photos and $invalidImgRows rows have damaged photo records (photo records could not be read). This package cannot be used to add photos to the existing import. Cancel or import it as a new ledger.',
        'The target ledger already has photos or damaged photo records, so this package cannot be used to add photos. Cancel or import it as a new ledger.',
        'Position unknown (photo record damaged)',
        r'This removes the photos added to $affectedRows rows. Image files not referenced anywhere else will be deleted from the app. The undo record is kept for audit.',
        'Ledger exported (this ledger has no photos)',
        r'Ledger exported with 0 photos. $skipped photos were not included (view reasons).',
        r'Ledger exported ($included photos included)',
      };
      for (final frozen in frozenPhotoSentences) {
        expect(
          strings,
          contains(frozen),
          reason: 'frozen sentence must stay in RstarStringsEn: $frozen',
        );
      }
      final patterns = <String, RegExp>{
        'ledger': RegExp(r'\bledger\b', caseSensitive: false),
        'bill': RegExp(r'\bbills?\b', caseSensitive: false),
        'record': RegExp(r'\brecords?\b', caseSensitive: false),
        'remark': RegExp(r'\bremarks?\b', caseSensitive: false),
        'alipan': RegExp(r'\balipan\b', caseSensitive: false),
        'auto-bookkeeping': RegExp(r'auto-bookkeeping', caseSensitive: false),
      };
      final violations = <String>[];
      for (final text in strings) {
        if (frozenPhotoSentences.contains(text)) continue;
        var scan = text;
        for (final phrase in allowedPhrases) {
          scan = scan.replaceAll(phrase, ' ');
        }
        for (final entry in patterns.entries) {
          if (entry.value.hasMatch(scan)) {
            violations.add('${entry.key}: $text');
          }
        }
      }
      expect(violations, isEmpty, reason: violations.join('\n'));

      // 可判别断言：旧混用文案会被上述守卫与以下抽查拦住。
      expect(
        en.singleCurrencyNoticeBody,
        'Although multiple currencies are supported, each book can use only one currency.',
      );
      expect(en.photoRestoreTitle, 'Book & photo restore');
      expect(
        en.photoRestorePreviewBody('Trip', 2, 1, '1 MB'),
        contains('This replaces the local book and photos'),
      );
      expect(en.autoDraftConfirmed, 'Saved to book');
      expect(en.noRecentBill, 'No entries this month');
      expect(en.photoViewerDeleteTitle, 'Remove this photo from the entry?');
      expect(
        en.photoSyncDeleteConfirmBody(2, 10, '20%'),
        contains('other entries are kept'),
      );
      expect(en.deleteRefundChildBlocked, contains('refund entry'));
      expect(
        en.migrationCleanupKindText('non_borrow_split_records_deleted'),
        'Legacy member split entries',
      );
      expect(en.importStandardTitle, 'Import standard entries (CSV / XLSX)');
      expect(en.autoSceneWechatBillDetail, 'Transaction details');
      expect(en.addRemark, 'Add note');
      expect(en.commonRemarks, 'Common notes');
      expect(en.autoRulesTitle, 'Auto bookkeeping rules');
      expect(en.cloudDbHomeRestoreHint, contains('Aliyun Drive'));
    },
  );

  test('Item 74 分类检查中英文 key 齐全、固定文案与动态占位', () {
    final getters = <String, String Function(RstarStrings)>{
      'categoryCheck': (s) => s.categoryCheck,
      'categoryCheckTitle': (s) => s.categoryCheckTitle,
      'categoryCheckRecheck': (s) => s.categoryCheckRecheck,
      'categoryCheckScope': (s) => s.categoryCheckScope,
      'categoryCheckSelectAllFiltered': (s) => s.categoryCheckSelectAllFiltered,
      'clearSelection': (s) => s.clearSelection,
      'categoryCheckConfirmTitle': (s) => s.categoryCheckConfirmTitle,
      'categoryCheckStorageReadonly': (s) => s.categoryCheckStorageReadonly,
      'categoryCheckBookMismatchManual': (s) =>
          s.categoryCheckBookMismatchManual,
      'categoryCheckRetry': (s) => s.categoryCheckRetry,
      'categoryCheckClean': (s) => s.categoryCheckClean,
      'categoryCheckFailed': (s) => s.categoryCheckFailed,
      'categoryCheckStale': (s) => s.categoryCheckStale,
      'categoryCheckBookUnavailable': (s) => s.categoryCheckBookUnavailable,
      'categoryCheckStateSelected': (s) => s.categoryCheckStateSelected,
      'categoryCheckStateUnselected': (s) => s.categoryCheckStateUnselected,
      'categoryCheckNoFiltered': (s) => s.categoryCheckNoFiltered,
      'categoryCheckGroupCrossBook': (s) => s.categoryCheckGroupCrossBook,
      'categoryCheckEmptyName': (s) => s.categoryCheckEmptyName,
      'categoryCheckExceptionCard': (s) => s.categoryCheckExceptionCard,
      'categoryCheckIssueDupGroup': (s) => s.categoryCheckIssueDupGroup,
      'categoryCheckIssueDupCategory': (s) => s.categoryCheckIssueDupCategory,
      'categoryCheckIssueBlankLike': (s) => s.categoryCheckIssueBlankLike,
      'categoryCheckIssueOrphanMissing': (s) =>
          s.categoryCheckIssueOrphanMissing,
      'categoryCheckIssueOrphanDeleted': (s) =>
          s.categoryCheckIssueOrphanDeleted,
      'categoryCheckIssueBookMismatch': (s) => s.categoryCheckIssueBookMismatch,
      'categoryCheckIssueTypeMismatch': (s) => s.categoryCheckIssueTypeMismatch,
      'categoryCheckStrategyMost': (s) => s.categoryCheckStrategyMost,
      'categoryCheckStrategyOldest': (s) => s.categoryCheckStrategyOldest,
      'categoryCheckStrategyNewest': (s) => s.categoryCheckStrategyNewest,
      'categoryCheckStrategyHint': (s) => s.categoryCheckStrategyHint,
      'categoryCheckSelectAllPending': (s) => s.categoryCheckSelectAllPending,
      'categoryCheckSuggestKeep': (s) => s.categoryCheckSuggestKeep,
      'categoryCheckPendingCleanup': (s) => s.categoryCheckPendingCleanup,
      'categoryCheckSetKeep': (s) => s.categoryCheckSetKeep,
      'categoryCheckNoKeepWarning': (s) => s.categoryCheckNoKeepWarning,
      'categoryCheckCreatedOlder': (s) => s.categoryCheckCreatedOlder,
      'categoryCheckCreatedNewer': (s) => s.categoryCheckCreatedNewer,
    };
    for (final entry in getters.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        expect(
          entry.value(s).trim(),
          isNotEmpty,
          reason: '${entry.key} / ${s.runtimeType}',
        );
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(s.categoryCheckSummary(4, 6), contains('4'));
      expect(s.categoryCheckSummary(4, 6), contains('6'));
      expect(s.categoryCheckDeleteSelected(3), contains('3'));
      expect(s.categoryCheckSelected(2), contains('2'));
      expect(s.categoryCheckConfirmBody(1, 3, 2), contains('1'));
      expect(s.categoryCheckConfirmBody(1, 3, 2), contains('3'));
      expect(s.categoryCheckConfirmBody(1, 3, 2), contains('2'));
      expect(s.categoryCheckDeleted(5, 2), contains('5'));
      expect(s.categoryCheckDeleted(5, 2), contains('2'));
      expect(s.categoryCheckGroupCascade(3), contains('3'));
      expect(s.categoryCheckParentGroup('GroupA'), contains('GroupA'));
      expect(s.categoryCheckDupGroupCard('DupA'), contains('DupA'));
      expect(s.categoryCheckDupCategoryCard('DupC'), contains('DupC'));
      expect(s.categoryCheckDupWith(2), contains('2'));
      expect(s.categoryCheckConfirmRetention(1, 3, 2), contains('1'));
      expect(s.categoryCheckConfirmRetention(1, 3, 2), contains('3'));
      expect(s.categoryCheckConfirmRetention(1, 3, 2), contains('2'));
      expect(s.categoryCheckUsedDetails(7), contains('7'));
      expect(
        s.categoryCheckSampleChildren(<String>['A', 'B'], false),
        contains('A'),
      );
      expect(
        s.categoryCheckSampleChildren(<String>['A', 'B'], false),
        contains('B'),
      );
      expect(
        s.categoryCheckSampleChildren(<String>['A', 'B'], true),
        contains('B'),
      );
    }
    expect(zh.categoryCheckStorageReadonly, '存储账本只读/已删除');
    expect(zh.categoryCheckBookMismatchManual, '跨账本归属异常：需手工/专项迁移修复，不在本卡删除');
    expect(
      en.categoryCheckBookMismatchManual,
      'Cross-book ownership mismatch: repair manually or via a migration task; not deleted here',
    );
    expect(zh.categoryCheckClean, '分类状态良好，未发现问题');
    expect(zh.categoryCheckConfirmTitle, '删除所选分类？');
    expect(zh.categoryCheckParentGroup('GroupA'), '所属大类：GroupA');
    expect(en.categoryCheckParentGroup('GroupA'), 'Category group: GroupA');
    expect(zh.categoryCheckSelectAllPending, '全选待删');
    expect(en.categoryCheckSelectAllPending, 'Select all to delete');
    expect(zh.categoryCheckSuggestKeep, '建议保留');
    expect(zh.categoryCheckPendingCleanup, '待清理');
    expect(zh.categoryCheckSetKeep, '设为保留');
    expect(zh.categoryCheckNoKeepWarning, '该组无保留项，将全部软删');
    expect(
      zh.categoryCheckConfirmRetention(2, 4, 1),
      '将保留 2 个、软删 4 个重复项（含级联子类 1 个）、历史账单不受影响',
    );
    expect(zh.categoryCheckUsedDetails(1), '关联 1 笔账单');
    expect(
      zh.categoryCheckSampleChildren(<String>['子一', '子二', '子三'], true),
      '含：子一、子二、子三 等',
    );
    expect(
      zh.categoryCheckSampleChildren(<String>['子一', '子二'], false),
      '含：子一、子二',
    );
    expect(zh.categoryCheckStale, contains('重新检查'));
    expect(en.categoryCheckStale.toLowerCase(), contains('recheck'));
    expect(
      userError(
        const BridgeError(message: '非法数据: CATEGORY_CHECK_ERR:stale: 分类检查结果已变更'),
        zh,
      ),
      zh.categoryCheckStale,
    );
    expect(
      userError(
        const BridgeError(message: '非法数据: CATEGORY_CHECK_ERR:stale: 分类检查结果已变更'),
        en,
      ),
      en.categoryCheckStale,
    );
  });

  test('Item 93-P2-4 导出预检与 v2 原因文案中英成对、非空且无技术码', () {
    final getters = <String, String Function(RstarStrings)>{
      'exportErrGeneric': (s) => s.exportErrGeneric,
      'exportErrRefDeleted': (s) => s.exportErrRefDeleted,
      'exportErrCurrencyUnusable': (s) => s.exportErrCurrencyUnusable,
      'exportErrCurrencySnapshotMissing': (s) =>
          s.exportErrCurrencySnapshotMissing,
      'exportErrGroupMissing': (s) => s.exportErrGroupMissing,
      'exportErrLoanRoleUnresolved': (s) => s.exportErrLoanRoleUnresolved,
      'exportErrRefundInconsistent': (s) => s.exportErrRefundInconsistent,
      'exportErrRefundComboOverlap': (s) => s.exportErrRefundComboOverlap,
      'exportErrPhotoPackageV2Required': (s) =>
          s.exportErrPhotoPackageV2Required,
      'exportWarningTransferCategoryIgnored': (s) =>
          s.exportWarningTransferCategoryIgnored,
      'exportWarningCategoryMissing': (s) => s.exportWarningCategoryMissing,
      'exportWarningImportKeyPlaintextOmitted': (s) =>
          s.exportWarningImportKeyPlaintextOmitted,
      'exportWarningRefundGroupOutOfScope': (s) =>
          s.exportWarningRefundGroupOutOfScope,
      'exportWarningLoanRoleCustom': (s) => s.exportWarningLoanRoleCustom,
      'v2ReasonRefund': (s) => s.v2ReasonRefund,
      'v2ReasonRefundDiff': (s) => s.v2ReasonRefundDiff,
      'v2ReasonTargetAmount': (s) => s.v2ReasonTargetAmount,
      'v2ReasonCombo': (s) => s.v2ReasonCombo,
      'v2ReasonDueDate': (s) => s.v2ReasonDueDate,
      'v2ReasonFeeIncluded': (s) => s.v2ReasonFeeIncluded,
      'v2ReasonImportKey': (s) => s.v2ReasonImportKey,
      'v2ReasonIsReimburse': (s) => s.v2ReasonIsReimburse,
    };
    for (final entry in getters.entries) {
      final zhText = entry.value(zh).trim();
      final enText = entry.value(en).trim();
      expect(zhText, isNotEmpty, reason: entry.key);
      expect(enText, isNotEmpty, reason: entry.key);
      expect(zhText, isNot(equals(enText)), reason: entry.key);
      expect(zhText, isNot(contains('EXPORT_ERR')), reason: entry.key);
      expect(enText, isNot(contains('EXPORT_ERR')), reason: entry.key);
      expect(zhText, isNot(contains('_')), reason: entry.key);
      expect(enText, isNot(contains('_')), reason: entry.key);
    }
    for (final code in <String>[
      'export_ref_deleted',
      'export_currency_unusable',
      'export_currency_snapshot_missing',
      'export_group_missing',
      'export_loan_role_unresolved',
      'export_refund_inconsistent',
      'export_refund_combo_overlap',
      'export_photo_package_v2_required',
    ]) {
      for (final s in <RstarStrings>[zh, en]) {
        final text = userError(
          BridgeError(message: 'EXPORT_ERR:$code'),
          s,
          fallback: s.msgSaveFailed,
        );
        expect(text, isNot(s.exportErrGeneric), reason: code);
        expect(text, isNot(contains(code)), reason: code);
      }
    }
  });

  test('Item 93-P2-6 导入预检/计划提交稳定码中英映射、成对与未知码回退', () {
    final cases = <String, String Function(RstarStrings)>{
      'preflight_stale': (s) => s.importErrPreflightStale,
      'skip_selection_invalid': (s) => s.importErrSkipSelectionInvalid,
      'skip_group_incomplete': (s) => s.importErrSkipGroupIncomplete,
      'skip_line_not_invalid': (s) => s.importErrSkipLineNotInvalid,
      'too_many_invalid_rows': (s) => s.importErrTooManyInvalidRows,
      'no_valid_rows': (s) => s.importErrNoValidRows,
      'missing_item_unresolved': (s) => s.importErrMissingItemUnresolved,
      'missing_item_choice_invalid': (s) => s.importErrMissingItemChoiceInvalid,
      'missing_item_ambiguous': (s) => s.importErrMissingItemAmbiguous,
      'create_name_duplicate': (s) => s.importErrCreateNameDuplicate,
      'missing_item_conflict': (s) => s.importErrMissingItemConflict,
      'category_parent_unresolved': (s) => s.importErrCategoryParentUnresolved,
      'too_many_missing_items': (s) => s.importErrTooManyMissingItems,
    };
    for (final entry in cases.entries) {
      final zhText = entry.value(zh).trim();
      final enText = entry.value(en).trim();
      expect(zhText, isNotEmpty, reason: entry.key);
      expect(enText, isNotEmpty, reason: entry.key);
      expect(zhText, isNot(equals(enText)), reason: entry.key);
      expect(zhText, isNot(contains(entry.key)), reason: entry.key);
      expect(enText, isNot(contains(entry.key)), reason: entry.key);
      expect(zhText, isNot(contains('_')), reason: entry.key);
      expect(enText, isNot(contains('_')), reason: entry.key);
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'CSV_ERR:${entry.key}: secret detail 3',
          '非法数据: CSV_ERR:${entry.key}: secret detail 3',
          'XLSX_ERR:${entry.key}: secret detail 3',
          '非法数据: XLSX_ERR:${entry.key}: secret detail 3',
        ]) {
          final error = BridgeError(message: message);
          final text = message.contains('CSV_ERR')
              ? csvErrorText(error, s)
              : xlsxErrorText(error, s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains(entry.key)));
          expect(userError(error, s), entry.value(s), reason: message);
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        csvErrorText(
          const BridgeError(message: 'CSV_ERR:unknown_q2_code: raw'),
          s,
        ),
        s.csvErrGeneric,
      );
      expect(
        xlsxErrorText(
          const BridgeError(message: 'XLSX_ERR:unknown_q2_code: raw'),
          s,
        ),
        s.importExportFailed,
      );
      // 既有 CSV 稳定码不被新增分派篡改。
      expect(
        csvErrorText(
          const BridgeError(message: 'CSV_ERR:legacy_removed_columns: x'),
          s,
        ),
        s.csvLegacyRemovedColumns,
      );
    }
  });

  test('Item 93-P2-10 导入预检/跳过/缺失项文案中英成对、固定短语与无技术码', () {
    final getters = <String, String Function(RstarStrings)>{
      'importPreflightTitle': (s) => s.importPreflightTitle,
      'importPreflightChecking': (s) => s.importPreflightChecking,
      'importCommitting': (s) => s.importCommitting,
      'importPreflightTargetBook': (s) => s.importPreflightTargetBook('账本A'),
      'importPreflightConfirmTarget': (s) => s.importPreflightConfirmTarget,
      'importFormatVersionLabel': (s) => s.importFormatVersionLabel,
      'importPreflightFormatV1': (s) => s.importPreflightFormat('v1'),
      'importPreflightFormatV2': (s) => s.importPreflightFormat('v2'),
      'importPreflightTotal': (s) => s.importPreflightTotal(12),
      'importPreflightValid': (s) => s.importPreflightValid(7),
      'importPreflightNeedsMapping': (s) => s.importPreflightNeedsMapping(3),
      'importPreflightInvalid': (s) => s.importPreflightInvalid(2),
      'importDuplicateBatch': (s) => s.importDuplicateBatch(7),
      'importAllowDuplicateAgain': (s) => s.importAllowDuplicateAgain,
      'importPreflightReportTitle': (s) => s.importPreflightReportTitle,
      'importCopyReport': (s) => s.importCopyReport,
      'importCopyError': (s) => s.importCopyError,
      'importReportCopied': (s) => s.importReportCopied,
      'importCopyFailed': (s) => s.importCopyFailed,
      'importMissingCount': (s) => s.importMissingCount(4),
      'importBatchId': (s) => s.importBatchId(7),
      'importCreatedSummary': (s) => s.importCreatedSummary(1, 2, 3, 4),
      'importIssuesTruncatedNotice': (s) => s.importIssuesTruncatedNotice,
      'importSkipSectionTitle': (s) => s.importSkipSectionTitle,
      'importSkipSectionHint': (s) => s.importSkipSectionHint,
      'importGroupKindRefund': (s) => s.importGroupKindRefund,
      'importGroupKindCombo': (s) => s.importGroupKindCombo,
      'importGroupSummary': (s) => s.importGroupSummary('组合组', 3, '4, 5, 6'),
      'importGroupMemberSkipHint': (s) => s.importGroupMemberSkipHint,
      'importIssueDetails': (s) => s.importIssueDetails,
      'importIssueReasonDetail': (s) => s.importIssueReasonDetail('原因'),
      'importIssueReasonUnavailable': (s) => s.importIssueReasonUnavailable,
      'importSkipAllHint': (s) => s.importSkipAllHint,
      'importConfirmImport': (s) => s.importConfirmImport,
      'importConfirmSkipImport': (s) => s.importConfirmSkipImport,
      'importMissingTruncatedNotice': (s) => s.importMissingTruncatedNotice,
      'importMissingSectionTitle': (s) => s.importMissingSectionTitle(4),
      'importMissingGroupHeader': (s) => s.importMissingGroupHeader('小类', 2),
      'importMissingKindAccount': (s) => s.importMissingKindName('account'),
      'importMissingKindGroup': (s) => s.importMissingKindName('group'),
      'importMissingKindCategory': (s) => s.importMissingKindName('category'),
      'importMissingKindMember': (s) => s.importMissingKindName('member'),
      'importMissingKindCurrency': (s) => s.importMissingKindName('currency'),
      'importMissingItemTitle': (s) => s.importMissingItemTitle('账户', '现金'),
      'importMissingTypeLabel': (s) => s.importMissingTypeLabel('支出'),
      'importMissingParentGroup': (s) => s.importMissingParentGroup('餐饮'),
      'importMissingActionMap': (s) => s.importMissingActionMap,
      'importMissingActionCreate': (s) => s.importMissingActionCreate,
      'importMissingAmbiguousHint': (s) => s.importMissingAmbiguousHint,
      'importMissingCurrencyHint': (s) => s.importMissingCurrencyHint,
      'importMissingNameConflict': (s) => s.importMissingNameConflict('餐饮, 交通'),
      'importConflictNameRequired': (s) => s.importConflictNameRequired,
      'importConflictCreateNameDuplicate': (s) =>
          s.importConflictCreateNameDuplicate,
      'importMissingCreateName': (s) => s.importMissingCreateName,
      'importMissingAccountType': (s) => s.importMissingAccountType,
      'importMissingAccountIcon': (s) => s.importMissingAccountIcon,
      'importMissingAccountDefaultsHint': (s) =>
          s.importMissingAccountDefaultsHint,
      'importMissingIncompleteHint': (s) => s.importMissingIncompleteHint,
      'importMissingCandidateOrdinal': (s) =>
          s.importMissingCandidateOrdinal(2),
      'importRejectedNoWrite': (s) => s.importRejectedNoWrite,
      'importRepreflight': (s) => s.importRepreflight,
    };
    for (final entry in getters.entries) {
      final zhText = entry.value(zh).trim();
      final enText = entry.value(en).trim();
      expect(zhText, isNotEmpty, reason: entry.key);
      expect(enText, isNotEmpty, reason: entry.key);
      expect(zhText, isNot(equals(enText)), reason: entry.key);
      expect(zhText, isNot(contains('_')), reason: entry.key);
      expect(enText, isNot(contains('_')), reason: entry.key);
    }
    expect(zh.importPreflightTargetBook('日常账本'), '将导入到：日常账本');
    expect(en.importPreflightTargetBook('Daily'), 'Import into: Daily');
    expect(zh.importDuplicateBatch(7), '此文件已导入过（批次 #7）');
    expect(en.importDuplicateBatch(7), contains('batch #7'));
    expect(
      zh.importIssuesTruncatedNotice,
      '待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入',
    );
    expect(zh.importIssuesTruncatedNotice, isNot(contains('列表被截断')));
    expect(zh.importMissingTruncatedNotice, '需要处理的缺失项超过 200，请先处理或整张拒绝导入');
    expect(zh.importSkipAllHint, '请取消导入或确认跳过全部坏行/整组');
    expect(zh.importMissingNameConflict('餐饮, 交通'), contains('与其它大类下的小类同名'));
    expect(zh.importMissingNameConflict('餐饮, 交通'), contains('餐饮, 交通'));
    expect(zh.importCreatedSummary(0, 0, 0, 0), isEmpty);
    expect(zh.importCreatedSummary(1, 0, 2, 0), contains('本次新建'));
    expect(zh.importCreatedSummary(1, 0, 2, 0), contains('账户 1'));
    expect(zh.importCreatedSummary(1, 0, 2, 0), contains('小类 2'));
    expect(zh.importPreflightFormat('v1'), contains('v1'));
    expect(zh.importPreflightFormat('v2'), contains('v2'));
    expect(en.importPreflightFormat('v2'), contains('v2'));

    final newRowCodes = <String>[
      'invalid_type',
      'invalid_date',
      'invalid_paid_state',
      'paid_state_not_allowed',
      'v2_loan_role_invalid',
      'v2_due_date_not_allowed',
      'v2_target_amount_not_allowed',
      'v2_fee_included_invalid',
      'v2_is_reimburse_invalid',
      'skip_group_member',
    ];
    for (final s in <RstarStrings>[zh, en]) {
      for (final code in newRowCodes) {
        final text = s.csvRowIssueText(code);
        expect(text, isNotEmpty, reason: code);
        expect(text, isNot(code), reason: code);
        expect(text, isNot(contains('_')), reason: code);
      }
    }
    expect(zh.csvRowIssueText('skip_group_member'), '随整组跳过');
    expect(en.csvRowIssueText('skip_group_member'), 'Skipped with group');
  });

  test('Item 93-P2-11 账户初始化与 v2 导出提示文案中英成对、固定短语与无技术码', () {
    final getters = <String, String Function(RstarStrings)>{
      'accountInitImportTitle': (s) => s.accountInitImportTitle,
      'accountInitImportHint': (s) => s.accountInitImportHint,
      'accountInitExportTitle': (s) => s.accountInitExportTitle,
      'accountInitExportHint': (s) => s.accountInitExportHint,
      'accountInitReviewTitle': (s) => s.accountInitReviewTitle,
      'accountInitChecking': (s) => s.accountInitChecking,
      'accountInitApplying': (s) => s.accountInitApplying,
      'accountInitExporting': (s) => s.accountInitExporting,
      'accountInitTargetBook': (s) => s.accountInitTargetBook('日常账本'),
      'accountInitConfirmTarget': (s) => s.accountInitConfirmTarget,
      'accountInitTotalCount': (s) => s.accountInitTotalCount(4),
      'accountInitCreateCount': (s) => s.accountInitCreateCount(1),
      'accountInitKeepCount': (s) => s.accountInitKeepCount(1),
      'accountInitUpdateCount': (s) => s.accountInitUpdateCount(2),
      'accountInitInvalidCount': (s) => s.accountInitInvalidCount(3),
      'accountInitItemsTitle': (s) => s.accountInitItemsTitle(5),
      'accountInitItemLine': (s) => s.accountInitItemLine(7),
      'accountInitActionCreate': (s) => s.accountInitActionCreate,
      'accountInitActionKeep': (s) => s.accountInitActionKeep,
      'accountInitActionUpdate': (s) => s.accountInitActionUpdate,
      'accountInitCurrency': (s) => s.accountInitCurrency('CNY'),
      'accountInitOpeningLabel': (s) => s.accountInitOpeningLabel('12.34'),
      'accountInitLimitLabel': (s) => s.accountInitLimitLabel('500.00'),
      'accountInitNone': (s) => s.accountInitNone,
      'accountInitBillingDayZero': (s) => s.accountInitBillingDay(0),
      'accountInitBillingDay': (s) => s.accountInitBillingDay(12),
      'accountInitRepayDayZero': (s) => s.accountInitRepayDay(0),
      'accountInitRepayDay': (s) => s.accountInitRepayDay(25),
      'accountInitIncludeInNetYes': (s) => s.accountInitIncludeInNet(true),
      'accountInitIncludeInNetNo': (s) => s.accountInitIncludeInNet(false),
      'accountInitOpeningIgnored': (s) => s.accountInitOpeningIgnored,
      'accountInitUpdateExisting': (s) => s.accountInitUpdateExisting,
      'accountInitInvalidNotice': (s) => s.accountInitInvalidNotice,
      'accountInitEmptyNotice': (s) => s.accountInitEmptyNotice,
      'accountInitSequentialHint': (s) => s.accountInitSequentialHint,
      'accountInitApply': (s) => s.accountInitApply,
      'accountInitResultTitle': (s) => s.accountInitResultTitle,
      'accountInitResultSummary': (s) => s.accountInitResultSummary(1, 2, 3),
      'accountInitResultTotal': (s) => s.accountInitResultTotal(6),
      'accountInitDone': (s) => s.accountInitDone(1, 2, 3),
      'accountInitRejected': (s) => s.accountInitRejected,
      'accountInitExportDone': (s) => s.accountInitExportDone(3),
      'accountInitExportFailed': (s) => s.accountInitExportFailed,
      'accountInitErrVersionUnsupported': (s) =>
          s.accountInitErrVersionUnsupported,
      'accountInitErrExportDuplicateName': (s) =>
          s.accountInitErrExportDuplicateName,
      'accountInitErrExportForeignCurrency': (s) =>
          s.accountInitErrExportForeignCurrency,
      'accountInitErrPreflightStale': (s) => s.accountInitErrPreflightStale,
      'accountInitErrUpdateSelectionInvalid': (s) =>
          s.accountInitErrUpdateSelectionInvalid,
      'accountInitErrInvalidHeader': (s) => s.accountInitErrInvalidHeader,
      'accountInitErrInvalidUtf8': (s) => s.accountInitErrInvalidUtf8,
      'accountInitErrTooManyRows': (s) => s.accountInitErrTooManyRows,
      'accountInitErrInvalidCsv': (s) => s.accountInitErrInvalidCsv,
      'accountInitErrIo': (s) => s.accountInitErrIo,
      'accountInitErrNameInvalid': (s) => s.accountInitErrNameInvalid,
      'accountInitErrDupInFile': (s) => s.accountInitErrDupInFile,
      'accountInitErrTypeInvalid': (s) => s.accountInitErrTypeInvalid,
      'accountInitErrIconTooLong': (s) => s.accountInitErrIconTooLong,
      'accountInitErrCurrencyInvalid': (s) => s.accountInitErrCurrencyInvalid,
      'accountInitErrOpeningInvalid': (s) => s.accountInitErrOpeningInvalid,
      'accountInitErrLimitInvalid': (s) => s.accountInitErrLimitInvalid,
      'accountInitErrBillingDateInvalid': (s) =>
          s.accountInitErrBillingDateInvalid,
      'accountInitErrRepayDateInvalid': (s) => s.accountInitErrRepayDateInvalid,
      'accountInitErrFieldNotAllowed': (s) => s.accountInitErrFieldNotAllowed,
      'accountInitErrIncludeInNetInvalid': (s) =>
          s.accountInitErrIncludeInNetInvalid,
      'accountInitErrAmbiguous': (s) => s.accountInitErrAmbiguous,
      'accountInitErrColumnCount': (s) => s.accountInitErrColumnCount,
      'accountInitErrGeneric': (s) => s.accountInitErrGeneric,
      'exportNeedsNewRstar': (s) => s.exportNeedsNewRstar,
      'exportNoticesTitle': (s) => s.exportNoticesTitle,
      'exportNoticeFormat': (s) => s.exportNoticeFormat('v2'),
      'exportNoticeFile': (s) => s.exportNoticeFile('a.csv'),
      'exportV2ReasonsTitle': (s) => s.exportV2ReasonsTitle,
      'exportV2ReasonUnknown': (s) => s.exportV2ReasonUnknown,
      'exportWarningsTitle': (s) => s.exportWarningsTitle,
      'exportWarningCount': (s) => s.exportWarningCount(3),
      'exportWarningUnknown': (s) => s.exportWarningUnknown,
      'exportIssuesTruncatedNotice': (s) => s.exportIssuesTruncatedNotice,
      'exportNotReimportable': (s) => s.exportNotReimportable,
      'exportCopyNotice': (s) => s.exportCopyNotice,
      'exportNoticeCopied': (s) => s.exportNoticeCopied,
    };
    for (final entry in getters.entries) {
      final zhText = entry.value(zh).trim();
      final enText = entry.value(en).trim();
      expect(zhText, isNotEmpty, reason: entry.key);
      expect(enText, isNotEmpty, reason: entry.key);
      expect(zhText, isNot(equals(enText)), reason: entry.key);
      expect(zhText, isNot(contains('_')), reason: entry.key);
      expect(enText, isNot(contains('_')), reason: entry.key);
    }

    expect(zh.accountInitTargetBook('日常账本'), '将应用到：日常账本');
    expect(zh.accountInitOpeningIgnored, '已有账户：期初不修改');
    expect(zh.accountInitUpdateExisting, '更新此账户属性');
    expect(zh.accountInitInvalidNotice, '清单有错误，修正源文件后重新导入');
    expect(
      zh.accountInitSequentialHint,
      '先导入账户初始化清单，再导入标准流水；账户清单单独提交，不会和流水合并在一起',
    );
    expect(zh.accountInitResultSummary(1, 2, 3), '新建 1，更新 2，保持不动 3');
    expect(zh.accountInitResultTotal(6), '清单共 6 个账户');
    expect(zh.accountInitDone(1, 2, 3), contains('新建 1，更新 2，保持不动 3'));
    expect(zh.accountInitExportDone(3), '已导出 3 个账户');
    expect(zh.accountInitErrVersionUnsupported, '此文件需要新版 Rstar，请升级后再导入');
    expect(zh.accountInitErrExportDuplicateName, '有同名存活账户，请先到账户管理改名或合并后再导出');
    expect(
      zh.accountInitErrExportForeignCurrency,
      '有非账本主币的存活账户，请先到账户管理删除或停用后再导出',
    );
    expect(zh.accountInitErrPreflightStale, '文件已变化，请重新预检后再确认');
    expect(zh.exportNeedsNewRstar, '此文件需新版 Rstar');
    expect(zh.exportIssuesTruncatedNotice, '还有更多提示未显示');
    expect(zh.exportNotReimportable, '此文件可能无法完整重导');
    expect(zh.exportWarningCount(3), '影响 3 行/组');
    expect(zh.accountInitImportHint, isNot(contains('_')));
    expect(zh.accountInitActionCreate, '新建');
    expect(zh.accountInitActionKeep, '保持不动');
    expect(zh.accountInitActionUpdate, '可更新');
    expect(zh.accountInitBillingDay(0), contains('无'));
    expect(zh.accountInitRepayDay(0), contains('无'));
    expect(zh.accountInitBillingDay(12), contains('12'));
    expect(zh.accountInitRepayDay(25), contains('25'));
    for (final text in <String>[
      zh.accountInitErrVersionUnsupported,
      zh.accountInitErrExportDuplicateName,
      zh.accountInitErrExportForeignCurrency,
      zh.accountInitErrPreflightStale,
      zh.accountInitInvalidNotice,
      zh.accountInitInvalidNotice,
      zh.exportNeedsNewRstar,
      zh.exportIssuesTruncatedNotice,
      zh.exportNotReimportable,
      zh.accountInitSequentialHint,
    ]) {
      expect(text, isNot(contains('_')));
      expect(text, isNot(contains('CSV_ERR')));
      expect(text, isNot(contains('FX_ERR')));
    }
  });

  test('zh_en_l10n_smoke', () {
    final getters = <String, String Function(RstarStrings)>{
      'autoSubImportFileLocal': (s) => s.autoSubImportFileLocal,
      'autoSubRowSummary': (s) => s.autoSubRowSummary(3, 4, 5),
      'autoSubLastUpdate': (s) => s.autoSubLastUpdate('06-15 12:00'),
      'autoSubNeverUpdated': (s) => s.autoSubNeverUpdated,
      'autoSubCheckFailedShort': (s) => s.autoSubCheckFailedShort,
      'autoSubOfficialTag': (s) => s.autoSubOfficialTag,
      'autoSubThirdPartyTag': (s) => s.autoSubThirdPartyTag,
      'autoSubDisabledTag': (s) => s.autoSubDisabledTag,
      'autoSubCheckShort': (s) => s.autoSubCheckShort,
      'autoSubConflictDeleteHint': (s) => s.autoSubConflictDeleteHint,
      'autoSubImportSheetTitle': (s) => s.autoSubImportSheetTitle,
      'autoSubNetworkOffShort': (s) => s.autoSubNetworkOffShort,
      'autoSubGoNetworkControl': (s) => s.autoSubGoNetworkControl,
      'autoSubDetailEnable': (s) => s.autoSubDetailEnable,
      'autoSubDetailEnableSubtitle': (s) => s.autoSubDetailEnableSubtitle,
      'autoSubDetailAutoUpdateSubtitle': (s) =>
          s.autoSubDetailAutoUpdateSubtitle,
      'autoSubDetailSceneCount': (s) => s.autoSubDetailSceneCount(5),
      'autoSubDetailAppsSection': (s) => s.autoSubDetailAppsSection,
      'autoSubDetailSourceSection': (s) => s.autoSubDetailSourceSection,
      'autoSubDetailCorruptOnly': (s) => s.autoSubDetailCorruptOnly,
      'autoSubDetailNoApps': (s) => s.autoSubDetailNoApps,
      'autoSubDetailHistoryToggle': (s) => s.autoSubDetailHistoryToggle,
      'autoSubDetailArchivesToggle': (s) => s.autoSubDetailArchivesToggle,
      'autoSubDetailCheckNow': (s) => s.autoSubDetailCheckNow,
      'autoSubDetailCheckOffline': (s) => s.autoSubDetailCheckOffline,
    };
    final forbidden = <String, RegExp>{
      'ledger': RegExp(r'\bledger\b', caseSensitive: false),
      'bill': RegExp(r'\bbills?\b', caseSensitive: false),
      'record': RegExp(r'\brecords?\b', caseSensitive: false),
      'remark': RegExp(r'\bremarks?\b', caseSensitive: false),
      'alipan': RegExp(r'\balipan\b', caseSensitive: false),
      'auto-bookkeeping': RegExp(r'auto-bookkeeping', caseSensitive: false),
    };
    for (final entry in getters.entries) {
      final zhText = entry.value(zh).trim();
      final enText = entry.value(en).trim();
      expect(zhText, isNotEmpty, reason: entry.key);
      expect(enText, isNotEmpty, reason: entry.key);
      expect(zhText, isNot(equals(enText)), reason: entry.key);
      expect(zhText, isNot(contains('_')), reason: entry.key);
      expect(enText, isNot(contains('_')), reason: entry.key);
      for (final pattern in forbidden.entries) {
        expect(
          pattern.value.hasMatch(enText),
          isFalse,
          reason: '${entry.key}: ${pattern.key} in "$enText"',
        );
      }
    }
    expect(zh.autoSubRowSummary(12, 3, 4), contains('12'));
    expect(zh.autoSubRowSummary(12, 3, 4), contains('3'));
    expect(zh.autoSubRowSummary(12, 3, 4), contains('4'));
    expect(en.autoSubRowSummary(12, 3, 4), contains('12'));
    expect(en.autoSubRowSummary(12, 3, 4), contains('3'));
    expect(en.autoSubRowSummary(12, 3, 4), contains('4'));
    expect(zh.autoSubLastUpdate('06-15 12:00'), contains('06-15 12:00'));
    expect(en.autoSubLastUpdate('06-15 12:00'), contains('06-15 12:00'));
    expect(
      en.autoSubRowSummary(1, 1, 1),
      isNot(equals(en.autoSubRowSummary(2, 1, 1))),
    );
  });

  test('统一账单包转换摘要与跳过截断文案：中英映射、未知值降级且无原始 slug', () {
    const sources = <String, (String, String)>{
      'legacy_rstar_csv': ('旧版 R星 CSV', 'Legacy Rstar CSV'),
      'legacy_xlsx6': ('旧版 R星 Excel', 'Legacy Rstar spreadsheet'),
      'wechat': ('微信支付', 'WeChat Pay'),
      'alipay': ('支付宝', 'Alipay'),
      'meituan': ('美团', 'Meituan'),
      'jd': ('京东', 'JD'),
      'bank': ('银行对账单', 'Bank statement'),
      'xiaoxing': ('小星记账', 'Xiaoxing'),
      'qianji': ('钱迹', 'Qianji'),
      'shayu': ('鲨鱼记账', 'Shayu'),
      'shouji': ('随手记', 'Shouji'),
      'rstar_v2': ('R星标准账单', 'Rstar standard statement'),
      'generic_csv': ('通用 CSV 文件', 'Generic CSV'),
      'generic_xlsx': ('通用 Excel 文件', 'Generic spreadsheet'),
      'generic_zip': ('通用压缩包', 'Generic archive'),
      'alipan': ('阿里云盘', 'Aliyun Drive'),
    };
    for (final entry in sources.entries) {
      expect(zh.ledgerPackageConversionSource(entry.key), entry.value.$1);
      expect(en.ledgerPackageConversionSource(entry.key), entry.value.$2);
      for (final s in <RstarStrings>[zh, en]) {
        final line = s.ledgerPackageConversionLine('2.0.0', entry.key);
        expect(line, isNot(contains(entry.key)), reason: entry.key);
        expect(line, contains('2.0.0'));
        expect(line, isNot(contains('LEDGER_PKG_ERR')));
      }
    }
    expect(zh.ledgerPackageConversionSource(' WeChat '), '微信支付');
    expect(en.ledgerPackageConversionSource(' ALIPAN '), 'Aliyun Drive');
    expect(zh.ledgerPackageConversionSource('unknown_source_slug'), '其他来源');
    expect(
      en.ledgerPackageConversionSource('unknown_source_slug'),
      'Other source',
    );
    expect(
      zh.ledgerPackageConversionSource('unknown_source_slug'),
      isNot(contains('unknown')),
    );
    expect(
      en.ledgerPackageConversionSource('unknown_source_slug'),
      isNot(contains('unknown')),
    );

    expect(
      zh.ledgerPackageConversionMissing(const <String>[]),
      zh.ledgerPackageConversionNone,
    );
    expect(
      zh.ledgerPackageConversionMissing(const <String>[
        'account',
        'category',
        'account_opening',
        'mystery_field',
      ]),
      '缺失字段：账户、分类、账户期初、其他字段',
    );
    expect(
      en.ledgerPackageConversionMissing(const <String>[
        'account',
        'category',
        'account_opening',
        'mystery_field',
      ]),
      'Missing fields: Account, Category, Account opening balance, Other field',
    );
    expect(
      zh.ledgerPackageConversionMissing(const <String>['category', 'category']),
      '缺失字段：分类',
    );
    expect(zh.ledgerPackageConversionCounts(4, 2), '按规则归一 4 项 · 排除 2 行');
    expect(
      en.ledgerPackageConversionCounts(4, 2),
      'Normalized by rules: 4 · Excluded rows: 2',
    );
    expect(zh.ledgerPackageBlankFieldsTitle, '缺少字段的流水');
    expect(en.ledgerPackageBlankFieldsTitle, 'Entries with missing fields');
    expect(zh.ledgerPackageExportTruncated(200, 201), '仅显示前 200 条，共 201 条');
    expect(
      en.ledgerPackageExportTruncated(200, 201),
      'Showing the first 200 of 201',
    );
    expect(
      zh.ledgerPackageErrPackageVersionUnsupported,
      '这个包由更高版本生成，请升级到最新版 R星记账后再导入',
    );
    expect(
      en.ledgerPackageErrPackageVersionUnsupported,
      'This package was created by a newer version. Please update Rstar and try again.',
    );
  });

  test('统一账单包 58 个错误码中英映射、无技术泄露与裸码路由', () {
    final getters = <String, String Function(RstarStrings)>{
      'invalid_zip': (s) => s.ledgerPackageErrInvalidZip,
      'encrypted_zip': (s) => s.ledgerPackageErrEncryptedZip,
      'unsafe_path': (s) => s.ledgerPackageErrUnsafePath,
      'duplicate_entry': (s) => s.ledgerPackageErrDuplicateEntry,
      'file_too_large': (s) => s.ledgerPackageErrFileTooLarge,
      'too_many_entries': (s) => s.ledgerPackageErrTooManyEntries,
      'package_too_large': (s) => s.ledgerPackageErrPackageTooLarge,
      'compression_ratio': (s) => s.ledgerPackageErrCompressionRatio,
      'missing_manifest': (s) => s.ledgerPackageErrMissingManifest,
      'invalid_manifest': (s) => s.ledgerPackageErrInvalidManifest,
      'invalid_package_layout': (s) => s.ledgerPackageErrInvalidPackageLayout,
      'package_version_unsupported': (s) =>
          s.ledgerPackageErrPackageVersionUnsupported,
      'empty_package': (s) => s.ledgerPackageErrEmptyPackage,
      'multiple_ledgers': (s) => s.ledgerPackageErrMultipleLedgers,
      'invalid_photos_header': (s) => s.ledgerPackageErrInvalidPhotosHeader,
      'invalid_photos_row': (s) => s.ledgerPackageErrInvalidPhotosRow,
      'row_out_of_range': (s) => s.ledgerPackageErrRowOutOfRange,
      'invalid_order': (s) => s.ledgerPackageErrInvalidOrder,
      'duplicate_mapping': (s) => s.ledgerPackageErrDuplicateMapping,
      'missing_photo': (s) => s.ledgerPackageErrMissingPhoto,
      'orphan_photo': (s) => s.ledgerPackageErrOrphanPhoto,
      'hash_mismatch': (s) => s.ledgerPackageErrHashMismatch,
      'unsupported_photo_format': (s) =>
          s.ledgerPackageErrUnsupportedPhotoFormat,
      'too_many_photos': (s) => s.ledgerPackageErrTooManyPhotos,
      'photo_too_large': (s) => s.ledgerPackageErrPhotoTooLarge,
      'photo_row_not_allowed': (s) => s.ledgerPackageErrPhotoRowNotAllowed,
      'invalid_current_generation': (s) =>
          s.ledgerPackageErrInvalidCurrentGeneration,
      'current_generation_changed': (s) =>
          s.ledgerPackageErrCurrentGenerationChanged,
      'photo_storage_error': (s) => s.ledgerPackageErrPhotoStorageError,
      'preflight_stale': (s) => s.ledgerPackageErrPreflightStale,
      'account_kind_unresolved': (s) => s.ledgerPackageErrAccountKindUnresolved,
      'blank_field_unresolved': (s) => s.ledgerPackageErrBlankFieldUnresolved,
      'missing_item_unresolved': (s) => s.ledgerPackageErrMissingItemUnresolved,
      'missing_item_choice_invalid': (s) =>
          s.ledgerPackageErrMissingItemChoiceInvalid,
      'missing_item_ambiguous': (s) => s.ledgerPackageErrMissingItemAmbiguous,
      'create_name_duplicate': (s) => s.ledgerPackageErrCreateNameDuplicate,
      'missing_item_conflict': (s) => s.ledgerPackageErrMissingItemConflict,
      'category_parent_unresolved': (s) =>
          s.ledgerPackageErrCategoryParentUnresolved,
      'too_many_missing_items': (s) => s.ledgerPackageErrTooManyMissingItems,
      'skip_selection_invalid': (s) => s.ledgerPackageErrSkipSelectionInvalid,
      'skip_line_not_invalid': (s) => s.ledgerPackageErrSkipLineNotInvalid,
      'skip_group_incomplete': (s) => s.ledgerPackageErrSkipGroupIncomplete,
      'too_many_invalid_rows': (s) => s.ledgerPackageErrTooManyInvalidRows,
      'no_valid_rows': (s) => s.ledgerPackageErrNoValidRows,
      'supplement_batch_not_found': (s) =>
          s.ledgerPackageErrSupplementBatchNotFound,
      'supplement_batch_modified': (s) =>
          s.ledgerPackageErrSupplementBatchModified,
      'supplement_target_has_photos': (s) =>
          s.ledgerPackageErrSupplementTargetHasPhotos,
      'insufficient_space': (s) => s.ledgerPackageErrInsufficientSpace,
      'canceled': (s) => s.ledgerPackageErrCanceled,
      'no_current_book': (s) => s.ledgerPackageErrNoCurrentBook,
      'book_not_found': (s) => s.ledgerPackageErrBookNotFound,
      'import_busy': (s) => s.ledgerPackageErrImportBusy,
      'export_busy': (s) => s.ledgerPackageErrExportBusy,
      'session_not_found': (s) => s.ledgerPackageErrSessionNotFound,
      'export_limit_exceeded': (s) => s.ledgerPackageErrExportLimitExceeded,
      'exported_at_mismatch': (s) => s.ledgerPackageErrExportedAtMismatch,
      'export_write_error': (s) => s.ledgerPackageErrExportWriteError,
      'internal_error': (s) => s.ledgerPackageErrInternalError,
    };
    expect(getters.length, 58);
    const forbidden = <String>[
      'LEDGER_PKG_ERR',
      'PHOTO_PKG_ERR',
      'PHOTO_EXPORT_ERR',
      'EXPORT_ERR',
      'CSV_ERR',
      'XLSX_ERR',
      'ledger-package-v1',
      'photo-package-v1',
      '指纹',
      '两段式',
    ];
    for (final entry in getters.entries) {
      final zhText = entry.value(zh);
      final enText = entry.value(en);
      expect(zhText.trim(), isNotEmpty, reason: entry.key);
      expect(enText.trim(), isNotEmpty, reason: entry.key);
      expect(zhText, isNot(equals(enText)), reason: entry.key);
      for (final text in <String>[zhText, enText]) {
        expect(text, isNot(contains('_')), reason: entry.key);
        for (final term in forbidden) {
          expect(text, isNot(contains(term)), reason: '${entry.key}: $term');
        }
      }
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'LEDGER_PKG_ERR:${entry.key}: secret detail',
          '非法数据: LEDGER_PKG_ERR:${entry.key}: secret detail',
        ]) {
          final error = BridgeError(message: message);
          final expected = entry.value(s);
          expect(ledgerPackageErrorText(error, s), expected);
          expect(userError(error, s), expected);
          expect(ledgerPackageErrorText(error, s), isNot(contains('secret')));
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        ledgerPackageErrorText(const BridgeError(message: 'something'), s),
        s.ledgerPackageErrInternalError,
      );
      expect(
        ledgerPackageErrorText(
          const BridgeError(message: 'LEDGER_PKG_ERR:'),
          s,
        ),
        s.ledgerPackageErrInternalError,
      );
      expect(
        ledgerPackageErrorText(
          const BridgeError(message: 'LEDGER_PKG_ERR:unknown_code: raw'),
          s,
        ),
        s.ledgerPackageErrInternalError,
      );
      expect(
        userError(
          const BridgeError(message: 'account_export_duplicate_name'),
          s,
        ),
        s.accountInitErrExportDuplicateName,
      );
      expect(
        userError(
          const BridgeError(message: 'account_export_foreign_currency'),
          s,
        ),
        s.accountInitErrExportForeignCurrency,
      );
    }
  });
}
