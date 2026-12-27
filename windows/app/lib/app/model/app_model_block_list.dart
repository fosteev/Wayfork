part of 'app_model.dart';

// Block list updates (F18, docs/design/08-windows.md, "Block list updates"): the
// service keeps the list up to date while the app runs; the app tells it whether
// to.

extension AppModelBlockList on AppModel {
  /// The list in use as the service reported it, else what this build ships.
  BlockListInfo get blockList => _serviceBlockList ?? _installedBlockList;

  Future<void> setBlockListAutoUpdate({required bool enabled}) =>
      updateSettings(
        (settings) => settings.copyWith(
          blockList: settings.blockList.copyWith(autoUpdate: enabled),
        ),
      );

  bool get isUpdatingBlockList => _updatingBlockList;

  /// Why the last update attempt failed; null after a successful one.
  String? get blockListUpdateError => _blockListError;

  bool get canUpdateBlockList => _client.isConnected && !_updatingBlockList;

  /// Asks the service which list it uses. A failed request keeps what was known;
  /// an answer that there is none does not, or a plan would name a missing file.
  Future<void> refreshBlockList() async {
    if (!_client.isConnected) return;
    try {
      final info = await _client.getBlockList();
      // The service has succeeded since: an earlier failure is over.
      if (info.checkedAt != _serviceBlockList?.checkedAt) {
        _blockListError = null;
      }
      _serviceBlockList = info.isAvailable ? info : null;
      _changed();
    } on Object catch (error) {
      logs.app(
        LogLevel.debug,
        'block list status: ${AppModel._describe(error)}',
      );
    }
  }

  /// Tells the service, when it connects and when the settings change, whether
  /// to update the list daily — it does so from then on, with the window closed
  /// too, until the app quits.
  Future<void> syncBlockList() async {
    await refreshBlockList();
    if (!_client.isConnected || _shuttingDown) return;
    final daily = settings.blockList.isEnabled && settings.blockList.autoUpdate;
    try {
      // Answers after an update when one was due.
      final result = await _client.setBlockListDaily(enabled: daily);
      // An update the user started meanwhile brings a newer answer.
      if (!_updatingBlockList) {
        _serviceBlockList = result.info.isAvailable ? result.info : null;
        _blockListError = result.error;
        _changed();
      }
    } on Object catch (error) {
      logs.app(
        LogLevel.debug,
        'daily block list update: ${AppModel._describe(error)}',
      );
    }
  }

  /// *Update now*. The list is downloaded, checked and swapped; on any failure
  /// the current one stays.
  Future<void> updateBlockList() async {
    if (!canUpdateBlockList) return;
    _updatingBlockList = true;
    _blockListError = null;
    _changed();
    try {
      final result = await _client.updateBlockList();
      _serviceBlockList = result.info.isAvailable ? result.info : null;
      _blockListError = result.error;
      // A failure is in the log already: the service writes it.
      if (result.error == null) {
        logs.app(
          LogLevel.info,
          result.changed ? 'block list updated' : 'block list is up to date',
        );
      }
    } on Object catch (error) {
      _blockListError = AppModel._describe(error);
      logs.app(LogLevel.warning, 'block list update: $_blockListError');
    } finally {
      _updatingBlockList = false;
      _changed();
    }
  }
}
