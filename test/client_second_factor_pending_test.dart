// NOT EXECUTED by the author: no Flutter/Dart toolchain was available.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/client_second_factor_pending.dart';

class Live implements RealtimeBridge {
  void Function(String)? listener;
  @override
  void Function() realtimeSubscribe(void Function(String) l) {
    listener = l;
    return () => listener = null;
  }
}

class Fake implements ClientApprovalBridge {
  final calls = <List<String>>[];
  String status =
      '{"pending":[{"pendingId":"p1","expiresInMs":600000,"choices":["11","22","33"]}]}';
  String approveResult = 'approved';
  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async {
    calls.add([action, pendingId, number]);
    return action == 'status' ? status : approveResult;
  }
}

class Failing extends Fake {
  bool fail = false;
  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async {
    if (fail) throw StateError('network');
    return super.clientApproval(action, pendingId, number);
  }
}

void main() {
  testWidgets('refresh failure keeps the live card and shows a retry notice', (
    t,
  ) async {
    final f = Failing(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
    f.fail = true;
    live.listener!('changed');
    await t.pump();
    await t.pump();
    expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('client-approval-refresh-failed')),
      findsOneWidget,
    );
  });
  testWidgets('replacing the approver clears old rows and resubscribes', (
    t,
  ) async {
    final f1 = Fake(), f2 = Fake()..status = '{"pending":[]}', live = Live();
    Widget app(Fake f) => MaterialApp(
      home: Scaffold(
        body: ClientSecondFactorPending(approver: f, realtime: live),
      ),
    );
    await t.pumpWidget(app(f1));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
    await t.pumpWidget(app(f2));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-approve')), findsNothing);
    expect(f2.calls.any((c) => c[0] == 'status'), isTrue);
  });

  test('parse keeps only well-formed rows and ignores absolute expiry', () {
    final rows = ClientApprovalRequest.parse(
      '{"pending":[{"pendingId":"a","expiresInMs":-5,"choices":["11","22","33"]},'
      '{"pendingId":"b","expiresInMs":1,"choices":["11","11","33"]},'
      '{"pendingId":"c","expiresInMs":1,"choices":["1","22","33"]}]}',
    );
    expect(rows.map((r) => r.pendingId), ['a']);
  });
  testWidgets('card shows, number pick approves, deny sends deny', (t) async {
    final f = Fake(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Someone is signing in to your account'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('card-approve')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('choice-22')));
    await t.pumpAndSettle();
    expect(f.calls.any((c) => c[0] == 'approve' && c[2] == '22'), isTrue);
    await t.tap(find.byKey(const ValueKey('card-deny')));
    await t.pumpAndSettle();
    expect(f.calls.any((c) => c[0] == 'deny' && c[1] == 'p1'), isTrue);
  });
  testWidgets('realtime changed refetches', (t) async {
    final f = Fake(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    final before = f.calls.length;
    live.listener!('changed');
    await t.pumpAndSettle();
    expect(f.calls.length, before + 1);
  });
}
