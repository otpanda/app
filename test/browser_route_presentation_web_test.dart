@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/main.dart';

import 'account_preview_test.dart' show RouterBridge;

void main() {
  testWidgets('host route frames update the mounted app and unlisten on exit', (
    t,
  ) async {
    const key = 'OTPandaNavigation';
    final previous = globalContext.getProperty<JSAny?>(key.toJS);
    addTearDown(() => globalContext.setProperty(key.toJS, previous));

    final listeners = <JSFunction>{};
    final requests = <String>[];
    var route = 'demo';
    void publish(String next) {
      route = next;
      for (final listener in listeners.toList()) {
        listener.callAsFunction();
      }
    }

    final host = JSObject()
      ..setProperty('current'.toJS, (() => route.toJS).toJS)
      ..setProperty(
        'listen'.toJS,
        ((JSFunction listener) {
          listeners.add(listener);
        }).toJS,
      )
      ..setProperty(
        'unlisten'.toJS,
        ((JSFunction listener) {
          listeners.remove(listener);
        }).toJS,
      )
      ..setProperty(
        'go'.toJS,
        ((JSString next) {
          requests.add(next.toDart);
          publish(next.toDart);
        }).toJS,
      );
    globalContext.setProperty(key.toJS, host);

    final bridge = RouterBridge('idle')..gate.complete();
    await t.pumpWidget(MaterialApp(home: AccountEntryRouter(bridge: bridge)));
    await t.pumpAndSettle();
    expect(find.byType(ClientHome), findsOneWidget);
    expect(listeners, hasLength(1));
    await t.tap(find.byTooltip('Account & security'));
    await t.pumpAndSettle();
    expect(requests, ['codes']);
    expect(find.byType(ClientHome), findsNothing);
    expect(
      t.widget<BrowserAccountPage>(find.byType(BrowserAccountPage)).navigation,
      'codes',
    );

    publish('demo');
    await t.pumpAndSettle();
    expect(find.byType(ClientHome), findsOneWidget);
    expect(requests, ['codes']);
    await t.pumpWidget(const SizedBox.shrink());
    expect(listeners, isEmpty);
    publish('codes');
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });
}
