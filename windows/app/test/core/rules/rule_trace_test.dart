import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/core/model/rule.dart';
import 'package:wayfork/core/model/rule_list.dart';
import 'package:wayfork/core/model/store.dart';
import 'package:wayfork/core/model/tunnel.dart';
import 'package:wayfork/core/rules/rule_trace.dart';

Tunnel _tunnel(String name, {required int slot, bool isEnabled = true}) =>
    Tunnel(
      name: name,
      isEnabled: isEnabled,
      slot: slot,
      kind: TunnelKindOpenVPN(
        OpenVPNMeta(
          remotes: const [
            Remote(host: 'vpn.example.net', port: 1194, proto: 'udp'),
          ],
          needsCredentials: false,
          needsKeyPassphrase: false,
          configHash: 'hash',
        ),
      ),
    );

void main() {
  test('ignores plain search terms and wildcard patterns', () {
    final store = Store.empty;
    expect(RuleTrace.evaluate('', store), isNull);
    expect(RuleTrace.evaluate('openai', store), isNull);
    expect(RuleTrace.evaluate('*.openai.com', store), isNull);
    expect(RuleTrace.evaluate('not a host', store), isNull);
  });

  test('Direct lists and Direct pins win over earlier tunnel lists', () {
    final germany = _tunnel('Germany', slot: 1);
    final work = _tunnel('Work', slot: 2);
    final aiList = RuleList(
      name: 'AI',
      target: RuleListExit(RuleTargetTunnel(germany.id)),
    );
    final workList = RuleList(
      name: 'Work',
      target: RuleListExit(RuleTargetTunnel(work.id)),
    );
    final directList = RuleList(
      name: 'Banks',
      target: const RuleListExit(RuleTargetDirect()),
    );

    final aiBank = Rule(pattern: 'bank.example', listID: aiList.id);
    final directBank = Rule(pattern: 'bank.example', listID: directList.id);
    final workApi = Rule(pattern: 'api.example', listID: workList.id);
    final pinnedDirectApi = Rule(
      pattern: 'api.example',
      target: const RuleTargetDirect(),
      listID: workList.id,
    );

    final store = Store(
      tunnels: [germany, work],
      lists: [aiList, workList, directList],
      rules: [aiBank, workApi, pinnedDirectApi, directBank],
    );

    final bank = RuleTrace.evaluate('https://sub.bank.example/login', store)!;
    expect(bank.query, 'sub.bank.example');
    expect(bank.kind, RuleTraceQueryKind.domain);
    expect(bank.winner?.rule.id, directBank.id);
    expect(bank.winner?.listID, directList.id);
    expect(bank.target, const RuleTargetDirect());
    expect(bank.laterMatches.map((r) => r.rule.id).toList(), [aiBank.id]);

    final api = RuleTrace.evaluate('api.example', store)!;
    expect(api.winner?.rule.id, pinnedDirectApi.id);
    expect(api.target, const RuleTargetDirect());
    expect(api.laterMatches.map((r) => r.rule.id).toList(), [workApi.id]);
  });

  test('respects list priority, paused lists/rules, and fallback exit', () {
    final germany = _tunnel('Germany', slot: 1);
    final finland = _tunnel('Finland', slot: 2);
    final pausedList = RuleList(
      name: 'Paused',
      target: RuleListExit(RuleTargetTunnel(germany.id)),
      isEnabled: false,
    );
    final first = RuleList(
      name: 'First',
      target: RuleListExit(RuleTargetTunnel(germany.id)),
    );
    final second = RuleList(
      name: 'Second',
      target: RuleListExit(RuleTargetTunnel(finland.id)),
    );

    final pausedRule = Rule(pattern: 'claude.ai', listID: pausedList.id);
    final disabledRule = Rule(
      pattern: 'claude.ai',
      listID: first.id,
      isEnabled: false,
    );
    final activeSecond = Rule(pattern: 'claude.ai', listID: second.id);

    final store = Store(
      tunnels: [germany, finland],
      lists: [pausedList, first, second],
      rules: [pausedRule, disabledRule, activeSecond],
      defaultTunnelID: finland.id,
    );

    final hit = RuleTrace.evaluate('claude.ai', store)!;
    expect(hit.winner?.rule.id, activeSecond.id);
    expect(hit.target, RuleTargetTunnel(finland.id));
    expect(hit.laterMatches, isEmpty);

    final fallback = RuleTrace.evaluate('unmatched.example', store)!;
    expect(fallback.isFallback, isTrue);
    expect(fallback.winner, isNull);
    expect(fallback.target, RuleTargetTunnel(finland.id));
  });

  test('handles IPv4/CIDR, transport narrowing and app rule caveats', () {
    final office = _tunnel('Office', slot: 1);
    final finland = _tunnel('Finland', slot: 2);
    final list = RuleList(
      name: 'Corp',
      target: RuleListExit(RuleTargetTunnel(office.id)),
    );

    final appRule = Rule(
      pattern: r'C:\Windows\System32\cmd.exe',
      match: RuleMatch.app,
      listID: list.id,
    );
    final udpIP = Rule(
      pattern: '10.8.0.0/16',
      match: RuleMatch.ip,
      target: const RuleTargetDirect(),
      listID: list.id,
      network: RuleNetwork.udp,
    );
    final broadIP = Rule(
      pattern: '10.8.0.0/16',
      match: RuleMatch.ip,
      listID: list.id,
    );

    final store = Store(
      tunnels: [office, finland],
      lists: [list],
      rules: [appRule, udpIP, broadIP],
      defaultTunnelID: finland.id,
    );

    final ipTrace = RuleTrace.evaluate('10.8.4.12', store)!;
    expect(ipTrace.kind, RuleTraceQueryKind.ip);
    expect(ipTrace.query, '10.8.4.12');
    expect(ipTrace.winner?.rule.id, udpIP.id);
    expect(ipTrace.target, const RuleTargetDirect());
    expect(ipTrace.hasTransportNarrowing, isTrue);
    expect(ipTrace.hasRelevantAppRules, isTrue);
    expect(ipTrace.laterMatches.map((r) => r.rule.id).toList(), [broadIP.id]);

    final loopback = RuleTrace.evaluate('127.0.0.1', store)!;
    expect(loopback.isFallback, isTrue);
    expect(loopback.hasRelevantAppRules, isTrue);
    expect(loopback.hasTransportNarrowing, isFalse);
  });

  test('falls back to Direct when default exit is unavailable', () {
    final disabled = _tunnel('Disabled', slot: 1, isEnabled: false);
    final store = Store(tunnels: [disabled], defaultTunnelID: disabled.id);
    final result = RuleTrace.evaluate('example.org', store)!;
    expect(result.isFallback, isTrue);
    expect(result.target, const RuleTargetDirect());
  });
}
