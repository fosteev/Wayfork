// Standalone Windows CI entry point. Load the real plugin without starting
// Wayfork, contacting its service or registering a notification icon.
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:wayfork/app/services/tray_backend.dart';
import 'package:wayfork/app/services/tray_menu.dart';
import 'package:win32/win32.dart' show GetCurrentProcess;

final _getGuiResources = DynamicLibrary.open('user32.dll')
    .lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>(
      'GetGuiResources',
    );

int _userObjects() {
  const grUserObjects = 1;
  final count = _getGuiResources(GetCurrentProcess().address, grUserObjects);
  if (count == 0) throw StateError('GetGuiResources failed');
  return count;
}

// One root, Lists and three route pickers. Each replacement used to leak four
// USER objects regardless of how many items the pickers contained.
List<TrayMenuEntry> _menu(int latency) => [
  TrayMenuItem(
    key: 'lists',
    label: 'Lists',
    submenu: [
      for (var i = 0; i < 3; i++)
        TrayMenuItem(
          key: 'list.$i',
          label: 'List $i',
          submenu: [
            TrayMenuItem(key: 'route.$i', label: 'Tunnel · $latency ms'),
          ],
        ),
    ],
  ),
];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final backend = TrayManagerBackend();
    await backend.setMenu(_menu(10));
    final initial = _userObjects();
    for (var i = 0; i < 100; i++) {
      await backend.setMenu(_menu(11 - i % 2));
    }
    final replaced = _userObjects();
    await backend.dispose();
    final disposed = _userObjects();
    debugPrintSynchronously(
      'Tray USER objects $initial -> $replaced -> $disposed',
    );
    // Allow a little unrelated Flutter activity during the loop. The last
    // tree must release all five handles on explicit plugin destruction.
    if (replaced > initial + 2 || disposed > replaced - 5) {
      throw StateError('Tray menu handles survived replacement or disposal');
    }
  } catch (error, stack) {
    debugPrintSynchronously('$error\n$stack');
    exit(1);
  }
  exit(0);
}
