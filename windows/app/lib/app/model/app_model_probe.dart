part of 'app_model.dart';

/// In-memory UI state for one on-demand host probe (F14 / L2); never persisted.
sealed class HostProbeState {
  const HostProbeState({required this.host, required this.exitName});

  final String host;
  final String exitName;

  bool get isRunning => this is HostProbeRunning;
}

final class HostProbeRunning extends HostProbeState {
  const HostProbeRunning({required super.host, required super.exitName});
}

final class HostProbeReachable extends HostProbeState {
  const HostProbeReachable({
    required super.host,
    required super.exitName,
    required this.milliseconds,
    this.memberName,
  });

  final int milliseconds;
  final String? memberName;
}

final class HostProbeFailed extends HostProbeState {
  const HostProbeFailed({
    required super.host,
    required super.exitName,
    required this.reason,
  });

  final String reason;
}

/// Progress of a sequential "Test all" run across one rule list.
final class BatchProbeProgress {
  const BatchProbeProgress({
    required this.listID,
    required this.completed,
    required this.total,
  });

  final String listID;
  final int completed;
  final int total;
}

extension AppModelProbe on AppModel {
  static String ruleProbeKey(String id) => 'rule:$id';

  static String traceProbeKey(String host, RuleTarget target) =>
      'trace:$host|${target.outboundTag}';

  int get probeVersion => _probeVersion;

  bool get isProbing => _activeProbeKey != null || _batchProbe != null;

  BatchProbeProgress? get batchProbe => _batchProbe;

  HostProbeState? probeState(String key) => _probeStates[key];

  void clearProbe(String key) {
    if (_probeStates.remove(key) != null) {
      _probeVersion++;
      _changed();
    }
  }

  void stopBatchProbe() {
    if (_batchProbe == null && _activeProbeKey == null) return;
    _batchProbeToken++;
    _batchProbe = null;
    final key = _activeProbeKey;
    if (key != null) {
      if (_probeStates[key]?.isRunning == true) {
        _probeStates.remove(key);
      }
      _activeProbeKey = null;
    }
    _probeVersion++;
    _changed();
  }

  void _clearAllProbes() {
    if (_activeProbeKey == null &&
        _batchProbe == null &&
        _probeStates.isEmpty) {
      return;
    }
    _batchProbeToken++;
    _batchProbe = null;
    _activeProbeKey = null;
    _probeStates.clear();
    _probeVersion++;
  }

  /// Why a Test button targeting `target` cannot run right now, or null when ready.
  String? probeDisabledReason(RuleTarget target) {
    if (!globalState.isRunning) return 'Turn Wayfork on to test';
    if (isProbing) return 'Another test is already running';
    return _probeExitInactiveReason(target);
  }

  /// Why "Test all" for `list` cannot run right now, or null when ready.
  String? batchProbeDisabledReason(RuleList list) {
    if (!globalState.isRunning) return 'Turn Wayfork on to test';
    if (isProbing) return 'Another test is already running';
    final rules = _store.rulesIn(list.id);
    final testable = rules
        .where((r) => r.isEnabled && r.probeHost != null)
        .toList(growable: false);
    if (testable.isEmpty) {
      if (rules.any((r) => r.probeHost != null)) {
        return 'All sites in this list are paused';
      }
      return 'No testable sites in this list';
    }
    final listExit = _resolveListTarget(list.target);
    final hasActiveExit = testable.any(
      (r) => _probeExitInactiveReason(r.target ?? listExit) == null,
    );
    if (!hasActiveExit) {
      return _probeExitInactiveReason(listExit) ?? 'Exit is not active';
    }
    return null;
  }

  RuleTarget _resolveListTarget(RuleListTarget target) => switch (target) {
    RuleListExit(:final exit) => exit,
    RuleListEverythingElse() => switch (_store.effectiveDefaultExit) {
      DefaultExitTunnel(:final tunnel) => RuleTargetTunnel(tunnel.id),
      DefaultExitGroup(:final group) => RuleTargetGroup(group.id),
      null => const RuleTargetDirect(),
    },
  };

  String? _probeExitInactiveReason(RuleTarget target) {
    switch (target) {
      case RuleTargetDirect():
        return null;
      case RuleTargetTunnel(:final tunnelID):
        final tunnel = _store.tunnel(tunnelID);
        if (tunnel == null) return 'Tunnel is missing';
        if (!tunnel.isEnabled) return '${tunnel.name} is off';
        if (_missingSecrets.contains(tunnelID)) {
          return '${tunnel.name} needs its secret';
        }
        if (tunnel.kind is TunnelKindOpenVPN) {
          final state = _status?.tunnels[tunnelID];
          if (state is! TunnelStateConnected) {
            return '${tunnel.name} is not connected';
          }
        }
        return null;
      case RuleTargetGroup(:final groupID):
        final group = _store.group(groupID);
        if (group == null) return 'Group is missing';
        if (!group.isEnabled) return '${group.name} is off';
        final available = RuleValidator.availableExitIDs(
          _store,
          missingSecrets: _missingSecrets,
        );
        if (!available.contains(groupID)) {
          return '${group.name} has no usable tunnel';
        }
        return null;
    }
  }

  /// Sends one on-demand HTTPS delay probe for `host` through `target` via the service.
  Future<void> runHostProbe({
    required String key,
    required String host,
    required RuleTarget target,
  }) async {
    if (isProbing) return;
    await _executeSingleProbe(key: key, host: host, target: target);
  }

