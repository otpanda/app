import 'package:flutter/foundation.dart';

import '../offline_totp/native_seed_custody.dart';
import '../offline_totp/seed_enrollment_coordinator.dart';
import '../offline_totp/seed_sync_channel.dart';

typedef LocalOfflineDisable = ({
  String owner,
  String install,
  int epoch,
  String keyId,
  bool Function() current,
  Future<bool> Function() validate,
});

/// Explicit enrollment UI lifetime. It does not create a replacement key, infer
/// account identity or enable opted-out custody. The root supplies its verified
/// owner and local-unlock fence, which are checked throughout the coordinator.
final class NativeOfflineEnrollment extends ChangeNotifier {
  NativeOfflineEnrollment({
    required this.enrollment,
    required this.custody,
    required this.sync,
    required this.isCurrent,
    required this.installId,
    this.hasLocalAuthority,
    this.allowManualEnable,
    this.prepareExplicitLogoutSuccessor,
    this.prepareGrantedLogoutSuccessor,
    this.runExplicitEnrollment,
    this.onRetired,
    this.onAutomaticRetired,
    this.onEraseCheck,
    this.onLocalDisabled,
  });
  final SeedEnrollmentCoordinator enrollment;
  final NativeSeedCustody custody;
  final SeedSyncChannel sync;
  final Future<bool> Function(String) isCurrent;
  final Future<String> Function() installId;
  final bool Function(String owner)? hasLocalAuthority;
  final bool Function(String owner, int epoch)? allowManualEnable;
  final Future<Future<bool> Function()?> Function(String owner, int epoch)?
  prepareExplicitLogoutSuccessor;
  final Future<Future<bool> Function()?> Function(String owner, int epoch)?
  prepareGrantedLogoutSuccessor;
  final Future<SeedEnrollResult> Function(
    String,
    Future<SeedEnrollResult> Function(),
  )?
  runExplicitEnrollment;
  Future<bool> _canReadState(String owner) async =>
      hasLocalAuthority?.call(owner) == true || await isCurrent(owner);
  final void Function(String owner, int through)? onRetired;
  final void Function(String owner, int through)? onAutomaticRetired;
  final void Function(String owner)? onLocalDisabled;
  final void Function(String owner, int? through)? onEraseCheck;
  final _unconfirmedErase = <String, int>{};
  final _boundDiscardInFlight = <String, int>{};
  bool get eraseUnknown => _unconfirmedErase.containsKey(owner);
  String? owner;
  bool busy = false, enabled = true, confirmed = false, _disposed = false;
  String? message;
  int _generation = 0;
  void bindOwner(String? value) {
    if (owner == value) return;
    ++_generation;
    owner = value;
    confirmed = false;
    message = eraseUnknown ? _unknown : null;
    _emit();
  }

  Future<void> refresh() async {
    final who = owner, generation = _generation;
    if (who == null || busy) return;
    final probing = _unconfirmedErase[who];
    if (probing != null) {
      await _reconcileErase(who, generation, probing);
      return;
    }
    try {
      final state = await custody.readOwnerState(who);
      final journal = await sync.enrollmentJournal(who);
      if (!await _canReadState(who) ||
          _disposed ||
          generation != _generation ||
          busy ||
          eraseUnknown) {
        return;
      }
      enabled = state.enabled;
      confirmed =
          state.enabled && journal?.phase == SeedEnrollmentPhase.confirmed;
      _emit();
    } catch (_) {
      if (!_disposed && generation == _generation) {
        message = 'Offline storage is unavailable. Existing data was kept.';
        _emit();
      }
    }
  }

  /// Already enrolled: spend the sign-in's grant to link this session to the
  /// install's active key. The Devices & sessions marker also needs local
  /// generation proof. True only on a confirmed link; the caller keeps a fresh
  /// grant for a later admission retry, and the next seed sync is the fallback.
  Future<bool> linkSession({required SeedEnrollGrant grant}) async {
    final who = owner;
    if (who == null || busy || eraseUnknown || !confirmed) return false;
    try {
      final journal = await sync.enrollmentJournal(who);
      if (!await isCurrent(who) ||
          _disposed ||
          journal == null ||
          journal.phase != SeedEnrollmentPhase.confirmed) {
        return false;
      }
      return await enrollment.linkSessionWithGrant(
        owner: who,
        keyId: journal.keyId,
        grant: grant,
      );
    } catch (_) {
      return false;
    }
  }

