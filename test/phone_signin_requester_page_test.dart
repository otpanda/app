import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/phone_signin_requester_page.dart';
import 'package:otpanda_client/native/native_auth.dart'
    show NativeAuthException;
import 'package:otpanda_client/native/native_phone_requester.dart';
import 'package:otpanda_client/native/native_auth.dart';

void main() {
  testWidgets(
    'clock unavailable exposes safe reference and retries without clearing custody',
    (t) async {
      var starts = 0, clears = 0;
      await t.pumpWidget(
        MaterialApp(
          home: PhoneSigninRequesterPage(
            start: () async {
              if (starts++ == 0) {
                throw const NativeAuthException('phone_clock_unavailable');
              }
              return NativePhoneRequest(
                'abcdefghijkl',
                'otpda_${'A' * 55}',
                null,
                999999999,
              );
            },
            restart: () async {
              clears++;
            },
            claim: () async {},
            watch: (_) => () {},
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Reference: phone_clock_unavailable'), findsOneWidget);
      expect(find.text('Start again'), findsNothing);
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(starts, 2);
      expect(clears, 0);
      expect(find.text('Reference: phone_clock_unavailable'), findsNothing);
    },
  );

  testWidgets(
    'explicit restart clears stuck custody and approval stops watch before adoption',
    (t) async {
      var starts = 0, restarts = 0, stopped = false, claims = 0;
      late void Function(String, NativePhoneRequest?) changed;
      final adopted = Completer<void>();
      await t.pumpWidget(
        MaterialApp(
          home: PhoneSigninRequesterPage(
            start: () async {
              if (starts++ == 0) throw StateError('unreadable');
              return NativePhoneRequest(
                'abcdefghijkl',
                'otpda_${'A' * 55}',
                null,
                999999999,
              );
            },
            restart: () async {
              restarts++;
            },
            claim: () async {
              expect(stopped, true);
              claims++;
              await adopted.future;
            },
            watch: (f) {
              changed = f;
              return () {
                stopped = true;
              };
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Start again'), findsOneWidget);
      await t.tap(find.text('Start again'));
      await t.pumpAndSettle();
      expect(restarts, 1);
      expect(starts, 2);
      changed('approved', null);
      await t.pump();
      expect(claims, 1);
      expect(find.text('Finishing sign-in...'), findsOneWidget);
      adopted.complete();
      await t.pumpAndSettle();
      changed('expired', null);
      await t.pump();
      expect(find.text('You are signed in.'), findsOneWidget);
      expect(find.text('Start again'), findsNothing);
    },
  );

  for (final kind in [
    'phone_update_required',
    'phone_server_update_required',
  ]) {
    testWidgets(
      'begin $kind shows the update message, not the generic restart text',
      (t) async {
        await t.pumpWidget(
          MaterialApp(
            home: PhoneSigninRequesterPage(
              start: () async => throw NativeAuthException(kind),
              restart: () async {},
              claim: () async {},
              watch: (f) => () {},
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.textContaining('needs an update'), findsOneWidget);
        expect(find.textContaining('could not be resumed'), findsNothing);
        expect(find.text('Start again'), findsOneWidget);
      },
    );
  }
}
