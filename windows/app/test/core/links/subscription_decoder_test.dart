import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/core/links/proxy_link_parser.dart';
import 'package:wayfork/core/links/subscription_decoder.dart';
import 'package:wayfork/core/links/subscription_device_id.dart';
import 'package:wayfork/core/links/subscription_fetcher.dart';

import '../fixtures.dart';

String _kind(ProxyLink link) => switch (link) {
  ProxyLinkVLESS() => 'vless',
  ProxyLinkShadowsocks() => 'shadowsocks',
  ProxyLinkTrojan() => 'trojan',
  ProxyLinkVMess() => 'vmess',
};

void main() {
  test('decodes the recorded subscription bodies exactly as Swift does', () {
    final fixture =
        jsonDecode(Fixtures.text('links/subscription.json'))
            as Map<String, Object?>;
    for (final testCase in (fixture['cases']! as List).cast<Map>()) {
      final name = testCase['name'];
      final body = testCase['body']! as String;
      final expected = testCase['expected'] as Map?;
      if (expected == null) {
        final error = testCase['error']! as Map;
        expect(
          () => SubscriptionDecoder.decode(body),
          throwsA(
            ProxyLinkException(
              error['case'] == 'unsupported'
                  ? ProxyLinkError.unsupported
                  : ProxyLinkError.invalid,
              error['message']! as String,
            ),
          ),
          reason: '$name should be refused',
        );
        continue;
      }
      final entries = SubscriptionDecoder.decode(body);
      expect(
        [
          for (final entry in entries.whereType<SubscriptionLink>())
            {
              'line': entry.line,
              'kind': _kind(entry.link),
              'name': entry.link.linkName,
              'server': entry.link.server,
              'port': entry.link.port,
            },
        ],
        expected['links'],
        reason: '$name links differ from the record',
      );
      expect(
        [
          for (final entry in entries.whereType<SubscriptionSkipped>())
            {'line': entry.line, 'reason': entry.reason},
        ],
        expected['skipped'],
        reason: '$name skipped lines differ from the record',
      );
      expect(
        [
          for (final entry in entries.whereType<SubscriptionNotice>())
            {'line': entry.line, 'text': entry.text},
        ],
        expected['notices'],
        reason: '$name notices differ from the record',
      );
    }
  });

  test('derives the recorded device IDs exactly as Swift does', () {
    final fixture =
        jsonDecode(Fixtures.text('links/device-id.json'))
            as Map<String, Object?>;
    for (final testCase in (fixture['cases']! as List).cast<Map>()) {
      expect(
        SubscriptionDeviceId.derive(
          machineId: testCase['machineID']! as String,
          host: testCase['host']! as String,
        ),
        testCase['expected'],
        reason: '${testCase['name']}',
      );
    }
  });

  test('device headers carry the derived ID and skip what is unknown', () {
    const facts = DeviceFacts(
      machineId: 'abc-1',
      os: 'Windows',
      osVersion: '10.0.26100',
      model: 'Example PC',
    );
    expect(facts.headers('sub.example.net'), {
      'x-hwid': SubscriptionDeviceId.derive(
        machineId: 'abc-1',
        host: 'sub.example.net',
      ),
      'x-device-os': 'Windows',
      'x-ver-os': '10.0.26100',
      'x-device-model': 'Example PC',
    });
    const unknown = DeviceFacts(
      machineId: null,
      os: 'Windows',
      osVersion: '10.0.26100',
    );
    expect(unknown.headers('sub.example.net'), {
      'x-device-os': 'Windows',
      'x-ver-os': '10.0.26100',
    });
  });

  test('device limit status from response headers', () {
    DeviceLimitStatus status(Map<String, String> headers) =>
        DeviceLimitStatus.fromHeaders(
          (name) => headers.entries
              .where((entry) => entry.key.toLowerCase() == name)
              .firstOrNull
              ?.value,
        );
    expect(status({}), DeviceLimitStatus.none);
    expect(
      status({'x-hwid-active': 'true', 'x-hwid-limit': 'true'}),
      DeviceLimitStatus.none,
    );
    expect(
      status({'x-hwid-not-supported': 'TRUE'}),
      DeviceLimitStatus.rejected,
    );
    expect(
      status({
        'X-HWID-Max-Devices-Reached': 'true',
        'x-hwid-not-supported': 'true',
      }),
      DeviceLimitStatus.limitReached,
    );
    expect(status({'x-hwid-not-supported': 'false'}), DeviceLimitStatus.none);
  });

  test('placeholder servers are notices', () {
    for (final server in [
      '0.0.0.0',
      '127.0.0.1',
      '127.8.9.10',
      '::',
      '[::]',
      '::1',
      '[::1]',
    ]) {
      expect(SubscriptionDecoder.isPlaceholder(server), isTrue, reason: server);
    }
    for (final server in [
      '1.1.1.1',
      '0.0.0.1',
      '128.0.0.1',
      '::2',
      'example.net',
      '0.0.0.0.example.net',
      '127.1',
    ]) {
      expect(
        SubscriptionDecoder.isPlaceholder(server),
        isFalse,
        reason: server,
      );
    }
  });

  test('entries keep the original line', () {
    const uri = 'trojan://fake-password@tls.example.net:443#DE';
    final entries = SubscriptionDecoder.decode('  $uri  \n');
    final entry = entries.single as SubscriptionLink;
    expect(entry.line, 1);
    expect(entry.uri, uri);
    expect(entry.link.linkName, 'DE');
  });

  test('recognises a pasted URL', () {
    expect(SubscriptionDecoder.isURL(' https://example.net/sub#Name '), isTrue);
    expect(SubscriptionDecoder.isURL('HTTP://example.net/sub'), isTrue);
    expect(SubscriptionDecoder.isURL('vless://x@example.net:443'), isFalse);
    expect(SubscriptionDecoder.isURL(''), isFalse);
  });
}
