import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/core/ipc/payloads.dart';
import 'package:wayfork/core/ipc/runtime_plan.dart';
import 'package:wayfork/core/model/export_document.dart';
import 'package:wayfork/core/model/tunnel_group.dart';

import 'fixtures.dart';

void main() {
  test('IPC payloads round-trip', () {
    final status = RuntimeStatus(
      engine: EngineState.running(since: Fixtures.date),
      tunnels: {
        'a': TunnelState.connected(
          since: Fixtures.date,
          ip: '10.8.0.2',
          interface: 'Wayfork-1',
        ),
        'b': const TunnelState.reconnecting(
          attempt: 3,
          nextIn: 4,
          reason: 'ping-restart',
        ),
        'c': const TunnelState.failed(reason: 'auth', permanent: true),
      },
      planHash: 'h',
      discoveredDNS: const {
        'a': ['10.8.0.1'],
      },
    );
    final statusJson = IpcCodec.encode(status);
    expect(
      RuntimeStatus.fromJson(
        IpcCodec.decode(statusJson)! as Map<String, Object?>,
      ),
      status,
    );

    final result = ApplyResult.failure(
      const DaemonError.configInvalid(output: 'bad json'),
    );
    expect(
      ApplyResult.fromJson(
        IpcCodec.decode(IpcCodec.encode(result))! as Map<String, Object?>,
      ),
      result,
    );
  });

  test('plan hashes include rule sets but config hash does not', () {
    final a = SingBoxPlan(config: '{}', ruleSets: const {'r.json': '1'});
    final b = SingBoxPlan(config: '{}', ruleSets: const {'r.json': '2'});
    expect(a.configHash, b.configHash);
    expect(
      RuntimePlan(singBox: a, openVPN: const []).planHash,
      isNot(RuntimePlan(singBox: b, openVPN: const []).planHash),
    );
    final plain = OpenVPNRuntime(
      id: 'x',
      interface: 'Wayfork-1',
      config: 'client',
    );
    final authenticated = OpenVPNRuntime(
      id: 'x',
      interface: 'Wayfork-1',
      config: 'client',
      credentials: const Credentials(username: 'u', password: 'p'),
    );
    expect(plain.configHash, isNot(authenticated.configHash));

    final encoded = IpcCodec.encode(
      RuntimePlan(singBox: a, openVPN: [authenticated]),
    );
    final decoded = RuntimePlan.fromJson(
      IpcCodec.decode(encoded)! as Map<String, Object?>,
    );
    expect(decoded.singBox.configHash, a.configHash);
    expect(decoded.openVPN.single.configHash, authenticated.configHash);
  });

  test('every sealed wire case is pinned', () {
    final engineCases = <EngineState, String>{
      const EngineState.stopped(): '{"stopped":{}}',
      const EngineState.starting(): '{"starting":{}}',
      EngineState.running(since: Fixtures.date):
          '{"running":{"since":"2026-08-25T12:00:00Z"}}',
      const EngineState.failed(reason: 'boom'): '{"failed":{"reason":"boom"}}',
    };
    for (final entry in engineCases.entries) {
      expect(IpcCodec.encode(entry.key), entry.value);
      expect(
        EngineState.fromJson(
          IpcCodec.decode(entry.value)! as Map<String, Object?>,
        ),
        entry.key,
      );
    }

    final tunnelCases = <TunnelState, String>{
      const TunnelState.disabled(): '{"disabled":{}}',
      const TunnelState.connecting(attempt: 2): '{"connecting":{"attempt":2}}',
      TunnelState.connected(
        since: Fixtures.date,
        ip: '10.8.0.2',
        interface: 'Wayfork-1',
      ): '{"connected":{"interface":"Wayfork-1","ip":"10.8.0.2","since":"2026-08-25T12:00:00Z"}}',
      const TunnelState.reconnecting(attempt: 3, nextIn: 4.5, reason: 'ping'):
          '{"reconnecting":{"attempt":3,"nextIn":4.5,"reason":"ping"}}',
      const TunnelState.failed(reason: 'auth', permanent: true):
          '{"failed":{"permanent":true,"reason":"auth"}}',
    };
    for (final entry in tunnelCases.entries) {
      expect(IpcCodec.encode(entry.key), entry.value);
      expect(
        TunnelState.fromJson(
          IpcCodec.decode(entry.value)! as Map<String, Object?>,
        ),
        entry.key,
      );
    }

    final resolverCases = <ResolverOverrideState, String>{
      const ResolverOverrideState.off(): '{"off":{}}',
      const ResolverOverrideState.active(service: 'Ethernet'):
          '{"active":{"service":"Ethernet"}}',
      ResolverOverrideState.shadowed(manual: const ['1.1.1.1']):
          '{"shadowed":{"manual":["1.1.1.1"]}}',
      const ResolverOverrideState.failed(reason: 'denied'):
          '{"failed":{"reason":"denied"}}',
    };
    for (final entry in resolverCases.entries) {
      expect(IpcCodec.encode(entry.key), entry.value);
      expect(
        ResolverOverrideState.fromJson(
          IpcCodec.decode(entry.value)! as Map<String, Object?>,
        ),
        entry.key,
      );
    }

    final errorCases = <DaemonError, String>{
      const DaemonError.binaryUntrusted(path: r'C:\bad.exe'):
          r'{"binaryUntrusted":{"path":"C:\\bad.exe"}}',
      const DaemonError.planInvalid(reason: 'too many'):
          '{"planInvalid":{"reason":"too many"}}',
      const DaemonError.configInvalid(output: 'bad'):
          '{"configInvalid":{"output":"bad"}}',
      DaemonError.startFailed(logTail: const ['one', 'two']):
          '{"startFailed":{"logTail":["one","two"]}}',
      const DaemonError.tunnelNotFound(id: 'x'):
          '{"tunnelNotFound":{"id":"x"}}',
      const DaemonError.notRunning(): '{"notRunning":{}}',
      const DaemonError.internalError(message: 'oops'):
          '{"internalError":{"message":"oops"}}',
    };
    for (final entry in errorCases.entries) {
      expect(IpcCodec.encode(entry.key), entry.value);
      expect(
        DaemonError.fromJson(
          IpcCodec.decode(entry.value)! as Map<String, Object?>,
        ),
        entry.key,
      );
    }
  });

  test('remaining payload models preserve their wire values', () {
    const counters = TrafficCounters(
      downBytesPerSecond: 12.5,
      upBytesPerSecond: 2,
      downTotal: 100,
      upTotal: 20,
      connections: 3,
      oneWayUDPFlows: 1,
    );
    expect(counters.isIdle, isFalse);
    final snapshot = TrafficSnapshot(
      sampledAt: Fixtures.date,
      interval: 1.25,
      tunnels: const {'a': counters},
      direct: TrafficCounters.zero,
    );
    final decoded = TrafficSnapshot.fromJson(
      IpcCodec.decode(IpcCodec.encode(snapshot))! as Map<String, Object?>,
    );
    expect(decoded, snapshot);
    expect(decoded.countersForTunnel('missing'), TrafficCounters.zero);
    expect(
      decoded.countersForRule('00000000-0000-4000-8000-000000000101'),
      isNull,
    );
    expect(RuntimeStatus.stopped.resolverOverride, const ResolverOverrideOff());

    final supportedIdle = TrafficSnapshot(
      sampledAt: Fixtures.date,
      interval: 1,
      tunnels: const {},
      direct: TrafficCounters.zero,
      rules: const {},
    );
    final decodedIdle = TrafficSnapshot.fromJson(
      IpcCodec.decode(IpcCodec.encode(supportedIdle))! as Map<String, Object?>,
    );
    expect(decodedIdle, supportedIdle);
    expect(
      decodedIdle.countersForRule('00000000-0000-4000-8000-000000000101'),
      TrafficCounters.zero,
    );

    const ruleID = '00000000-0000-4000-8000-000000000101';
    final populated = TrafficSnapshot(
      sampledAt: Fixtures.date,
      interval: 1,
      tunnels: const {},
      direct: TrafficCounters.zero,
      rules: const {ruleID: counters},
    );
    final decodedPopulated = TrafficSnapshot.fromJson(
      IpcCodec.decode(IpcCodec.encode(populated))! as Map<String, Object?>,
    );
    expect(decodedPopulated, populated);
    expect(decodedPopulated.countersForRule(ruleID.toUpperCase()), counters);
  });

  test('traffic counters read a missing one-way count as zero', () {
    // A service build that predates the dead-UDP detector (H3).
    final decoded = TrafficCounters.fromJson(const {
      'downBytesPerSecond': 1.0,
      'upBytesPerSecond': 2.0,
      'downTotal': 3,
      'upTotal': 4,
      'connections': 5,
    });
    expect(decoded.oneWayUDPFlows, 0);
    expect(decoded.connections, 5);
  });

  test('runtime plan cross-client hash pins and optional wire fields', () {
    // Pin 1: legacy-f23 two-tunnels (no probeURL, no groupPolicies).
    const variant = 'legacy-f23/singbox/two-tunnels';
    final ruleSets = <String, String>{
      for (final name in [
        'rules-direct.json',
        'rules-direct-ip.json',
        'rules-t-${Fixtures.workID}.json',
        'rules-t-${Fixtures.workID}-ip.json',
        'rules-t-${Fixtures.homeID}.json',
        'rules-t-${Fixtures.homeID}-ip.json',
      ])
        name: Fixtures.text('$variant/$name'),
    };
    final twoTunnels = RuntimePlan(
      singBox: SingBoxPlan(
        config: Fixtures.text('$variant/sing-box.json'),
        ruleSets: ruleSets,
      ),
      openVPN: [
        OpenVPNRuntime(
          id: Fixtures.workID,
          interface: 'Wayfork-1',
          config: 'client\nremote <SERVER> 1194\n',
        ),
        OpenVPNRuntime(
          id: Fixtures.homeID,
          interface: 'Wayfork-2',
          config: 'client\nremote <SERVER> 443\n',
        ),
      ],
    );
    expect(
      twoTunnels.planHash,
      '9bbb5a830eb85079ee4b239f10e06601bea150a1fda67d6af8712ef4b886ab2e',
    );
    final twoTunnelsJson = twoTunnels.toJson();
    expect(twoTunnelsJson.containsKey('probeURL'), isFalse);
    expect(twoTunnelsJson.containsKey('groupPolicies'), isFalse);

    // Pin 2: shared Stage 2/4 populated vector (matches Swift & Go).
    final vector = RuntimePlan(
      singBox: SingBoxPlan(config: '{}', ruleSets: const {}),
      openVPN: const [],
      overrideSystemDNS: true,
      probeURL: 'https://probe.example/204',
      groupPolicies: const {
        '22222222-2222-2222-2222-222222222222': GroupPolicy.firstLive,
        '11111111-1111-1111-1111-111111111111': GroupPolicy.fastest,
      },
    );
    const wantPin =
        '9592e5a5405ad2df23cd0cb35b7e02c51c4bd170dea43e7f7ec25bf28c6cd724';
    expect(vector.planHash, wantPin);

    final encoded = IpcCodec.encode(vector);
    expect(encoded, contains('"probeURL":"https://probe.example/204"'));
    expect(encoded, contains('"groupPolicies":{'));
    final decoded = RuntimePlan.fromJson(
      IpcCodec.decode(encoded)! as Map<String, Object?>,
    );
    expect(decoded, vector);
    expect(decoded.planHash, wantPin);

    // Empty probeURL / groupPolicies are omitted on the wire and decode empty.
    final empty = RuntimePlan(
      singBox: SingBoxPlan(config: '{}', ruleSets: const {}),
      openVPN: const [],
      probeURL: '',
    );
    expect(empty.toJson().containsKey('probeURL'), isFalse);
    expect(empty.toJson().containsKey('groupPolicies'), isFalse);
    final decodedMinimal = RuntimePlan.fromJson(const {
      'version': 1,
      'singBox': {
        'config': '{}',
        'configHash': 'h',
        'ruleSets': <String, Object?>{},
      },
      'openVPN': <Object?>[],
    });
    expect(decodedMinimal.probeURL, isNull);
    expect(decodedMinimal.groupPolicies, isEmpty);

    // Mutations affect planHash and equality; insertion order does not.
    final reordered = RuntimePlan(
      singBox: SingBoxPlan(config: '{}', ruleSets: const {}),
      openVPN: const [],
      probeURL: 'https://probe.example/204',
      groupPolicies: const {
        '11111111-1111-1111-1111-111111111111': GroupPolicy.fastest,
        '22222222-2222-2222-2222-222222222222': GroupPolicy.firstLive,
      },
    );
    expect(reordered.planHash, wantPin);
    expect(reordered, vector);
    expect(reordered.hashCode, vector.hashCode);

    final altURL = RuntimePlan(
      singBox: SingBoxPlan(config: '{}', ruleSets: const {}),
      openVPN: const [],
      probeURL: 'https://other.example/204',
      groupPolicies: vector.groupPolicies,
    );
    expect(altURL.planHash, isNot(wantPin));
    expect(altURL, isNot(vector));

    final altPolicy = RuntimePlan(
      singBox: SingBoxPlan(config: '{}', ruleSets: const {}),
      openVPN: const [],
      probeURL: vector.probeURL,
      groupPolicies: const {
        '22222222-2222-2222-2222-222222222222': GroupPolicy.fastest,
        '11111111-1111-1111-1111-111111111111': GroupPolicy.fastest,
      },
    );
    expect(altPolicy.planHash, isNot(wantPin));
    expect(altPolicy, isNot(vector));
  });
}
