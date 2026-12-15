import 'package:wayfork/core/support/uuid.dart';

enum RuleMatch {
  suffix('suffix'),
  exact('exact'),
  wildcard('wildcard'),
  app('app'),
  ip('ip');

  const RuleMatch(this.jsonValue);

  final String jsonValue;

  static const typedCases = [suffix, exact, wildcard, ip];

  bool get isApp => this == app;
  bool get isIP => this == ip;

  static RuleMatch fromJson(Object? value) {
    if (value is String) {
      for (final match in values) {
        if (match.jsonValue == value) return match;
      }
    }
    throw FormatException('Unknown rule match: $value');
  }
}

/// F23: the transport an app or IP rule is narrowed to; null on a rule means both.
enum RuleNetwork {
  tcp('tcp'),
  udp('udp');

  const RuleNetwork(this.jsonValue);

  final String jsonValue;

  static RuleNetwork fromJson(Object? value) {
    if (value is String) {
      for (final network in values) {
        if (network.jsonValue == value) return network;
      }
    }
    throw FormatException('Unknown rule network: $value');
  }

  /// Domain rules feed DNS and are never narrowed: only app and IP rules keep a network.
  static RuleNetwork? normalized(RuleNetwork? network, RuleMatch match) =>
      match.isApp || match.isIP ? network : null;
}

sealed class RuleTarget {
  const RuleTarget();

  String? get tunnelID;

  /// F16: the group this target names, null otherwise.
  String? get groupID;

  /// The tunnel or group id; null for Direct.
  String? get exitID => tunnelID ?? groupID;
  bool get isDirect;

  /// sing-box outbound tag (`direct`, `t-<id>`, or `g-<id>`).
  String get outboundTag => switch (this) {
    RuleTargetDirect() => 'direct',
    RuleTargetTunnel(:final tunnelID) => 't-$tunnelID',
    RuleTargetGroup(:final groupID) => 'g-$groupID',
  };
}

/// A rule routed through a tunnel group (F16).
final class RuleTargetGroup extends RuleTarget {
  RuleTargetGroup(String groupID) : groupID = _uuid(groupID, 'groupID');

  @override
  final String groupID;

  @override
  String? get tunnelID => null;

  @override
  bool get isDirect => false;

  @override
  bool operator ==(Object other) =>
      other is RuleTargetGroup && groupID == other.groupID;

  @override
  int get hashCode => groupID.hashCode ^ 0x5a5a;
}

final class RuleTargetTunnel extends RuleTarget {
  RuleTargetTunnel(String tunnelID) : tunnelID = _uuid(tunnelID, 'tunnelID');

  @override
  final String tunnelID;

  @override
  String? get groupID => null;

  @override
  bool get isDirect => false;

  @override
  bool operator ==(Object other) =>
      other is RuleTargetTunnel && tunnelID == other.tunnelID;

  @override
  int get hashCode => tunnelID.hashCode;
}

final class RuleTargetDirect extends RuleTarget {
  const RuleTargetDirect();

  @override
  String? get tunnelID => null;

  @override
  String? get groupID => null;

  @override
  bool get isDirect => true;

  @override
  bool operator ==(Object other) => other is RuleTargetDirect;

  @override
  int get hashCode => 0;
}

final class Rule {
  factory Rule({
    String? id,
    required String pattern,
    RuleMatch match = RuleMatch.suffix,
    RuleTarget? target,
    String? listID,
    bool isEnabled = true,
    String? note,
    RuleNetwork? network,
  }) => Rule._(
    id: _uuid(id ?? Uuid.generate(), 'id'),
    pattern: pattern,
    match: match,
    target: target,
    listID: listID == null ? null : _uuid(listID, 'listID'),
    isEnabled: isEnabled,
    note: note,
    network: RuleNetwork.normalized(network, match),
  );

  factory Rule.tunnel({
    String? id,
    required String pattern,
    RuleMatch match = RuleMatch.suffix,
    required String tunnelID,
    bool isEnabled = true,
    String? note,
    RuleNetwork? network,
  }) => Rule(
    id: id,
    pattern: pattern,
    match: match,
    target: RuleTargetTunnel(tunnelID),
    isEnabled: isEnabled,
    note: note,
    network: network,
  );

  const Rule._({
    required this.id,
    required this.pattern,
    required this.match,
    required this.target,
    required this.listID,
    required this.isEnabled,
    required this.note,
    required this.network,
  });

