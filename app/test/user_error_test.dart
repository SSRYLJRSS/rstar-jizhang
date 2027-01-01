// 用户可见错误文案（批次 5）：异常不得以类名 / 原始 toString 形式出现在提示里。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

void main() {
  test('BridgeError 与普通异常都不泄漏类名或原始异常串', () {
    final samples = <Object>[
      const BridgeError(message: '数据库错误: disk I/O error'),
      const BridgeError(message: '记录不存在: 表=detail id=7'),
      Exception('boom'),
      StateError('bad state'),
    ];
    for (final e in samples) {
      for (final s in <RstarStrings>[zh, en]) {
        final text = userError(e, s);
        expect(text, isNotEmpty);
        expect(text, isNot(contains('Instance of')));
        expect(text, isNot(contains('Exception:')));
        expect(text, isNot(contains('BridgeError')));
        expect(text, isNot(contains('StateError')));
        expect(text, isNot(contains('数据库错误')));
      }
    }
  });

  test('按网络 / 权限 / 存储 / 未知给出对应文案', () {
    expect(
      userError(const BridgeError(message: '数据库错误: x'), zh),
      zh.errStorage,
    );
    expect(userError(Exception('SocketException: failed'), zh), zh.errNetwork);
    expect(userError(const BridgeError(message: '连接超时'), zh), zh.errNetwork);
    expect(userError(Exception('Permission denied'), zh), zh.errPermission);
    expect(userError(const BridgeError(message: '其他问题'), zh), zh.errGeneric);
    expect(userError(Exception('boom'), en), en.errGeneric);
  });

  test('fallback 只在无法分类时替换通用文案', () {
    expect(
      userError(Exception('boom'), zh, fallback: zh.msgSaveFailed),
      zh.msgSaveFailed,
    );
    expect(
      userError(Exception('SocketException'), zh, fallback: zh.msgSaveFailed),
      zh.errNetwork,
    );
  });

  test('8 个注册机器前缀逐个映射，未知码回退各自通用文案且不泄漏原文', () {
    final cases = <(String, String, String)>[
      (
        'TRANSFER_ERR:unsupported_combo_refund: raw-detail',
        zh.transferComboRefund,
        zh.transferFailed,
      ),
      (
        'MEMBER_ERR:counterparty_required: raw-detail',
        zh.counterpartyRequired,
        zh.memberErrGeneric,
      ),
      (
        'MIGRATION_ERR:pending: raw-detail',
        zh.migrationErrPending,
        zh.migrationErrGeneric,
      ),
      (
        'CSV_ERR:legacy_removed_columns: raw-detail',
        zh.csvLegacyRemovedColumns,
        zh.csvErrGeneric,
      ),
      ('XLSX_ERR:io: raw-detail', zh.pickFileFailed, zh.importExportFailed),
      (
        'FX_ERR:rate_missing: raw-detail',
        zh.fxErrorRateMissing,
        zh.fxErrorGeneric,
      ),
      (
        'RULE_ERR:file_too_large: raw-detail',
        zh.autoSubErrorFileTooLarge,
        zh.autoSubErrorGeneric,
      ),
      (
        'RESCUE_ERR:corrupt_candidate: raw-detail',
        zh.rescueErrCorruptCandidate,
        zh.rescueErrGenericIo,
      ),
    ];
    for (final (raw, expected, unknownGeneric) in cases) {
      final marker = raw.split(':').first;
      final known = userError(BridgeError(message: '非法数据: $raw'), zh);
      expect(known, expected, reason: marker);
      expect(known, isNot(contains('raw-detail')), reason: marker);

      final unknownRaw = '$marker:__unknown_code__: raw-detail';
      final unknown = userError(
        BridgeError(message: '非法数据: $unknownRaw'),
        zh,
        fallback: zh.msgSaveFailed,
      );
      expect(unknown, unknownGeneric, reason: marker);
      expect(unknown, isNot(contains('raw-detail')), reason: marker);
      expect(unknown, isNot(contains(marker)), reason: marker);
    }
  });

  test('EXPORT_ERR: 全部预检码中英映射、errorText 原码与未知码兜底', () {
    final expected = <String, String Function(RstarStrings)>{
      'export_ref_deleted': (s) => s.exportErrRefDeleted,
      'export_currency_unusable': (s) => s.exportErrCurrencyUnusable,
      'export_currency_snapshot_missing': (s) =>
          s.exportErrCurrencySnapshotMissing,
      'export_group_missing': (s) => s.exportErrGroupMissing,
      'export_loan_role_unresolved': (s) => s.exportErrLoanRoleUnresolved,
      'export_refund_inconsistent': (s) => s.exportErrRefundInconsistent,
      'export_refund_combo_overlap': (s) => s.exportErrRefundComboOverlap,
      'export_photo_package_v2_required': (s) =>
          s.exportErrPhotoPackageV2Required,
      'export_transfer_category_ignored': (s) =>
          s.exportWarningTransferCategoryIgnored,
      'export_category_missing': (s) => s.exportWarningCategoryMissing,
      'export_import_key_plaintext_omitted': (s) =>
          s.exportWarningImportKeyPlaintextOmitted,
      'export_refund_group_out_of_scope': (s) =>
          s.exportWarningRefundGroupOutOfScope,
      'v2_trigger_loan_role': (s) => s.exportWarningLoanRoleCustom,
      'v2_trigger_refund': (s) => s.v2ReasonRefund,
      'v2_trigger_refund_diff': (s) => s.v2ReasonRefundDiff,
      'v2_trigger_target_amount': (s) => s.v2ReasonTargetAmount,
      'v2_trigger_combo': (s) => s.v2ReasonCombo,
      'v2_trigger_due_date': (s) => s.v2ReasonDueDate,
      'v2_trigger_fee_included': (s) => s.v2ReasonFeeIncluded,
      'v2_trigger_import_key': (s) => s.v2ReasonImportKey,
      'v2_trigger_is_reimburse': (s) => s.v2ReasonIsReimburse,
    };
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'EXPORT_ERR:${entry.key}',
          '非法数据: EXPORT_ERR:${entry.key}: secret detail',
        ]) {
          final e = BridgeError(message: message);
          expect(errorText(e), message);
          final text = userError(e, s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains('EXPORT_ERR')));
          expect(text.trim(), isNotEmpty);
        }
      }
    }
    for (final s in <RstarStrings>[zh, en]) {
      // 中英配对非空且不同。
      expect(
        zh.exportErrRefundComboOverlap,
        isNot(equals(en.exportErrRefundComboOverlap)),
      );
      expect(s.exportErrRefundComboOverlap, contains(s == zh ? '组合' : 'combo'));
      expect(
        s.exportErrCurrencySnapshotMissing,
        contains(s == zh ? '币种' : 'currency'),
      );
      expect(s.exportErrGeneric.trim(), isNotEmpty);
      // 多个 blocking 码取第一个稳定码。
      expect(
        exportErrorText(
          const BridgeError(
            message: 'EXPORT_ERR:export_ref_deleted; EXPORT_ERR:export_group_missing',
          ),
          s,
        ),
        s.exportErrRefDeleted,
      );
      // 未知码、缺码回退通用文案且不泄漏原文。
      for (final raw in <String>[
        'EXPORT_ERR:__unknown_code__: raw-detail',
        'EXPORT_ERR:',
      ]) {
        final text = userError(
          BridgeError(message: raw),
          s,
          fallback: s.msgSaveFailed,
        );
        expect(text, s.exportErrGeneric, reason: raw);
        expect(text, isNot(contains('raw-detail')));
      }
      // 无 `EXPORT_ERR:` 前缀的其他错误仍走各自分类/fallback。
      expect(
        userError(
          const BridgeError(message: 'EXPORT_ERR raw-detail'),
          s,
          fallback: s.msgSaveFailed,
        ),
        s.msgSaveFailed,
      );
      expect(
        exportErrorText(const BridgeError(message: 'EXPORT_ERR raw'), s),
        s.exportErrGeneric,
      );
      // PHOTO_EXPORT_ERR 不误入 EXPORT_ERR 分派。
      expect(
        userError(
          const BridgeError(message: 'PHOTO_EXPORT_ERR:internal_error: detail'),
          s,
        ),
        isNot(s.exportErrGeneric),
      );
    }
  });

  test('.rstar 规则稳定码与阿里云盘异常可稳定分类为本地化文案', () {
    expect(
      userError(const BridgeError(message: 'rules_backup_too_large: 99MB'), zh),
      zh.backupRulesErrorTooLarge,
    );
    expect(
      userError(
        const BridgeError(message: 'rules_backup_corrupt: bad json'),
        zh,
      ),
      zh.backupRulesErrorCorrupt,
    );

    final reauth = <AlipanException>[
      AlipanException('需要重新登录阿里云盘', code: 'needs_reauth'),
      AlipanException('未连接阿里云盘', code: 'invalid_grant'),
      AlipanException('未识别到授权码'),
      AlipanException('授权会话无效或已使用，请重新授权'),
      AlipanException('授权会话已失效，请重新打开授权页'),
      AlipanException('授权失败：未返回 access_token'),
      AlipanException('刷新登录失败：未返回 access_token'),
    ];
    for (final e in reauth) {
      expect(userError(e, zh), zh.alipanNeedsReauth, reason: e.message);
    }

    final network = <AlipanException>[
      AlipanException('网络不可用：SocketException'),
      AlipanException('云盘请求超时'),
      AlipanException('限流', statusCode: 429, code: 'TooManyRequests'),
      AlipanException('云盘请求失败（HTTP 500）'),
    ];
    for (final e in network) {
      expect(userError(e, zh), zh.errNetwork, reason: e.message);
    }

    // 状态码/错误码与消息无关时也能稳定分类，不依赖服务端文案。
    for (final e in <AlipanException>[
      AlipanException('opaque', statusCode: 401),
      AlipanException('opaque', code: 'InvalidGrant'),
      AlipanException('opaque', code: 'AccessTokenExpired'),
    ]) {
      expect(userError(e, zh), zh.alipanNeedsReauth, reason: e.message);
    }
    for (final e in <AlipanException>[
      AlipanException('opaque', statusCode: 429),
      AlipanException('opaque', statusCode: 403),
      AlipanException('opaque', code: 'TooManyRequests'),
    ]) {
      expect(userError(e, zh), zh.errNetwork, reason: e.message);
    }

    for (final e in <AlipanException>[
      AlipanException('不存在', statusCode: 404, code: 'NotFound'),
      AlipanException('同名', statusCode: 409, code: 'FileAlreadyExists'),
      AlipanException('本地备份文件不存在'),
    ]) {
      expect(
        userError(e, zh, fallback: zh.backupCloudFailed),
        zh.backupCloudFailed,
        reason: e.message,
      );
      expect(
        userError(e, zh, fallback: zh.backupCloudFailed),
        isNot(contains(e.message)),
      );
    }
  });

  test('联网总开关关闭优先映射专用文案且不落入「检查网络」', () {
    const disabled = NetworkDisabledException();
    expect(NetworkDisabledException.code, 'network_disabled');
    expect(disabled.toString(), startsWith('network_disabled'));
    expect(disabled.toString(), isNot(contains('NetworkDisabledException')));

    for (final s in <RstarStrings>[zh, en]) {
      expect(userError(disabled, s), s.networkDisabledGeneric);
      expect(
        userError(const NetworkDisabledException('raw detail'), s),
        s.networkDisabledGeneric,
      );
      expect(
        userError(Exception('network_disabled: raw detail'), s),
        s.networkDisabledGeneric,
      );
      expect(
        userError(
          const BridgeError(message: '网络错误: network_disabled: raw detail'),
          s,
        ),
        s.networkDisabledGeneric,
      );
      expect(
        userError(const BridgeError(message: 'network_disabled'), s),
        s.networkDisabledGeneric,
      );
      expect(
        userError(disabled, s, fallback: s.msgSaveFailed),
        s.networkDisabledGeneric,
      );
      final alipanDisabled = userError(
        AlipanException('联网总开关已关闭', code: 'network_disabled'),
        s,
        fallback: s.msgSaveFailed,
      );
      expect(alipanDisabled, s.alipanErrorNetworkDisabled);
      expect(alipanDisabled, isNot(s.errNetwork));
      expect(
        userError(
          AlipanException('network_disabled', code: ' NETWORK_DISABLED '),
          s,
        ),
        s.alipanErrorNetworkDisabled,
      );
      // code 优先于 401/429 等既有分类，不误报需重新登录或网络失败。
      expect(
        userError(
          AlipanException('opaque', statusCode: 401, code: 'network_disabled'),
          s,
        ),
        s.alipanErrorNetworkDisabled,
      );
    }
  });

  test('v5 稳定错误码双语映射：前缀匹配不被底层 Display 污染', () {
    final samples = <(String, String Function(RstarStrings))>[
      ('backup_too_many_photos', (s) => s.backupErrorTooManyPhotos),
      ('backup_package_too_many_entries', (s) => s.backupErrorTooManyEntries),
      ('backup_photo_too_large', (s) => s.backupErrorPhotoTooLarge),
      ('backup_db_too_large', (s) => s.backupErrorDbTooLarge),
      ('backup_manifest_too_large', (s) => s.backupErrorManifestTooLarge),
      ('backup_compression_ratio', (s) => s.backupErrorCompressionRatio),
      ('backup_package_overflow', (s) => s.backupErrorPackageOverflow),
      ('rules_backup_too_large', (s) => s.backupRulesErrorTooLarge),
      ('rules_backup_too_many', (s) => s.backupRulesErrorTooMany),
      ('rules_backup_entry_invalid', (s) => s.backupRulesErrorEntryInvalid),
      ('rules_backup_corrupt', (s) => s.backupRulesErrorCorrupt),
      ('rules_target_changed', (s) => s.backupRulesErrorTargetChanged),
      ('invalid_zip', (s) => s.backupErrorInvalidZip),
      ('unsupported_encryption', (s) => s.backupErrorUnsupportedEncryption),
      ('wrong_password', (s) => s.backupErrorWrongPassword),
      ('invalid_package_layout', (s) => s.backupErrorInvalidPackageLayout),
      ('duplicate_entry', (s) => s.backupErrorDuplicateEntry),
      ('unsafe_path', (s) => s.backupErrorUnsafePath),
      (
        'package_version_unsupported',
        (s) => s.backupErrorPackageVersionUnsupported,
      ),
      ('invalid_manifest', (s) => s.backupErrorInvalidManifest),
      ('checksum_mismatch', (s) => s.backupErrorChecksumMismatch),
      ('encryption_mode_mismatch', (s) => s.backupErrorEncryptionModeMismatch),
      ('backup_settings_too_large', (s) => s.backupErrorSettingsTooLarge),
      ('backup_photo_missing', (s) => s.backupErrorPhotoMissing),
      ('ledger_summary_overflow', (s) => s.backupErrorLedgerSummaryOverflow),
      ('invalid_settings', (s) => s.backupErrorInvalidSettings),
      (
        'settings_invalid_category',
        (s) => s.backupErrorSettingsInvalidCategory,
      ),
      ('invalid_domain_selection', (s) => s.backupErrorInvalidDomainSelection),
      ('invalid_photos_mode', (s) => s.backupErrorInvalidPhotosMode),
      ('invalid_photo_manifest', (s) => s.backupErrorInvalidPhotoManifest),
      ('restore_ticket_invalid', (s) => s.backupErrorRestoreTicketInvalid),
      ('restore_ticket_expired', (s) => s.backupErrorRestoreTicketExpired),
      (
        'restore_journal_unsupported',
        (s) => s.backupErrorRestoreJournalUnsupported,
      ),
      ('rules_reload_failed', (s) => s.backupErrorRulesReloadFailed),
      (
        'settings_restore_no_target',
        (s) => s.backupErrorSettingsRestoreNoTarget,
      ),
      ('preview_changed', (s) => s.backupRulesErrorTargetChanged),
      ('restore_failed', (s) => s.backupRestoreFailed),
      ('rollback_incomplete', (s) => rescueErrorText('rollback_incomplete', s)),
    ];
    for (final s in <RstarStrings>[zh, en]) {
      for (final (code, expected) in samples) {
        final error = BridgeError(message: '$code: detail');
        expect(rstarV5ErrorCode(error), code, reason: code);
        expect(
          userError(error, s),
          expected(s),
          reason: '${s.runtimeType}: $code',
        );
        expect(
          userError(error, s),
          isNot(contains('Instance of')),
          reason: code,
        );
      }
      final migration = const BridgeError(
        message: 'MIGRATION_ERR:confirmation_required: 恢复包含待迁移旧库',
      );
      expect(userError(migration, s), s.migrationErrConfirmationRequired);
      final photoMissing = const BridgeError(
        message: 'photo_missing: missing_photo_keys=book_1/a%2Cb%3Bc%25d.jpg,book_2/普通.webp; 缺少 2 张',
      );
      expect(
        userError(photoMissing, s),
        s.rstarPhotoMissingSummary(2, 'book_1/a,b;c%d.jpg, book_2/普通.webp'),
      );
      expect(
        userError(AlipanException('x', code: 'backup_password_unavailable'), s),
        s.backupPasswordUnavailable,
      );
      expect(
        userError(
          AlipanException('x', code: 'cloud_plain_upload_ack_required'),
          s,
        ),
        s.cloudPlainUploadAckRequired,
      );
    }
    // 旧底层 `非法数据: ` 包装前缀不得被当作机器码前缀命中。
    for (final s in <RstarStrings>[zh, en]) {
      const wrapped = BridgeError(message: '非法数据: invalid_domain_selection: x');
      expect(rstarV5ErrorCode(wrapped), isNull);
      expect(rstarV5ErrorText(wrapped, s), isNull);
    }
  });
}
