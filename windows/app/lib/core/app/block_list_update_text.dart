import 'package:wayfork/core/app/feature_text.dart';

/// Strings of the list rows in the *Blocking* section (F18;
/// docs/design/08-windows.md, "Block list updates").
abstract final class BlockListUpdateText {
  /// The line beside *Update now*: what happened last, or what is going on.
  static String status({
    required BlockListInfo info,
    required bool isUpdating,
    required String? error,
  }) {
    if (isUpdating) return 'Loading the list…';
    // The reason is technical and long: it goes to the log.
    if (error != null) {
      return 'Update failed, the current list stays. See Logs.';
    }
    final checkedAt = info.checkedAt;
    if (checkedAt == null) return 'Not checked for a newer list yet';
    final checked = 'Last checked ${BlockListText.dateTime(checkedAt)}';
    // A check that found nothing newer is later than the installed download.
    final updatedAt = info.updatedAt;
    return updatedAt == null || checkedAt.isAfter(updatedAt)
        ? '$checked · already up to date'
        : checked;
  }

  static const daily = 'While Wayfork runs and blocking is on';
}