  factory Rule.fromJson(Map<String, Object?> json) {
    final targetName = json['target'];
    final bindings = [
      'target',
      'tunnelID',
      'groupID',
    ].where(json.containsKey).toList();
    if (bindings.length > 1 || bindings.any((key) => json[key] == null)) {
      throw const FormatException('Conflicting rule bindings');
    }
    final RuleTarget? target;
    if (targetName != null) {
      if (targetName != 'direct') {
        throw FormatException('Unknown rule target "$targetName"');
      }
      target = const RuleTargetDirect();
    } else if (json['tunnelID'] case final String tunnelID) {
      target = RuleTargetTunnel(tunnelID);
    } else if (json['groupID'] case final String groupID) {
      target = RuleTargetGroup(groupID);
    } else {
      if (json['listID'] == null) {
        throw const FormatException('Inherited rule needs listID');
      }
      target = null;
    }
    return Rule(
      id: _requiredString(json, 'id'),
      listID: _optionalString(json, 'listID'),
      pattern: _requiredString(json, 'pattern'),
      match: RuleMatch.fromJson(json['match']),
      target: target,
      isEnabled: _requiredBool(json, 'isEnabled'),
      note: _optionalString(json, 'note'),
      network: json['network'] == null
          ? null
          : RuleNetwork.fromJson(json['network']),
    );
  }

  final String id;
  final String pattern;
  final RuleMatch match;
  final RuleTarget? target;
  final String? listID;
  bool get isPinned => target != null;
  final bool isEnabled;
  final String? note;

  /// F23: tcp or udp for an app or IP rule narrowed to one transport; null = both.
  final RuleNetwork? network;

  String? get tunnelID => target?.tunnelID;

  /// The tunnel or group this rule routes to; null for an exception (F16).
  String? get exitID => target?.exitID;
  bool get isException => target?.isDirect == true;
  bool get isApp => match.isApp;
  bool get isIP => match.isIP;

  /// Concrete hostname suitable for an on-demand probe (F14 / L2), or null for
  /// app, IP, single-label, or mid-pattern wildcard rules. Leading `*.`
  /// wildcards probe the apex domain so rules like `*.example.com` can be tested.
  String? get probeHost => switch (match) {
    RuleMatch.exact ||
    RuleMatch.suffix => pattern.contains('.') ? pattern : null,
    RuleMatch.wildcard => () {
      if (!pattern.startsWith('*.')) return null;
      final apex = pattern.substring(2);
      return !apex.contains('*') && apex.contains('.') ? apex : null;
    }(),
    RuleMatch.app || RuleMatch.ip => null,
  };

  Map<String, Object?> toJson() => {
    'id': Uuid.encode(id),
    if (listID != null) 'listID': Uuid.encode(listID!),
    'pattern': pattern,
    'match': match.jsonValue,
    if (target case RuleTargetTunnel(:final tunnelID))
      'tunnelID': Uuid.encode(tunnelID)
    else if (target case RuleTargetGroup(:final groupID))
      'groupID': Uuid.encode(groupID)
    else if (target is RuleTargetDirect)
      'target': 'direct',
    'isEnabled': isEnabled,
    if (note != null) 'note': note,
    if (network != null) 'network': network!.jsonValue,
  };

  Rule copyWith({
    String? id,
    String? pattern,
    RuleMatch? match,
    Object? target = _unset,
    Object? listID = _unset,
    bool? isEnabled,
    Object? note = _unset,
    Object? network = _unset,
  }) => Rule(
    id: id ?? this.id,
    pattern: pattern ?? this.pattern,
    match: match ?? this.match,
    target: identical(target, _unset) ? this.target : target as RuleTarget?,
    listID: identical(listID, _unset) ? this.listID : listID as String?,
    isEnabled: isEnabled ?? this.isEnabled,
    note: identical(note, _unset) ? this.note : note as String?,
    network: identical(network, _unset)
        ? this.network
        : network as RuleNetwork?,
  );

  @override
  bool operator ==(Object other) =>
      other is Rule &&
      id == other.id &&
      pattern == other.pattern &&
      match == other.match &&
      target == other.target &&
      listID == other.listID &&
      isEnabled == other.isEnabled &&
      note == other.note &&
      network == other.network;

  @override
  int get hashCode =>
      Object.hash(id, pattern, match, target, listID, isEnabled, note, network);
}

const _unset = Object();

String _uuid(String value, String name) {
  final normalized = Uuid.normalize(value);
  if (normalized == null) throw FormatException('$name must be a UUID');
  return normalized;
}

String _requiredString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is String) return value;
  throw FormatException('$key must be a string');
}

String? _optionalString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null || value is String) return value as String?;
  throw FormatException('$key must be a string or null');
}

bool _requiredBool(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is bool) return value;
  throw FormatException('$key must be a boolean');
}
