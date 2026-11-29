// Host-VM test of the fixture's Dart driver with MOCKED channels. Checks the driver logic and the log vocabulary only. Not native behaviour, not OS evidence.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'export_fixture_main.dart' as fx;

void main() {
  for (final tile in ['aegis', 'qr']) {
    testWidgets(
      'fixture drives the real page: tap, passkey, $tile outcome, logs',
      (t) async {
        final logs = <String>[];
        final passkey = Completer<String?>();
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('lockfx/driver'),
          (c) async {
            if (c.method == 'config') {
              return {
                'mode': 'export',
                'action': tile,
                'cancelMs': 0,
                'scenario': 'x',
              };
            }
            if (c.method == 'log') {
              final kv = Map<String, String>.from(c.arguments['kv'] as Map);
              logs.add(
                '${c.arguments['name']} life=${kv['life']} ${kv.entries.where((e) => e.key != 'life').map((e) => '${e.key}=${e.value}').join(' ')}',
              );
            }
            return null;
          },
        );
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('app.otpanda/passkey'),
          (c) async => passkey.future,
        );
        unawaited(fx.main());
        for (var i = 0; i < 60; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(
          logs.any((l) => l.startsWith('tap_tile') && l.contains('hit=true')),
          isTrue,
          reason: logs.join('\n'),
        );
        expect(logs.any((l) => l.startsWith('passkey_start')), isTrue);
        expect(
          logs.any(
            (l) => l.startsWith('save_called') || l.startsWith('qr_visible'),
          ),
          isFalse,
        );
        passkey.complete('{"id":"x"}');
        for (var i = 0; i < 20; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(
          logs.any(
            (l) => l.startsWith('passkey_return') && l.contains('value=ok'),
          ),
          isTrue,
        );
        fx.qrWatcher?.cancel();
        if (tile == 'aegis') {
          expect(
            logs.where((l) => l.startsWith('save_called life=resumed')).length,
            1,
            reason: logs.join('\n'),
          );
        } else {
          expect(
            logs.any(
              (l) =>
                  l.startsWith('qr_visible life=resumed') &&
                  l.contains('value=1'),
            ),
            isTrue,
            reason: logs.join('\n'),
          );
        }
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
