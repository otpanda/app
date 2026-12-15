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
    this.reuseWithinPeriod = false,
  });
  final NativeSeedCustody custody;
  final String owner;
  final int epoch;
  final bool Function() stillUnlocked;
  final int Function() clock;
  final bool reuseWithinPeriod;
  bool _closed = false;
  int? _lastClock;
  int _readGeneration = 0;
  Map<String, ({CustodyCatalogEntry entry, ReceivedCode code, String lease})>
  _display = const {};

  bool _sameBinding(CustodyCatalogEntry before, CustodyCatalogEntry after) =>
      before.epoch == after.epoch &&
      before.seedVersion == after.seedVersion &&
      before.period == after.period &&
      before.digits == after.digits &&
      before.algorithm == after.algorithm;

  Future<List<ReceivedCode>> read(Iterable<ManagedEntry> visible) async =>
      (await readWithRouting(visible)).codes;

  Future<LocalCodeRead> readWithRouting(Iterable<ManagedEntry> visible) async {
    const empty = (codes: <ReceivedCode>[], routing: <String, int>{});
    final generation = ++_readGeneration;
    // A refusal or interrupted read must never leave reusable digits behind.
    final previous = _display;
    _display = const {};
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
    if (!alive() || !catalog.enabled || catalog.epoch != epoch) return empty;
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
    // One channel round trip. The mounted display can renew a period lease
    // with a fresh native key operation; other readers still generate directly.
    final requests = [
      for (final entry in eligible)
        BatchCodeRequest(
          entryId: entry.entryId,
          seedVersion: entry.seedVersion,
          unixSeconds: now ~/ 1000,
        ),
    ];
    final platform = custody;
    final readDisplay =
        reuseWithinPeriod && platform is NativeDisplayCodeCustody
        ? platform as NativeDisplayCodeCustody
        : null;
    final reusable = [
      for (final entry in eligible)
        if (previous[entry.entryId] case final prior?
            when _sameBinding(prior.entry, entry) && prior.code.active(now))
          prior
        else
          null,
    ];
    final displayChecks = readDisplay != null && requests.isNotEmpty
        ? await readDisplay.readDisplayBatch(owner, [
            for (var i = 0; i < requests.length; i++)
              (code: requests[i], lease: reusable[i]?.lease),
          ])
        : const <DisplayCodeCheck>[];
    final generated = readDisplay == null && requests.isNotEmpty
        ? await custody.generateBatch(owner, requests)
        : const <BatchCodeResult>[];
    final after = clock();
    if (!alive() ||
        after < now ||
        (readDisplay == null ? generated.length : displayChecks.length) !=
            eligible.length) {
      return empty;
    }
    final result = <ReceivedCode>[];
    final generatedEntries = <String, CustodyCatalogEntry>{};
    final next =
        <
          String,
          ({CustodyCatalogEntry entry, ReceivedCode code, String lease})
        >{};
    for (var i = 0; i < eligible.length; i++) {
      final entry = eligible[i], prior = reusable[i];
      final check = readDisplay != null ? displayChecks[i] : null;
      final value = switch (check) {
        DisplayCodeDerived(:final value) when prior == null => value,
        DisplayCodeReused() => prior?.code.value,
        null => generated[i].value,
        _ => null,
      };
      if (value == null ||
          !RegExp('^[0-9]{${entry.digits}}\$').hasMatch(value)) {
        continue;
      }
      final start = (now ~/ (entry.period * 1000)) * entry.period * 1000;
      final end = start + entry.period * 1000;
      generatedEntries[entry.entryId] = entry;
      if (after >= end) continue;
      final code = ReceivedCode.fromJson({
        'entryId': entry.entryId,
        'code': value,
        'receivedAt': start,
        'expiresAt': end,
      });
      result.add(code);
      final lease = switch (check) {
        DisplayCodeDerived(:final lease) => lease,
        DisplayCodeReused() => prior?.lease,
        _ => null,
      };
      if (lease != null) {
        next[entry.entryId] = (entry: entry, code: code, lease: lease);
      }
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
          _sameBinding(before, after) &&
          after.seedVersion >= after.floor &&
          after.seedVersion >= after.minAcceptedVersion) {
        routing[after.entryId] = after.digits;
      }
    }
    _display = {
      for (final MapEntry(key: id, value: reuse) in next.entries)
        if (routing.containsKey(id) && reuse.code.active(finish)) id: reuse,
    };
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
    _display = const {};
    ++_readGeneration;
  }

  @override
  String toString() => 'NativeWorkspaceCodeReader(redacted)';
}
