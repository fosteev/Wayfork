import 'dart:async';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:wayfork/app/model/app_model.dart';
import 'package:wayfork/app/services/diagnostics_exporter.dart';
import 'package:wayfork/app/services/file_picker.dart';
import 'package:wayfork/app/services/log_center.dart';
import 'package:wayfork/app/ui/app_actions.dart';
import 'package:wayfork/app/ui/app_scope.dart';
import 'package:wayfork/app/ui/backup_dialogs.dart';
import 'package:wayfork/app/ui/widgets/components.dart';
import 'package:wayfork/core/app/block_list_update_text.dart';
import 'package:wayfork/core/app/import_export.dart';
import 'package:wayfork/core/app/feature_text.dart';
import 'package:wayfork/core/app/status_text.dart';
import 'package:wayfork/core/ipc/payloads.dart';
import 'package:wayfork/core/model/settings.dart';
import 'package:wayfork/core/support/probe_url_validation.dart';

part 'block_list_rows.dart';

/// General (docs/design/prototype/windows.html, board 6): the settings of the
/// macOS General pane retitled for Windows — "Launch at login" becomes
/// *Start at sign-in*, the helper block becomes the **service** block (which
/// runs as LocalSystem and is repaired by the installer, not by the app).
class GeneralPage extends StatefulWidget {
  const GeneralPage({
    required this.picker,
    this.diagnostics = const DiagnosticsExporter(),
    this.openFolder = openFolderInExplorer,
    this.openSettings = openInstalledApps,
    this.reveal = revealInExplorer,
    super.key,
  });

  /// The save and open dialogs of Backup and Export Diagnostics.
  final FilePicker picker;

  /// Builds the diagnostics bundle; injected in the tests, which have no
  /// `ipconfig` to run.
  final DiagnosticsExporter diagnostics;

  /// Seams for the tests: all three shell out to Explorer on Windows.
  final Future<void> Function(String path) openFolder;
  final Future<void> Function() openSettings;
  final Future<void> Function(String path) reveal;

  @override
  State<GeneralPage> createState() => _GeneralPageState();
}

class _GeneralPageState extends State<GeneralPage> {
  final _dns = TextEditingController();
  final _dnsFocus = FocusNode();
  String? _dnsError;
  final _probeURL = TextEditingController();
  final _probeURLFocus = FocusNode();
  String? _probeURLError;
  String? _lastProbeURL;
  bool _loaded = false;

  /// Which resolver mode the radio group shows. Kept here rather than derived
  /// from the settings: picking *Custom* has to enable the field before there
  /// are any servers to store.
  bool _customDNS = false;

  /// Which probe mode the radio group shows. Kept here so switching to
  /// *Custom* enables the field before a valid HTTPS URL is committed.
  bool _useCustomProbeURL = false;

