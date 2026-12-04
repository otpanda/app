import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/adaptive_panel.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/entry_domains_dialog.dart';
import 'package:otpanda_client/session_contract.dart';

class FakeBridge implements EntryDomainsBridge {
  Map<String, List<String>> stored = {
    'e1': ['example.com'],
  };
  final replaced = <(String, List<String>)>[];
  bool failRead = false;

  @override
  Future<Map<String, List<String>>> readEntryDomains() async {
    if (failRead) throw StateError('network');
    return stored;
  }

  @override
  Future<List<String>> replaceEntryDomains(
    String entryId,
    List<String> domains,
  ) async {
    replaced.add((entryId, List.of(domains)));
    stored[entryId] = List.of(domains);
    return domains;
  }
}

Future<FakeBridge> open(WidgetTester t, {double width = 390}) async {
  final bridge = FakeBridge();
  t.view.physicalSize = Size(width, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => FilledButton(
            key: const Key('open'),
            onPressed: () => showAdaptivePanel<bool>(
              context: context,
              builder: (_) => EntryDomainsDialog(
                bridge: bridge,
                entry: const ManagedEntry('e1', 'Mozilla', 'me', true),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.byKey(const Key('open')));
  await t.pumpAndSettle();
  return bridge;
}

void main() {
  testWidgets('loads the list, adds and removes websites, saves the replace', (
    t,
  ) async {
    final bridge = await open(t);
    expect(find.byKey(const Key('entry-domains')), findsOneWidget);
    // The row plus the input's hint text both render the domain string.
    expect(find.text('example.com'), findsNWidgets(2));
    // Save is disabled until the list changes.
    expect(
      t.widget<FilledButton>(find.byKey(const Key('domains-save'))).onPressed,
      isNull,
    );
    await t.enterText(find.byKey(const Key('domain-input')), 'app.example.com');
    await t.tap(find.byKey(const Key('domain-add')));
    await t.pumpAndSettle();
    expect(find.text('app.example.com'), findsOneWidget);
    await t.tap(find.byKey(const Key('domain-remove-example.com')));
    await t.pumpAndSettle();
    expect(find.text('example.com'), findsOneWidget);
    await t.tap(find.byKey(const Key('domains-save')));
    await t.pumpAndSettle();
    expect(bridge.replaced, hasLength(1));
    expect(bridge.replaced.single.$1, 'e1');
    expect(bridge.replaced.single.$2, ['app.example.com']);
    // Saving pops the flow.
    expect(find.byKey(const Key('entry-domains')), findsNothing);
  });

  testWidgets('a failed read shows a retry inside the flow, not a dead box', (
    t,
  ) async {
    final bridge = await open(t);
    bridge.failRead = true;
    await t.tap(find.byKey(const Key('adaptive-panel-close')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('open')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('domains-load-error')), findsOneWidget);
    bridge.failRead = false;
    await t.tap(find.byKey(const Key('domains-retry')));
    await t.pumpAndSettle();
    expect(find.text('example.com'), findsNWidgets(2));
  });

  testWidgets('full-screen on mobile, side panel on desktop and web', (
    t,
  ) async {
    await open(t, width: 390);
    expect(find.byKey(const Key('adaptive-side-panel')), findsNothing);
    expect(find.byKey(const Key('entry-domains')), findsOneWidget);
    await t.tap(find.byKey(const Key('adaptive-panel-close')));
    await t.pumpAndSettle();

    await open(t, width: 1100);
    expect(find.byKey(const Key('adaptive-side-panel')), findsOneWidget);
    expect(find.byKey(const Key('entry-domains')), findsOneWidget);
  });
}
