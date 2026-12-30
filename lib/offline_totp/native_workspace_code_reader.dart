import '../local_codes_display.dart';
import '../session_contract.dart';
import 'native_seed_custody.dart';

typedef LocalCodeRead = ({List<ReceivedCode> codes, Set<String> invalidated});

/// Already bound to one native owner/install/epoch and renewed registration.
/// This must not dispatch the ordinary generation or key-loss path.
typedef ColdRenewalCodeGeneration = Future<String> Function(
  String entryId,
  int seedVersion,
  int unixSeconds,
);

/// Both calls are the settled-only, exact native renewal lane. Ordinary
/// custody cannot be reached from a speculative reader.
typedef ColdRenewalCodeSource = ({
  Future<CustodyCatalog> Function() readCatalog,
  ColdRenewalCodeGeneration generate,
});

/// Generates only codes for entries already visible in an unlocked workspace.
/// No network, seed extraction, session restoration or capability changes.
final class NativeWorkspaceCodeReader {
  NativeWorkspaceCodeReader({
    required NativeSeedCustody custody,
    required this.owner,
    required this.epoch,
    required this.stillUnlocked,
    required this.clock,
  }) : _source = (
         readCatalog: (() => custody.readCatalog(owner)),
         generate: ((entry, version, seconds) => custody.generate(
           ownerId: owner,
           entryId: entry,
           seedVersion: version,
           unixSeconds: seconds,
         )),
       );

  NativeWorkspaceCodeReader.coldRenewal(
    this._source, {
    required this.owner,
    required this.epoch,
    required this.stillUnlocked,
    required this.clock,
  });

  final ColdRenewalCodeSource _source;
  final String owner;
  final int epoch;
  final bool Function() stillUnlocked;
  final int Function() clock;
  bool _closed = false;
  int? _lastClock;
  int _readGeneration = 0;

  Future<List<ReceivedCode>> read(
    Iterable<ManagedEntry> visible, {
    bool Function()? isCurrent,
  }) async => (await readWithRouting(visible, isCurrent: isCurrent)).codes;

  Future<LocalCodeRead> readWithRouting(
    Iterable<ManagedEntry> visible, {
    Map<String, int>? periodStarts,
    bool Function()? isCurrent,
  }) async {
    const empty = (codes: <ReceivedCode>[], invalidated: <String>{});
    final generation = ++_readGeneration;
    bool alive() =>
        !_closed &&
        generation == _readGeneration &&
        stillUnlocked() &&
        (isCurrent?.call() ?? true);
    if (!alive()) return empty;
    final now = clock();
    if (now < 0 || (_lastClock != null && now < _lastClock!)) return empty;
    _lastClock = now;
    final entries = {
      for (final e in visible)
        if (e.totp) e.id,
    };
    LocalCodeRead retired() =>
        (codes: const [], invalidated: {...?periodStarts?.keys});
    final catalog = await _source.readCatalog();
    if (!alive()) return empty;
    if (!catalog.enabled || catalog.epoch != epoch) return retired();
    bool eligible(CustodyCatalogEntry entry, CustodyCatalog from) =>
        entries.contains(entry.entryId) &&
        entry.epoch == epoch &&
        entry.seedVersion >= entry.floor &&
        entry.seedVersion >= entry.minAcceptedVersion &&
        entry.period >= 1 &&
        entry.period <= 86400 &&
        entry.digits >= 6 &&
        entry.digits <= 10 &&
        !from.pendingPurge.contains(entry.entryId);
    final authorized = {
      for (final entry in catalog.entries)
        if (eligible(entry, catalog) &&
            (periodStarts == null || periodStarts.containsKey(entry.entryId)))
          entry.entryId: entry,
    };
    final invalidated = {
      for (final id in periodStarts?.keys ?? const <String>[])
        if (!authorized.containsKey(id)) id,
    };
    final result = await Future.wait(
      authorized.values.map((entry) async {
        if (!alive()) return null;
        final period = entry.period * 1000;
        final initialStart = (now ~/ period) * period;
        final start = periodStarts?[entry.entryId] ?? initialStart;
        final end = start + period;
        // This read can fetch exactly the current period or the next imminent
        // period. It never asks custody for a multi-period window.
        if (start % period != 0 ||
            start < initialStart ||
            start > initialStart + period ||
            start - now > localPrecomputeLeadMs ||
            end <= now) {
          return null;
        }
        try {
          final value = await _source.generate(
            entry.entryId,
            entry.seedVersion,
            start ~/ 1000,
          );
          if (!RegExp('^[0-9]{${entry.digits}}\$').hasMatch(value)) return null;
          return ReceivedCode.fromJson({
            'entryId': entry.entryId,
            'code': value,
            'receivedAt': start,
            'expiresAt': end,
          });
        } catch (e) {
          // Missing/unreadable key: no code for the requested period. Do not
          // treat an unannounced provider failure as an observed removal.
          // A positively gone wrapping key is different: it can never read
          // again, so it surfaces for the key-loss cleanup.
          if (e is CustodyException && e.error == CustodyError.missingKey) {
            rethrow;
          }
          return null;
        }
      }),
    );
    if (!alive() || clock() < now) return empty;
    final finalCatalog = await _source.readCatalog();
    final finish = clock();
    if (!alive() || finish < now) return empty;
    if (!finalCatalog.enabled || finalCatalog.epoch != epoch) return retired();
    _lastClock = finish;
    final current = {for (final e in finalCatalog.entries) e.entryId: e};
    final admitted = <String>{};
    for (final before in authorized.values) {
      final after = current[before.entryId];
      if (after != null &&
          eligible(after, finalCatalog) &&
          after.seedVersion == before.seedVersion &&
          after.period == before.period &&
          after.digits == before.digits &&
          after.algorithm == before.algorithm) {
        admitted.add(after.entryId);
      } else if (periodStarts != null) {
        invalidated.add(before.entryId);
      }
    }
    return (
      codes: List<ReceivedCode>.unmodifiable(
        result.whereType<ReceivedCode>().where(
          (code) => code.expiresAt > finish && admitted.contains(code.entryId),
        ),
      ),
      invalidated: Set<String>.unmodifiable(invalidated),
    );
  }

  void close() {
    _closed = true;
    ++_readGeneration;
  }

  @override
  String toString() => 'NativeWorkspaceCodeReader(redacted)';
}
