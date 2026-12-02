import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_root_io.dart';

void main() {
  test(
    'root drops selected document when identity changes during picker',
    () async {
      var current = true, calls = 0;
      final gate = Completer<String?>();
      final read = guardedImportFile(
        current: () async => current,
        pick: () {
          calls++;
          return gate.future;
        },
        settle: () async => true,
      );
      await Future<void>.delayed(Duration.zero);
      current = false;
      gate.complete('synthetic document');
      expect(await read, null);
      expect(calls, 1);
    },
  );
  test(
    'root keeps a document picked across the picker foreground race',
    () async {
      // The system picker returns its result before Flutter reports resumed,
      // so the foreground half of current() is still false when the picker
      // answer lands; settle() flips it once the resume catches up. Without
      // the settle step this document was dropped silently (issue #362).
      var foreground = true;
      var settled = 0;
      final read = guardedImportFile(
        current: () async => foreground,
        pick: () async {
          foreground = false;
          return 'synthetic document';
        },
        settle: () async {
          settled++;
          foreground = true;
          return true;
        },
      );
      expect(await read, 'synthetic document');
      expect(settled, 1);
    },
  );
  test(
    'root still drops the document when the app stays backgrounded',
    () async {
      var foreground = true;
      final read = guardedImportFile(
        current: () async => foreground,
        pick: () async {
          foreground = false;
          return 'synthetic document';
        },
        settle: () async => false, // never resumed: the user really left
      );
      expect(await read, null);
    },
  );
  test('root never opens picker while locked or retired', () async {
    var calls = 0;
    expect(
      await guardedImportFile(
        current: () async => false,
        pick: () async {
          calls++;
          return 'synthetic';
        },
      ),
      null,
    );
    expect(calls, 0);
  });
}
