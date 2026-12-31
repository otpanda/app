import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/offline_setup_request.dart';

// His report on a1.46: he turned offline codes off and on, the switch briefly
// showed off, and the setup dialog never appeared. The app pulls codes on every
// open, so a routine pull was in flight when he tapped. a1.46's pull ended with
// "if nothing is running, drop the request", which dropped HIS request: the
// manual setup then took nothing, opened no dialog, and the row fell back to
// the off switch.
void main() {
  const ledger = OfflineSetupRequestLedger();

  test('a routine pull in flight at the tap never drops the request', () {
    // The pull recorded request 4 and was already running when the user tapped,
    // which made request 5.
    expect(
      ledger.pullMayDropRequest(
        running: false,
        tookRequest: false,
        announced: false,
        seenRequestId: 4,
        currentRequestId: 5,
      ),
      isFalse,
      reason: 'the pull that was running at the tap is not the answer to it',
    );
  });

  test(
    'the pull that followed the tap drops a request it took nothing for',
    () {
      expect(
        ledger.pullMayDropRequest(
          running: false,
          tookRequest: false,
          announced: false,
          seenRequestId: 5,
          currentRequestId: 5,
        ),
        isTrue,
      );
    },
  );

  test('a pull that took the request drops it when no setup announced', () {
    expect(
      ledger.pullMayDropRequest(
        running: false,
        tookRequest: true,
        announced: false,
        seenRequestId: 5,
        currentRequestId: 5,
      ),
      isTrue,
    );
  });

  test('a setup that announced is never dropped by the pull', () {
    expect(
      ledger.pullMayDropRequest(
        running: false,
        tookRequest: true,
        announced: true,
        seenRequestId: 5,
        currentRequestId: 5,
      ),
      isFalse,
    );
    expect(
      ledger.pullMayDropRequest(
        running: true,
        tookRequest: false,
        announced: false,
        seenRequestId: 5,
        currentRequestId: 5,
      ),
      isFalse,
      reason: 'a running pull cannot know the outcome yet',
    );
  });
}
