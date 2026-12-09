import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The device ID a subscription fetch sends as `x-hwid`
/// (docs/design/04-tunnels.md, "Device ID and provider notices"). Dart twin of
/// Swift's `SubscriptionDeviceID`, replaying `fixtures/links/device-id.json`.
/// Derived on every fetch, never stored: the same machine and provider host
/// always give the same ID, two hosts give unrelated ones, and the raw machine
/// ID never leaves the computer.
abstract final class SubscriptionDeviceId {
  static const _label = 'wayfork-hwid-v1';
  static const _length = 32;

  static String derive({required String machineId, required String host}) {
    final input = <int>[
      ...utf8.encode(_label),
      0,
      ...utf8.encode(machineId.trim().toLowerCase()),
      0,
      ...utf8.encode(host.trim().toLowerCase()),
    ];
    return sha256.convert(input).toString().substring(0, _length);
  }
}

/// What the device headers say about this computer. [machineId] is null when
/// it cannot be read; the fetch then goes out without `x-hwid`. The platform
/// reads live in the app layer (`app/services/windows_device_facts.dart`).
final class DeviceFacts {
  const DeviceFacts({
    required this.machineId,
    required this.os,
    required this.osVersion,
    this.model,
  });

  final String? machineId;
  final String os;
  final String osVersion;
  final String? model;

  /// The Remnawave / Happ device header set for a fetch from [host]. Only
  /// `x-hwid` is required by the panels; the rest label the device in the
  /// provider's device list.
  Map<String, String> headers(String host) {
    final machineId = this.machineId;
    final model = this.model;
    return {
      if (machineId != null && machineId.isNotEmpty)
        'x-hwid': SubscriptionDeviceId.derive(machineId: machineId, host: host),
      'x-device-os': os,
      'x-ver-os': osVersion,
      if (model != null && model.isNotEmpty) 'x-device-model': model,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is DeviceFacts &&
      machineId == other.machineId &&
      os == other.os &&
      osVersion == other.osVersion &&
      model == other.model;

  @override
  int get hashCode => Object.hash(machineId, os, osVersion, model);
}
