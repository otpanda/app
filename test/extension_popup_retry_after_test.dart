import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/extension_popup.dart';
import 'package:otpanda_client/session_contract.dart';

import 'extension_popup_isolation_test.dart' show IdentityBridge;

class LimitedBridge extends IdentityBridge {
  LimitedBridge(this.seconds);
  final int? seconds;
  @override
  Future<SessionResponse> read(String path) async {
    reads.add(path);
    return SessionResponse(429, '{}', retryAfterSeconds: seconds);
  }
}

void main() {
  for (final seconds in <int?>[120, 600, 3600, null]) {
    testWidgets('hints wait Retry-After $seconds before next popup read', (
      t,
    ) async {
      final b = LimitedBridge(seconds);
      await t.pumpWidget(
        MaterialApp(
          home: ExtensionPopupView(bridge: b, clock: () => b.now),
        ),
      );
      await t.pumpAndSettle();
      expect(b.reads.length, 1);
      b.hint!('changed');
      final wait = seconds ?? 60;
      b.now += wait * 1000 - 1;
      await t.pump(Duration(milliseconds: wait * 1000 - 1));
      expect(b.reads.length, 1, reason: 'no read before server delay');
      b.now += 1;
      await t.pump(const Duration(milliseconds: 1));
      await t.pump();
      expect(b.reads.length, 2, reason: 'trailing hint reads when delay ends');
      await t.pumpWidget(const SizedBox());
    });
  }
}
