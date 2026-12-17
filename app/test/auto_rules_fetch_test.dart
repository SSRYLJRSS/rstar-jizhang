// 订阅 URL 工具与抓取错误映射测试（ADR-0082 §5.2/§5.3）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';

void main() {
  test('仅接受 https 链接，拒绝 http/file/content/空白/超长', () {
    expect(isValidHttpsUrl('https://example.com/rules.json'), isTrue);
    expect(isValidHttpsUrl('  https://example.com/rules.json  '), isTrue);
    expect(isValidHttpsUrl('https://example.com:8443/a?x=1'), isTrue);
    expect(isValidHttpsUrl('http://example.com/rules.json'), isFalse);
    expect(isValidHttpsUrl('file:///sdcard/rules.json'), isFalse);
    expect(isValidHttpsUrl('content://media/1'), isFalse);
    expect(isValidHttpsUrl('example.com/rules.json'), isFalse);
    expect(isValidHttpsUrl('https://example.com/a b'), isFalse);
    expect(isValidHttpsUrl('https://example.com/\n'), isFalse);
    expect(isValidHttpsUrl(''), isFalse);
    expect(isValidHttpsUrl(null), isFalse);
    expect(isValidHttpsUrl('https://example.com/${'a' * 2048}'), isFalse);
  });

  test('host/端口归一化', () {
    expect(hostOfUrl('https://Example.COM:443/a'), 'example.com');
    expect(hostOfUrl('not a url'), isNull);
    expect(
      normalizeHostPort(Uri.parse('https://example.com/a')),
      'example.com',
    );
    expect(
      normalizeHostPort(Uri.parse('https://example.com:443/a')),
      'example.com',
    );
    expect(
      normalizeHostPort(Uri.parse('https://example.com:8443/a')),
      'example.com:8443',
    );
  });

  test('checkUpdateUrl 相对解析：仅同 host https，绝对/协议相对/跨 host 无效', () {
    final base = Uri.parse('https://example.com/rules.json');
    expect(
      resolveSameHostCheckUrl('check.json', base).toString(),
      'https://example.com/check.json',
    );
    expect(
      resolveSameHostCheckUrl('/v1/check', base).toString(),
      'https://example.com/v1/check',
    );
    expect(
      resolveSameHostCheckUrl('https://example.com/check.json', base),
      isNull,
    );
    expect(resolveSameHostCheckUrl('//example.com/check.json', base), isNull);
    expect(
      resolveSameHostCheckUrl('https://other.example.com/check.json', base),
      isNull,
    );
    expect(
      resolveSameHostCheckUrl('http://example.com/check.json', base),
      isNull,
    );
    expect(resolveSameHostCheckUrl('  ', base), isNull);
    expect(resolveSameHostCheckUrl(null, base), isNull);
    expect(
      resolveSameHostCheckUrl(
        'check.json',
        Uri.parse('https://example.com:8443/rules.json'),
      ).toString(),
      'https://example.com:8443/check.json',
    );
    expect(
      resolveSameHostCheckUrl(
        'check.json',
        Uri.parse('https://example.com:8443/rules.json'),
      )!.host,
      'example.com',
    );
  });

  test('脱敏 URL：隐藏 query/fragment 与长 token path 段', () {
    final redacted = redactUrlForDisplay(
      'https://raw.githubusercontent.com/user/repo/main/'
      'AbCdEfGhIjKlMnOpQrStUvWx1234/rules.json?token=SECRET#frag',
    );
    expect(redacted, contains('raw.githubusercontent.com'));
    expect(redacted, contains('/main/…/rules.json'));
    expect(redacted, contains('?…'));
    expect(redacted, contains('#…'));
    expect(redacted, isNot(contains('SECRET')));
    expect(redacted, isNot(contains('AbCdEf')));
    expect(redacted, isNot(contains('frag')));

    expect(
      redactUrlForDisplay('https://example.com/v1/AbCdEfGhIjKlMnOp.json'),
      'https://example.com/v1/…',
    );
    expect(
      redactUrlForDisplay('https://example.com/v1/rules.json'),
      'https://example.com/v1/rules.json',
    );
    expect(redactUrlForDisplay('not a url'), '');
  });

  test('检查更新响应解析与抓取错误码', () {
    expect(
      parseCheckUpdatePayload(
        utf8.encode('{"id":"example.pack","version":3,"extra":1}'),
      ),
      (id: 'example.pack', version: 3),
    );
    expect(parseCheckUpdatePayload(utf8.encode('{')), isNull);
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":1,"version":3}')),
      isNull,
    );
    expect(
      parseCheckUpdatePayload(utf8.encode('{"id":"a","version":"3"}')),
      isNull,
    );
    expect(fetchErrorCode(const FetchedBytes(status: 200)), isNull);
    expect(fetchErrorCode(const FetchedBytes(status: 404)), 'network_error');
    expect(fetchErrorCode(const FetchedBytes(errorCode: 'timeout')), 'timeout');
    expect(
      fetchErrorCode(const FetchedBytes(errorCode: 'file_too_large')),
      'file_too_large',
    );
  });

  test('HttpSubscriptionFetcher 拒绝非 https 输入且不抛异常', () async {
    final fetcher = HttpSubscriptionFetcher(
      overallTimeout: const Duration(milliseconds: 200),
    );
    final result = await fetcher.fetch('http://example.com/rules.json');
    expect(result.errorCode, 'network_error');
    final invalid = await fetcher.fetch('not a url');
    expect(invalid.errorCode, 'network_error');
  });

  test('safeSourceHostLabel 回退', () {
    expect(
      safeSourceHostLabel('https://example.com/a?token=x', 'fallback'),
      'example.com',
    );
    expect(safeSourceHostLabel(null, 'fallback'), 'fallback');
  });
}