  /// [grant]: what this sign-in left, so the key enrolls with no passkey prompt.
  Future<void> setUp({SeedEnrollGrant? grant}) async {
    final who = owner, generation = _generation;
    if (who == null || busy || eraseUnknown) {
      if (grant != null) {
        debugPrint(
          'otpanda: offline auto-enrollment skipped: current-check failed',
        );
      }
      return;
    }
    busy = true;
    message = null;
    _emit();
    try {
      if (!await isCurrent(who) || _disposed || generation != _generation) {
        return;
      }
      var state = await custody.readOwnerState(who);
      if (!await isCurrent(who) || _disposed || generation != _generation) {
        if (grant != null) {
          debugPrint('otpanda: offline auto-enrollment skipped: not current');
        }
        return;
      }
      // Explicit OFF must survive an interrupted manual ON after custody
      // was enabled but before the new enrollment was verified. The durable
      // native preflight also refuses unreadable or unsettled retirement.
      final explicitRecovery =
          !state.enabled ||
          ((grant != null || (allowManualEnable != null && !confirmed)) &&
              !await sync.permitsAutomaticEnrollment(who));
      if (!await isCurrent(who) || _disposed || generation != _generation) {
        return;
      }
      final stageLogoutSuccessor = grant == null
          ? await prepareExplicitLogoutSuccessor?.call(who, state.epoch)
          : explicitRecovery
          ? await prepareGrantedLogoutSuccessor?.call(who, state.epoch)
          : null;
      if (!await isCurrent(who) || _disposed || generation != _generation) {
        return;
      }
      if (explicitRecovery) {
        if (grant != null && stageLogoutSuccessor == null) return;
        if (stageLogoutSuccessor == null &&
            allowManualEnable?.call(who, state.epoch) == false) {
          message = 'Offline setup could not verify this device. Existing data was kept.';
          return;
        }
      }
      if (!state.enabled) {
        // Reversible ON (#526): the owner opted out (OFF erased this
        // device's keys). Re-enable custody at the current post-erase epoch
        // — it never rewinds — then enroll a fresh key below. An uncertain
        // erase keeps setup blocked above (eraseUnknown), never here.
        try {
          await custody.enableOwner(who, epoch: state.epoch);
        } catch (_) {
          message = 'Offline setup is unavailable. Existing data was kept.';
          return;
        }
        final checked = await custody.readOwnerState(who);
        if (_disposed ||
            generation != _generation ||
            !await isCurrent(who) ||
            !checked.enabled ||
            checked.epoch != state.epoch) {
          return;
        }
        state = checked;
        enabled = true;
        _emit();
      }
      final id = await installId();
      if (_disposed || generation != _generation || !await isCurrent(who)) {
        return;
      }
      Future<SeedEnrollResult> run() => enrollment.run(
        owner: who,
        installId: id,
        grant: grant,
        grantEpoch: grant == null ? null : state.epoch,
      );
      final explicit = runExplicitEnrollment;
      final result = await (grant == null && explicit != null
          ? explicit(who, run)
          : run());
      if (_disposed || generation != _generation || !await isCurrent(who)) {
        return;
      }
      final seedConfirmed =
          result.outcome == SeedEnrollOutcome.confirmed ||
          result.outcome == SeedEnrollOutcome.alreadyConfirmed;
      final settled =
          seedConfirmed &&
          (stageLogoutSuccessor == null || await stageLogoutSuccessor());
      if (!await isCurrent(who) || _disposed || generation != _generation) {
        return;
      }
      confirmed = settled;
      // No success prose: the switch itself shows On once codes genuinely
      // work. Only failures get words.
      message = confirmed ? null : 'Offline setup did not finish. Existing data was kept. Try again when connected.';
      if (!confirmed && grant != null) {
        debugPrint(
          'otpanda: offline auto-enrollment outcome: ${result.outcome.name}',
        );
      }
    } catch (e) {
      if (grant != null) {
        debugPrint('otpanda: offline auto-enrollment failed: $e');
      }
      if (!_disposed && generation == _generation) {
        message = 'Offline setup is unavailable. Existing data was kept.';
      }
    } finally {
      busy = false;
      _emit();
    }
  }

