import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/offline_gate.dart';

void main() {
  Widget host(bool offline, VoidCallback tap) => MaterialApp(
    home: Scaffold(
      body: OfflineGate(
        offline: offline,
        child: Center(
          child: ElevatedButton(onPressed: tap, child: const Text('Change')),
        ),
      ),
    ),
  );

  testWidgets('online the section is untouched', (t) async {
    var taps = 0;
    await t.pumpWidget(host(false, () => taps++));
    await t.tap(find.text('Change'));
    expect(taps, 1);
  });

  testWidgets('offline the section shows but cannot be used', (t) async {
    var taps = 0;
    await t.pumpWidget(host(true, () => taps++));
    expect(find.text('Change'), findsOneWidget);
    await t.tap(find.text('Change'), warnIfMissed: false);
    expect(taps, 0);
  });
}
