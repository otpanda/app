import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/adaptive_panel.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/entry_domains_dialog.dart';
import 'package:otpanda_client/session_contract.dart';

import 'theme_screens_test.dart' show fonts, shot;

class FakeBridge implements EntryDomainsBridge {
  Map<String, List<String>> stored = {
    'e1': ['example.com'],
  };
  final replaced = <(String, List<String>)>[];
  bool failRead = false, failReplace = false;
  Completer<void>? saveGate;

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
    await saveGate?.future;
    if (failReplace) throw StateError('unknown result');
    stored[entryId] = List.of(domains);
    return domains;
  }
}

Future<FakeBridge> open(
  WidgetTester t, {
  double width = 390,
  ValueChanged<bool?>? onResult,
}) async {
  final bridge = FakeBridge();
  t.view.physicalSize = Size(width, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    RepaintBoundary(
      key: const Key('shot-root'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              key: const Key('open'),
              onPressed: () async {
                final result = await showAdaptivePanel<bool>(
                  context: context,
                  builder: (_) => EntryDomainsDialog(
                    bridge: bridge,
                    entry: const ManagedEntry('e1', 'Mozilla', 'demo', true),
                  ),
                );
                onResult?.call(result);
              },
              child: const Text('Open'),
            ),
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

  testWidgets(
    'queued save sends one frozen list and reopening checks uncertainty',
    (t) async {
      if (Platform.environment['THEME_SHOTS'] != null) await fonts(t);
      final results = <bool?>[];
      final bridge = await open(t, onResult: results.add);
      bridge.saveGate = Completer<void>();
      bridge.failReplace = true;
      await t.enterText(
        find.byKey(const Key('domain-input')),
        'app.example.com',
      );
      await t.tap(find.byKey(const Key('domain-add')));
      await t.pumpAndSettle();
      final savedTap = t
          .widget<FilledButton>(find.byKey(const Key('domains-save')))
          .onPressed!;
      final queuedRemove = t
          .widget<IconButton>(
            find.byKey(const Key('domain-remove-example.com')),
          )
          .onPressed!;
      savedTap();
      queuedRemove();
      savedTap();
      await t.pumpAndSettle();
      expect(bridge.replaced, hasLength(1));
      expect(bridge.replaced.single.$1, 'e1');
      expect(bridge.replaced.single.$2, ['example.com', 'app.example.com']);
      expect(
        find.byKey(const Key('domain-remove-example.com')),
        findsOneWidget,
      );
      bridge.saveGate!.complete();
      await t.pumpAndSettle();
      expect(
        find.text(
          'Could not confirm the change. Close and reopen this editor to check whether it was saved.',
        ),
        findsOneWidget,
      );
      if (Platform.environment['THEME_SHOTS'] != null) {
        await shot(t, 'domains-save-unknown');
      }
      await t.tap(find.byKey(const Key('adaptive-panel-close')));
      await t.pumpAndSettle();
      expect(results, [true]);
      await t.tap(find.byKey(const Key('open')));
      await t.pumpAndSettle();
      expect(find.text('app.example.com'), findsNothing);
      expect(
        find.byKey(const Key('domain-remove-example.com')),
        findsOneWidget,
      );
    },
  );

  testWidgets('late save reply does not pop another screen after disposal', (
    t,
  ) async {
    final bridge = await open(t);
    bridge.saveGate = Completer<void>();
    await t.enterText(find.byKey(const Key('domain-input')), 'app.example.com');
    await t.tap(find.byKey(const Key('domain-add')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('domains-save')));
    await t.pump();
    expect(bridge.replaced, hasLength(1));
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Replacement'))),
    );
    bridge.saveGate!.complete();
    await t.pumpAndSettle();
    expect(find.text('Replacement'), findsOneWidget);
    expect(t.takeException(), isNull);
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
