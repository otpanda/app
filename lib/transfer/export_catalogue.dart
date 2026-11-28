import 'export_selection_page.dart';

/// Pages metadata only. A partial, looping or malformed catalogue is never shown
/// as complete. Begin still freezes and validates the selected owner entries.
Future<List<ExportCandidate>> loadExportCatalogue(
  Future<Map<String, dynamic>> Function(Map<String, dynamic>) post,
) async {
  final all = <ExportCandidate>[], seen = <String>{};
  String? after;
  // A finite guard prevents a changing catalogue from trapping this screen.
  for (var page = 0; page < 120; page++) {
    final v = await post({'after': ?after});
    if (v.keys.length != 2 ||
        !v.containsKey('nextCursor') ||
        v['entries'] is! List) {
      throw StateError('Invalid export list');
    }
    final rows = v['entries'] as List;
    if (rows.length > 100) throw StateError('Invalid export list');
    String? last = after;
    for (final r in rows) {
      if (r is! Map ||
          r.length != 3 ||
          r['entryId'] is! String ||
          !RegExp(r'^[A-Za-z0-9._-]{1,256}$').hasMatch(r['entryId']) ||
          !(r['label'] == null || r['label'] is String) ||
          !(r['account'] == null || r['account'] is String)) {
        throw StateError('Invalid export entry');
      }
      final id = r['entryId'] as String;
      if ((last != null && last.compareTo(id) >= 0) || !seen.add(id)) {
        throw StateError('Invalid export order');
      }
      last = id;
      all.add(
        ExportCandidate(
          entryId: id,
          title: (r['label'] as String?) ?? 'Authenticator',
          subtitle: (r['account'] as String?) ?? '',
        ),
      );
    }
    final next = v['nextCursor'];
    if (next == null) return all;
    if (next is! String ||
        rows.length != 100 ||
        next != last ||
        next == after) {
      throw StateError('Incomplete export list');
    }
    after = next;
  }
  throw StateError('Export list is too large. Nothing was exported.');
}
