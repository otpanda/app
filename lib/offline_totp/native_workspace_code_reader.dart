import '../session_contract.dart';
import 'native_seed_custody.dart';

typedef LocalCodeRead = ({List<ReceivedCode> codes, Map<String, int> routing});

/// Generates only codes for entries already visible in an unlocked workspace.
/// No network, seed extraction, session restoration or capability changes.
final class NativeWorkspaceCodeReader {
  NativeWorkspaceCodeReader({
    required this.custody,
    required this.owner,
    required this.epoch,
    required this.stillUnlocked,
    required this.clock,
  });
  final NativeSeedCustody custody;
  final String owner;
  final int epoch;
  final bool Function() stillUnlocked;
  final int Function() clock;
  bool _closed = false;
  int? _lastClock;
  int _readGeneration = 0;

  Future<List<ReceivedCode>> read(Iterable<ManagedEntry> visible) async =>
      (await readWithRouting(visible)).codes;

  Future<LocalCodeRead> readWithRouting(
    Iterable<ManagedEntry> visible, {
    void Function(bool)? observeSeedEligibility,
  }) async {
    const empty = (codes: <ReceivedCode>[], routing: <String, int>{});
    final generation = ++_readGeneration;
    bool alive() =>
        !_closed && generation == _readGeneration && stillUnlocked();
    if (!alive()) return empty;
    final now = clock();
    if (now < 0 || (_lastClock != null && now < _lastClock!)) return empty;
    _lastClock = now;
    final entries = {
      for (final e in visible)
        if (e.totp) e.id,
    };
    final catalog = await custody.readCatalog(owner);
    if (!alive()) return empty;
    if (!catalog.enabled || catalog.epoch != epoch) {
      observeSeedEligibility?.call(false);
      return empty;
    }
    final eligible = [
      for (final entry in catalog.entries)
        if (entries.contains(entry.entryId) &&
            entry.epoch == epoch &&
            entry.seedVersion >= entry.floor &&
            entry.seedVersion >= entry.minAcceptedVersion &&
            entry.period >= 1 &&
            entry.period <= 86400 &&
            [6, 7, 8].contains(entry.digits) &&
            !catalog.pendingPurge.contains(entry.entryId))
          entry,
    ];
    if (observeSeedEligibility != null) {
      final digits = {
        for (final e in visible)
          if (e.totp) e.id: e.expectedDigits,
      };
      observeSeedEligibility(
        eligible.any(
          (e) => digits[e.entryId] == null || digits[e.entryId] == e.digits,
        ),
      );
    }
    // One store round trip for every code: per-code channel calls made a cold
    // open take about a second for a full page of entries.
    final generated = eligible.isEmpty
        ? const <BatchCodeResult>[]
        : await custody.generateBatch(owner, [
            for (final entry in eligible)
              BatchCodeRequest(
                entryId: entry.entryId,
                seedVersion: entry.seedVersion,
                unixSeconds: now ~/ 1000,
              ),
          ]);
    final after = clock();
    if (!alive() || after < now) return empty;
    final result = <ReceivedCode>[];
    final generatedEntries = <String, CustodyCatalogEntry>{};
    for (var i = 0; i < eligible.length; i++) {
      final entry = eligible[i], item = generated[i];
      // A failed item never yields a code: locked/missing/tamper/revoked state
      // must never retain the last code.
      final value = item.value;
      if (value == null) continue;
      final start = (now ~/ (entry.period * 1000)) * entry.period * 1000;
      final end = start + entry.period * 1000;
      if (!RegExp('^[0-9]{${entry.digits}}\$').hasMatch(value)) {
        continue;
      }
      generatedEntries[entry.entryId] = entry;
      if (after >= end) continue;
      result.add(
        ReceivedCode.fromJson({
          'entryId': entry.entryId,
          'code': value,
          'receivedAt': start,
          'expiresAt': end,
        }),
      );
    }
    final finalCatalog = await custody.readCatalog(owner);
    final finish = clock();
    if (!alive() ||
        finish < now ||
        !finalCatalog.enabled ||
        finalCatalog.epoch != epoch) {
      return empty;
    }
    _lastClock = finish;
    final current = {for (final e in finalCatalog.entries) e.entryId: e};
    final routing = <String, int>{};
    for (final before in generatedEntries.values) {
      final after = current[before.entryId];
      if (after != null &&
          !finalCatalog.pendingPurge.contains(before.entryId) &&
          after.epoch == epoch &&
          after.seedVersion == before.seedVersion &&
          after.seedVersion >= after.floor &&
          after.seedVersion >= after.minAcceptedVersion &&
          after.period == before.period &&
          after.digits == before.digits &&
          after.algorithm == before.algorithm) {
        routing[after.entryId] = after.digits;
      }
    }
    return (
      codes: List<ReceivedCode>.unmodifiable(
        result.where(
          (code) => code.active(finish) && routing.containsKey(code.entryId),
        ),
      ),
      routing: Map<String, int>.unmodifiable(routing),
    );
  }

  void close() {
    _closed = true;
    ++_readGeneration;
  }

  @override
  String toString() => 'NativeWorkspaceCodeReader(redacted)';
}
