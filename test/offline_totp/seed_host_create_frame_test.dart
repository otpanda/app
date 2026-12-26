import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';

import '../../tool/android-seed-host/fixture_main.dart';

const fixtureLabel = 'Synthetic offline service';
const fixtureRow = ManagedEntry(
  'sealed-entry',
  fixtureLabel,
  'fixture',
  true,
  true,
);

NativeWorkspaceSnapshot snapshot({
  String snapshotOwner = owner,
  String install = 'fixture-install',
  int epoch = 0,
  List<ManagedEntry> entries = const [fixtureRow],
}) => NativeWorkspaceSnapshot(
  ownerId: snapshotOwner,
  installId: install,
  epoch: epoch,
  savedAtMs: 59000,
  entries: entries,
  codes: [],
  sources: [],
  unassigned: [],
);

void main() {
  testWidgets('only the mounted create fixture completes the paint signal', (
    tester,
  ) async {
    var paints = 0;
    final fixture = seedHostCreateFrame(
      snapshot(),
      'fixture-install',
      onFixturePainted: () => paints++,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    expect(paints, 0, reason: 'an unrelated frame cannot settle the fixture');
    await tester.pumpWidget(
      seedHostCreateFrame(
        null,
        'fixture-install',
        onFixturePainted: () => paints++,
      ),
    );
    expect(
      paints,
      0,
      reason: 'an empty fixture frame cannot settle the fixture',
    );
    await tester.pumpWidget(fixture);
    expect(find.text(fixtureLabel), findsOneWidget);
    expect(paints, 1);
    await tester.pump();
    expect(paints, 1);
  });

  testWidgets(
    'create frame exposes the checked service as visible and accessible text',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          seedHostCreateFrame(snapshot(), 'fixture-install'),
        );
        expect(find.text(fixtureLabel), findsOneWidget);
        expect(find.bySemanticsLabel(fixtureLabel), findsOneWidget);

        final renamed = fixtureRow.withText(
          service: 'Synthetic renamed service',
        );
        await tester.pumpWidget(
          seedHostCreateFrame(snapshot(entries: [renamed]), 'fixture-install'),
        );
        expect(find.text(fixtureLabel), findsNothing);
        expect(find.text(renamed.service), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'create frame does not expose the label for missing or out-of-scope state',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        for (final invalid in <NativeWorkspaceSnapshot?>[
          null,
          snapshot(snapshotOwner: 'other-fixture-owner'),
          snapshot(install: 'another-fixture-install'),
          snapshot(epoch: 1),
          snapshot(entries: []),
          snapshot(
            entries: [
              const ManagedEntry(
                'other-entry',
                fixtureLabel,
                'fixture',
                true,
                true,
              ),
            ],
          ),
          snapshot(
            entries: [
              const ManagedEntry('sealed-entry', fixtureLabel, 'fixture', true),
            ],
          ),
        ]) {
          await tester.pumpWidget(
            seedHostCreateFrame(invalid, 'fixture-install'),
          );
          expect(find.text(fixtureLabel), findsNothing);
          expect(find.bySemanticsLabel(fixtureLabel), findsNothing);
        }
      } finally {
        semantics.dispose();
      }
    },
  );
}
