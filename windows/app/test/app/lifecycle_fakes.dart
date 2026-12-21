import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:wayfork/app/services/file_picker.dart';
import 'package:wayfork/app/services/running_apps.dart';
import 'package:wayfork/app/services/tray_backend.dart';
import 'package:wayfork/app/services/tray_menu.dart';
import 'package:wayfork/app/services/window_backend.dart';
import 'package:wayfork/core/app/running_app.dart';

/// Records what the tray was asked to display and replays its events.
final class FakeTrayBackend implements TrayBackend {
  final icons = <String>[];
  final toolTips = <String>[];
  final menus = <List<TrayMenuEntry>>[];
  int popUps = 0;
  int disposals = 0;

  /// Holds [popUpMenu] open until completed, like a menu on screen.
  Completer<void>? menuOpen;

  /// Thrown by [setIcon] when set (a shell that refuses the icon).
  Object? iconFailure;
  Object? menuFailure;

  VoidCallback? _onActivate;
  VoidCallback? _onMenuRequested;
  TrayCommandSink? _onCommand;

  List<TrayMenuEntry> get menu => menus.isEmpty ? const [] : menus.last;
  String? get icon => icons.isEmpty ? null : icons.last;
  String? get toolTip => toolTips.isEmpty ? null : toolTips.last;

  void activate() => _onActivate?.call();
  void requestMenu() => _onMenuRequested?.call();
  void send(TrayCommand command) => _onCommand?.call(command);

  /// Clicks the entry with this key, submenus included.
  void click(String key) {
    final item = _find(menu, key);
    if (item == null) throw StateError('no tray item "$key"');
    final command = item.command;
    if (command == null) throw StateError('tray item "$key" has no command');
    send(command);
  }

  TrayMenuItem? _find(List<TrayMenuEntry> entries, String key) {
    for (final entry in entries) {
      if (entry is! TrayMenuItem) continue;
      if (entry.key == key) return entry;
      final submenu = entry.submenu;
      if (submenu == null) continue;
      final found = _find(submenu, key);
      if (found != null) return found;
    }
    return null;
  }

  @override
  Future<void> start({
    required VoidCallback onActivate,
    required VoidCallback onMenuRequested,
    required TrayCommandSink onCommand,
  }) async {
    _onActivate = onActivate;
    _onMenuRequested = onMenuRequested;
    _onCommand = onCommand;
  }

  @override
  Future<void> setIcon(String asset) async {
    final failure = iconFailure;
    if (failure != null) throw failure;
    icons.add(asset);
  }

  @override
  Future<void> setToolTip(String toolTip) async => toolTips.add(toolTip);

  @override
  Future<void> setMenu(List<TrayMenuEntry> entries) async {
    final failure = menuFailure;
    if (failure != null) throw failure;
    menus.add(entries);
  }

  @override
  Future<void> popUpMenu() async {
    popUps += 1;
    await menuOpen?.future;
  }

  @override
  Future<void> dispose() async => disposals += 1;
}

/// A window that only remembers whether it is up and in front.
final class FakeWindowBackend implements WindowBackend {
  bool visible = false;
  bool focused = false;
  bool destroyed = false;
  int disposals = 0;
  VoidCallback? _onClose;

  /// The user pressed the caption's close button.
  void close() => _onClose?.call();

  @override
  Future<void> start({
    required bool startHidden,
    required VoidCallback onClose,
  }) async {
    _onClose = onClose;
    visible = !startHidden;
    focused = visible;
  }

  @override
  Future<bool> isVisible() async => visible;

  @override
  Future<bool> isFocused() async => focused;

  @override
  Future<void> show() async {
    visible = true;
  }

  @override
  Future<void> hide() async {
    visible = false;
    focused = false;
  }

  @override
  Future<void> focus() async {
    focused = true;
  }

  @override
  Future<void> destroy() async {
    destroyed = true;
    visible = false;
  }

  @override
  Future<void> dispose() async => disposals += 1;
}

/// Answers the two file dialogs of the `.ovpn` import with canned paths.
final class FakeFilePicker implements FilePicker {
  FakeFilePicker({this.file, this.directory});

  /// What [openFile] returns; null is a cancelled dialog.
  String? file;
  String? directory;

  /// What [saveFile] returns; null is a cancelled dialog.
  String? savePath;
  String? suggestedName;
  int openCalls = 0;
  int directoryCalls = 0;
  int saveCalls = 0;

  @override
  Future<String?> openFile({
    required String label,
    required List<String> extensions,
    String? confirmButtonText,
  }) async {
    openCalls += 1;
    return file;
  }

  @override
  Future<String?> chooseDirectory({String? confirmButtonText}) async {
    directoryCalls += 1;
    return directory;
  }

  @override
  Future<String?> saveFile({
    required String label,
    required List<String> extensions,
    required String suggestedName,
    String? confirmButtonText,
  }) async {
    saveCalls += 1;
    this.suggestedName = suggestedName;
    return savePath;
  }
}

/// Canned answers for the "Application…" picker, without Win32 (F10).
final class FakeRunningApps implements RunningAppSource {
  FakeRunningApps({this.apps = const [], this.background = const []});

  /// What [list] returns without background processes, and the head of what it
  /// returns with them.
  List<RunningApp> apps;

  /// Added on top of [apps] when background processes are asked for.
  List<RunningApp> background;

  /// Thrown instead of answering, for the failure path.
  Object? failure;

  int calls = 0;
  bool? lastIncludedBackground;

  @override
  Future<List<RunningApp>> list({bool includeBackground = false}) async {
    calls += 1;
    lastIncludedBackground = includeBackground;
    if (failure case final failure?) throw failure;
    return includeBackground ? [...apps, ...background] : apps;
  }
}
