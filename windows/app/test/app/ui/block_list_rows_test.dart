import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/app/model/app_model.dart';

import 'general_page_test.dart' show page;
import 'ui_harness.dart';

void main() {
  testWidgets('the page follows what the service updated on its own', (
    tester,
  ) async {
    final app = await boot(tester);
    app.service.blockList = {'available': true, 'entries': 3};
    await tester.pumpWidget(page(app).widget);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Not checked for a newer list yet'), findsOneWidget);

    app.service.blockList = {
      ...app.service.blockList,
      'checkedAt': '2026-12-25T12:00:00Z',
    };
    await tester.pump(const Duration(minutes: 1));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Last checked 2026-12-25'), findsOneWidget);
    expect(find.textContaining('already up to date'), findsOneWidget);

    // A check that brought a new list does not say so.
    app.service.blockList = {
      ...app.service.blockList,
      'updatedAt': '2026-12-25T12:00:00Z',
    };
    await tester.pump(const Duration(minutes: 1));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('already up to date'), findsNothing);
  });

  testWidgets('a failed update is one short line, the reason is in the log', (
    tester,
  ) async {
    final app = await boot(tester);
    app.service.blockList = {'available': true, 'entries': 3};
    app.service.blockListError = 'download failed: Get "https://x": no host';
    await tester.runAsync(app.model.refreshBlockList);
    await tester.pumpWidget(page(app).widget);
    await tester.runAsync(app.model.updateBlockList);
    await tester.pumpAndSettle();

    expect(
      find.text('Update failed, the current list stays. See Logs.'),
      findsOneWidget,
    );
    expect(find.textContaining('no host'), findsNothing);
  });
}
