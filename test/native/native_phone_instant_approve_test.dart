import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/native/native_phone_approver.dart';
import 'package:otpanda_client/phone_signin_instant_scanner.dart';
import 'package:otpanda_client/phone_signin_qr.dart';
import 'package:otpanda_client/phone_signin_scanner.dart';

import 'native_phone_approver_test.dart' show Pass;

NativePhoneApprover _approver(
  Object Function() identity,
  Future<SessionResponse> Function(String path, Map<String, dynamic> body) send,
) => NativePhoneApprover(
  identity: identity,
  bearer: () async => 'bearer',
  passkeys: Pass(),
  request: (method, path, {body, query, required bearer}) async {
    expect(method, 'POST');
    expect(bearer, 'bearer');
    return send(path, jsonDecode(body!) as Map<String, dynamic>);
  },
);

void main() {
  final qr = PhoneSigninQr('abcdefghijkl', 'otpda_${'A' * 55}');
  test(
    'approve is ONE scan-approve request: no number, no passkey, no challenge',
    () async {
      final paths = <String>[];
      Map<String, dynamic>? sent;
      final a = _approver(() => 1, (path, body) async {
        paths.add(path);
        sent = body;
        return const SessionResponse(
          200,
          '{"status":"approved","delegationId":"x"}',
        );
      });
      expect(await a.approve(qr), 'approved');
      expect(paths, ['/auth/phone-signin/scan-approve']);
      expect(sent, {
        'request_id': 'abcdefghijkl',
        'rendezvous': 'otpda_${'A' * 55}',
      });
    },
  );
  test(
    'approve fails when the session changes mid-request or the server refuses',
    () async {
      var epoch = 1;
      final a = _approver(() => epoch, (path, body) async {
        epoch = 2;
        return const SessionResponse(200, '{"status":"approved"}');
      });
      await expectLater(a.approve(qr), throwsStateError);
      final b = _approver(
        () => 1,
        (p, body) async => const SessionResponse(401, '{}'),
      );
      await expectLater(b.approve(qr), throwsStateError);
      final c = _approver(
        () => 1,
        (p, body) async => const SessionResponse(200, '{"status":"pending"}'),
      );
      await expectLater(c.approve(qr), throwsA(isA<FormatException>()));
    },
  );
  testWidgets(
    'scanning a valid code approves at once with no second step; bad codes do nothing',
    (t) async {
      var calls = 0;
      late void Function(String) feed;
      await t.pumpWidget(
        MaterialApp(
          home: PhoneSigninInstantScanner(
            cameraBuilder: (onText, onError) {
              feed = onText;
              return const ColoredBox(color: Colors.grey);
            },
            onApprove: (q) async {
              calls++;
              expect(q.requestId, 'abcdefghijkl');
              return 'approved';
            },
          ),
        ),
      );
      feed('not a code');
      await t.pump();
      expect(calls, 0);
      expect(find.textContaining('not a supported'), findsOneWidget);
      feed(
        jsonEncode([
          'otpanda-phone-signin',
          1,
          'abcdefghijkl',
          'otpda_${'A' * 55}',
        ]),
      );
      await t.pumpAndSettle();
      expect(calls, 1);
      expect(
        find.text('Approved. Continue on the other device.'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('signin-result-approved')), findsOneWidget);
      expect(find.textContaining('number'), findsNothing);
      feed(
        jsonEncode([
          'otpanda-phone-signin',
          1,
          'abcdefghijkl',
          'otpda_${'A' * 55}',
        ]),
      );
      await t.pump();
      expect(calls, 1, reason: 'a second frame never re-approves');
    },
  );

  test('426 from scan-approve is a typed update-required error, not a generic refusal', () async {
    final a = _approver(
      () => 1,
      (p, body) async =>
          const SessionResponse(426, '{"error":"update_required"}'),
    );
    await expectLater(a.approve(qr), throwsA(isA<PhoneSigninUpdateRequired>()));
    // A changed session wins over the status: never a typed answer for a
    // request that no longer belongs to this session.
    var epoch = 1;
    final b = _approver(() => epoch, (p, body) async {
      epoch = 2;
      return const SessionResponse(426, '{}');
    });
    await expectLater(b.approve(qr), throwsStateError);
    // 400 and 404 stay generic refusals on the scanner side.
    for (final st in [400, 404]) {
      final c = _approver(
        () => 1,
        (p, body) async => SessionResponse(st, '{}'),
      );
      await expectLater(c.approve(qr), throwsStateError);
    }
  });

  Future<void> scanWith(
    WidgetTester t,
    Future<String> Function(PhoneSigninQr) onApprove,
  ) async {
    late void Function(String) feed;
    await t.pumpWidget(
      MaterialApp(
        home: PhoneSigninInstantScanner(
          cameraBuilder: (onText, onError) {
            feed = onText;
            return const ColoredBox(color: Colors.grey);
          },
          onApprove: onApprove,
        ),
      ),
    );
    feed(
      jsonEncode([
        'otpanda-phone-signin',
        1,
        'abcdefghijkl',
        'otpda_${'A' * 55}',
      ]),
    );
    await t.pumpAndSettle();
  }

  testWidgets(
    'new scanner: 426 shows the clear update copy, a generic failure shows the expired copy',
    (t) async {
      await scanWith(t, (q) async => throw const PhoneSigninUpdateRequired());
      expect(
        find.textContaining('needs the latest OTPanda update'),
        findsOneWidget,
      );
      expect(find.textContaining('no longer valid'), findsNothing);
      await scanWith(t, (q) async => throw StateError('request refused'));
      expect(find.textContaining('no longer valid'), findsOneWidget);
      expect(find.textContaining('latest OTPanda update'), findsNothing);
    },
  );

  // What an OLD scanner (source of the previous scanner at the client base,
  // widget-level, not the shipped alpha30 binary) shows when the server
  // refuses its scan with 426: its approver turns any non-200 into a
  // StateError and it has one catch-all message, with no update wording.
  testWidgets(
    'OLD scanner on 426/refusal: generic "no longer available" copy, no update hint',
    (t) async {
      late void Function(String) feed;
      await t.pumpWidget(
        MaterialApp(
          home: PhoneSigninScanner(
            cameraBuilder: (onText, onError) {
              feed = onText;
              return const ColoredBox(color: Colors.grey);
            },
            onScan: (q) async => throw StateError('request refused'),
            onDecide: (q, n) async => 'approved',
          ),
        ),
      );
      feed(
        jsonEncode([
          'otpanda-phone-signin',
          1,
          'abcdefghijkl',
          'otpda_${'A' * 55}',
        ]),
      );
      await t.pumpAndSettle();
      expect(
        find.text(
          'This sign-in request is no longer available. Scan a new code.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('update'), findsNothing);
    },
  );
}