  /// Sequentially probes every enabled testable site rule in `list`.
  Future<void> runBatchProbe(RuleList list) async {
    if (batchProbeDisabledReason(list) != null) return;
    final listExit = _resolveListTarget(list.target);
    final items = <({String key, String host, RuleTarget target})>[
      for (final rule in _store.rulesIn(list.id))
        if (rule.isEnabled && rule.probeHost != null)
          (
            key: ruleProbeKey(rule.id),
            host: rule.probeHost!,
            target: rule.target ?? listExit,
          ),
    ];
    if (items.isEmpty) return;

    final token = ++_batchProbeToken;
    for (final item in items) {
      _probeStates.remove(item.key);
    }
    _batchProbe = BatchProbeProgress(
      listID: list.id,
      completed: 0,
      total: items.length,
    );
    _probeVersion++;
    _changed();

    try {
      for (var i = 0; i < items.length; i++) {
        if (_batchProbeToken != token) return;
        final item = items[i];
        await _executeSingleProbe(
          key: item.key,
          host: item.host,
          target: item.target,
          batchToken: token,
        );
        if (_batchProbeToken != token) return;
        _batchProbe = BatchProbeProgress(
          listID: list.id,
          completed: i + 1,
          total: items.length,
        );
        _probeVersion++;
        _changed();
      }
    } finally {
      if (_batchProbeToken == token && _batchProbe != null) {
        _batchProbe = null;
        _probeVersion++;
        _changed();
      }
    }
  }

  Future<void> _executeSingleProbe({
    required String key,
    required String host,
    required RuleTarget target,
    int? batchToken,
  }) async {
    final exitName = target.isDirect ? 'Direct' : targetName(target);
    if (!globalState.isRunning) {
      _probeStates[key] = HostProbeFailed(
        host: host,
        exitName: exitName,
        reason: 'Turn Wayfork on to test',
      );
      _probeVersion++;
      _changed();
      return;
    }
    final inactive = _probeExitInactiveReason(target);
    if (inactive != null) {
      _probeStates[key] = HostProbeFailed(
        host: host,
        exitName: exitName,
        reason: inactive,
      );
      _probeVersion++;
      _changed();
      return;
    }

    _activeProbeKey = key;
    _probeStates[key] = HostProbeRunning(host: host, exitName: exitName);
    _probeVersion++;
    _changed();

    try {
      final result = await _client.probe(
        ProbeRequest(host: host, exitTag: target.outboundTag),
      );
      if (_activeProbeKey != key) return;
      if (batchToken != null && _batchProbeToken != batchToken) return;
      if (result.ok && result.milliseconds != null) {
        final memberName = result.activeMember == null
            ? null
            : _store.tunnel(result.activeMember!)?.name;
        _probeStates[key] = HostProbeReachable(
          host: host,
          exitName: exitName,
          milliseconds: result.milliseconds!,
          memberName: memberName,
        );
      } else {
        _probeStates[key] = HostProbeFailed(
          host: host,
          exitName: exitName,
          reason: _formatProbeFailure(result, target, exitName),
        );
      }
    } catch (error) {
      if (_activeProbeKey != key) return;
      if (batchToken != null && _batchProbeToken != batchToken) return;
      final message = error is ServiceException
          ? error.message
          : error.toString();
      _probeStates[key] = HostProbeFailed(
        host: host,
        exitName: exitName,
        reason: message,
      );
    } finally {
      if (_activeProbeKey == key) {
        _activeProbeKey = null;
        _probeVersion++;
        _changed();
      }
    }
  }

  String _formatProbeFailure(
    ProbeResult result,
    RuleTarget target,
    String exitName,
  ) {
    final sample = _exitLatencySample(target);
    final timeoutSec = LatencyProbe.onDemandTimeout.inSeconds;
    switch (result.error) {
      case ProbeErrorKind.notRunning:
        return 'Wayfork is not running';
      case ProbeErrorKind.busy:
        return 'Another test is already running';
      case ProbeErrorKind.invalidHost:
        return 'Not a valid hostname';
      case ProbeErrorKind.invalidExit:
        return result.message ?? '$exitName is not active right now';
      case ProbeErrorKind.timeout:
        if (sample?.milliseconds case final ms?) {
          return 'no answer in $timeoutSec s — $exitName itself is fine ($ms ms)';
        }
        if (sample?.unreachable == true) {
          return '$exitName is not reachable right now';
        }
        return 'no answer in $timeoutSec s';
      case ProbeErrorKind.failed || null:
        if (sample?.unreachable == true) {
          return '$exitName is not reachable right now';
        }
        if (sample?.milliseconds case final ms?) {
          final detail = result.message;
          if (detail != null && detail.isNotEmpty) {
            return '$detail — $exitName itself is fine ($ms ms)';
          }
          return 'no answer from the site — $exitName itself is fine ($ms ms)';
        }
        return result.message ?? 'connection failed';
    }
  }

  LatencySample? _exitLatencySample(RuleTarget target) => switch (target) {
    RuleTargetDirect() => null,
    RuleTargetTunnel(:final tunnelID) => () {
      final tunnel = _store.tunnel(tunnelID);
      return tunnel == null ? null : latency(tunnel);
    }(),
    RuleTargetGroup(:final groupID) => () {
      final group = _store.group(groupID);
      if (group == null) return null;
      final member = activeMember(group);
      return member == null ? null : latency(member);
    }(),
  };
}
