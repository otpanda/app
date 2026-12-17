/// The server's weighted use scores, not a copy/event log. Only IDs and
/// bounded finite scores are accepted. An empty map is a known empty rank.
Map<String, double> parseCodesFrequency(Object? input) {
  if (input is! List || input.length > 1000) {
    throw const FormatException('Invalid Codes ranking');
  }
  final scores = <String, double>{};
  for (final row in input) {
    if (row is! Map) throw const FormatException('Invalid rank row');
    final id = row['entryId'], score = row['score'];
    if (id is! String ||
        id.trim().isEmpty ||
        id.length > 256 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(id) ||
        scores.containsKey(id) ||
        score is! num ||
        !score.isFinite ||
        score < 0 ||
        score > 90000) {
      throw const FormatException('Invalid rank row');
    }
    scores[id] = score.toDouble();
  }
  return Map.unmodifiable(scores);
}

List<Map<String, Object?>> encodeCodesFrequency(Map<String, double> scores) => [
  for (final row in scores.entries) {'entryId': row.key, 'score': row.value},
];

/// A native rank belongs to this exact admitted workspace, not just its owner.
typedef CodesFrequencyScope = ({String owner, String install, int epoch});
typedef CachedCodesFrequency = ({
  CodesFrequencyScope scope,
  Map<String, double> scores,
  bool Function() current,
});
