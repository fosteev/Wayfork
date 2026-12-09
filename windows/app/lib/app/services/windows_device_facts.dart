import 'dart:io';

import 'package:wayfork/app/services/windows_registry.dart';
import 'package:wayfork/core/links/subscription_device_id.dart';

/// This PC as the subscription device headers describe it
/// (docs/design/08-windows.md, "Device-limited subscriptions"): `MachineGuid`,
/// the BIOS product name and the Windows version, all readable by a standard
/// user. Anything unreadable is left out rather than guessed.
abstract final class WindowsDeviceFacts {
  static const _cryptography = r'SOFTWARE\Microsoft\Cryptography';
  static const _bios = r'HARDWARE\DESCRIPTION\System\BIOS';
  static const _currentVersion =
      r'SOFTWARE\Microsoft\Windows NT\CurrentVersion';

  static DeviceFacts read() {
    if (!Platform.isWindows) {
      return const DeviceFacts(machineId: null, os: 'Windows', osVersion: '');
    }
    return DeviceFacts(
      machineId: WindowsRegistry.readMachineString(
        _cryptography,
        'MachineGuid',
      ),
      os: 'Windows',
      osVersion: _osVersion(),
      model: WindowsRegistry.readMachineString(
        _bios,
        'SystemProductName',
      )?.trim(),
    );
  }

  /// `major.minor.build`, e.g. `10.0.26100`. The registry numbers are what
  /// `RtlGetVersion` reports, without the compatibility shims of
  /// `GetVersionEx`; `Platform.operatingSystemVersion` is the fallback.
  static String _osVersion() {
    final major = WindowsRegistry.readMachineDword(
      _currentVersion,
      'CurrentMajorVersionNumber',
    );
    final minor = WindowsRegistry.readMachineDword(
      _currentVersion,
      'CurrentMinorVersionNumber',
    );
    final build = WindowsRegistry.readMachineString(
      _currentVersion,
      'CurrentBuildNumber',
    );
    if (major != null && minor != null && build != null) {
      return '$major.$minor.$build';
    }
    final match = RegExp(
      r'(\d+)\.(\d+)\s*\(Build (\d+)\)',
    ).firstMatch(Platform.operatingSystemVersion);
    return match == null
        ? Platform.operatingSystemVersion
        : '${match[1]}.${match[2]}.${match[3]}';
  }
}