  /// The last `AppNavigator.diagnosticsToken` this page acted on: the tray and
  /// the alert button land here and expect the sheet to be open.
  int _diagnosticsToken = 0;
  bool _exporting = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final token = NavigationScope.of(context).diagnosticsToken;
    if (token != _diagnosticsToken) {
      _diagnosticsToken = token;
      if (token != 0) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(_exportDiagnostics()),
        );
      }
    }
    final settings = AppScope.of(context).settings;
    if (!_loaded) {
      _loaded = true;
      final directDNS = settings.directDNS;
      if (directDNS case DirectDNSCustom(:final servers)) {
        _customDNS = true;
        _dns.text = servers.join(', ');
      }
      _syncProbeURL(settings.probeURL);
      _dnsFocus.addListener(() {
        if (!_dnsFocus.hasFocus) _commitDNS();
      });
      _probeURLFocus.addListener(() {
        if (!_probeURLFocus.hasFocus && _useCustomProbeURL) {
          _commitProbeURL();
        }
      });
      return;
    }
    if (settings.probeURL != _lastProbeURL) {
      _syncProbeURL(settings.probeURL);
    }
  }

  @override
  void dispose() {
    _dns.dispose();
    _dnsFocus.dispose();
    _probeURL.dispose();
    _probeURLFocus.dispose();
    super.dispose();
  }

  AppModel get _model => AppScope.of(context);

  Future<void> _set(Settings Function(Settings settings) mutate) =>
      _model.updateSettings(mutate);

  void _commitDNS() {
    // The field also commits when it loses focus, which is exactly what
    // switching back to System does — that blur must not undo the switch.
    if (!_customDNS) return;
    final servers = _dns.text
        .split(RegExp('[, ]'))
        .map((server) => server.trim())
        .where((server) => server.isNotEmpty)
        .toList();
    if (servers.isEmpty ||
        servers.any((server) => InternetAddress.tryParse(server) == null)) {
      setState(() {
        _dnsError = servers.isEmpty
            ? 'Enter at least one resolver address'
            : 'Not an IP address';
      });
      return;
    }
    setState(() => _dnsError = null);
    unawaited(
      _set(
        (settings) => settings.copyWith(directDNS: DirectDNSCustom(servers)),
      ),
    );
  }

  void _setCustomDNS(bool custom) {
    setState(() {
      _customDNS = custom;
      _dnsError = null;
    });
    if (custom) {
      _commitDNS();
    } else {
      unawaited(
        _set(
          (settings) => settings.copyWith(directDNS: const DirectDNSSystem()),
        ),
      );
    }
  }

  void _syncProbeURL(String? value) {
    _lastProbeURL = value;
    if (value != null) {
      _useCustomProbeURL = true;
      _probeURL.text = value;
    } else {
      _useCustomProbeURL = false;
      _probeURL.text = '';
    }
    _probeURLError = null;
  }

  void _commitProbeURL() {
    if (!_useCustomProbeURL) return;
    switch (ProbeURLValidation.validate(_probeURL.text)) {
      case ProbeURLValid(:final value):
        _probeURL.text = value;
        setState(() => _probeURLError = null);
        if (_model.settings.probeURL != value) {
          _lastProbeURL = value;
          unawaited(_set((settings) => settings.copyWith(probeURL: value)));
        }
      case ProbeURLInvalid(:final error):
        setState(() => _probeURLError = error.description);
    }
  }

  void _setUseCustomProbeURL(bool custom) {
    if (!custom) {
      setState(() {
        _useCustomProbeURL = false;
        _probeURLError = null;
      });
      if (_model.settings.probeURL != null) {
        _lastProbeURL = null;
        unawaited(_set((settings) => settings.copyWith(clearProbeURL: true)));
      }
    } else {
      setState(() => _useCustomProbeURL = true);
    }
  }

  /// Backup › Export…: the options sheet, the save dialog, the write.
  Future<void> _exportStore() async {
    final model = _model;
    final includeSecrets = await showExportDialog(
      context,
      tunnels: model.store.tunnels.length,
      rules: model.store.rules.length,
    );
    if (includeSecrets == null) return;
    final path = await widget.picker.saveFile(
      label: 'Wayfork export',
      extensions: const ['json'],
      suggestedName: AppModelImportExport.exportFileName,
      confirmButtonText: 'Export',
    );
    if (path == null) return;
    await model.exportStoreTo(path, includeSecrets: includeSecrets);
  }

  /// Backup › Import…: the open dialog, the summary, Replace all / Merge.
  Future<void> _importStore() async {
    final model = _model;
    final path = await widget.picker.openFile(
      label: 'Wayfork export',
      extensions: const ['json'],
      confirmButtonText: 'Import',
    );
    if (path == null) return;
    final document = await model.readImport(path);
    if (document == null || !mounted) return;
    final mode = await showImportDialog(
      context,
      StoreImporter.preview(document),
    );
    if (mode == null) return;
    await model.performImport(document, mode);
  }

  /// "Export Diagnostics…", from the button and from the failed-card action.
  Future<void> _exportDiagnostics() async {
    if (_exporting || !mounted) return;
    _exporting = true;
    try {
      final model = _model;
      final includeServers = await showDiagnosticsDialog(context);
      if (includeServers == null) return;
      final path = await widget.picker.saveFile(
        label: 'Diagnostics archive',
        extensions: const ['zip'],
        suggestedName: widget.diagnostics.suggestedFileName(),
        confirmButtonText: 'Export',
      );
      if (path == null) return;
      final written = await widget.diagnostics.export(
        model,
        path: path,
        includeServerAddresses: includeServers,
      );
      if (written) await widget.reveal(path);
    } finally {
      _exporting = false;
    }
  }

  /// The counterpart of the macOS "Reinstall helper": on Windows the service
  /// belongs to the installer, so the app can only point at it.
  Future<void> _repair() async {
    final confirmed = await showQuestionDialog(
      context,
      title: 'Repair the Wayfork service',
      message:
          'The Wayfork service is installed by the Wayfork installer and runs '
          'as LocalSystem. To reinstall it, open Installed apps, pick Wayfork '
          'and choose Modify → Repair, then reopen Wayfork.',
      confirm: 'Open Installed Apps',
    );
    if (confirmed) await widget.openSettings();
  }

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final settings = model.settings;
    final isCustomDNS = _customDNS;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PageTitle('General'),
          const SizedBox(height: 14),
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _BlockingSection(model: model),
                  _Section(
                    title: 'Startup',
                    children: [
                      _SettingRow(
                        label: 'Open Wayfork at sign-in',
                        child: ToggleSwitch(
                          checked: settings.launchAtLogin,
                          onChanged: (on) => unawaited(
                            _set(
                              (settings) =>
                                  settings.copyWith(launchAtLogin: on),
                            ),
                          ),
                        ),
                      ),
                      _SettingRow(
                        label: 'Turn on when it opens',
                        child: ToggleSwitch(
                          checked: settings.connectOnLaunch,
                          onChanged: (on) => unawaited(
                            _set(
                              (settings) =>
                                  settings.copyWith(connectOnLaunch: on),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  _Section(
                    title: 'Reliability',
                    children: [
                      _SettingRow(
                        label: 'Reconnect tunnels on their own',
                        child: ToggleSwitch(
                          checked: settings.autoReconnect,
                          onChanged: (on) => unawaited(
                            _set(
                              (settings) =>
                                  settings.copyWith(autoReconnect: on),
                            ),
                          ),
                        ),
                      ),
                      _SettingRow(
                        label: 'Notify me when a tunnel stops working',
                        child: ToggleSwitch(
                          checked: settings.notifyOnTunnelFailure,
                          onChanged: (on) => unawaited(
                            _set(
                              (settings) =>
                                  settings.copyWith(notifyOnTunnelFailure: on),
                            ),
                          ),
                        ),
                      ),
                      _SettingRow(
                        label: 'Tunnel check',
                        hint: _useCustomProbeURL
                            ? null
                            : 'Cloudflare, with Google as fallback.',
                        child: Row(
                          children: [
                            RadioGroup<bool>(
                              groupValue: _useCustomProbeURL,
                              onChanged: (custom) =>
                                  _setUseCustomProbeURL(custom ?? false),
                              child: const Row(
                                children: [
                                  RadioButton(
                                    value: false,
                                    content: Text('Default'),
                                  ),
                                  SizedBox(width: 14),
                                  RadioButton(
                                    value: true,
                                    content: Text('Custom'),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 240,
                              child: FieldWithError(
                                error: _probeURLError,
                                child: TextBox(
                                  controller: _probeURL,
                                  focusNode: _probeURLFocus,
                                  enabled: _useCustomProbeURL,
                                  placeholder:
                                      'https://example.com/generate_204',
                                  onSubmitted: (_) => _commitProbeURL(),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  _Section(
                    title: 'DNS',
                    children: [
                      _SettingRow(
                        label: 'Use Wayfork as the system resolver while On',
                        hint:
                            'Points the adapters at Wayfork so a router or a '
                            'stale resolver cannot route around the rules.',
                        child: ToggleSwitch(
                          checked: settings.overrideSystemDNS,
                          onChanged: (on) => unawaited(
                            _set(
                              (settings) =>
                                  settings.copyWith(overrideSystemDNS: on),
                            ),
                          ),
                        ),
                      ),
                      _SettingRow(
                        label: 'DNS for sites outside tunnels',
                        hint:
                            "Sites that go through a tunnel always use that tunnel's DNS",
                        child: Row(
                          children: [
                            RadioGroup<bool>(
                              groupValue: isCustomDNS,
                              onChanged: (custom) =>
                                  _setCustomDNS(custom ?? false),
                              child: const Row(
                                children: [
                                  RadioButton(
                                    value: false,
                                    content: Text('Same as Windows'),
                                  ),
                                  SizedBox(width: 14),
                                  RadioButton(
                                    value: true,
                                    content: Text('Custom'),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 190,
                              child: FieldWithError(
                                error: _dnsError,
                                child: TextBox(
                                  controller: _dns,
                                  focusNode: _dnsFocus,
                                  enabled: isCustomDNS,
                                  placeholder: '1.1.1.1, 9.9.9.9',
                                  onSubmitted: (_) => _commitDNS(),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  _Section(
                    title: 'Logs',
                    children: [
                      _SettingRow(
                        label: 'Detail',
                        hint: settings.logLevel == LogLevel.debug
                            ? '"Everything" may include the names of sites you open.'
                            : null,
                        child: SizedBox(
                          width: 130,
                          child: ComboBox<LogLevel>(
                            isExpanded: true,
                            value: settings.logLevel,
                            items: [
                              for (final level in LogLevel.values)
                                ComboBoxItem(
                                  value: level,
                                  child: Text(_levelTitle(level)),
                                ),
                            ],
                            onChanged: (level) => unawaited(
                              _set(
                                (settings) =>
                                    settings.copyWith(logLevel: level),
                              ),
                            ),
                          ),
                        ),
                      ),
                      _SettingRow(
                        label: 'Keep logs for',
                        child: Row(
                          children: [
                            SizedBox(
                              width: 110,
                              child: NumberBox<int>(
                                value: settings.logRetentionDays,
                                min: 1,
                                max: 365,
                                clearButton: false,
                                mode: SpinButtonPlacementMode.inline,
                                onChanged: (days) => unawaited(
                                  _set(
                                    (settings) => settings.copyWith(
                                      logRetentionDays: days?.clamp(1, 365),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            SecondaryText('days'),
                            const SizedBox(width: 14),
                            Button(
                              onPressed: () => unawaited(
                                widget.openFolder(
                                  model.logs.directory?.path ??
                                      LogCenter.defaultDirectory().path,
                                ),
                              ),
                              child: const Text('Open Logs Folder'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  _Section(
                    title: 'Service & About',
                    children: [
                      _ServiceRow(onRepair: () => unawaited(_repair())),
                      _SettingRow(
                        label: 'Wayfork ${model.appVersion}',
                        hint: _binaryVersions(model.serviceInfo),
                        child: Button(
                          onPressed: () => unawaited(_exportDiagnostics()),
                          child: const Text('Export Diagnostics…'),
                        ),
                      ),
                    ],
                  ),
                  _Section(
                    title: 'Backup',
                    children: [
                      _SettingRow(
                        label: 'Tunnels and rules',
                        hint:
                            'wayfork-export.json carries tunnels, rules and '
                            'settings between machines.',
                        child: Row(
                          children: [
                            Button(
                              onPressed: () => unawaited(_exportStore()),
                              child: const Text('Export…'),
                            ),
                            const SizedBox(width: 8),
                            Button(
                              onPressed: () => unawaited(_importStore()),
                              child: const Text('Import…'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The pinned binaries the service reports (the prototype's About line).
  static String _binaryVersions(DaemonInfo? info) {
    if (info == null) return 'service not connected';
    final singBox = info.singBoxVersion.isEmpty
        ? 'sing-box ?'
        : 'sing-box ${info.singBoxVersion}';
    final openVPN = info.openVPNVersion.isEmpty
        ? 'OpenVPN ?'
        : 'OpenVPN ${info.openVPNVersion}';
    return '$singBox · $openVPN';
  }
}

/// Glyph, state and version of the Windows service, with the repair the
/// installer owns.
class _ServiceRow extends StatelessWidget {
  const _ServiceRow({required this.onRepair});

  final VoidCallback onRepair;

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final issue = model.serviceIssue;
    final info = model.serviceInfo;
    final theme = FluentTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          StatusGlyphView(
            glyph: switch (issue?.needsRepair) {
              null => StatusGlyph.up,
              true => StatusGlyph.failed,
              false => StatusGlyph.transitioning,
            },
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              issue?.message ?? 'Wayfork service running',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: issue?.needsRepair ?? false
                    ? theme.resources.systemFillColorCritical
                    : null,
              ),
            ),
          ),
          if (issue == null && info != null) ...[
            const SizedBox(width: 6),
            SecondaryText('· v${info.version} · LocalSystem'),
          ],
          const Spacer(),
          Button(onPressed: onRepair, child: const Text('Repair…')),
        ],
      ),
    );
  }
}

/// A titled group of setting rows.
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6, left: 2),
          child: SecondaryText(title),
        ),
        GroupCard(children: children),
      ],
    ),
  );
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({required this.label, required this.child, this.hint});

  final String label;
  final String? hint;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
              if (hint case final hint?) ...[
                const SizedBox(height: 2),
                SecondaryText(hint, maxLines: 2, overflow: TextOverflow.clip),
              ],
            ],
          ),
        ),
        const SizedBox(width: 12),
        child,
      ],
    ),
  );
}

String _levelTitle(LogLevel level) => StatusText.logDetailName(level);

/// General › Blocking (F18): the switch with its one-line hint, and the
/// *Never block* chips.
class _BlockingSection extends StatefulWidget {
  const _BlockingSection({required this.model});

  final AppModel model;

  @override
  State<_BlockingSection> createState() => _BlockingSectionState();
}

class _BlockingSectionState extends State<_BlockingSection> {
  final _exception = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _exception.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final message = await widget.model.addBlockException(_exception.text);
    if (!mounted) return;
    setState(() {
      _error = message;
      if (message == null) _exception.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final theme = FluentTheme.of(context);
    final info = model.blockList;
    final settings = model.settings;
    return _Section(
      title: 'Blocking',
      children: [
        _SettingRow(
          label: 'Block ads and trackers',
          hint: model.blockListHint,
          child: ToggleSwitch(
            checked: settings.blockList.isEnabled,
            onChanged: info.isAvailable
                ? (on) => unawaited(model.setBlockList(enabled: on))
                : null,
          ),
        ),
        _BlockListRows(model: model),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Never block'),
                    SizedBox(height: 2),
                    SecondaryText(BlockListText.exceptionsHint),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (settings.blockList.exceptions.isNotEmpty)
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final host in settings.blockList.exceptions)
                            _ExceptionChip(
                              host: host,
                              onRemove: () =>
                                  unawaited(model.removeBlockException(host)),
                            ),
                        ],
                      ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 200,
                          child: TextBox(
                            controller: _exception,
                            placeholder: 'Add a site…',
                            onSubmitted: (_) => unawaited(_add()),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Button(
                          onPressed: () => unawaited(_add()),
                          child: const Text('Add'),
                        ),
                      ],
                    ),
                    if (_error case final error?)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: SecondaryText(
                          error,
                          color: theme.resources.systemFillColorCritical,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ExceptionChip extends StatelessWidget {
  const _ExceptionChip({required this.host, required this.onRemove});

  final String host;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 3, 4, 3),
      decoration: BoxDecoration(
        color: theme.resources.controlAltFillColorSecondary,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MonoText(host),
          const SizedBox(width: 4),
          Tooltip(
            message: 'Remove $host',
            child: IconButton(
              icon: const Icon(FluentIcons.chrome_close, size: 8),
              onPressed: onRemove,
            ),
          ),
        ],
      ),
    );
  }
}
