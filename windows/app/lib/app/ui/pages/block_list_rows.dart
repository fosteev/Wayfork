part of 'general_page.dart';

/// The rows of General › Blocking about the list itself: the daily update and
/// *Update now* (F18).
class _BlockListRows extends StatefulWidget {
  const _BlockListRows({required this.model});

  final AppModel model;

  @override
  State<_BlockListRows> createState() => _BlockListRowsState();
}

class _BlockListRowsState extends State<_BlockListRows> {
  /// The service updates the list on its own; this only shows it.
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    unawaited(widget.model.refreshBlockList());
    _refresh = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(widget.model.refreshBlockList());
    });
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final info = model.blockList;
    final rows = [
      _SettingRow(
        label: 'Update the list daily',
        hint: BlockListUpdateText.daily,
        child: ToggleSwitch(
          checked: model.settings.blockList.autoUpdate,
          onChanged: info.isAvailable
              ? (on) => unawaited(model.setBlockListAutoUpdate(enabled: on))
              : null,
        ),
      ),
      _SettingRow(
        label: 'List updates',
        hint: BlockListUpdateText.status(
          info: info,
          isUpdating: model.isUpdatingBlockList,
          error: model.blockListUpdateError,
        ),
        child: Button(
          onPressed: info.isAvailable && model.canUpdateBlockList
              ? () => unawaited(model.updateBlockList())
              : null,
          child: const Text('Update now'),
        ),
      ),
    ];
    // One child of the section's card, so it draws the dividers in between.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, row) in rows.indexed) ...[
          if (index > 0)
            Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
          row,
        ],
      ],
    );
  }
}
