import 'package:wayfork/core/app/feature_text.dart';
import 'package:wayfork/core/ipc/service_connection.dart';

/// What `updateBlockList` and `setBlockListDaily` answer:
/// the list in use afterwards, and why it is still the previous one when the
/// update failed.
final class BlockListUpdateResult {
  const BlockListUpdateResult({
    required this.info,
    required this.changed,
    this.error,
  });

  final BlockListInfo info;
  final bool changed;
  final String? error;
}

/// The block list requests (F18; docs/design/08-windows.md, "Block list
/// updates").
extension BlockListCalls on ServiceConnection {
  Future<BlockListInfo> getBlockList() async =>
      _info(await call('getBlockList'));

  Future<BlockListUpdateResult> updateBlockList() async =>
      _result(await call('updateBlockList'));

  /// Whether the service updates the list daily, for as long as this connection
  /// lasts. An update that is due runs before the answer.
  Future<BlockListUpdateResult> setBlockListDaily({
    required bool enabled,
  }) async =>
      _result(await call('setBlockListDaily', params: {'enabled': enabled}));

  static BlockListUpdateResult _result(Object? result) {
    final json = _object(result);
    return BlockListUpdateResult(
      info: _info(json['status']),
      changed: json['changed'] == true,
      error: json['error'] as String?,
    );
  }

  static Map<String, Object?> _object(Object? value) {
    if (value is Map<String, Object?>) return value;
    throw const FormatException('expected an object');
  }

  static BlockListInfo _info(Object? result) {
    final json = _object(result);
    return json['available'] == true
        ? BlockListInfo.fromSidecar(json)
        : BlockListInfo.missing;
  }
}