  /// Update the switch and local fence after an actual native vault loss.
  /// Native owns the proof and cleanup; a delayed callback can never erase
  /// a newer enrollment or manufacture a queue disposition.
  Future<void> eraseUnreadable(String who) async {
    final generation = _generation;
    if (who != owner || _disposed || busy || eraseUnknown) return;
    busy = true;
    _emit();
    try {
      final receipt = await sync.nativeLossReceipt(who);
      final state = await custody.readOwnerState(who);
      if (_disposed || generation != _generation) return;
      if (receipt != null &&
          receipt.denied &&
          !state.enabled &&
          receipt.through + 1 == state.epoch) {
        (onAutomaticRetired ?? onRetired)?.call(who, receipt.through);
        enabled = false;
        confirmed = false;
        message = receipt.complete
            ? null
            : 'Offline codes are off. Key cleanup is still pending.';
      } else if (receipt != null &&
          !receipt.denied &&
          receipt.through == state.epoch) {
        _unconfirmedErase[who] = receipt.through;
        onEraseCheck?.call(who, receipt.through);
        message = _unknown;
      } else if (receipt == null && !state.enabled && state.epoch > 0) {
        // Older local enrollment without an exact successor proof. The
        // disabled custody epoch is still enough to suppress the old display.
        (onAutomaticRetired ?? onRetired)?.call(who, state.epoch - 1);
        enabled = false;
        confirmed = false;
      }
    } catch (_) {
      // Do not infer retirement or issue any cleanup command from Dart.
    } finally {
      busy = false;
      _emit();
    }
  }

  /// The UI confirms first. Local erase never waits on the network; for a
  /// bound manual OFF native queues a proof scoped to the old enrollment.
  Future<void> disable({
    LocalOfflineDisable? proof,
    Future<bool> Function()? discard,
  }) async {
    final who = owner, generation = _generation;
    if (who == null) return;
    Future<bool> current() async => proof == null
        ? await isCurrent(who)
        : proof.owner == who && proof.current() && await proof.validate();
    bool sameOwner() => !_disposed && generation == _generation;
    if (!await current() ||
        _disposed ||
        generation != _generation ||
        busy ||
        eraseUnknown) {
      return;
    }
    busy = true;
    message = null;
    _emit();
    int? before;
    try {
      final state = await custody.readOwnerState(who);
      if (!await current() || !sameOwner()) return;
      if (proof != null && (!state.enabled || state.epoch != proof.epoch)) {
        return;
      }
      if (proof == null && discard != null && !await discard()) {
        if (sameOwner()) {
          message =
              'Could not discard the queued changes. Nothing was turned off.';
        }
        return;
      }
      if (!await current() || !sameOwner()) return;
      before = state.epoch;
      _unconfirmedErase[who] = before;
      if (proof != null && discard != null) _boundDiscardInFlight[who] = before;
      onEraseCheck?.call(who, before);
      final erased = proof == null
          ? await sync.erase(
              owner: who,
              epoch: before,
              reason: SeedEraseReason.disable,
            )
          : await sync.disableBound(
              owner: who,
              install: proof.install,
              epoch: proof.epoch,
              keyId: proof.keyId,
              discardQueue: discard != null,
            );
      onRetired?.call(who, erased.retiredThrough);
      var discardPending = false;
      if (proof != null && discard != null) {
        // Native already persisted the exact discard decision before retiring
        // custody. Never destroy the queue on a refused/uncertain erase.
        try {
          discardPending = !proof.current() || !await discard();
        } catch (_) {
          discardPending = true;
        }
      }
      // Reconnect must read the native decision before drain, including if
      // local discard was interrupted. Do not clear the guard on a failed drop.
      if (!discardPending) _finishEraseCheck(who);
      if (!sameOwner()) return;
      enabled = false;
      confirmed = false;
      if (proof != null) onLocalDisabled?.call(who);
      message = discardPending
          ? 'Offline codes are off. Queued changes were not sent.'
          : erased.complete
          ? null
          : 'Offline codes are off. Key cleanup is still pending.';
    } catch (e) {
      if (before != null &&
          e is SeedSyncFailure &&
          e.kind == SeedSyncFailureKind.disableRefused) {
        _finishEraseCheck(who);
        if (sameOwner()) {
          message = 'The offline setup changed. Nothing was turned off.';
        }
      } else if (before != null) {
        await _reconcileErase(who, generation, before);
      } else if (!_disposed && generation == _generation) {
        message = 'Could not check offline storage. No erase was started.';
      }
    } finally {
      busy = false;
      _emit();
    }
  }

