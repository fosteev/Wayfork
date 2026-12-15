import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:wayfork/app/model/app_alert.dart';
import 'package:wayfork/app/model/app_model.dart';
import 'package:wayfork/app/services/file_picker.dart';
import 'package:wayfork/app/services/running_apps.dart';
import 'package:wayfork/app/ui/app_scope.dart';
import 'package:wayfork/app/ui/pick_application_dialog.dart';
import 'package:wayfork/app/ui/rule_list_dialog.dart';
import 'package:wayfork/app/ui/widgets/components.dart';
import 'package:wayfork/app/ui/widgets/rule_lists.dart';
import 'package:wayfork/core/app/global_state.dart';
import 'package:wayfork/core/app/status_text.dart';
import 'package:wayfork/core/app/traffic_format.dart';
import 'package:wayfork/core/ipc/payloads.dart';
import 'package:wayfork/core/model/rule.dart';
import 'package:wayfork/core/model/rule_list.dart';
import 'package:wayfork/core/model/store.dart';
import 'package:wayfork/core/rules/fake_ip.dart';
import 'package:wayfork/core/rules/rule_pattern.dart';
import 'package:wayfork/core/rules/rule_trace.dart';
import 'package:wayfork/core/rules/rule_validator.dart';

/// F24: Direction A Split Workspace (docs/design/prototype/rules-split.html).
class RulesPage extends StatefulWidget {
  const RulesPage({
    required this.picker,
    required this.runningApps,
    required this.onAction,
    super.key,
  });

  final FilePicker picker;
  final RunningAppSource runningApps;
  final void Function(AppAction action) onAction;

  @override
  State<RulesPage> createState() => _RulesPageState();
}

final class _ListDrag {
  const _ListDrag(this.id);
  final String id;
}

final class _RowsDrag {
  _RowsDrag(Set<String> ids) : ids = Set.of(ids);
  final Set<String> ids;
}

enum _DetailMode { list, recent }

class _RulesPageState extends State<RulesPage> {
  final _search = TextEditingController();
  final _quickAdd = TextEditingController();
  final _renameController = TextEditingController();
  final _renameFocus = FocusNode();

  AppModel? _model;
  Store? _lastStore;
  GlobalState? _lastGlobalState;
  RuntimeStatus? _lastStatus;
  ListRouteUndo? _lastUndo;
  int _lastMissingSecretCount = -1;
  String? _lastPreferredList;
  int _lastRecentCount = -1;
  int _lastProbeVersion = -1;

  _DetailMode _mode = _DetailMode.list;
  String? _selectedListID;
  String? _editingRuleID;
  String? _renamingListID;
  String? _flashRuleID;
  Timer? _flashTimer;
  String? _anchor;
  final _selected = <String>{};
  final _errors = <String, String>{};
  bool _appDropHover = false;

