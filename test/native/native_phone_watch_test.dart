import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';
import 'package:otpanda_client/native/native_realtime.dart';

import 'native_auth_test.dart' show FakeKeystore;
import 'native_phone_requester_test.dart' show Custody, Store;

class Socket implements RealtimeSocket {
  final frames = StreamController<String>();
  @override
  String get protocol => 'otpanda.v1';
  @override
  Stream<String> get messages => frames.stream;
  @override
  int? get closeCode => null;
  @override
  void close([int code = 1000]) {
    if (!frames.isClosed) unawaited(frames.close());
  }
}

void main() {
  for (final state in ['approved', 'denied', 'expired']) {
    test(
      'native disconnected $state is terminal without another ticket',
      () async {
        final custody = Custody(),
            key = FakeKeystore()
              ..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        var status = 'pending', tickets = 0;
        final events = <String>[], sockets = <Socket>[];
        final c = NativePhoneRequester(
          key: key,
          custody: custody,
          deviceStore: Store(),
          now: () => 1000,
          post: (path, b) async {
            if (path.endsWith('/time')) return (status: 404, body: null);
            if (path.endsWith('/begin')) {
              return (
                status: 200,
                body: {
                  'requestId': 'abcdefghijkl',
                  'rendezvous': 'otpda_${'A' * 55}',
                  'expiresAt': 500000,
                },
              );
            }
            if (path.endsWith('/status')) {
              return (
                status: 200,
                body: {'status': status, 'expiresAt': 500000},
              );
            }
            if (path.endsWith('/answer')) {
              return (
                status: 200,
                body: {'number': '123456', 'expiresAt': 500000},
              );
            }
            tickets++;
            return (
              status: 200,
              body: {
                'ticket': 'ps1.${'A' * 16}.${'B' * 43}',
                'expiresAt': 20000,
              },
            );
          },
        );
        await c.start();
        final stop = c.watch(
          connect: (p) async {
            final s = Socket();
            sockets.add(s);
            return s;
          },
          changed: (s, p) => events.add(s),
        );
        for (var i = 0; i < 30 && sockets.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(sockets.length, 1);
        status = state;
        sockets.single.close();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(events.last, state);
        expect(events.where((x) => x == state).length, 1);
        expect(tickets, 1);
        if (state != 'approved') expect(custody.record, isNull);
        stop();
      },
    );
  }
}