  static const _unknown =
      'Could not confirm whether offline codes are off. Local codes are hidden for now.';

  /// Called only after reopening the exact native-retired Discard scope and
  /// settling its whole queue. A custody epoch advance alone is not proof.
  void retiredDiscardSettled(String who, int retiredEpoch) {
    if (_boundDiscardInFlight[who] != retiredEpoch ||
        _unconfirmedErase[who] != retiredEpoch) {
      return;
    }
    _finishEraseCheck(who);
    if (owner == who) {
      message = null;
      _emit();
    }
  }

  void _finishEraseCheck(String who) {
    _boundDiscardInFlight.remove(who);
    _unconfirmedErase.remove(who);
    onEraseCheck?.call(who, null);
  }

  Future<void> _reconcileErase(String who, int generation, int before) async {
    CustodyOwnerState? state;
    SeedEnrollmentJournal? journal;
    var reconciled = false;
    try {
      // Android processes both calls on the same native worker as the erase.
      // A newer custody epoch authoritatively denies older epochs. If still
      // enabled at the original epoch, a confirmed journal is also required:
      // an owed or uncommitted native intent makes that read fail closed.
      state = await custody.readOwnerState(who);
      if (_unconfirmedErase[who] != before || _disposed) return;
      if (state.epoch > before) onRetired?.call(who, state.epoch - 1);
      if (!state.enabled && state.epoch > before) {
        reconciled = true;
      } else if (state.enabled && state.epoch >= before) {
        journal = await sync.enrollmentJournal(who);
        final checked = await custody.readOwnerState(who);
        if (checked.epoch != state.epoch || checked.enabled != state.enabled) {
          throw StateError('Custody changed during status check');
        }
        reconciled =
            journal?.phase == SeedEnrollmentPhase.confirmed ||
            state.epoch > before;
      }
    } catch (_) {
      // Keep only the affected local cause suspended; never replay the erase.
    }
    if (_disposed || _unconfirmedErase[who] != before) return;
    final discardOwed =
        reconciled &&
        state != null &&
        state.epoch > before &&
        _boundDiscardInFlight[who] == before;
    if (reconciled && !discardOwed) _finishEraseCheck(who);
    if (!await _canReadState(who) ||
        _disposed ||
        generation != _generation ||
        (discardOwed && _unconfirmedErase[who] != before)) {
      return;
    }
    if (!reconciled || state == null) {
      message = _unknown;
    } else {
      enabled = state.enabled;
      confirmed =
          state.enabled && journal?.phase == SeedEnrollmentPhase.confirmed;
      message = discardOwed
          ? 'Offline codes are off. Queued changes were not sent.'
          : !state.enabled
          ? 'Offline codes are off. Could not confirm key cleanup.'
          : confirmed
          ? 'Offline codes are still on.'
          : 'Could not confirm offline setup for the current enrollment.';
    }
    _emit();
    if (discardOwed) onLocalDisabled?.call(who);
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    super.dispose();
  }
}
