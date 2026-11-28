import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/transfer/export_catalogue.dart';
import 'package:otpanda_client/transfer/export_routes.dart';

void main() {
  test('pages 237 metadata entries with explicit completion', () async {
    var calls = 0;
    final rows = List.generate(
      237,
      (i) => {
        'entryId': i.toString().padLeft(4, '0'),
        'label': 'Account $i',
        'account': 'a',
      },
    );
    final got = await loadExportCatalogue((b) async {
      calls++;
      final start = b['after'] == null ? 0 : int.parse(b['after']) + 1;
      final end = (start + 100).clamp(0, rows.length);
      return {
        'entries': rows.sublist(start, end),
        'nextCursor': end < rows.length ? rows[end - 1]['entryId'] : null,
      };
    });
    expect(got.length, 237);
    expect(calls, 3);
    expect(exportSelectionCapacity(got.map((e) => e.entryId)), 200);
  });
  test('list allowlist is exact and separate', () {
    expect(exportRequestAllowed('/v1/manage/totp/export-list', {}), true);
    expect(
      exportRequestAllowed('/v1/manage/totp/export-list', {'after': 'a.b-1'}),
      true,
    );
    for (final b in [
      {'after': ''},
      {'after': null},
      {'after': 'x', 'seed': 'x'},
      {'after': 'bad space'},
    ]) {
      expect(exportRequestAllowed('/v1/manage/totp/export-list', b), false);
    }
  });
  test(
    'partial, missing completion and repeated entries fail closed',
    () async {
      for (final body in [
        {'entries': []},
        {'entries': [], 'nextCursor': 'x'},
        {
          'entries': [
            {'entryId': 'a', 'label': 'A', 'account': null},
            {'entryId': 'a', 'label': 'A', 'account': null},
          ],
          'nextCursor': null,
        },
      ]) {
        await expectLater(
          loadExportCatalogue((_) async => body),
          throwsStateError,
        );
      }
    },
  );
}
