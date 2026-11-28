import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/offline_totp/signout_custody_controller.dart';
import 'package:otpanda_client/offline_totp/signout_unsynced_dialog.dart';

Future<KeyDisposition?> _open(
  WidgetTester t,
  Size size,
  int count,
  Future<void> Function() act,
) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  KeyDisposition? result = KeyDisposition.none;
  await t.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async =>
              result = await showUnsyncedKeysDialog(c, count: count),
          child: const Text('go'),
        ),
      ),
    ),
  );
  await t.tap(find.text('go'));
  await t.pumpAndSettle();
  await act();
  await t.pumpAndSettle();
  return result;
}

void main() {
  for (final size in [const Size(320, 640), const Size(1100, 800)]) {
    testWidgets('keep, discard and cancel at $size, no overflow', (t) async {
      expect(
        await _open(t, size, 3, () async {
          expect(find.text('Keep 3 unsynced keys?'), findsOneWidget);
          expect(find.textContaining('lost for good'), findsOneWidget);
          expect(find.byKey(const Key('signout-unsynced-keep')), findsOneWidget);
          expect(find.byKey(const Key('signout-unsynced-discard')), findsOneWidget);
          expect(find.byKey(const Key('signout-unsynced-cancel')), findsOneWidget);
          expect(t.takeException(), isNull);
          await t.tap(find.byKey(const Key('signout-unsynced-keep')));
        }),
        KeyDisposition.keep,
      );
      expect(
        await _open(t, size, 1, () async {
          expect(find.text('Keep 1 unsynced key?'), findsOneWidget);
          await t.tap(find.byKey(const Key('signout-unsynced-discard')));
        }),
        KeyDisposition.discard,
      );
      expect(
        await _open(t, size, 1, () async {
          await t.tap(find.byKey(const Key('signout-unsynced-cancel')));
        }),
        isNull,
      );
    });
  }

  testWidgets('tapping outside dismisses as cancel', (t) async {
    expect(
      await _open(t, const Size(800, 600), 2, () async {
        await t.tapAt(const Offset(5, 5));
      }),
      isNull,
    );
  });
}
