import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:wayfork/app/model/app_alert.dart';
import 'package:wayfork/app/model/app_model.dart';
import 'package:wayfork/app/ui/add_link_dialog.dart';
import 'package:wayfork/app/ui/add_wireguard_dialog.dart';
import 'package:wayfork/app/ui/app_scope.dart';
import 'package:wayfork/app/ui/pages/group_details.dart';
import 'package:wayfork/app/ui/pages/tunnel_details.dart';
import 'package:wayfork/app/ui/tunnel_import.dart';
import 'package:wayfork/app/ui/widgets/components.dart';
import 'package:wayfork/core/app/status_text.dart';
import 'package:wayfork/core/model/settings.dart';
import 'package:wayfork/core/model/tunnel.dart';

/// Tunnels (docs/design/prototype/windows.html, board 4): rows that expand in
/// place — no master/detail split — with `+ Add` for the two import paths.
/// A `.ovpn` dropped anywhere in the window lands here as well (the drop
/// target is the shell).
class TunnelsPage extends StatefulWidget {
  const TunnelsPage({required this.importer, super.key});

  final TunnelImporter importer;

  @override
  State<TunnelsPage> createState() => _TunnelsPageState();
}

class _TunnelsPageState extends State<TunnelsPage> {
  Future<void> _addLink() async {
    final model = AppScope.of(context);
    final outcome = await showAddLinkDialog(
      context,
      store: model.store,
      fetch: (url) async {
        final response = await fetchSubscription(url);
        if (!response.sentDeviceId) {
          model.logs.app(
            LogLevel.warning,
            'subscription: no machine id, device headers not sent',
          );
        }
        return response;
      },
    );
    switch (outcome) {
      case null:
        return;
      case AddLinkSingle(:final link):
        final error = await model.addLink(link);
        if (error != null && mounted) {
          model.showAlert(
            AppAlert(title: 'Cannot add the tunnel', message: error),
          );
        }
      case AddLinkSubscription(:final links, :final host):
        // addLinks shows its own alert when it stops early.
        await model.addLinks(links, host: host);
    }
  }

  Future<void> _addWireGuard() async {
    final model = AppScope.of(context);
    final imported = await showAddWireGuardDialog(
      context,
      picker: widget.importer.picker,
    );
    if (imported == null) return;
    final error = await model.addWireGuard(imported.result, imported.name);
    if (error != null && mounted) {
      model.showAlert(AppAlert(title: 'Cannot add the tunnel', message: error));
    }
  }

  /// The expansion is model state (an import and the ✎ of a failed card both
  /// point at a tunnel), but a click here only moves the UI.
  void _toggle(AppModel model, String id) => setState(() {
    model.expandedTunnelID = model.expandedTunnelID == id ? null : id;
  });

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const PageTitle('Tunnels'),
              const Spacer(),
              DropDownButton(
                leading: const Icon(FluentIcons.add, size: 12),
                title: const Text('Add'),
                items: [
                  MenuFlyoutItem(
                    text: const Text('Import OpenVPN Config…'),
                    onPressed: () =>
                        unawaited(widget.importer.importFromPicker()),
                  ),
                  MenuFlyoutItem(
                    text: const Text('Add WireGuard…'),
                    onPressed: () => unawaited(_addWireGuard()),
                  ),
                  MenuFlyoutItem(
                    text: const Text('Add from link…'),
                    onPressed: () => unawaited(_addLink()),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          Expanded(
            child: model.store.tunnels.isEmpty
                ? _emptyState(context)
                : SingleChildScrollView(
                    child: GroupCard(
                      children: [
                        for (final tunnel in model.store.tunnels)
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _TunnelRow(
                                tunnel: tunnel,
                                expanded: model.expandedTunnelID == tunnel.id,
                                onTap: () => _toggle(model, tunnel.id),
                              ),
                              if (model.expandedTunnelID == tunnel.id)
                                switch (tunnel.kind) {
                                  TunnelKindOpenVPN() => OpenVPNDetail(
                                    key: ValueKey('detail-${tunnel.id}'),
                                    tunnel: tunnel,
                                    importer: widget.importer,
                                  ),
                                  TunnelKindWireGuard() => WireGuardDetail(
                                    key: ValueKey('detail-${tunnel.id}'),
                                    tunnel: tunnel,
                                    picker: widget.importer.picker,
                                  ),
                                  _ => LinkDetail(
                                    key: ValueKey('detail-${tunnel.id}'),
                                    tunnel: tunnel,
                                  ),
                                },
                            ],
                          ),
                        // F16: groups after the tunnels, *New group…* last.
                        for (final group in model.store.groups)
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              GroupRow(
                                group: group,
                                expanded: model.expandedTunnelID == group.id,
                                onTap: () => _toggle(model, group.id),
                              ),
                              if (model.expandedTunnelID == group.id)
                                GroupDetail(
                                  key: ValueKey('detail-${group.id}'),
                                  group: group,
                                ),
                            ],
                          ),
                        NewGroupRow(
                          showsHint: model.store.groups.isEmpty,
                          onTap: () => unawaited(showNewGroupDialog(context)),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _emptyState(BuildContext context) => Align(
    alignment: Alignment.topLeft,
    child: SecondaryText(
      'No tunnels yet. Add an OpenVPN file (.ovpn), a WireGuard config or a '
      'link with + Add, or drop a file on the window.',
      maxLines: 3,
      overflow: TextOverflow.clip,
    ),
  );
}

/// Glyph, name, badge, one-line state, the enabled switch and the chevron.
class _TunnelRow extends StatelessWidget {
  const _TunnelRow({
    required this.tunnel,
    required this.expanded,
    required this.onTap,
  });

  final Tunnel tunnel;
  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final theme = FluentTheme.of(context);
    final summary = model.rowSummary(tunnel);
    return HoverButton(
      onPressed: onTap,
      builder: (context, states) => Container(
        color: states.isHovered
            ? theme.resources.subtleFillColorSecondary
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: [
            StatusGlyphView(glyph: summary.glyph),
            const SizedBox(width: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 70, maxWidth: 180),
              child: Text(
                tunnel.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: SecondaryText(
                summary.text,
                color: summary.isError
                    ? theme.resources.systemFillColorCritical
                    : null,
              ),
            ),
            const SizedBox(width: 10),
            // F14: the same number as the card, for connected tunnels only.
            if (model.latency(tunnel) case final latency
                when (model.globalState.isRunning &&
                        (summary.glyph == StatusGlyph.up ||
                            summary.text.startsWith('Not reachable'))) ||
                    (model.isEngineRestarting && latency != null)) ...[
              LatencyLabel(sample: latency),
              if (latency != null) ...[
                const SizedBox(width: 6),
                SparklineView(sample: latency),
              ],
              const SizedBox(width: 10),
            ],
            Tooltip(
              message: tunnel.isEnabled ? 'Turn off' : 'Turn on',
              child: ToggleSwitch(
                checked: tunnel.isEnabled,
                onChanged: (enabled) =>
                    unawaited(model.setEnabled(tunnel.id, enabled)),
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              expanded ? FluentIcons.chevron_down : FluentIcons.chevron_right,
              size: 10,
              color: theme.resources.textFillColorSecondary,
            ),
          ],
        ),
      ),
    );
  }
}