  AppModel _readModel(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'no AppScope above RulesPage');
    return scope!.notifier!;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final model = _readModel(context);
    if (!identical(_model, model)) {
      _model?.removeListener(_onModelChanged);
      _model = model;
      model.addListener(_onModelChanged);
      _captureStructuralSnapshot(model);
    }
    _ensureSelection(model);
  }

  @override
  void dispose() {
    _model?.removeListener(_onModelChanged);
    _flashTimer?.cancel();
    _search.dispose();
    _quickAdd.dispose();
    _renameController.dispose();
    _renameFocus.dispose();
    super.dispose();
  }

  void _captureStructuralSnapshot(AppModel model) {
    _lastStore = model.store;
    _lastGlobalState = model.globalState;
    _lastStatus = model.status;
    _lastUndo = model.listRouteUndo;
    _lastMissingSecretCount = model.missingSecrets.length;
    _lastPreferredList = model.listPreferences.lastUsed;
    _lastRecentCount = model.recentHosts.length;
    _lastProbeVersion = model.probeVersion;
  }

  /// Ignore 1 s traffic-only notifications here so inline editing and the rule
  /// table stay untouched; live traffic cells subscribe on their own.
  void _onModelChanged() {
    final model = _model;
    if (!mounted || model == null) return;
    final structuralChanged =
        !identical(model.store, _lastStore) ||
        model.globalState != _lastGlobalState ||
        model.status != _lastStatus ||
        !identical(model.listRouteUndo, _lastUndo) ||
        model.missingSecrets.length != _lastMissingSecretCount ||
        model.listPreferences.lastUsed != _lastPreferredList ||
        model.probeVersion != _lastProbeVersion ||
        (_mode == _DetailMode.recent &&
            model.recentHosts.length != _lastRecentCount);
    if (!structuralChanged) return;
    _captureStructuralSnapshot(model);
    setState(() {
      _ensureSelection(model);
    });
  }

  List<RuleList> _directLists(AppModel model) => model.store.lists
      .where((l) => l.target == const RuleListExit(RuleTargetDirect()))
      .toList(growable: false);

  List<RuleList> _priorityLists(AppModel model) => model.store.lists
      .where((l) => l.target != const RuleListExit(RuleTargetDirect()))
      .toList(growable: false);

  List<RuleList> _orderedLists(AppModel model) => [
    ..._directLists(model),
    ..._priorityLists(model),
  ];

  void _ensureSelection(AppModel model) {
    final ordered = _orderedLists(model);
    if (_selectedListID == null || model.store.list(_selectedListID!) == null) {
      _selectedListID = ordered.isEmpty ? null : ordered.first.id;
    }
    final validIDs = model.store.rules.map((r) => r.id).toSet();
    _selected.removeWhere((id) => !validIDs.contains(id));
  }

  void _selectList(String id) {
    setState(() {
      _search.clear();
      _mode = _DetailMode.list;
      _selectedListID = id;
      _selected.clear();
      _editingRuleID = null;
      _renamingListID = null;
      _errors.clear();
    });
  }

  void _selectRecent() {
    setState(() {
      _search.clear();
      _mode = _DetailMode.recent;
      _selected.clear();
      _editingRuleID = null;
      _renamingListID = null;
      _errors.clear();
    });
  }

  void _jumpToRule(String listID, String ruleID) {
    _flashTimer?.cancel();
    setState(() {
      _search.clear();
      _mode = _DetailMode.list;
      _selectedListID = listID;
      _selected
        ..clear()
        ..add(ruleID);
      _editingRuleID = null;
      _flashRuleID = ruleID;
    });
    _flashTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted && _flashRuleID == ruleID) {
        setState(() => _flashRuleID = null);
      }
    });
  }

  void _edit(String? id) => setState(() {
    _editingRuleID = id;
    _errors.clear();
  });

  void _doneEditing() => setState(() => _editingRuleID = null);

  void _setError(String listID, String? message) => setState(() {
    if (message == null) {
      _errors.remove(listID);
    } else {
      _errors[listID] = message;
    }
  });

  void _selectRow(String id, List<Rule> currentRows) {
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    setState(() {
      if (keys.contains(LogicalKeyboardKey.shiftLeft) ||
          keys.contains(LogicalKeyboardKey.shiftRight)) {
        final rows = currentRows.map((r) => r.id).toList();
        final a = rows.indexOf(_anchor ?? id);
        final b = rows.indexOf(id);
        if (a >= 0 && b >= 0) {
          _selected.addAll(rows.sublist(a < b ? a : b, (a > b ? a : b) + 1));
        }
      } else if (keys.contains(LogicalKeyboardKey.controlLeft) ||
          keys.contains(LogicalKeyboardKey.controlRight)) {
        if (!_selected.add(id)) _selected.remove(id);
        _anchor = id;
      } else if (_selected.length == 1 && _selected.contains(id)) {
        _selected.clear();
        _anchor = null;
      } else {
        _selected
          ..clear()
          ..add(id);
        _anchor = id;
      }
    });
  }

  void _startInlineRename(RuleList list) {
    setState(() {
      _renamingListID = list.id;
      _renameController.text = list.name;
    });
    _renameFocus.requestFocus();
  }

  Future<void> _commitInlineRename(AppModel model, RuleList list) async {
    final next = _renameController.text.trim();
    if (next.isEmpty || next == list.name) {
      setState(() => _renamingListID = null);
      return;
    }
    try {
      await model.editRuleList(list.id, (l) => l.copyWith(name: next));
      if (mounted) {
        setState(() {
          _renamingListID = null;
          _errors.remove(list.id);
        });
      }
    } on FormatException {
      if (mounted) {
        _setError(list.id, 'Use a unique name (1–40 characters).');
      }
    }
  }

  Future<void> _openNewList(AppModel model, {String? initialInput}) async {
    final createdID = await showNewRuleList(
      context,
      model,
      picker: widget.picker,
      apps: widget.runningApps,
      initialInput: initialInput,
    );
    if (mounted && createdID != null && model.store.list(createdID) != null) {
      _selectList(createdID);
    }
  }

  Future<void> _pickApp(AppModel model, String listID) async {
    final path = await showPickApplicationDialog(
      context,
      apps: widget.runningApps,
      picker: widget.picker,
    );
    if (!mounted || path == null || model.store.list(listID) == null) return;
    final error = await model.addRule(
      pattern: path,
      match: RuleMatch.app,
      target: const RuleTargetDirect(),
      listID: listID,
    );
    if (mounted) _setError(listID, error);
  }

  Future<void> _submitQuickAdd(AppModel model, RuleList list) async {
    final raw = _quickAdd.text.trim();
    if (raw.isEmpty) return;
    final isApp = raw.toLowerCase().endsWith('.exe');
    final match = isApp ? RuleMatch.app : RulePattern.inferMatch(raw);
    final error = await model.addRule(
      pattern: raw,
      match: match,
      target: const RuleTargetDirect(),
      listID: list.id,
    );
    if (!mounted) return;
    if (error == null) {
      _quickAdd.clear();
      _setError(list.id, null);
    } else {
      _setError(list.id, error);
    }
  }

  Future<void> _renameDialog(AppModel model, RuleList list) async {
    final controller = TextEditingController(text: list.name);
    String? error;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => ContentDialog(
          title: const Text('Rename list'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextBox(controller: controller, maxLength: 40),
              if (error != null) ...[
                const SizedBox(height: 6),
                SecondaryText(
                  error!,
                  color: FluentTheme.of(
                    context,
                  ).resources.systemFillColorCritical,
                ),
              ],
            ],
          ),
          actions: [
            Button(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                try {
                  await model.editRuleList(
                    list.id,
                    (l) => l.copyWith(name: controller.text.trim()),
                  );
                  if (context.mounted) Navigator.of(context).pop();
                } on FormatException {
                  setDialog(
                    () => error = 'Use a unique name (1–40 characters).',
                  );
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    controller.dispose();
  }

  Future<void> _deleteList(AppModel model, RuleList list) async {
    final count = model.store.rulesIn(list.id).length;
    if (await showQuestionDialog(
          context,
          title: 'Delete list',
          message:
              'Delete ${list.name} and its ${StatusText.count(count, 'rule')}?',
          confirm: 'Delete',
        ) &&
        model.store.list(list.id) != null) {
      await model.deleteRuleList(list.id);
    }
  }

  Future<void> _editNoteDialog(AppModel model, Rule rule) async {
    final controller = TextEditingController(text: rule.note ?? '');
    await showDialog<void>(
      context: context,
      builder: (context) => ContentDialog(
        title: Text(
          'Note for ${rule.isApp ? RulePattern.appName(rule.pattern) : rule.pattern}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        content: TextBox(
          controller: controller,
          placeholder: 'Why is this rule here?',
          maxLines: 3,
          minLines: 2,
          autofocus: true,
        ),
        actions: [
          Button(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              await model.setRuleNote(rule.id, controller.text);
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final model = _model ?? _readModel(context);
    final theme = FluentTheme.of(context);
    final directLists = _directLists(model);
    final priorityLists = _priorityLists(model);
    final orderedLists = _orderedLists(model);
    final query = _search.text.trim();
    final activeList = _selectedListID == null
        ? (orderedLists.isEmpty ? null : orderedLists.first)
        : (model.store.list(_selectedListID!) ??
              (orderedLists.isEmpty ? null : orderedLists.first));

    return LayoutBuilder(
      builder: (context, constraints) {
        final railWidth = constraints.maxWidth >= 680 ? 236.0 : 204.0;
        return Stack(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: railWidth,
                  child: _RulesRail(
                    model: model,
                    searchController: _search,
                    directLists: directLists,
                    priorityLists: priorityLists,
                    selectedListID: query.isEmpty && _mode == _DetailMode.list
                        ? activeList?.id
                        : null,
                    isRecentSelected:
                        query.isEmpty && _mode == _DetailMode.recent,
                    onSearchChanged: () => setState(() {}),
                    onClearSearch: () => setState(() => _search.clear()),
                    onNewList: () => unawaited(_openNewList(model)),
                    onSelectList: _selectList,
                    onSelectRecent: _selectRecent,
                    onDropRules: (ids, targetListID) {
                      unawaited(model.moveRules(ids, targetListID));
                      setState(() => _selected.removeAll(ids));
                    },
                    onReorderPriority: (draggedID, beforeID) {
                      unawaited(
                        model.reorderRuleList(draggedID, before: beforeID),
                      );
                    },
                  ),
                ),
                Container(
                  width: 1,
                  color: theme.resources.dividerStrokeColorDefault,
                ),
                Expanded(
                  child: _buildDetailPane(
                    context,
                    model: model,
                    query: query,
                    activeList: activeList,
                    priorityLists: priorityLists,
                    orderedLists: orderedLists,
                  ),
                ),
              ],
            ),
            if (model.listRouteUndo != null)
              Positioned(
                left: 16,
                right: 16,
                bottom: 12,
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: const ListRouteUndoBar(),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildDetailPane(
    BuildContext context, {
    required AppModel model,
    required String query,
    required RuleList? activeList,
    required List<RuleList> priorityLists,
    required List<RuleList> orderedLists,
  }) {
    if (query.isNotEmpty) {
      return _SearchTraceDetail(
        model: model,
        query: query,
        orderedLists: orderedLists,
        onClear: () => setState(() => _search.clear()),
        onJump: _jumpToRule,
      );
    }
    if (_mode == _DetailMode.recent) {
      return _RecentSitesDetail(
        model: model,
        orderedLists: orderedLists,
        onNewListForHost: (host) => unawaited(
          _openNewList(model, initialInput: model.recentRulePattern(host)),
        ),
      );
    }
    if (activeList == null) {
      return _EmptyDetailState(
        title: 'No rule lists yet',
        message:
            'No lists yet. Create a list for sites, apps or IP ranges that share a route.',
        actionLabel: 'New list',
        onAction: () => unawaited(_openNewList(model)),
      );
    }
    return _buildActiveListDetail(
      context,
      model: model,
      list: activeList,
      priorityLists: priorityLists,
      orderedLists: orderedLists,
    );
  }

  Widget _buildActiveListDetail(
    BuildContext context, {
    required AppModel model,
    required RuleList list,
    required List<RuleList> priorityLists,
    required List<RuleList> orderedLists,
  }) {
    final theme = FluentTheme.of(context);
    final rows = model.store.rulesIn(list.id);
    final selectedInList = rows
        .where((r) => _selected.contains(r.id))
        .toList(growable: false);
    final isDirect = list.target == const RuleListExit(RuleTargetDirect());
    final priorityIndex = priorityLists.indexWhere((l) => l.id == list.id);
    final countLabel = StatusText.count(rows.length, 'rule');
    final subtitle = isDirect
        ? 'Direct · checked first · $countLabel'
        : 'Priority #${priorityIndex + 1} of ${priorityLists.length} · $countLabel';
    final error = _errors[list.id];

    return DropTarget(
      onDragEntered: (_) => setState(() => _appDropHover = true),
      onDragExited: (_) => setState(() => _appDropHover = false),
      onDragDone: (details) async {
        setState(() => _appDropHover = false);
        for (final file in details.files) {
          if (!file.path.toLowerCase().endsWith('.exe')) continue;
          final err = await model.addRule(
            pattern: file.path,
            match: RuleMatch.app,
            target: const RuleTargetDirect(),
            listID: list.id,
          );
          if (mounted && err != null) _setError(list.id, err);
        }
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compactTraffic = constraints.maxWidth < 480;
          return DecoratedBox(
            decoration: BoxDecoration(
              border: _appDropHover
                  ? Border.all(
                      color: theme.accentColor.defaultBrushFor(
                        theme.brightness,
                      ),
                      width: 2,
                    )
                  : null,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ListDetailHeader(
                  model: model,
                  list: list,
                  subtitle: subtitle,
                  priorityIndex: priorityIndex,
                  priorityCount: priorityLists.length,
                  stackActions: constraints.maxWidth < 620,
                  isRenaming: _renamingListID == list.id,
                  renameController: _renameController,
                  renameFocus: _renameFocus,
                  onStartInlineRename: () => _startInlineRename(list),
                  onCommitInlineRename: () =>
                      unawaited(_commitInlineRename(model, list)),
                  onCancelInlineRename: () =>
                      setState(() => _renamingListID = null),
                  onRenameDialog: () => unawaited(_renameDialog(model, list)),
                  onMoveUp: priorityIndex > 0
                      ? () => unawaited(
                          model.reorderRuleList(
                            list.id,
                            before: priorityLists[priorityIndex - 1].id,
                          ),
                        )
                      : null,
                  onMoveDown:
                      priorityIndex >= 0 &&
                          priorityIndex + 1 < priorityLists.length
                      ? () {
                          final before =
                              priorityIndex + 2 < priorityLists.length
                              ? priorityLists[priorityIndex + 2].id
                              : null;
                          unawaited(
                            model.reorderRuleList(list.id, before: before),
                          );
                        }
                      : null,
                  onDelete: () => unawaited(_deleteList(model, list)),
                ),
                const Divider(),
                if (!list.isEnabled)
                  _StatusBanner(
                    isError: false,
                    message:
                        'Paused — rules in this list (including pins) are skipped; traffic falls through to lower lists.',
                    action: Button(
                      onPressed: () => unawaited(
                        model.editRuleList(
                          list.id,
                          (l) => l.copyWith(isEnabled: true),
                        ),
                      ),
                      child: const Text('Resume'),
                    ),
                  )
                else
                  _ListExitWarningBanner(model: model, list: list),
                if (rows.isEmpty)
                  Expanded(
                    child: DragTarget<_RowsDrag>(
                      onWillAcceptWithDetails: (_) => true,
                      onAcceptWithDetails: (details) {
                        unawaited(model.moveRules(details.data.ids, list.id));
                        setState(() => _selected.removeAll(details.data.ids));
                      },
                      builder: (context, _, _) => _EmptyDetailState(
                        title: 'No sites or apps in ${list.name}',
                        message:
                            'Type a domain or IP range below, drop an .exe file, or drag rules here from another list.',
                      ),
                    ),
                  )
                else ...[
                  _RuleTableHeader(compactTraffic: compactTraffic),
                  const Divider(),
                  Expanded(
                    child: ListView.separated(
                      itemCount: rows.length,
                      separatorBuilder: (_, _) => Divider(
                        style: DividerThemeData(
                          decoration: BoxDecoration(
                            color: theme.resources.dividerStrokeColorDefault,
                          ),
                          horizontalMargin: EdgeInsets.zero,
                        ),
                      ),
                      itemBuilder: (context, index) {
                        final rule = rows[index];
                        return _RuleRow(
                          key: ValueKey(rule.id),
                          model: model,
                          rule: rule,
                          list: list,
                          orderedLists: orderedLists,
                          issues: model.ruleIssues[rule.id] ?? const [],
                          isSelected: _selected.contains(rule.id),
                          isFlashing: _flashRuleID == rule.id,
                          isEditing: _editingRuleID == rule.id,
                          compactTraffic: compactTraffic,
                          selectedIDs: _selected,
                          onSelect: () => _selectRow(rule.id, rows),
                          onEdit: _edit,
                          onEditFinished: _doneEditing,
                          onEditNote: () =>
                              unawaited(_editNoteDialog(model, rule)),
                          onError: (msg) => _setError(list.id, msg),
                          onJump: _jumpToRule,
                          onAction: widget.onAction,
                        );
                      },
                    ),
                  ),
                ],
                if (error != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    color: theme.resources.systemFillColorCriticalBackground,
                    child: Row(
                      children: [
                        Expanded(
                          child: SecondaryText(
                            error,
                            color: theme.resources.systemFillColorCritical,
                            maxLines: 2,
                          ),
                        ),
                        IconButton(
                          icon: const Icon(FluentIcons.chrome_close, size: 10),
                          onPressed: () => _setError(list.id, null),
                        ),
                      ],
                    ),
                  ),
                const Divider(),
                if (selectedInList.length >= 2)
                  _BulkActionBar(
                    model: model,
                    list: list,
                    selectedRows: selectedInList,
                    otherLists: orderedLists
                        .where((l) => l.id != list.id)
                        .toList(growable: false),
                    onClearSelection: () => setState(() => _selected.clear()),
                  )
                else
                  _QuickAddBar(
                    controller: _quickAdd,
                    model: model,
                    onChanged: () => setState(() => _errors.remove(list.id)),
                    onSubmit: () => unawaited(_submitQuickAdd(model, list)),
                    onPickApp: () => unawaited(_pickApp(model, list.id)),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// MARK: - Left Rail

class _RulesRail extends StatefulWidget {
  const _RulesRail({
    required this.model,
    required this.searchController,
    required this.directLists,
    required this.priorityLists,
    required this.selectedListID,
    required this.isRecentSelected,
    required this.onSearchChanged,
    required this.onClearSearch,
    required this.onNewList,
    required this.onSelectList,
    required this.onSelectRecent,
    required this.onDropRules,
    required this.onReorderPriority,
  });

  final AppModel model;
  final TextEditingController searchController;
  final List<RuleList> directLists;
  final List<RuleList> priorityLists;
  final String? selectedListID;
  final bool isRecentSelected;
  final VoidCallback onSearchChanged;
  final VoidCallback onClearSearch;
  final VoidCallback onNewList;
  final ValueChanged<String> onSelectList;
  final VoidCallback onSelectRecent;
  final void Function(Set<String> ids, String targetListID) onDropRules;
  final void Function(String draggedID, String? beforeID) onReorderPriority;

  @override
  State<_RulesRail> createState() => _RulesRailState();
}

class _RulesRailState extends State<_RulesRail> {
  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final query = widget.searchController.text;
    final defaultTarget = widget.model.store.defaultTunnelID == null
        ? const RuleTargetDirect()
        : widget.model.store.group(widget.model.store.defaultTunnelID!) != null
        ? RuleTargetGroup(widget.model.store.defaultTunnelID!)
        : RuleTargetTunnel(widget.model.store.defaultTunnelID!);

    return Container(
      color: theme.resources.layerFillColorDefault,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            child: Row(
              children: [
                Expanded(
                  child: TextBox(
                    key: const ValueKey('rules-search'),
                    controller: widget.searchController,
                    placeholder: 'Search or test site…',
                    prefix: Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: Icon(
                        FluentIcons.search,
                        size: 12,
                        color: theme.resources.textFillColorTertiary,
                      ),
                    ),
                    suffix: query.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(
                              FluentIcons.chrome_close,
                              size: 10,
                            ),
                            onPressed: widget.onClearSearch,
                          ),
                    onChanged: (_) => widget.onSearchChanged(),
                  ),
                ),
                const SizedBox(width: 6),
                Tooltip(
                  message: 'New list',
                  child: Button(
                    key: const ValueKey('new-list-button'),
                    style: ButtonStyle(
                      padding: WidgetStateProperty.all(
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      ),
                    ),
                    onPressed: widget.onNewList,
                    child: const Icon(FluentIcons.add, size: 12),
                  ),
                ),
              ],
            ),
          ),
          const Divider(),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.directLists.isNotEmpty) ...[
                    _railSection(context, 'Direct first', 'Always wins'),
                    for (final list in widget.directLists)
                      _RailListItem(
                        key: ValueKey('rail-list-${list.id}'),
                        model: widget.model,
                        list: list,
                        isDirect: true,
                        rank: null,
                        isSelected: widget.selectedListID == list.id,
                        onSelect: () => widget.onSelectList(list.id),
                        onDropRules: (ids) => widget.onDropRules(ids, list.id),
                        onReorderBefore: null,
                      ),
                  ],
                  _railSection(context, 'Priority lists', 'Drag to reorder'),
                  if (widget.priorityLists.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      child: SecondaryText(
                        'No tunnel lists yet',
                        color: theme.resources.textFillColorTertiary,
                      ),
                    )
                  else ...[
                    for (var i = 0; i < widget.priorityLists.length; i++)
                      _RailListItem(
                        key: ValueKey(
                          'rail-list-${widget.priorityLists[i].id}',
                        ),
                        model: widget.model,
                        list: widget.priorityLists[i],
                        isDirect: false,
                        rank: i + 1,
                        isSelected:
                            widget.selectedListID == widget.priorityLists[i].id,
                        onSelect: () =>
                            widget.onSelectList(widget.priorityLists[i].id),
                        onDropRules: (ids) =>
                            widget.onDropRules(ids, widget.priorityLists[i].id),
                        onReorderBefore: (draggedID) =>
                            widget.onReorderPriority(
                              draggedID,
                              widget.priorityLists[i].id,
                            ),
                      ),
                    DragTarget<_ListDrag>(
                      key: const ValueKey('list-order-end'),
                      onWillAcceptWithDetails: (_) => true,
                      onAcceptWithDetails: (details) =>
                          widget.onReorderPriority(details.data.id, null),
                      builder: (context, candidate, _) => Container(
                        height: 8,
                        decoration: candidate.isEmpty
                            ? null
                            : BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: theme.accentColor.defaultBrushFor(
                                      theme.brightness,
                                    ),
                                    width: 2,
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  _railSection(context, 'Discovery', null),
                  _RailRecentItem(
                    model: widget.model,
                    isSelected: widget.isRecentSelected,
                    onSelect: widget.onSelectRecent,
                  ),
                ],
              ),
            ),
          ),
          const Divider(),
          Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            color: theme.resources.cardBackgroundFillColorSecondary,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Everything else',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      flex: 0,
                      child: SecondaryText(
                        'Fallback',
                        color: theme.resources.textFillColorTertiary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                RuleRouteMenu(
                  key: const ValueKey('fallback-route-menu'),
                  model: widget.model,
                  value: RuleListExit(defaultTarget),
                  followDefault: false,
                  maxWidth: double.infinity,
                  onChanged: (target) => unawaited(
                    widget.model.setDefaultTunnel(
                      (target as RuleListExit).exit.exitID,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _railSection(BuildContext context, String title, String? hint) {
    final color = FluentTheme.of(context).resources.textFillColorTertiary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 3),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ),
          if (hint != null) ...[
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, color: color),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RailListItem extends StatelessWidget {
  const _RailListItem({
    required this.model,
    required this.list,
    required this.isDirect,
    required this.rank,
    required this.isSelected,
    required this.onSelect,
    required this.onDropRules,
    required this.onReorderBefore,
    super.key,
  });

  final AppModel model;
  final RuleList list;
  final bool isDirect;
  final int? rank;
  final bool isSelected;
  final VoidCallback onSelect;
  final ValueChanged<Set<String>> onDropRules;
  final ValueChanged<String>? onReorderBefore;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final ruleCount = model.store.rulesIn(list.id).length;

    Widget tile(bool rowsHover, bool listHover) {
      final accent = theme.accentColor.defaultBrushFor(theme.brightness);
      return Opacity(
        opacity: list.isEnabled ? 1 : 0.54,
        child: HoverButton(
          onPressed: onSelect,
          builder: (context, states) => Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            decoration: BoxDecoration(
              color: rowsHover
                  ? accent.withValues(alpha: 0.14)
                  : isSelected
                  ? theme.resources.cardBackgroundFillColorDefault
                  : states.isHovered
                  ? theme.resources.subtleFillColorSecondary
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              border: rowsHover
                  ? Border.all(color: accent, width: 1.5)
                  : isSelected
                  ? Border.all(color: theme.resources.cardStrokeColorDefault)
                  : null,
            ),
            foregroundDecoration: listHover
                ? BoxDecoration(
                    border: Border(top: BorderSide(color: accent, width: 2)),
                  )
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    SizedBox(
                      width: 15,
                      child: Center(
                        child: isDirect
                            ? Icon(
                                FluentIcons.forward,
                                size: 10,
                                color: theme.resources.systemFillColorSuccess,
                              )
                            : Text(
                                '${rank ?? ''}',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: theme.resources.textFillColorTertiary,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: ruleListColor(list),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        list.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    _RailListTrafficMeta(
                      model: model,
                      listID: list.id,
                      isEnabled: list.isEnabled,
                      ruleCount: ruleCount,
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Padding(
                  padding: const EdgeInsets.only(left: 21),
                  child: _RailListExitSubtitle(model: model, list: list),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return DragTarget<Object>(
      onWillAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _RowsDrag) return true;
        if (data is _ListDrag && onReorderBefore != null) {
          return data.id != list.id;
        }
        return false;
      },
      onAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _RowsDrag) {
          onDropRules(data.ids);
        } else if (data is _ListDrag && onReorderBefore != null) {
          onReorderBefore!(data.id);
        }
      },
      builder: (context, candidates, _) {
        final rowsHover = candidates.any((c) => c is _RowsDrag);
        final listHover = candidates.any((c) => c is _ListDrag);
        final child = tile(rowsHover, listHover);
        if (onReorderBefore == null) return child;
        return Draggable<_ListDrag>(
          data: _ListDrag(list.id),
          feedback: _DragFeedback(text: list.name),
          childWhenDragging: Opacity(opacity: 0.4, child: child),
          child: child,
        );
      },
    );
  }
}

/// Observes live `model.traffic` independently for a single rail item's rate.
class _RailListTrafficMeta extends StatelessWidget {
  const _RailListTrafficMeta({
    required this.model,
    required this.listID,
    required this.isEnabled,
    required this.ruleCount,
  });

  final AppModel model;
  final String listID;
  final bool isEnabled;
  final int ruleCount;

  @override
  Widget build(BuildContext context) {
    final secondary = FluentTheme.of(context).resources.textFillColorSecondary;
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        var totalDown = 0.0;
        final traffic = model.globalState.isRunning && isEnabled
            ? model.traffic
            : null;
        if (traffic != null && traffic.rules != null) {
          for (final rule in model.store.rulesIn(listID)) {
            if (!rule.isEnabled) continue;
            final counters = traffic.countersForRule(rule.id);
            if (counters != null) totalDown += counters.downBytesPerSecond;
          }
        }
        final text = totalDown > 0
            ? '${_compactRate(totalDown)}/s'
            : '$ruleCount';
        return Text(
          text,
          style: TextStyle(
            fontSize: 11,
            color: secondary,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        );
      },
    );
  }
}

/// Observes exit latency / status independently for a rail item's subtitle.
class _RailListExitSubtitle extends StatelessWidget {
  const _RailListExitSubtitle({required this.model, required this.list});

  final AppModel model;
  final RuleList list;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final resolved = _resolvedListTarget(model.store, list.target);
        final detail = model.listTargetDetail(list.target);
        final isError = list.isEnabled && _isExitDetailError(detail);
        final String line;
        if (!list.isEnabled) {
          line = 'Paused';
        } else if (list.target is RuleListEverythingElse) {
          line = 'Fallback (${model.everythingElseName})';
        } else if (resolved.isDirect) {
          line = 'Direct';
        } else {
          final name = model.targetName(resolved);
          if (isError) {
            line = '$name · ${detail.toLowerCase()}';
          } else if (model.globalState.isRunning && detail.isNotEmpty) {
            line = '$name · $detail';
          } else {
            line = name;
          }
        }
        return Row(
          children: [
            _ExitDot(
              target: resolved,
              isRunning: model.globalState.isRunning,
              isError: isError,
            ),
            const SizedBox(width: 5),
            Expanded(
              child: Text(
                line,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: isError
                      ? theme.resources.systemFillColorCritical
                      : theme.resources.textFillColorSecondary,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _RailRecentItem extends StatelessWidget {
  const _RailRecentItem({
    required this.model,
    required this.isSelected,
    required this.onSelect,
  });

  final AppModel model;
  final bool isSelected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return HoverButton(
      key: const ValueKey('rail-recent'),
      onPressed: onSelect,
      builder: (context, states) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected
              ? theme.resources.cardBackgroundFillColorDefault
              : states.isHovered
              ? theme.resources.subtleFillColorSecondary
              : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          border: isSelected
              ? Border.all(color: theme.resources.cardStrokeColorDefault)
              : null,
        ),
        child: Row(
          children: [
            Icon(
              FluentIcons.clock,
              size: 13,
              color: theme.resources.textFillColorSecondary,
            ),
            const SizedBox(width: 7),
            const Expanded(
              child: Text(
                'Recent sites',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
            ),
            ListenableBuilder(
              listenable: model,
              builder: (context, _) {
                if (!model.globalState.isRunning) {
                  return SecondaryText('Off');
                }
                final count = model.recentHosts.length;
                if (count == 0) return SecondaryText('0');
                final accent = theme.accentColor.defaultBrushFor(
                  theme.brightness,
                );
                return Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: accent,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _ExitDot extends StatelessWidget {
  const _ExitDot({
    required this.target,
    required this.isRunning,
    required this.isError,
  });

  final RuleTarget target;
  final bool isRunning;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    if (!isRunning) {
      return Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: theme.resources.textFillColorTertiary,
        ),
      );
    }
    if (isError) {
      return Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: theme.resources.systemFillColorCritical,
        ),
      );
    }
    if (target.isDirect) {
      return Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: theme.resources.textFillColorSecondary,
            width: 1.4,
          ),
        ),
      );
    }
    if (target is RuleTargetGroup) {
      return Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(2),
          color: theme.accentColor.defaultBrushFor(theme.brightness),
        ),
      );
    }
    return Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: theme.resources.systemFillColorSuccess,
      ),
    );
  }
}

// MARK: - Detail Header & Banners

class _ListDetailHeader extends StatefulWidget {
  const _ListDetailHeader({
    required this.model,
    required this.list,
    required this.subtitle,
    required this.priorityIndex,
    required this.priorityCount,
    required this.stackActions,
    required this.isRenaming,
    required this.renameController,
    required this.renameFocus,
    required this.onStartInlineRename,
    required this.onCommitInlineRename,
    required this.onCancelInlineRename,
    required this.onRenameDialog,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onDelete,
  });

  final AppModel model;
  final RuleList list;
  final String subtitle;
  final int priorityIndex;
  final int priorityCount;
  final bool stackActions;
  final bool isRenaming;
  final TextEditingController renameController;
  final FocusNode renameFocus;
  final VoidCallback onStartInlineRename;
  final VoidCallback onCommitInlineRename;
  final VoidCallback onCancelInlineRename;
  final VoidCallback onRenameDialog;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final VoidCallback onDelete;

  @override
  State<_ListDetailHeader> createState() => _ListDetailHeaderState();
}

class _ListDetailHeaderState extends State<_ListDetailHeader> {
  final _colorFlyout = FlyoutController();
  final _menuFlyout = FlyoutController();

  @override
  void dispose() {
    _colorFlyout.dispose();
    _menuFlyout.dispose();
    super.dispose();
  }

  void _showColorMenu() {
    unawaited(
      _colorFlyout.showFlyout(
        builder: (context) => FlyoutContent(
          child: SizedBox(
            width: 148,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'List color',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < ruleListColors.length; i++)
                      GestureDetector(
                        onTap: () {
                          Navigator.of(context).pop();
                          unawaited(
                            widget.model.editRuleList(
                              widget.list.id,
                              (l) => l.copyWith(color: i),
                            ),
                          );
                        },
                        child: Container(
                          width: 26,
                          height: 26,
                          decoration: BoxDecoration(
                            color: ruleListColors[i],
                            borderRadius: BorderRadius.circular(5),
                            border: widget.list.color == i
                                ? Border.all(
                                    color: FluentTheme.of(
                                      context,
                                    ).resources.textFillColorPrimary,
                                    width: 2,
                                  )
                                : null,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Button(
                  onPressed: () {
                    Navigator.of(context).pop();
                    unawaited(
                      widget.model.editRuleList(
                        widget.list.id,
                        (l) => l.copyWith(color: null),
                      ),
                    );
                  },
                  child: Text(
                    widget.list.color == null ? '✓ Automatic' : 'Automatic',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showListMenu() {
    final list = widget.list;
    unawaited(
      _menuFlyout.showFlyout(
        builder: (flyoutContext) => MenuFlyout(
          items: [
            MenuFlyoutItem(
              text: const Text('Rename…'),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                Future.microtask(widget.onRenameDialog);
              },
            ),
            MenuFlyoutSubItem(
              text: const Text('Color'),
              showBehavior: SubItemShowAction.press,
              items: (_) => [
                MenuFlyoutItem(
                  text: const Text('Automatic'),
                  onPressed: () {
                    Navigator.of(flyoutContext).pop();
                    unawaited(
                      widget.model.editRuleList(
                        list.id,
                        (l) => l.copyWith(color: null),
                      ),
                    );
                  },
                ),
                for (var color = 0; color < ruleListColors.length; color++)
                  MenuFlyoutItem(
                    leading: Container(
                      width: 10,
                      height: 10,
                      color: ruleListColors[color],
                    ),
                    text: Text('Color ${color + 1}'),
                    onPressed: () {
                      Navigator.of(flyoutContext).pop();
                      unawaited(
                        widget.model.editRuleList(
                          list.id,
                          (l) => l.copyWith(color: color),
                        ),
                      );
                    },
                  ),
              ],
            ),
            MenuFlyoutItem(
              text: Text(list.showInMenu ? '✓ Show in tray' : 'Show in tray'),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                unawaited(
                  widget.model.editRuleList(
                    list.id,
                    (l) => l.copyWith(showInMenu: !l.showInMenu),
                  ),
                );
              },
            ),
            if (widget.priorityIndex >= 0) ...[
              const MenuFlyoutSeparator(),
              MenuFlyoutItem(
                text: const Text('Move priority up'),
                onPressed: widget.onMoveUp == null
                    ? null
                    : () {
                        Navigator.of(flyoutContext).pop();
                        widget.onMoveUp!();
                      },
              ),
              MenuFlyoutItem(
                text: const Text('Move priority down'),
                onPressed: widget.onMoveDown == null
                    ? null
                    : () {
                        Navigator.of(flyoutContext).pop();
                        widget.onMoveDown!();
                      },
              ),
            ],
            const MenuFlyoutSeparator(),
            MenuFlyoutItem(
              text: const Text('Delete list…'),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                Future.microtask(widget.onDelete);
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final list = widget.list;
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.model.batchProbe case final batch?
            when batch.listID == list.id) ...[
          const SizedBox(
            width: 12,
            height: 12,
            child: ProgressRing(strokeWidth: 1.75),
          ),
          const SizedBox(width: 5),
          SecondaryText('${batch.completed}/${batch.total}'),
          const SizedBox(width: 6),
          Tooltip(
            message: 'Stop testing sites in ${list.name}',
            child: Button(
              key: ValueKey('list-stop-test-${list.id}'),
              onPressed: widget.model.stopBatchProbe,
              child: const Text('Stop'),
            ),
          ),
        ] else ...[
          () {
            final disabledReason = widget.model.batchProbeDisabledReason(list);
            return Tooltip(
              message:
                  disabledReason ?? 'Test all enabled sites in ${list.name}',
              child: Button(
                key: ValueKey('list-test-all-${list.id}'),
                onPressed: disabledReason == null
                    ? () => unawaited(widget.model.runBatchProbe(list))
                    : null,
                child: const Text('Test all'),
              ),
            );
          }(),
        ],
        const SizedBox(width: 8),
        Flexible(
          child: RuleRouteMenu(
            key: ValueKey('list-route-menu-${list.id}'),
            model: widget.model,
            value: list.target,
            maxWidth: 184,
            onChanged: (target) =>
                unawaited(widget.model.setListTarget(list.id, target)),
          ),
        ),
      ],
    );
    final header = Padding(
      padding: EdgeInsets.fromLTRB(16, 11, 12, widget.stackActions ? 0 : 11),
      child: Row(
        children: [
          FlyoutTarget(
            controller: _colorFlyout,
            child: Tooltip(
              message: 'Change list color',
              child: GestureDetector(
                onTap: _showColorMenu,
                child: RuleListBadge(list, size: 26, radius: 6),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.isRenaming)
                  CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.escape):
                          widget.onCancelInlineRename,
                    },
                    child: SizedBox(
                      height: 28,
                      child: TextBox(
                        controller: widget.renameController,
                        focusNode: widget.renameFocus,
                        maxLength: 40,
                        onSubmitted: (_) => widget.onCommitInlineRename(),
                      ),
                    ),
                  )
                else
                  GestureDetector(
                    onDoubleTap: widget.onStartInlineRename,
                    child: Tooltip(
                      message: '${list.name} — double-click to rename',
                      child: Text(
                        list.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 1),
                SecondaryText(widget.subtitle),
              ],
            ),
          ),
          if (!widget.stackActions) ...[const SizedBox(width: 8), actions],
          const SizedBox(width: 8),
          ToggleSwitch(
            checked: list.isEnabled,
            onChanged: (enabled) => unawaited(
              widget.model.editRuleList(
                list.id,
                (l) => l.copyWith(isEnabled: enabled),
              ),
            ),
          ),
          const SizedBox(width: 4),
          FlyoutTarget(
            controller: _menuFlyout,
            child: IconButton(
              key: ValueKey('list-menu-${list.id}'),
              icon: const Icon(FluentIcons.more),
              onPressed: _showListMenu,
            ),
          ),
        ],
      ),
    );
    if (!widget.stackActions) return header;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        header,
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 11),
          child: actions,
        ),
      ],
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.isError,
    required this.message,
    required this.action,
  });

  final bool isError;
  final String message;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
          color: isError
              ? theme.resources.systemFillColorCriticalBackground
              : theme.resources.cardBackgroundFillColorSecondary,
          child: Row(
            children: [
              if (isError) ...[
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: theme.resources.systemFillColorCritical,
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: SecondaryText(
                  message,
                  color: isError
                      ? theme.resources.systemFillColorCritical
                      : theme.resources.textFillColorSecondary,
                  maxLines: 2,
                ),
              ),
              const SizedBox(width: 8),
              action,
            ],
          ),
        ),
        const Divider(),
      ],
    );
  }
}

class _ListExitWarningBanner extends StatelessWidget {
  const _ListExitWarningBanner({required this.model, required this.list});

  final AppModel model;
  final RuleList list;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) {
      final detail = model.listTargetDetail(list.target);
      if (!_isExitDetailError(detail)) return const SizedBox.shrink();
      final name = model.listTargetName(list.target);
      return _StatusBanner(
        isError: true,
        message: 'Exit $name — ${detail.toLowerCase()}.',
        action: RuleRouteMenu(
          model: model,
          value: list.target,
          maxWidth: 150,
          onChanged: (target) =>
              unawaited(model.setListTarget(list.id, target)),
        ),
      );
    },
  );
}

// MARK: - Table Header, Traffic Cell & Rule Row

class _RuleTableHeader extends StatelessWidget {
  const _RuleTableHeader({required this.compactTraffic});

  final bool compactTraffic;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return Container(
      height: 26,
      padding: const EdgeInsets.fromLTRB(14, 0, 10, 0),
      color: theme.resources.cardBackgroundFillColorSecondary,
      child: Row(
        children: [
          const SizedBox(width: 24),
          const SizedBox(width: 8),
          const Expanded(child: SecondaryText('Site or app')),
          const SizedBox(width: 8),
          SizedBox(
            width: compactTraffic ? 104 : 124,
            child: const SecondaryText('Match & scope'),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: compactTraffic ? 68 : 112,
            child: const Align(
              alignment: Alignment.centerRight,
              child: SecondaryText('Traffic'),
            ),
          ),
          const SizedBox(width: 8),
          const SizedBox(width: 48),
          const SizedBox(width: 28),
        ],
      ),
    );
  }
}

/// Observes live per-rule traffic in isolation so the rest of the rule editor
/// does not rebuild on 1 s traffic ticks.
class _RuleTrafficCell extends StatelessWidget {
  const _RuleTrafficCell({
    required this.model,
    required this.ruleID,
    required this.isActive,
    required this.compact,
  });

  final AppModel model;
  final String ruleID;
  final bool isActive;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final width = compact ? 68.0 : 112.0;
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final counters = model.globalState.isRunning && isActive
            ? model.traffic?.countersForRule(ruleID)
            : null;
        final String tooltip;
        final Widget content;
        if (counters == null) {
          tooltip =
              'Traffic unavailable while off, paused, without a fresh sample, or with an older service.';
          content = Text(
            '—',
            style: TextStyle(
              fontSize: 11.5,
              color: theme.resources.textFillColorTertiary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          );
        } else if (counters.isIdle) {
          tooltip = counters.downTotal == 0 && counters.upTotal == 0
              ? 'Observed idle · 0 B/s'
              : 'Download 0 B/s · Upload 0 B/s\n${TrafficFormat.tooltip(counters)}';
          content = Text(
            '0 B/s',
            style: TextStyle(
              fontSize: 11.5,
              color: theme.resources.textFillColorTertiary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          );
        } else {
          tooltip =
              'Download ${TrafficFormat.rate(counters.downBytesPerSecond)} · '
              'Upload ${TrafficFormat.rate(counters.upBytesPerSecond)}\n'
              '${TrafficFormat.tooltip(counters)}';
          final showDown =
              counters.downBytesPerSecond > 0 ||
              counters.upBytesPerSecond == 0 ||
              !compact;
          final showUp =
              counters.upBytesPerSecond > 0 &&
              (!compact || counters.downBytesPerSecond == 0);
          content = Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showDown) ...[
                Text(
                  '↓',
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.resources.textFillColorTertiary,
                  ),
                ),
                Text(
                  _compactRate(counters.downBytesPerSecond),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: theme.resources.textFillColorPrimary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              if (showDown && showUp) const SizedBox(width: 6),
              if (showUp) ...[
                Text(
                  '↑',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: theme.resources.textFillColorTertiary,
                  ),
                ),
                Text(
                  _compactRate(counters.upBytesPerSecond),
                  style: TextStyle(
                    fontSize: 10.5,
                    color: theme.resources.textFillColorSecondary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          );
        }
        return SizedBox(
          width: width,
          child: Align(
            alignment: Alignment.centerRight,
            child: Tooltip(message: tooltip, child: content),
          ),
        );
      },
    );
  }
}

class _RuleRow extends StatefulWidget {
  const _RuleRow({
    required this.model,
    required this.rule,
    required this.list,
    required this.orderedLists,
    required this.issues,
    required this.isSelected,
    required this.isFlashing,
    required this.isEditing,
    required this.compactTraffic,
    required this.selectedIDs,
    required this.onSelect,
    required this.onEdit,
    required this.onEditFinished,
    required this.onEditNote,
    required this.onError,
    required this.onJump,
    required this.onAction,
    super.key,
  });

  final AppModel model;
  final Rule rule;
  final RuleList list;
  final List<RuleList> orderedLists;
  final List<RuleIssue> issues;
  final bool isSelected;
  final bool isFlashing;
  final bool isEditing;
  final bool compactTraffic;
  final Set<String> selectedIDs;
  final VoidCallback onSelect;
  final ValueChanged<String?> onEdit;
  final VoidCallback onEditFinished;
  final VoidCallback onEditNote;
  final ValueChanged<String?> onError;
  final void Function(String listID, String ruleID) onJump;
  final void Function(AppAction action) onAction;

  @override
  State<_RuleRow> createState() => _RuleRowState();
}

class _RuleRowState extends State<_RuleRow> {
  final _menu = FlyoutController();
  final _pinMenu = FlyoutController();
  final _traitMenu = FlyoutController();
  bool _hovered = false;

  @override
  void dispose() {
    _menu.dispose();
    _pinMenu.dispose();
    _traitMenu.dispose();
    super.dispose();
  }

  Future<void> _changeMatch(RuleMatch match) async {
    if (match == widget.rule.match) return;
    final error = await widget.model.updateRule(
      widget.rule.id,
      pattern: widget.rule.pattern,
      match: match,
    );
    if (mounted) widget.onError(error);
  }

  Future<void> _changeNetwork(RuleNetwork? network) async {
    if (network == widget.rule.network) return;
    final error = await widget.model.updateRule(
      widget.rule.id,
      pattern: widget.rule.pattern,
      match: widget.rule.match,
      network: network,
    );
    if (mounted) widget.onError(error);
  }

  void _showPinMenu() {
    final model = widget.model;
    final rule = widget.rule;
    unawaited(
      _pinMenu.showFlyout(
        builder: (flyoutContext) => MenuFlyout(
          items: [
            MenuFlyoutItem(
              leading: rule.target == null
                  ? const Icon(FluentIcons.check_mark, size: 10)
                  : null,
              text: Text(
                'Use list route (${model.listTargetName(widget.list.target)})',
              ),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                unawaited(model.pinRule(rule.id, null));
              },
            ),
            const MenuFlyoutSeparator(),
            for (final group in model.store.groups)
              MenuFlyoutItem(
                leading: rule.target == RuleTargetGroup(group.id)
                    ? const Icon(FluentIcons.check_mark, size: 10)
                    : null,
                text: Text(group.name),
                onPressed: () {
                  Navigator.of(flyoutContext).pop();
                  unawaited(model.pinRule(rule.id, RuleTargetGroup(group.id)));
                },
              ),
            for (final tunnel in model.store.tunnels)
              MenuFlyoutItem(
                leading: rule.target == RuleTargetTunnel(tunnel.id)
                    ? const Icon(FluentIcons.check_mark, size: 10)
                    : null,
                text: Text(tunnel.name),
                onPressed: () {
                  Navigator.of(flyoutContext).pop();
                  unawaited(
                    model.pinRule(rule.id, RuleTargetTunnel(tunnel.id)),
                  );
                },
              ),
            MenuFlyoutItem(
              leading: rule.target == const RuleTargetDirect()
                  ? const Icon(FluentIcons.check_mark, size: 10)
                  : null,
              text: const Text('Direct'),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                unawaited(model.pinRule(rule.id, const RuleTargetDirect()));
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showTraitMenu() {
    final rule = widget.rule;
    unawaited(
      _traitMenu.showFlyout(
        builder: (flyoutContext) => MenuFlyout(
          items: rule.isApp || rule.isIP
              ? [
                  for (final choice in _NetworkChoice.values)
                    MenuFlyoutItem(
                      leading: rule.network == choice.network
                          ? const Icon(FluentIcons.check_mark, size: 10)
                          : null,
                      text: Text(choice.title),
                      onPressed: () {
                        Navigator.of(flyoutContext).pop();
                        unawaited(_changeNetwork(choice.network));
                      },
                    ),
                ]
              : [
                  for (final match in RuleMatch.typedCases)
                    MenuFlyoutItem(
                      leading: rule.match == match
                          ? const Icon(FluentIcons.check_mark, size: 10)
                          : null,
                      text: Text(_matchChoiceLabel(match)),
                      onPressed: () {
                        Navigator.of(flyoutContext).pop();
                        unawaited(_changeMatch(match));
                      },
                    ),
                ],
        ),
      ),
    );
  }

  void _showRowMenu({Offset? position}) {
    final model = widget.model;
    final rule = widget.rule;
    final probeHost = rule.probeHost;
    final effectiveTarget =
        rule.target ?? _resolvedListTarget(model.store, widget.list.target);
    final probeKey = AppModelProbe.ruleProbeKey(rule.id);
    final probeDisabled = model.probeDisabledReason(effectiveTarget) != null;
    final others = widget.orderedLists
        .where((l) => l.id != widget.list.id)
        .toList(growable: false);
    unawaited(
      _menu.showFlyout(
        position: position,
        builder: (flyoutContext) => MenuFlyout(
          items: [
            if (probeHost != null) ...[
              MenuFlyoutItem(
                text: Text('Test $probeHost'),
                onPressed: probeDisabled
                    ? null
                    : () {
                        Navigator.of(flyoutContext).pop();
                        unawaited(
                          model.runHostProbe(
                            key: probeKey,
                            host: probeHost,
                            target: effectiveTarget,
                          ),
                        );
                      },
              ),
              const MenuFlyoutSeparator(),
            ],
            if (rule.isApp)
              MenuFlyoutItem(
                text: const Text('Show in Explorer'),
                onPressed: () {
                  Navigator.of(flyoutContext).pop();
                  widget.onAction(AppAction.revealFile(rule.pattern));
                },
              ),
            MenuFlyoutItem(
              text: const Text('Edit'),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                widget.onEdit(rule.id);
              },
            ),
            MenuFlyoutItem(
              text: Text(
                (rule.note ?? '').isEmpty ? 'Add note…' : 'Edit note…',
              ),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                Future.microtask(widget.onEditNote);
              },
            ),
            if (others.isNotEmpty)
              MenuFlyoutSubItem(
                text: const Text('Move to list'),
                showBehavior: SubItemShowAction.press,
                items: (_) => [
                  for (final other in others)
                    MenuFlyoutItem(
                      text: Text(other.name),
                      onPressed: () {
                        Navigator.of(flyoutContext).pop();
                        final ids = widget.selectedIDs.contains(rule.id)
                            ? widget.selectedIDs
                            : {rule.id};
                        unawaited(model.moveRules(ids, other.id));
                      },
                    ),
                ],
              ),
            MenuFlyoutSubItem(
              text: const Text('Route this one via'),
              showBehavior: SubItemShowAction.press,
              items: (_) => [
                for (final group in model.store.groups)
                  MenuFlyoutItem(
                    text: Text(group.name),
                    onPressed: () {
                      Navigator.of(flyoutContext).pop();
                      unawaited(
                        model.pinRule(rule.id, RuleTargetGroup(group.id)),
                      );
                    },
                  ),
                for (final tunnel in model.store.tunnels)
                  MenuFlyoutItem(
                    text: Text(tunnel.name),
                    onPressed: () {
                      Navigator.of(flyoutContext).pop();
                      unawaited(
                        model.pinRule(rule.id, RuleTargetTunnel(tunnel.id)),
                      );
                    },
                  ),
                MenuFlyoutItem(
                  text: const Text('Direct'),
                  onPressed: () {
                    Navigator.of(flyoutContext).pop();
                    unawaited(model.pinRule(rule.id, const RuleTargetDirect()));
                  },
                ),
              ],
            ),
            if (rule.target != null)
              MenuFlyoutItem(
                text: const Text('Use list route'),
                onPressed: () {
                  Navigator.of(flyoutContext).pop();
                  unawaited(model.pinRule(rule.id, null));
                },
              ),
            const MenuFlyoutSeparator(),
            MenuFlyoutItem(
              text: const Text('Delete'),
              onPressed: () {
                Navigator.of(flyoutContext).pop();
                unawaited(model.removeRule(rule.id));
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final rule = widget.rule;
    final theme = FluentTheme.of(context);
    if (widget.isEditing) {
      return RuleEditor(
        initialText: rule.pattern,
        initialMatch: rule.match,
        initialNetwork: rule.network,
        lockPattern: rule.isApp,
        onSubmit: (pattern, match, network) => model.updateRule(
          rule.id,
          pattern: pattern,
          match: match,
          network: network,
        ),
        onDone: widget.onEditFinished,
        hint: 'Enter to save, Esc to discard',
      );
    }

    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final caution = theme.resources.systemFillColorCaution;
    final critical = theme.resources.systemFillColorCritical;

    final shadowedBy = widget.issues
        .whereType<RuleIssueShadowed>()
        .firstOrNull
        ?.by;
    final earlierWinner = shadowedBy == null
        ? null
        : model.store.rules.where((r) => r.id == shadowedBy).firstOrNull;
    final earlierList = earlierWinner?.listID == null
        ? null
        : model.store.list(earlierWinner!.listID!);

    final row = Opacity(
      opacity: rule.isEnabled && widget.list.isEnabled ? 1 : 0.48,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 5, 10, 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 24,
              child: Checkbox(
                checked: rule.isEnabled,
                onChanged: (enabled) =>
                    unawaited(model.setRuleEnabled(rule.id, enabled ?? false)),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      rule.isApp
                          ? _AppRuleLabel(path: rule.pattern)
                          : GestureDetector(
                              onDoubleTap: () => widget.onEdit(rule.id),
                              child: Tooltip(
                                message:
                                    '${rule.pattern} — double-click to edit',
                                child: MonoText(rule.pattern),
                              ),
                            ),
                      if (rule.target case final target?)
                        FlyoutTarget(
                          controller: _pinMenu,
                          child: Tooltip(
                            message:
                                'Pinned exit — stays even if list route changes',
                            child: GestureDetector(
                              onTap: _showPinMenu,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  border: Border.all(
                                    color: theme
                                        .resources
                                        .controlStrokeColorDefault,
                                  ),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(FluentIcons.pinned, size: 9),
                                    const SizedBox(width: 3),
                                    Flexible(
                                      child: Text(
                                        'Pinned · ${target.isDirect ? 'Direct' : model.targetName(target)}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 10.5),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (rule.isApp && !_AppFile.exists(rule.pattern))
                        Chip(
                          'not found',
                          tint: caution,
                          tooltip:
                              '${rule.pattern} is missing; the rule matches again once it is back',
                        ),
                      for (final issue in widget.issues)
                        ...switch (issue) {
                          RuleIssueCoversLocalNetwork(
                            :final interface,
                            :final network,
                          ) =>
                            [
                              Chip(
                                'LAN overlap',
                                tint: caution,
                                tooltip:
                                    'Covers your LAN ($interface, $network); devices in it go through the tunnel while Wayfork is on',
                              ),
                            ],
                          RuleIssueCoversTunnelServer(:final tunnelName) => [
                            Chip(
                              'tunnel server',
                              tint: critical,
                              tooltip:
                                  'This pattern covers the server of $tunnelName; its own traffic would loop',
                            ),
                          ],
                          RuleIssueDuplicate() => [
                            Chip(
                              'duplicate',
                              tint: caution,
                              tooltip:
                                  'Same pattern, match and network as an earlier rule of this list',
                            ),
                          ],
                          RuleIssueTunnelMissing() => [
                            Chip('no tunnel', tint: critical),
                          ],
                          RuleIssueMissingSecret() => [
                            Chip('missing secret', tint: critical),
                          ],
                          RuleIssueShadowed() ||
                          RuleIssueTunnelDisabled() => const [],
                        },
                    ],
                  ),
                  if (!rule.isEnabled)
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: SecondaryText('paused'),
                    ),
                  if (shadowedBy != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Row(
                        children: [
                          Flexible(
                            child: SecondaryText(
                              'Shadowed by ${earlierList?.name ?? 'an earlier list'}',
                              color: caution,
                            ),
                          ),
                          if (earlierWinner?.listID case final targetListID?)
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: HoverButton(
                                onPressed: () => widget.onJump(
                                  targetListID,
                                  earlierWinner!.id,
                                ),
                                builder: (context, states) => Text(
                                  'Show →',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w500,
                                    color: accent,
                                    decoration: states.isHovered
                                        ? TextDecoration.underline
                                        : null,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  for (final issue in widget.issues)
                    if (issue is RuleIssueTunnelDisabled)
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: SecondaryText(
                          'paused — ${model.targetName(model.store.targetFor(rule) ?? const RuleTargetDirect())} is off',
                        ),
                      ),
                  if (rule.note case final note? when note.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Tooltip(message: note, child: SecondaryText(note)),
                    ),
                  if (rule.probeHost case final host?)
                    if (model.probeState(AppModelProbe.ruleProbeKey(rule.id))
                        case final probeState?)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: _HostProbeStatusLine(
                          state: probeState,
                          retryDisabledReason: model.probeDisabledReason(
                            rule.target ??
                                _resolvedListTarget(
                                  model.store,
                                  widget.list.target,
                                ),
                          ),
                          onRetry: () => unawaited(
                            model.runHostProbe(
                              key: AppModelProbe.ruleProbeKey(rule.id),
                              host: host,
                              target:
                                  rule.target ??
                                  _resolvedListTarget(
                                    model.store,
                                    widget.list.target,
                                  ),
                            ),
                          ),
                          onDismiss: () => model.clearProbe(
                            AppModelProbe.ruleProbeKey(rule.id),
                          ),
                        ),
                      ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: widget.compactTraffic ? 104 : 124,
              child: _buildTraitsCell(context),
            ),
            const SizedBox(width: 8),
            _RuleTrafficCell(
              model: model,
              ruleID: rule.id,
              isActive: widget.list.isEnabled && rule.isEnabled,
              compact: widget.compactTraffic,
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 48,
              child: switch (rule.probeHost) {
                final host? => Align(
                  alignment: Alignment.centerRight,
                  child: _RuleProbeButton(
                    key: ValueKey('row-test-${rule.id}'),
                    model: model,
                    host: host,
                    target:
                        rule.target ??
                        _resolvedListTarget(model.store, widget.list.target),
                    probeKey: AppModelProbe.ruleProbeKey(rule.id),
                    highlighted: _hovered || widget.isSelected,
                  ),
                ),
                null => const SizedBox.shrink(),
              },
            ),
            const SizedBox(width: 4),
            SizedBox(
              width: 24,
              child: IconButton(
                key: ValueKey('row-menu-${rule.id}'),
                icon: Icon(
                  FluentIcons.more,
                  size: 12,
                  color: _hovered || widget.isSelected
                      ? theme.resources.textFillColorSecondary
                      : theme.resources.textFillColorTertiary,
                ),
                onPressed: _showRowMenu,
              ),
            ),
          ],
        ),
      ),
    );

    final bgColor = widget.isFlashing
        ? caution.withValues(alpha: 0.18)
        : widget.isSelected
        ? accent.withValues(alpha: 0.14)
        : _hovered
        ? theme.resources.subtleFillColorSecondary
        : null;

    return DragTarget<_RowsDrag>(
      onWillAcceptWithDetails: (details) => !details.data.ids.contains(rule.id),
      onAcceptWithDetails: (details) => unawaited(
        model.moveRules(details.data.ids, rule.listID!, before: rule.id),
      ),
      builder: (context, candidate, _) => MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          color: bgColor,
          foregroundDecoration: candidate.isEmpty
              ? null
              : BoxDecoration(
                  border: Border(top: BorderSide(color: accent, width: 2)),
                ),
          child: FlyoutTarget(
            controller: _menu,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onSelect,
              onSecondaryTapUp: (details) =>
                  _showRowMenu(position: details.globalPosition),
              child: Draggable<_RowsDrag>(
                data: _RowsDrag(
                  widget.selectedIDs.contains(rule.id)
                      ? widget.selectedIDs
                      : {rule.id},
                ),
                feedback: _DragFeedback(
                  text: rule.isApp
                      ? RulePattern.appName(rule.pattern)
                      : rule.pattern,
                ),
                childWhenDragging: Opacity(opacity: 0.4, child: row),
                child: row,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTraitsCell(BuildContext context) {
    final theme = FluentTheme.of(context);
    final rule = widget.rule;
    final isNarrowed = (rule.isApp || rule.isIP)
        ? rule.network != null
        : rule.match != RuleMatch.suffix;
    final label = (rule.isApp || rule.isIP)
        ? _NetworkChoice.of(rule.network).title
        : _matchChoiceLabel(rule.match);

    final quietButton = FlyoutTarget(
      controller: _traitMenu,
      child: HoverButton(
        onPressed: _showTraitMenu,
        builder: (context, states) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          decoration: BoxDecoration(
            color: states.isHovered
                ? theme.resources.subtleFillColorSecondary
                : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: isNarrowed ? FontWeight.w500 : FontWeight.w400,
                    color: isNarrowed
                        ? theme.resources.textFillColorPrimary
                        : theme.resources.textFillColorSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 3),
              Icon(
                FluentIcons.chevron_down,
                size: 8,
                color: theme.resources.textFillColorTertiary,
              ),
            ],
          ),
        ),
      ),
    );

    if (rule.isIP) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Chip('IP'),
          const SizedBox(width: 3),
          Flexible(child: quietButton),
        ],
      );
    }
    return Align(alignment: Alignment.centerLeft, child: quietButton);
  }
}

// MARK: - Bottom Quick-Add Bar & Bulk Bar

class _QuickAddBar extends StatelessWidget {
  const _QuickAddBar({
    required this.controller,
    required this.model,
    required this.onChanged,
    required this.onSubmit,
    required this.onPickApp,
  });

  final TextEditingController controller;
  final AppModel model;
  final VoidCallback onChanged;
  final VoidCallback onSubmit;
  final VoidCallback onPickApp;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final trimmed = controller.text.trim();
    final inferred = trimmed.isEmpty
        ? null
        : trimmed.toLowerCase().endsWith('.exe')
        ? RuleMatch.app
        : RulePattern.inferMatch(trimmed);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      color: theme.resources.cardBackgroundFillColorSecondary,
      child: Row(
        children: [
          Expanded(
            child: TextBox(
              key: const ValueKey('quick-add-input'),
              controller: controller,
              placeholder: 'Add site, *.wildcard, or 10.0.0.0/24',
              onChanged: (text) {
                final translated = FakeIP.translate(text, model.fakeIPs);
                if (translated case FakeIPPatternTranslation(:final pattern)) {
                  controller.value = TextEditingValue(
                    text: pattern,
                    selection: TextSelection.collapsed(offset: pattern.length),
                  );
                }
                onChanged();
              },
              onSubmitted: (_) => onSubmit(),
              suffix: inferred == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          _matchBadge(inferred),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: accent,
                          ),
                        ),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            key: const ValueKey('quick-add-submit'),
            onPressed: trimmed.isEmpty ? null : onSubmit,
            child: const Text('Add'),
          ),
          const SizedBox(width: 6),
          Button(
            key: const ValueKey('quick-add-app'),
            onPressed: onPickApp,
            child: const Text('App…'),
          ),
        ],
      ),
    );
  }
}

class _BulkActionBar extends StatefulWidget {
  const _BulkActionBar({
    required this.model,
    required this.list,
    required this.selectedRows,
    required this.otherLists,
    required this.onClearSelection,
  });

  final AppModel model;
  final RuleList list;
  final List<Rule> selectedRows;
  final List<RuleList> otherLists;
  final VoidCallback onClearSelection;

  @override
  State<_BulkActionBar> createState() => _BulkActionBarState();
}

class _BulkActionBarState extends State<_BulkActionBar> {
  final _moveFlyout = FlyoutController();

  @override
  void dispose() {
    _moveFlyout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final ids = widget.selectedRows.map((r) => r.id).toSet();
    final allPaused = widget.selectedRows.every((r) => !r.isEnabled);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      color: accent.withValues(alpha: 0.12),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '${widget.selectedRows.length} rules selected',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: accent,
            ),
          ),
          if (widget.otherLists.isNotEmpty)
            FlyoutTarget(
              controller: _moveFlyout,
              child: Button(
                onPressed: () => unawaited(
                  _moveFlyout.showFlyout(
                    builder: (flyoutContext) => MenuFlyout(
                      items: [
                        for (final other in widget.otherLists)
                          MenuFlyoutItem(
                            text: Text(other.name),
                            onPressed: () {
                              Navigator.of(flyoutContext).pop();
                              unawaited(widget.model.moveRules(ids, other.id));
                              widget.onClearSelection();
                            },
                          ),
                      ],
                    ),
                  ),
                ),
                child: const Text('Move to list ▾'),
              ),
            ),
          Button(
            onPressed: () async {
              await widget.model.update(
                (store) => store.copyWith(
                  rules: [
                    for (final rule in store.rules)
                      if (ids.contains(rule.id))
                        rule.copyWith(isEnabled: allPaused)
                      else
                        rule,
                  ],
                ),
              );
              widget.onClearSelection();
            },
            child: Text(allPaused ? 'Resume' : 'Pause'),
          ),
          Button(
            onPressed: () async {
              await widget.model.update(
                (store) => store.copyWith(
                  rules: store.rules.where((r) => !ids.contains(r.id)).toList(),
                ),
              );
              widget.onClearSelection();
            },
            child: const Text('Delete'),
          ),
          HyperlinkButton(
            onPressed: widget.onClearSelection,
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }
}

// MARK: - Search & Route Trace Detail

class _SearchTraceDetail extends StatelessWidget {
  const _SearchTraceDetail({
    required this.model,
    required this.query,
    required this.orderedLists,
    required this.onClear,
    required this.onJump,
  });

  final AppModel model;
  final String query;
  final List<RuleList> orderedLists;
  final VoidCallback onClear;
  final void Function(String listID, String ruleID) onJump;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final needle = query.toLowerCase();
    final routedExitIDs = RuleValidator.availableExitIDs(
      model.store,
      missingSecrets: model.missingSecrets,
    );
    final trace = RuleTrace.evaluate(
      query,
      model.store,
      routedExitIDs: routedExitIDs,
    );
    final hits = <({RuleList list, Rule rule})>[
      for (final list in orderedLists)
        for (final rule in model.store.rulesIn(list.id))
          if (rule.pattern.toLowerCase().contains(needle) ||
              (rule.note ?? '').toLowerCase().contains(needle) ||
              (rule.isApp &&
                  RulePattern.appName(
                    rule.pattern,
                  ).toLowerCase().contains(needle)) ||
              list.name.toLowerCase().contains(needle))
            (list: list, rule: rule),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final compactTraffic = constraints.maxWidth < 480;
        final listColWidth = compactTraffic ? 128.0 : 156.0;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 11, 14, 11),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Search & Route Trace',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        SecondaryText(
                          '${StatusText.count(hits.length, 'matching rule')} for “$query”',
                        ),
                      ],
                    ),
                  ),
                  Button(onPressed: onClear, child: const Text('Done')),
                ],
              ),
            ),
            const Divider(),
            if (trace != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                child: _RouteTraceCard(
                  model: model,
                  trace: trace,
                  onJump: onJump,
                ),
              ),
            Container(
              height: 26,
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 0),
              color: theme.resources.cardBackgroundFillColorSecondary,
              child: Row(
                children: [
                  const SizedBox(width: 24),
                  const SizedBox(width: 8),
                  const Expanded(child: SecondaryText('Site or app')),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: listColWidth,
                    child: const SecondaryText('List → Exit'),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: compactTraffic ? 68 : 112,
                    child: const Align(
                      alignment: Alignment.centerRight,
                      child: SecondaryText('Traffic'),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(),
            Expanded(
              child: hits.isEmpty
                  ? _EmptyDetailState(
                      title: 'No rules match “$query”',
                      message: trace != null
                          ? 'You can still see above where ${trace.query} would route right now, or clear search to add it to a list.'
                          : 'Try a different site, app, or list name, or enter a full domain or IPv4 address to trace its route.',
                    )
                  : ListView.separated(
                      itemCount: hits.length,
                      separatorBuilder: (_, _) => Divider(
                        style: DividerThemeData(
                          decoration: BoxDecoration(
                            color: theme.resources.dividerStrokeColorDefault,
                          ),
                          horizontalMargin: EdgeInsets.zero,
                        ),
                      ),
                      itemBuilder: (context, index) {
                        final hit = hits[index];
                        final effective =
                            hit.rule.target ??
                            _resolvedListTarget(model.store, hit.list.target);
                        final exitName = effective.isDirect
                            ? 'Direct'
                            : model.targetName(effective);
                        final issues =
                            model.ruleIssues[hit.rule.id] ?? const [];
                        final shadowedBy = issues
                            .whereType<RuleIssueShadowed>()
                            .firstOrNull
                            ?.by;
                        final earlier = shadowedBy == null
                            ? null
                            : model.store.rules
                                  .where((r) => r.id == shadowedBy)
                                  .firstOrNull;
                        return Opacity(
                          opacity: hit.rule.isEnabled && hit.list.isEnabled
                              ? 1
                              : 0.48,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 5, 14, 5),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 24,
                                  child: Checkbox(
                                    checked: hit.rule.isEnabled,
                                    onChanged: (enabled) => unawaited(
                                      model.setRuleEnabled(
                                        hit.rule.id,
                                        enabled ?? false,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 2,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          hit.rule.isApp
                                              ? _AppRuleLabel(
                                                  path: hit.rule.pattern,
                                                )
                                              : MonoText(hit.rule.pattern),
                                          if (earlier?.listID
                                              case final winListID?)
                                            GestureDetector(
                                              onTap: () => onJump(
                                                winListID,
                                                earlier!.id,
                                              ),
                                              child: Chip(
                                                'shadowed',
                                                tint: theme
                                                    .resources
                                                    .systemFillColorCaution,
                                              ),
                                            ),
                                        ],
                                      ),
                                      if (hit.rule.note case final note?
                                          when note.isNotEmpty)
                                        SecondaryText(note),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: listColWidth,
                                  child: HoverButton(
                                    onPressed: () =>
                                        onJump(hit.list.id, hit.rule.id),
                                    builder: (context, states) => Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: states.isHovered
                                            ? theme
                                                  .resources
                                                  .subtleFillColorSecondary
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Row(
                                        children: [
                                          Container(
                                            width: 8,
                                            height: 8,
                                            decoration: BoxDecoration(
                                              color: ruleListColor(hit.list),
                                              borderRadius:
                                                  BorderRadius.circular(2.5),
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                          Expanded(
                                            child: Text(
                                              '${hit.list.name} → $exitName',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                _RuleTrafficCell(
                                  model: model,
                                  ruleID: hit.rule.id,
                                  isActive:
                                      hit.list.isEnabled && hit.rule.isEnabled,
                                  compact: compactTraffic,
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _RouteTraceCard extends StatelessWidget {
  const _RouteTraceCard({
    required this.model,
    required this.trace,
    required this.onJump,
  });

  final AppModel model;
  final RuleTraceResult trace;
  final void Function(String listID, String ruleID) onJump;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final isDirect = trace.target.isDirect;
    final tint = isDirect
        ? theme.resources.systemFillColorSuccess
        : theme.accentColor.defaultBrushFor(theme.brightness);
    final exitName = isDirect ? 'Direct' : model.targetName(trace.target);
    final winningList = trace.winner == null
        ? null
        : model.store.list(trace.winner!.listID);

    String detailSentence() {
      final winner = trace.winner;
      if (winner == null) {
        return 'No active rule matched — falls through to Everything else ($exitName).';
      }
      final scope = winner.rule.network == null
          ? ''
          : ' · ${winner.rule.network!.jsonValue.toUpperCase()} only';
      var text =
          'Matched ${winner.rule.pattern} (${_matchBadge(winner.rule.match)}$scope).';
      if (trace.laterMatches.isNotEmpty) {
        final laterList =
            model.store.list(trace.laterMatches.first.listID)?.name ??
            'another list';
        if (trace.hasTransportNarrowing) {
          text += ' Other transport continues to $laterList.';
        } else if (trace.laterMatches.length == 1) {
          text += ' Later match in $laterList is shadowed.';
        } else {
          text +=
              ' Later matches in $laterList (+${trace.laterMatches.length - 1} more) are shadowed.';
        }
      }
      return text;
    }

    String? caveat() {
      if (trace.hasRelevantAppRules && trace.hasTransportNarrowing) {
        return 'Static trace ignores process and transport — earlier app rules or the other transport protocol may route some connections differently.';
      }
      if (trace.hasRelevantAppRules) {
        return 'Active app rules earlier in priority may route connections from those apps differently.';
      }
      if (trace.hasTransportNarrowing && trace.winner?.rule.network != null) {
        final net = trace.winner!.rule.network!;
        final other = net == RuleNetwork.tcp ? 'UDP' : 'TCP';
        return 'Only ${net.jsonValue.toUpperCase()} matches this rule; $other falls through.';
      }
      return null;
    }

    final note = caveat();
    final isDomain = trace.kind == RuleTraceQueryKind.domain;
    final probeKey = AppModelProbe.traceProbeKey(trace.query, trace.target);
    final probeState = isDomain ? model.probeState(probeKey) : null;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.11),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: tint.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _ExitDot(
                target: trace.target,
                isRunning: model.globalState.isRunning,
                isError: false,
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    MonoText(trace.query),
                    const Text('→'),
                    Text(
                      exitName,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    Chip(winningList?.name ?? 'Fallback'),
                  ],
                ),
              ),
              if (isDomain) ...[
                const SizedBox(width: 8),
                _RuleProbeButton(
                  key: const ValueKey('trace-test-button'),
                  model: model,
                  host: trace.query,
                  target: trace.target,
                  probeKey: probeKey,
                  highlighted: true,
                ),
              ],
              if (trace.winner case final winner?) ...[
                const SizedBox(width: 8),
                HoverButton(
                  onPressed: () => onJump(winner.listID, winner.rule.id),
                  builder: (context, states) => Text(
                    'Show →',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: theme.accentColor.defaultBrushFor(
                        theme.brightness,
                      ),
                      decoration: states.isHovered
                          ? TextDecoration.underline
                          : null,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 3),
          Padding(
            padding: const EdgeInsets.only(left: 14),
            child: SecondaryText(detailSentence(), maxLines: 2),
          ),
          if (note != null)
            Padding(
              padding: const EdgeInsets.only(left: 14, top: 2),
              child: SecondaryText(
                note,
                color: theme.resources.systemFillColorCaution,
                maxLines: 2,
              ),
            ),
          if (probeState != null)
            Padding(
              padding: const EdgeInsets.only(left: 14, top: 4),
              child: _HostProbeStatusLine(
                state: probeState,
                retryDisabledReason: model.probeDisabledReason(trace.target),
                onRetry: () => unawaited(
                  model.runHostProbe(
                    key: probeKey,
                    host: trace.query,
                    target: trace.target,
                  ),
                ),
                onDismiss: () => model.clearProbe(probeKey),
              ),
            ),
        ],
      ),
    );
  }
}

class _RuleProbeButton extends StatelessWidget {
  const _RuleProbeButton({
    required this.model,
    required this.host,
    required this.target,
    required this.probeKey,
    required this.highlighted,
    super.key,
  });

  final AppModel model;
  final String host;
  final RuleTarget target;
  final String probeKey;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final exitName = target.isDirect ? 'Direct' : model.targetName(target);
    final state = model.probeState(probeKey);
    if (state != null && state.isRunning) {
      return Tooltip(
        message: 'Testing $host via $exitName…',
        child: const SizedBox(
          width: 14,
          height: 14,
          child: ProgressRing(strokeWidth: 2),
        ),
      );
    }
    final disabledReason = model.probeDisabledReason(target);
    final enabled = disabledReason == null;
    return Tooltip(
      message: disabledReason ?? 'Test $host via $exitName',
      child: HoverButton(
        onPressed: enabled
            ? () => unawaited(
                model.runHostProbe(key: probeKey, host: host, target: target),
              )
            : null,
        builder: (context, states) {
          final hovered = enabled && states.isHovered;
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: hovered
                  ? accent.withValues(alpha: 0.12)
                  : theme.resources.subtleFillColorSecondary.withValues(
                      alpha: highlighted ? 0.8 : 0.4,
                    ),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: hovered
                    ? accent.withValues(alpha: 0.4)
                    : theme.resources.controlStrokeColorDefault.withValues(
                        alpha: highlighted ? 0.9 : 0.45,
                      ),
              ),
            ),
            child: Text(
              'Test',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: !enabled
                    ? theme.resources.textFillColorDisabled
                    : hovered
                    ? accent
                    : highlighted
                    ? theme.resources.textFillColorPrimary
                    : theme.resources.textFillColorSecondary,
              ),
            ),
          );
        },
      ),
    );
  }
}

class _HostProbeStatusLine extends StatelessWidget {
  const _HostProbeStatusLine({
    required this.state,
    required this.retryDisabledReason,
    required this.onRetry,
    required this.onDismiss,
  });

  final HostProbeState state;
  final String? retryDisabledReason;
  final VoidCallback onRetry;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final success = theme.resources.systemFillColorSuccess;
    final caution = theme.resources.systemFillColorCaution;

    Widget dismissButton() => Tooltip(
      message: 'Dismiss test result',
      child: HoverButton(
        onPressed: onDismiss,
        builder: (context, states) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
          child: Icon(
            FluentIcons.chrome_close,
            size: 8.5,
            color: states.isHovered
                ? theme.resources.textFillColorPrimary
                : theme.resources.textFillColorTertiary,
          ),
        ),
      ),
    );

    return switch (state) {
      HostProbeRunning(:final host, :final exitName) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 10,
            height: 10,
            child: ProgressRing(strokeWidth: 1.75),
          ),
          const SizedBox(width: 5),
          Flexible(child: SecondaryText('Testing $host via $exitName…')),
        ],
      ),
      HostProbeReachable(
        :final exitName,
        :final memberName,
        :final milliseconds,
      ) =>
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(FluentIcons.completed_solid, size: 11, color: success),
            const SizedBox(width: 5),
            Flexible(
              child: SecondaryText(
                'Reachable · $milliseconds ms via '
                '${memberName == null ? exitName : '$exitName ($memberName)'}',
              ),
            ),
            const SizedBox(width: 4),
            dismissButton(),
          ],
        ),
      HostProbeFailed(:final reason) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(FluentIcons.info_solid, size: 11, color: caution),
          const SizedBox(width: 5),
          Flexible(
            child: Tooltip(
              message: reason,
              child: SecondaryText(
                'Failed · $reason',
                color: caution,
                maxLines: 2,
              ),
            ),
          ),
          if (retryDisabledReason == null) ...[
            const SizedBox(width: 6),
            HoverButton(
              onPressed: onRetry,
              builder: (context, states) => Text(
                'Retry',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: accent,
                  decoration: states.isHovered
                      ? TextDecoration.underline
                      : null,
                ),
              ),
            ),
          ],
          const SizedBox(width: 4),
          dismissButton(),
        ],
      ),
    };
  }
}

// MARK: - Recent Sites Detail

class _RecentSitesDetail extends StatelessWidget {
  const _RecentSitesDetail({
    required this.model,
    required this.orderedLists,
    required this.onNewListForHost,
  });

  final AppModel model;
  final List<RuleList> orderedLists;
  final ValueChanged<String> onNewListForHost;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final rows = model.recentHosts;
        final preferredID = model.preferredListID;
        final preferred = preferredID == null
            ? (orderedLists.isEmpty ? null : orderedLists.first)
            : (model.store.list(preferredID) ??
                  (orderedLists.isEmpty ? null : orderedLists.first));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 11, 16, 11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Recent sites',
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SecondaryText(
                    model.globalState.isRunning
                        ? 'Unmatched domains seen in the last 5 minutes'
                        : 'Turn Wayfork on to see recent connections',
                  ),
                ],
              ),
            ),
            const Divider(),
            if (!model.globalState.isRunning)
              const Expanded(
                child: _EmptyDetailState(
                  title: 'Wayfork is off',
                  message:
                      'Turn Wayfork on to capture unmatched sites and add them to lists in one click.',
                ),
              )
            else if (rows.isEmpty)
              const Expanded(
                child: _EmptyDetailState(
                  title: 'Nothing new in the last 5 minutes',
                  message:
                      'Unmatched sites you visit appear here so you can route them without typing domains by hand.',
                ),
              )
            else ...[
              Container(
                height: 26,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                color: theme.resources.cardBackgroundFillColorSecondary,
                child: const Row(
                  children: [
                    Expanded(child: SecondaryText('Domain')),
                    SizedBox(width: 8),
                    SizedBox(width: 84, child: SecondaryText('App')),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 156,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: SecondaryText('Add to list'),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(),
              Expanded(
                child: ListView.separated(
                  itemCount: rows.length,
                  separatorBuilder: (_, _) => const Divider(),
                  itemBuilder: (context, index) => _RecentSiteRow(
                    model: model,
                    row: rows[index],
                    preferred: preferred,
                    orderedLists: orderedLists,
                    onNewList: () => onNewListForHost(rows[index].host),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _RecentSiteRow extends StatefulWidget {
  const _RecentSiteRow({
    required this.model,
    required this.row,
    required this.preferred,
    required this.orderedLists,
    required this.onNewList,
  });

  final AppModel model;
  final RecentHost row;
  final RuleList? preferred;
  final List<RuleList> orderedLists;
  final VoidCallback onNewList;

  @override
  State<_RecentSiteRow> createState() => _RecentSiteRowState();
}

class _RecentSiteRowState extends State<_RecentSiteRow> {
  final _flyout = FlyoutController();

  @override
  void dispose() {
    _flyout.dispose();
    super.dispose();
  }

  Future<void> _addTo(RuleList list) async {
    final error = await widget.model.quickAdd(
      input: widget.model.recentRulePattern(widget.row.host),
      target: const RuleTargetDirect(),
      listID: list.id,
    );
    if (error == null) {
      widget.model.hideRecent(widget.row.host);
    }
  }

  @override
  Widget build(BuildContext context) {
    final process = _processLabel(widget.row.processPath);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Tooltip(
              message: widget.row.host,
              child: MonoText(widget.row.host),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 84,
            child: SecondaryText(process.isEmpty ? '—' : process),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 156,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (widget.preferred case final target?) ...[
                  Flexible(
                    child: Button(
                      onPressed: () => unawaited(_addTo(target)),
                      child: Text(
                        '+ ${target.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  FlyoutTarget(
                    controller: _flyout,
                    child: Button(
                      style: ButtonStyle(
                        padding: WidgetStateProperty.all(
                          const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 5,
                          ),
                        ),
                      ),
                      onPressed: () => unawaited(
                        _flyout.showFlyout(
                          builder: (flyoutContext) => MenuFlyout(
                            items: [
                              for (final list in widget.orderedLists)
                                MenuFlyoutItem(
                                  text: Text(
                                    '${list.name} · ${widget.model.listTargetName(list.target)}',
                                  ),
                                  onPressed: () {
                                    Navigator.of(flyoutContext).pop();
                                    unawaited(_addTo(list));
                                  },
                                ),
                              const MenuFlyoutSeparator(),
                              MenuFlyoutItem(
                                text: const Text('New list…'),
                                onPressed: () {
                                  Navigator.of(flyoutContext).pop();
                                  Future.microtask(widget.onNewList);
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      child: const Icon(FluentIcons.chevron_down, size: 9),
                    ),
                  ),
                ] else
                  Button(
                    onPressed: widget.onNewList,
                    child: const Text('+ New list'),
                  ),
                IconButton(
                  icon: const Icon(FluentIcons.chrome_close, size: 10),
                  onPressed: () => widget.model.hideRecent(widget.row.host),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyDetailState extends StatelessWidget {
  const _EmptyDetailState({
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(28),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                color: FluentTheme.of(context).resources.textFillColorSecondary,
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 12),
              FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    ),
  );
}

// MARK: - Inline RuleEditor & Helpers

/// The row in edit mode: pattern, match and (F23) network.
class RuleEditor extends StatefulWidget {
  const RuleEditor({
    required this.onSubmit,
    required this.onDone,
    required this.hint,
    this.initialText = '',
    this.initialMatch = RuleMatch.suffix,
    this.initialNetwork,
    this.lockPattern = false,
    super.key,
  });

  final Future<String?> Function(
    String pattern,
    RuleMatch match,
    RuleNetwork? network,
  )
  onSubmit;
  final VoidCallback onDone;
  final String hint;
  final String initialText;
  final RuleMatch initialMatch;
  final RuleNetwork? initialNetwork;
  final bool lockPattern;

  @override
  State<RuleEditor> createState() => _RuleEditorState();
}

class _RuleEditorState extends State<RuleEditor> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  late RuleMatch _match;
  RuleNetwork? _network;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller.text = widget.initialText;
    _match = widget.initialMatch;
    _network = widget.initialNetwork;
    _focus.requestFocus();
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged(String text) {
    final translated = FakeIP.translate(text, AppScope.of(context).fakeIPs);
    setState(() {
      _error = null;
      if (translated case FakeIPPatternTranslation(:final pattern)) {
        _controller.value = TextEditingValue(
          text: pattern,
          selection: TextSelection.collapsed(offset: pattern.length),
        );
        _match = RulePattern.inferMatch(pattern);
        _network = RuleNetwork.normalized(_network, _match);
        return;
      }
      _match = switch (RulePattern.inferMatch(text)) {
        RuleMatch.wildcard => RuleMatch.wildcard,
        RuleMatch.ip => RuleMatch.ip,
        _ => _match == RuleMatch.ip ? RuleMatch.suffix : _match,
      };
      _network = RuleNetwork.normalized(_network, _match);
    });
  }

  Future<void> _submit() async {
    final message = await widget.onSubmit(
      _controller.text,
      _match,
      RuleNetwork.normalized(_network, _match),
    );
    if (!mounted) return;
    if (message == null) {
      widget.onDone();
    } else {
      setState(() => _error = message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.onDone,
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 24,
                  child: Checkbox(checked: true, onChanged: null),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: CallbackShortcuts(
                    bindings: {
                      if (widget.lockPattern) ...{
                        const SingleActivator(LogicalKeyboardKey.enter): () =>
                            unawaited(_submit()),
                        const SingleActivator(
                          LogicalKeyboardKey.numpadEnter,
                        ): () =>
                            unawaited(_submit()),
                      },
                    },
                    child: TextBox(
                      controller: _controller,
                      focusNode: _focus,
                      readOnly: widget.lockPattern,
                      placeholder: 'example.com or 10.0.0.0/24',
                      onChanged: _onChanged,
                      onSubmitted: (_) => unawaited(_submit()),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 108,
                  child: widget.lockPattern
                      ? SecondaryText(_matchChoiceLabel(_match))
                      : ComboBox<RuleMatch>(
                          isExpanded: true,
                          value: _match,
                          items: [
                            for (final match in RuleMatch.typedCases)
                              ComboBoxItem(
                                value: match,
                                child: Text(_matchChoiceLabel(match)),
                              ),
                          ],
                          onChanged: (match) => setState(() {
                            _match = match ?? _match;
                            _network = RuleNetwork.normalized(_network, _match);
                          }),
                        ),
                ),
                if (_match.isApp || _match.isIP) ...[
                  const SizedBox(width: 8),
                  Tooltip(
                    message:
                        'UDP carries calls, voice and games; TCP carries everything else.',
                    child: SizedBox(
                      width: 112,
                      child: ComboBox<_NetworkChoice>(
                        isExpanded: true,
                        value: _NetworkChoice.of(_network),
                        items: [
                          for (final choice in _NetworkChoice.values)
                            ComboBoxItem(
                              value: choice,
                              child: Text(choice.title),
                            ),
                        ],
                        onChanged: (choice) {
                          setState(() {
                            if (choice != null) _network = choice.network;
                          });
                          _focus.requestFocus();
                        },
                      ),
                    ),
                  ),
                ],
              ],
            ),
            if (_error case final message?)
              Padding(
                padding: const EdgeInsets.only(top: 3, left: 32),
                child: SecondaryText(
                  message,
                  color: theme.resources.systemFillColorCritical,
                  maxLines: 2,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AppRuleLabel extends StatelessWidget {
  const _AppRuleLabel({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    final exists = _AppFile.exists(path);
    return Tooltip(
      message: path,
      child: Opacity(
        opacity: exists ? 1 : 0.6,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              FluentIcons.app_icon_default,
              size: 12,
              color: FluentTheme.of(context).resources.textFillColorSecondary,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                RulePattern.appName(path),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

abstract final class _AppFile {
  static const _ttl = Duration(seconds: 5);
  static final _cache = <String, ({DateTime at, bool exists})>{};

  static bool exists(String path) {
    final now = DateTime.now();
    final cached = _cache[path];
    if (cached != null && now.difference(cached.at) < _ttl) {
      return cached.exists;
    }
    final exists = File(path).existsSync();
    _cache[path] = (at: now, exists: exists);
    return exists;
  }
}

class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: theme.resources.cardBackgroundFillColorDefault,
        border: Border.all(color: theme.resources.cardStrokeColorDefault),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: 'Consolas',
          fontSize: 12,
          color: theme.resources.textFillColorPrimary,
        ),
      ),
    );
  }
}

RuleTarget _resolvedListTarget(Store store, RuleListTarget target) =>
    switch (target) {
      RuleListExit(:final exit) => exit,
      RuleListEverythingElse() => switch (store.effectiveDefaultExit) {
        DefaultExitTunnel(:final tunnel) => RuleTargetTunnel(tunnel.id),
        DefaultExitGroup(:final group) => RuleTargetGroup(group.id),
        null => const RuleTargetDirect(),
      },
    };

String _processLabel(String? path) {
  if (path == null || path.isEmpty) return '';
  return RulePattern.appName(path);
}

bool _isExitDetailError(String detail) =>
    detail == 'Disabled' ||
    detail == 'Missing secret' ||
    detail == 'Not reachable' ||
    detail == 'Missing exit';

String _compactRate(double bytesPerSecond) {
  final clamped = bytesPerSecond.isFinite && bytesPerSecond > 0
      ? bytesPerSecond
      : 0.0;
  const units = ['B', 'K', 'M', 'G', 'T', 'P'];
  var value = clamped;
  var unit = 0;
  while (value >= 999.5 && unit < units.length - 1) {
    value /= 1000;
    unit += 1;
  }
  if (unit == 0) return '${value.round()}B';
  final text = value < 9.95
      ? value.toStringAsFixed(1)
      : value.toStringAsFixed(0);
  return '$text${units[unit]}';
}

String _matchBadge(RuleMatch match) => switch (match) {
  RuleMatch.suffix => 'subdomains',
  RuleMatch.exact => 'exact',
  RuleMatch.wildcard => 'wildcard',
  RuleMatch.ip => 'IP range',
  RuleMatch.app => 'app',
};

String _matchChoiceLabel(RuleMatch match) => switch (match) {
  RuleMatch.suffix => 'subdomains',
  RuleMatch.exact => 'exact only',
  RuleMatch.wildcard => 'wildcard',
  RuleMatch.ip => 'IP range',
  RuleMatch.app => 'app',
};

enum _NetworkChoice {
  both('TCP + UDP', null),
  tcp('TCP only', RuleNetwork.tcp),
  udp('UDP only', RuleNetwork.udp);

  const _NetworkChoice(this.title, this.network);

  final String title;
  final RuleNetwork? network;

  static _NetworkChoice of(RuleNetwork? network) =>
      values.firstWhere((choice) => choice.network == network);
}
