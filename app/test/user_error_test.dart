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
}
