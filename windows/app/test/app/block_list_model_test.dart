import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/app/model/app_model.dart';
import 'package:wayfork/core/model/settings.dart';

import 'fakes.dart';

void main() {
  Map<String, Object?> list({String? checkedAt}) => {
    'available': true,
    'version': '202612251240',
    'entries': 69721,
    'checkedAt': ?checkedAt,
  };

  Settings blocking({bool autoUpdate = true}) => Settings(
    blockList: BlockListSettings(isEnabled: true, autoUpdate: autoUpdate),
  );

  Future<Harness> started(
    Settings settings,
    Map<String, Object?> status,
  ) async {
    final harness = Harness(settings: settings)..service.blockList = status;
    addTearDown(harness.dispose);
    await harness.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return harness;
  }

  test('the service is told whether to update daily', () async {
    final harness = await started(
      blocking(),
      list(checkedAt: '2020-01-01T00:00:00Z'),
    );
    final daily = harness.service.blockListDaily;
    expect(daily, [true]);

    Future<void> settled() =>
        Future<void>.delayed(const Duration(milliseconds: 50));
    await harness.model.setBlockListAutoUpdate(enabled: false);
    await settled();
    await harness.model.setBlockListAutoUpdate(enabled: true);
    await settled();
    await harness.model.setBlockList(enabled: false);
    await settled();
    expect(daily, [true, false, true, false]);

    // The app itself downloads nothing, however old the list is.
    expect(harness.service.blockListUpdates, 0);
    expect(harness.model.blockList.entries, 69721);
  });

  test('quitting ends the connection the daily update hangs on', () async {
    final harness = await started(blocking(), list());
    expect(harness.service.blockListDaily, [true]);
    expect(harness.service.current.toService.isClosed, false);

    await harness.model.shutdown();

    expect(harness.service.current.toService.isClosed, true);
    expect(harness.service.blockListUpdates, 0);
  });

  test('a new connection switches the daily update on again', () async {
    final harness = await started(blocking(), list());

    await harness.service.current.drop();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(harness.service.connections, hasLength(2));
    expect(harness.service.blockListDaily, [true, true]);
  });

  test('a daily update that failed is shown until one works', () async {
    final harness = await started(blocking(), list());
    harness.service.blockListDailyError = 'download failed';
    await harness.model.syncBlockList();
    expect(harness.model.blockListUpdateError, 'download failed');
    expect(harness.model.blockList.entries, 69721);

    harness.service.blockListDailyError = null;
    await harness.model.syncBlockList();
    expect(harness.model.blockListUpdateError, isNull);
  });

  test('an update of the service in the background ends the message', () async {
    // At sign-in the network was not up yet.
    final harness = await started(blocking(), list());
    harness.service.blockListDailyError = 'download failed';
    await harness.model.syncBlockList();
    await harness.model.refreshBlockList();
    expect(harness.model.blockListUpdateError, 'download failed');

    harness.service.blockList = list(checkedAt: '2026-12-26T07:01:00Z');
    await harness.model.refreshBlockList();
    expect(harness.model.blockListUpdateError, isNull);
  });

  test('a failed update is shown and the list stays', () async {
    final harness = await started(blocking(autoUpdate: false), list());
    harness.service.blockListError = 'download failed';

    await harness.model.updateBlockList();

    expect(harness.model.blockListUpdateError, 'download failed');
    expect(harness.model.blockList.entries, 69721);
    expect(harness.model.isUpdatingBlockList, false);
  });

  test('a list the service lost is not offered any more', () async {
    final harness = await started(blocking(), {
      ...list(checkedAt: DateTime.now().toUtc().toIso8601String()),
    });
    expect(harness.model.blockList.isAvailable, true);

    harness.service.blockList = {'available': false};
    await harness.model.syncBlockList();

    expect(harness.model.blockList.isAvailable, false);
    expect(harness.service.blockListUpdates, 0);
  });

  test('the store keeps the daily switch only when it is off', () {
    expect(const BlockListSettings().toJson(), isNot(contains('autoUpdate')));
    final off = const BlockListSettings(autoUpdate: false).toJson();
    expect(BlockListSettings.fromJson(off).autoUpdate, false);
  });
}
