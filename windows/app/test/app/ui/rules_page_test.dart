import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/app/model/app_alert.dart';
import 'package:wayfork/app/model/app_model.dart';
import 'package:wayfork/app/ui/app_navigation.dart';
import 'package:wayfork/app/ui/pages/rules_page.dart';
import 'package:wayfork/core/app/running_app.dart';
import 'package:wayfork/core/ipc/payloads.dart';
import 'package:wayfork/core/ipc/service_connection.dart';
import 'package:wayfork/core/model/rule.dart';
import 'package:wayfork/core/model/store.dart';
import 'package:wayfork/core/secrets/secret_store.dart';

import '../../core/app/sample_store.dart';
import '../fakes.dart';
import '../lifecycle_fakes.dart';
import 'ui_harness.dart';

/// The page with the two halves of its "App…" — the running apps it
/// lists and the file dialog behind *Browse…* — and the actions it emits.
({
  Widget widget,
  FakeFilePicker picker,
  FakeRunningApps apps,
  List<AppAction> performed,
})
page(Harness app, AppNavigator navigator, {FakeRunningApps? apps}) {
  final picker = FakeFilePicker();
  final running = apps ?? FakeRunningApps();
  final performed = <AppAction>[];
  return (
    widget: scoped(
      app.model,
      navigator,
      RulesPage(picker: picker, runningApps: running, onAction: performed.add),
    ),
    picker: picker,
    apps: running,
    performed: performed,
  );
}

Future<void> quickAdd(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(const ValueKey('quick-add-input')), text);
  await tester.pumpAndSettle();
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pumpAndSettle();
}

Future<void> submitEditor(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(RuleEditor).first, text);
  await tester.pumpAndSettle();
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'Split Workspace lists follow priority order with a pinned fallback footer',
    (tester) async {
      final app = await boot(tester);
      await tester.pumpWidget(page(app, AppNavigator()).widget);
      await tester.pumpAndSettle();

      expect(find.text('Everything else'), findsOneWidget);
      expect(find.text('Fallback'), findsOneWidget);
      expect(find.text('Priority lists'), findsOneWidget);
      expect(find.text('Recent sites'), findsOneWidget);

      final workRail = find.byKey(
        ValueKey('rail-list-${app.model.store.lists[0].id}'),
      );
      final homeRail = find.byKey(
        ValueKey('rail-list-${app.model.store.lists[1].id}'),
      );
      expect(
        tester.getTopLeft(workRail).dy,
        lessThan(tester.getTopLeft(homeRail).dy),
      );
      // First list (Work) is selected by default and shows its rules.
      expect(find.text('example.com'), findsOneWidget);
      expect(find.text('api.internal.example.com'), findsOneWidget);
      // Selecting Home shows its wildcard rule.
      await tester.tap(homeRail);
      await tester.pumpAndSettle();
      expect(find.text('*.cdn.example.com'), findsOneWidget);
      expect(find.text('wildcard'), findsOneWidget);
    },
  );

  testWidgets(
    'quick-add adds an inherited rule at the end of the chosen list',
    (tester) async {
      final app = await boot(tester);
      await tester.pumpWidget(page(app, AppNavigator()).widget);
      await tester.pumpAndSettle();

      // Select Home in the rail.
      await tester.tap(
        find.byKey(ValueKey('rail-list-${app.model.store.lists[1].id}')),
      );
      await tester.pumpAndSettle();

      await quickAdd(tester, 'shop.example.com');

      final rule = app.model.store.rulesForTunnel(app.sample.home.id).last;
      expect(rule.pattern, 'shop.example.com');
      expect(rule.match, RuleMatch.suffix);
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  testWidgets('quick-add refuses an invalid pattern and shows the reason', (
    tester,
  ) async {
    final app = await boot(tester);
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    await quickAdd(tester, 'not a domain');

    expect(find.text('Not a valid domain'), findsOneWidget);
    expect(app.model.store.exceptions, isEmpty);
  });

  testWidgets('quick-add infers wildcard and IP match live', (tester) async {
    final app = await boot(tester);
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('quick-add-input')),
      '*.shop.example.com',
    );
    await tester.pumpAndSettle();
    expect(find.text('wildcard'), findsOneWidget, reason: 'live match badge');

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(
      app.model.store.rulesForTunnel(app.sample.work.id).last.match,
      RuleMatch.wildcard,
    );

    await tester.enterText(
      find.byKey(const ValueKey('quick-add-input')),
      '203.0.113.0/24',
    );
    await tester.pumpAndSettle();
    expect(find.text('IP range'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    final ipRule = app.model.store.rulesForTunnel(app.sample.work.id).last;
    expect(ipRule.match, RuleMatch.ip);
    expect(ipRule.network, isNull);
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('double-click edits a pattern in place and notes use a dialog', (
    tester,
  ) async {
    final app = await boot(tester);
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(ValueKey('rail-list-${app.model.store.lists[1].id}')),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('news.example.org'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('news.example.org'));
    await tester.pumpAndSettle();
    expect(find.byType(RuleEditor), findsOneWidget);

    await submitEditor(tester, 'press.example.org');
    expect(
      app.model.store.rules.map((rule) => rule.pattern),
      contains('press.example.org'),
    );

    // Add a note through the row context menu dialog.
    await tester.tap(find.text('press.example.org'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add note…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(ContentDialog),
        matching: find.byType(TextBox),
      ),
      'Editorial site',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Editorial site'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets(
    'search shows flat cross-list matches and a Route Trace verdict card',
    (tester) async {
      final sample = SampleStore();
      final direct = sample.store.ensureList(const RuleTargetDirect());
      final store = direct.store.copyWith(
        rules: [
          Rule(
            pattern: 'example.com',
            target: const RuleTargetDirect(),
            listID: direct.listID,
          ),
          ...sample.store.rules,
        ],
      );
      final app = await boot(tester, store: store);
      await tester.runAsync(() async {
        await app.secrets.write(
          sampleOpenVPNConfig,
          SecretKey(SecretKind.ovpn, sample.work.id),
        );
        await app.model.recomputeMissingSecrets();
      });
      await tester.pumpWidget(page(app, AppNavigator()).widget);
      await tester.pumpAndSettle();

      // Plain word: flat search without a Route Trace verdict.
      await tester.enterText(find.byKey(const ValueKey('rules-search')), 'cdn');
      await tester.pumpAndSettle();
      expect(find.text('Search & Route Trace'), findsOneWidget);
      expect(find.text('*.cdn.example.com'), findsOneWidget);
      expect(find.text('news.example.org'), findsNothing);
      expect(find.text('1 matching rule for “cdn”'), findsOneWidget);

      // Concrete host: Route Trace shows Direct winning and Work shadowed.
      await tester.enterText(
        find.byKey(const ValueKey('rules-search')),
        'sub.example.com',
      );
      await tester.pumpAndSettle();
      expect(find.text('sub.example.com'), findsAtLeastNWidgets(2));
      expect(
        find.textContaining('Matched example.com (subdomains).'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Later match in Work is shadowed.'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'diagnostics show paused, Shadowed by + Show jump, and disabled tunnel',
    (tester) async {
      final sample = SampleStore();
      final destination = sample.store.ensureList(const RuleTargetDirect());
      final store = destination.store.copyWith(
        tunnels: [
          sample.work,
          sample.home,
          sample.lab.copyWith(isEnabled: false),
        ],
        rules: [
          Rule(
            pattern: 'example.com',
            target: const RuleTargetDirect(),
            listID: destination.listID,
          ),
          ...sample.store.rules,
        ],
      );
      final app = await boot(tester, store: store);
      await tester.runAsync(() async {
        await app.secrets.write(
          sampleOpenVPNConfig,
          SecretKey(SecretKind.ovpn, sample.work.id),
        );
        await app.model.recomputeMissingSecrets();
      });
      await tester.pumpWidget(page(app, AppNavigator()).widget);
      await tester.pumpAndSettle();

      // Direct list is in Direct first at top of rail; select Work to inspect its diagnostics.
      final workList = app.model.store.lists.firstWhere(
        (l) => l.name == 'Work',
      );
      await tester.tap(find.byKey(ValueKey('rail-list-${workList.id}')));
      await tester.pumpAndSettle();

      expect(find.text('paused'), findsOneWidget, reason: 'old.example.com');
      expect(find.text('Shadowed by Direct'), findsOneWidget);
      expect(find.text('Show →'), findsOneWidget);

      // Clicking Show → jumps straight to the winning Direct list.
      await tester.tap(find.text('Show →'));
      await tester.pumpAndSettle();
      expect(find.text('Direct · checked first · 1 rule'), findsOneWidget);

      // Selecting Lab shows the disabled-tunnel diagnostic.
      final labList = app.model.store.lists.firstWhere((l) => l.name == 'Lab');
      await tester.tap(find.byKey(ValueKey('rail-list-${labList.id}')));
      await tester.pumpAndSettle();
      expect(find.text('paused — Lab is off'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets('App… adds the app picked from running apps', (tester) async {
    final app = await boot(tester);
    final view = page(
      app,
      AppNavigator(),
      apps: FakeRunningApps(
        apps: const [
          RunningApp(
            path: r'C:\Program Files\Example\example.exe',
            name: 'Example',
            windowTitle: 'Example — Untitled',
            hasWindow: true,
          ),
        ],
      ),
    );

    await tester.pumpWidget(view.widget);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-add-app')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Example'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add Rule'));
    await tester.pumpAndSettle();

    expect(view.picker.openCalls, 0, reason: 'no file dialog on this path');
    final rule = app.model.store.rules
        .where((r) => r.match == RuleMatch.app)
        .single;
    expect(rule.match, RuleMatch.app);
    expect(rule.pattern, r'C:\Program Files\Example\example.exe');
    expect(find.text('example'), findsOneWidget, reason: 'the name, not path');
    expect(find.text('TCP + UDP'), findsOneWidget);
    expect(find.text('not found'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('context menu moves and deletes a rule', (tester) async {
    final app = await boot(tester);
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(ValueKey('rail-list-${app.model.store.lists[1].id}')),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('news.example.org'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work').last);
    await tester.pumpAndSettle();

    expect(
      app.model.store.rulesIn(app.model.store.lists.first.id).last.pattern,
      'news.example.org',
    );

    // Select Lab and delete its rule via context menu.
    await tester.tap(
      find.byKey(ValueKey('rail-list-${app.model.store.lists[2].id}')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('docs.example.net'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(app.model.store.rulesForTunnel(app.sample.lab.id), isEmpty);
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('dragging a rule onto a list in the rail moves it there', (
    tester,
  ) async {
    final app = await boot(tester);
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    // Select Lab so docs.example.net is shown in the table.
    await tester.tap(
      find.byKey(ValueKey('rail-list-${app.model.store.lists[2].id}')),
    );
    await tester.pumpAndSettle();

    final homeRail = find.byKey(
      ValueKey('rail-list-${app.model.store.lists[1].id}'),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('docs.example.net')),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveTo(tester.getCenter(homeRail));
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      app.model.store
          .rulesForTunnel(app.sample.home.id)
          .map((rule) => rule.pattern),
      contains('docs.example.net'),
    );
    expect(app.model.store.rulesForTunnel(app.sample.lab.id), isEmpty);
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('per-rule traffic renders rates, idle 0 B/s, and — for legacy', (
    tester,
  ) async {
    final app = await boot(tester, on: true);
    final workRules = app.model.store.rulesIn(app.model.store.lists.first.id);
    final firstRule = workRules[0];
    final secondRule = workRules[1];
    final now = DateTime.now();

    // 1. Older service without `rules` field -> shows `—`.
    await goRunning(
      tester,
      app,
      traffic: TrafficSnapshot(
        sampledAt: now,
        interval: 1,
        tunnels: const {},
        direct: const TrafficCounters(),
      ),
    );
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();
    expect(find.text('—'), findsWidgets);

    // 2. Supported service with live rates on firstRule, idle on secondRule.
    final supportedSample = TrafficSnapshot(
      sampledAt: now.add(const Duration(seconds: 1)),
      interval: 1,
      tunnels: const {},
      direct: const TrafficCounters(),
      rules: {
        firstRule.id: const TrafficCounters(
          downBytesPerSecond: 620000,
          upBytesPerSecond: 24000,
          downTotal: 1200000,
          upTotal: 48000,
          connections: 2,
        ),
      },
    );
    await tester.runAsync(() async {
      app.service.current.push(
        ServiceEvent.trafficChanged,
        supportedSample.toJson(),
      );
    });
    await pumpUntil(
      tester,
      () => app.model.traffic?.rules != null,
      what: 'per-rule traffic sample',
    );
    await tester.pump();
    expect(find.text('620K'), findsOneWidget);
    expect(find.text('24K'), findsOneWidget);
    expect(find.text('0 B/s'), findsWidgets);
    expect(find.text('620K/s'), findsOneWidget, reason: 'rail aggregate down');
    expect(secondRule.isEnabled, isTrue);
    await tester.pump(const Duration(seconds: 31));
  });

  testWidgets('an app rule reveals its executable and edits its network', (
    tester,
  ) async {
    final sample = SampleStore();
    final destination = sample.store.ensureList(const RuleTargetDirect());
    final app = await boot(
      tester,
      store: destination.store.copyWith(
        rules: [
          Rule(
            listID: destination.listID,
            pattern: r'C:\Program Files\Example\example.exe',
            match: RuleMatch.app,
            target: const RuleTargetDirect(),
            network: RuleNetwork.udp,
          ),
        ],
      ),
    );
    final view = page(app, AppNavigator());

    await tester.pumpWidget(view.widget);
    await tester.pumpAndSettle();
    expect(find.text('UDP only'), findsOneWidget);

    await tester.tap(find.text('example'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show in Explorer'));
    await tester.pumpAndSettle();
    expect(view.performed, [
      const AppAction.revealFile(r'C:\Program Files\Example\example.exe'),
    ]);

    // Change protocol via quiet inline selector.
    await tester.tap(find.text('UDP only'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('TCP only').last);
    await tester.pumpAndSettle();
    expect(app.model.store.exceptions.single.network, RuleNetwork.tcp);
    expect(find.text('TCP only'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('without tunnels Direct lists can still be created', (
    tester,
  ) async {
    final app = await boot(tester, store: Store.empty);
    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();
    expect(find.text('No rule lists yet'), findsOneWidget);
    await tester.tap(find.text('New list'));
    await tester.pumpAndSettle();
    expect(find.text('Sites and apps'), findsOneWidget);
  });

  testWidgets('row Test button probes a site rule and shows result or error', (
    tester,
  ) async {
    final app = await boot(tester);
    final workID = app.model.store.tunnels[0].id;
    await tester.runAsync(() async {
      await app.secrets.write(
        sampleOpenVPNConfig,
        SecretKey(SecretKind.ovpn, workID),
      );
      await app.model.recomputeMissingSecrets();
      app.service.current.pushStatus(
        RuntimeStatus(
          engine: EngineState.running(since: DateTime.utc(2026, 8, 28, 12)),
          tunnels: {
            workID: TunnelStateConnected(
              interface: 'utun9',
              since: DateTime.utc(2026, 8, 28, 12),
            ),
          },
        ),
      );
    });
    await pumpUntil(
      tester,
      () => app.model.status?.tunnels[workID] is TunnelStateConnected,
      what: 'connected work tunnel',
    );
    app.service.probeResult = const ProbeResult.success(milliseconds: 184);

    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    final firstRule = app.model.store.rules.first;
    expect(firstRule.probeHost, 'example.com');
    await tester.tap(find.byKey(ValueKey('row-test-${firstRule.id}')));
    await pumpUntil(
      tester,
      () => app.model.probeState('rule:${firstRule.id}') is HostProbeReachable,
      what: 'row probe reachable',
    );
    await tester.pumpAndSettle();

    expect(app.service.probed, [
      ProbeRequest(host: 'example.com', exitTag: 't-$workID'),
    ]);
    expect(find.text('Reachable · 184 ms via Work'), findsOneWidget);

    // Timeout failure shows clear reason and Retry button.
    app.service.probeResult = const ProbeResult.failure(
      ProbeErrorKind.timeout,
      message: 'context deadline exceeded',
    );
    await tester.tap(find.byKey(ValueKey('row-test-${firstRule.id}')));
    await pumpUntil(
      tester,
      () => app.model.probeState('rule:${firstRule.id}') is HostProbeFailed,
      what: 'row probe failed',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Failed · no answer in 10 s'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('Route Trace card Test button probes the traced domain', (
    tester,
  ) async {
    final app = await boot(tester);
    final workID = app.model.store.tunnels[0].id;
    await tester.runAsync(() async {
      await app.secrets.write(
        sampleOpenVPNConfig,
        SecretKey(SecretKind.ovpn, workID),
      );
      await app.model.recomputeMissingSecrets();
      app.service.current.pushStatus(
        RuntimeStatus(
          engine: EngineState.running(since: DateTime.utc(2026, 8, 28, 12)),
          tunnels: {
            workID: TunnelStateConnected(
              interface: 'utun9',
              since: DateTime.utc(2026, 8, 28, 12),
            ),
          },
        ),
      );
    });
    await pumpUntil(
      tester,
      () => app.model.status?.tunnels[workID] is TunnelStateConnected,
      what: 'connected work tunnel',
    );
    app.service.probeResult = const ProbeResult.success(milliseconds: 97);

    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('rules-search')),
      'sub.example.com',
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('trace-test-button')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('trace-test-button')));
    await pumpUntil(
      tester,
      () =>
          app.model.probeState('trace:sub.example.com|t-$workID')
              is HostProbeReachable,
      what: 'trace probe reachable',
    );
    await tester.pumpAndSettle();

    expect(
      app.service.probed.last,
      ProbeRequest(host: 'sub.example.com', exitTag: 't-$workID'),
    );
    expect(find.text('Reachable · 97 ms via Work'), findsOneWidget);
  });

  testWidgets('Test all probes every enabled site in the list sequentially', (
    tester,
  ) async {
    final app = await boot(tester);
    final workID = app.model.store.tunnels[0].id;
    final workList = app.model.store.lists.first;
    await tester.runAsync(() async {
      await app.secrets.write(
        sampleOpenVPNConfig,
        SecretKey(SecretKind.ovpn, workID),
      );
      await app.model.recomputeMissingSecrets();
      app.service.current.pushStatus(
        RuntimeStatus(
          engine: EngineState.running(since: DateTime.utc(2026, 8, 28, 12)),
          tunnels: {
            workID: TunnelStateConnected(
              interface: 'utun9',
              since: DateTime.utc(2026, 8, 28, 12),
            ),
          },
        ),
      );
    });
    await pumpUntil(
      tester,
      () => app.model.status?.tunnels[workID] is TunnelStateConnected,
      what: 'connected work tunnel',
    );
    app.service.onProbe = (req) => req.host == 'example.com'
        ? const ProbeResult.success(milliseconds: 111)
        : const ProbeResult.failure(
            ProbeErrorKind.failed,
            message: 'connection refused',
          );

    await tester.pumpWidget(page(app, AppNavigator()).widget);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(ValueKey('list-test-all-${workList.id}')));
    await pumpUntil(
      tester,
      () => !app.model.isProbing && app.service.probed.length == 2,
      what: 'batch probe completed',
    );
    await tester.pumpAndSettle();

    expect(app.service.probed, [
      ProbeRequest(host: 'example.com', exitTag: 't-$workID'),
      ProbeRequest(host: 'api.internal.example.com', exitTag: 't-$workID'),
    ]);
    expect(find.text('Reachable · 111 ms via Work'), findsOneWidget);
    expect(find.text('Failed · connection refused'), findsOneWidget);
  });
}
