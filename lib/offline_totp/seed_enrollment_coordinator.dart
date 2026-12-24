import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'seed_sync_channel.dart';

/// Inactive, unregistered coordinator for the settled v2 enrollment contract:
/// context, native prepare, passkey step-up, enroll-begin, native sign, enroll-finish,
/// then confirm. Nothing here creates a platform host, HTTP client or passkey UI.
///
/// Rules this file enforces:
///  * Native owns the durable journal (prepared, signed, confirmed). Every run starts
///    from it. A prepared key resumes with its own key id and public point.
///  * Nothing replaces, resets or purges a key. A stale generation, a missing server
///    answer or an opaque status preserves state and returns a recoverable outcome.
///    A separately fenced reset is a different, explicitly approved operation.
///  * A signed attempt is an unknown outcome. Only a key-signed status `active` for
///    the exact key id confirms. Status gives no definite "absent" answer (an unknown
///    key looks like a transient failure), so absence is never assumed. An unconfirmed
///    signed attempt resumes with the SAME key id, public point and action digest
///    through a fresh challenge. The server commits one row per key id (insert-only, one
///    shared predicate), so a repeat can never create a second key: it either commits
///    this key once or is refused. No stored token or signature is replayed.
///  * The account and the sync setting are re-checked before every step that
///    spends a challenge, signs or finishes.

enum SeedEnrollOutcome {
  /// Server committed and native recorded confirmation in this run.
  confirmed,

  /// Journal was already confirmed. No network was used.
  alreadyConfirmed,

  /// A signature exists. The server result is unknown and status cannot say yet.
  pendingServerOutcome,

  /// Server generation moved since the key was prepared. State preserved.
  staleGeneration,

  /// The signed key is revoked or superseded on the server and was never confirmed.
  /// Needs the separately fenced reset. State preserved.
  revokedUnconfirmed,

  /// The server reports a generation change for a signed key. State preserved.
  generationChangedUnconfirmed,

  /// The owner signed out, switched or disabled key sync mid-run. Nothing was sent after.
  notCurrent,

  /// The journal belongs to another install id. Nothing was sent.
  installMismatch,

  /// Server challenge disagrees with the native journal (owner, key, install, generation).
  challengeMismatch,

  /// Native refused to sign because the server action digest is not the one it computes.
  actionMismatch,

  /// Server or network unavailable before any signature. State preserved. Retry later.
  serverUnavailable,

  /// Native unavailable or a non-recoverable native failure. State preserved.
  nativeUnavailable,
}

final class SeedEnrollResult {
  const SeedEnrollResult(this.outcome, {this.keyId});
  final SeedEnrollOutcome outcome;
  final String? keyId;
  @override
  String toString() => 'SeedEnrollResult(${outcome.name})';
}

/// What a sign-in left to enroll without a passkey prompt: the single-use grant
/// and the secret whose hash the sign-in carried. Memory only, never persisted.
final class SeedEnrollGrant {
  const SeedEnrollGrant(this.grant, this.secret);
  final String grant, secret;
}

enum SeedServerKeyState { active, revoked, generationChanged, unknown }

final class SeedStepUpBegin {
  const SeedStepUpBegin(this.token, this.options);
  final String token;

  /// Opaque passkey request options for the platform passkey asserter.
  final Object options;
}

final class SeedEnrollChallenge {
  const SeedEnrollChallenge({
    required this.token,
    required this.ownerId,
    required this.keyId,
    required this.installId,
    required this.generation,
    required this.challenge,
    required this.actionDigest,
    required this.expiresAt,
  });
  final String token, ownerId, keyId, installId, challenge, actionDigest;
  final int generation, expiresAt;
}

/// Server side of the contract. Implementations map every failure to an exception.
/// The server answers every state failure with an opaque 409, so a failure never
/// proves an operation did not commit.
abstract interface class SeedEnrollmentApi {
  Future<int> context();
  Future<SeedStepUpBegin> stepUpBegin({
    required String installId,
    required String keyId,
    required Map<String, String> publicJwk,
  });
  Future<SeedEnrollChallenge> enrollBegin({
    required String installId,
    required String keyId,
    required Map<String, String> publicJwk,
    required Object assertion,
    required String token,
  });

  /// Same challenge as [enrollBegin], authorized by the sign-in's grant and secret
  /// instead of a passkey step-up.
  Future<SeedEnrollChallenge> enrollBeginWithGrant({
    required String installId,
    required String keyId,
    required Map<String, String> publicJwk,
    required String grant,
    required String secret,
  });

  /// True only when the server returned a successful finish. Anything else,
  /// including a thrown error or timeout, is unknown.
  Future<bool> enrollFinish({required String signature, required String token});

  /// Spends the sign-in's grant to link this session to the install's
  /// already-active key (no enrollment). True only on a confirmed link.
  Future<bool> linkSessionWithGrant({
    required String keyId,
    required String grant,
    required String secret,
  });

  /// Key-signed status for [keyId]. Opaque or failed answers are `unknown`.
  Future<SeedServerKeyState> keyStatus({
    required String owner,
    required String keyId,
  });
}

abstract interface class SeedPasskeyAsserter {
  /// Throws when the user cancels or the platform fails.
  Future<Object> assertStepUp(Object options);
}

/// Whether [owner] is still the signed-in owner with key sync enabled.
typedef SeedEnrollmentGuard = Future<bool> Function(String owner);

abstract interface class SeedEnrollmentNative {
  Future<SeedEnrollmentJournal?> journal(String owner);
  Future<SeedEnrollment> prepare({
    required String owner,
    required String installId,
    required int generation,
    int? grantEpoch,
  });
  Future<String> signEnroll({
    required String owner,
    required String keyId,
    required String challenge,
    required String actionDigest,
    required int expiresAt,
    int? grantEpoch,
  });
  Future<bool> confirm({
    required String owner,
    required String keyId,
    required String actionDigest,
    int? grantEpoch,
  });
}

final class SeedEnrollmentNativeAdapter implements SeedEnrollmentNative {
  SeedEnrollmentNativeAdapter(this.channel);
  final SeedSyncChannel channel;
  @override
  Future<SeedEnrollmentJournal?> journal(String owner) =>
      channel.enrollmentJournal(owner);
  @override
  Future<SeedEnrollment> prepare({
    required String owner,
    required String installId,
    required int generation,
    int? grantEpoch,
  }) => channel.prepareEnrollment(
    owner: owner,
    installId: installId,
    generation: generation,
    grantEpoch: grantEpoch,
  );
  @override
  Future<String> signEnroll({
    required String owner,
    required String keyId,
    required String challenge,
    required String actionDigest,
    required int expiresAt,
    int? grantEpoch,
  }) => channel.enrollProof(
    owner: owner,
    keyId: keyId,
    challenge: challenge,
    actionDigest: actionDigest,
    expiresAt: expiresAt,
    grantEpoch: grantEpoch,
  );
  @override
  Future<bool> confirm({
    required String owner,
    required String keyId,
    required String actionDigest,
    int? grantEpoch,
  }) => channel.confirmEnrollment(
    owner: owner,
    keyId: keyId,
    actionDigest: actionDigest,
    grantEpoch: grantEpoch,
  );
}

/// JWK for a native uncompressed P-256 point, in the member order the server hashes.
Map<String, String> seedPublicJwk(Uint8List point) {
  if (point.length != 65 || point[0] != 4) {
    throw ArgumentError('uncompressed P-256 point required');
  }
  String b64(List<int> b) => base64UrlEncode(b).replaceAll('=', '');
  return {
    'kty': 'EC',
    'crv': 'P-256',
    'x': b64(point.sublist(1, 33)),
    'y': b64(point.sublist(33, 65)),
  };
}

final class SeedEnrollmentCoordinator {
  SeedEnrollmentCoordinator({
    required this.native,
    required this.api,
    required this.passkey,
    required this.isCurrent,
    this.fixtureDiagnostic,
  });
  final SeedEnrollmentNative native;
  final SeedEnrollmentApi api;
  final SeedPasskeyAsserter passkey;
  final SeedEnrollmentGuard isCurrent;
  final void Function(String)? fixtureDiagnostic;
  final _running = <String, ({bool fenced, Future<SeedEnrollResult> result})>{};

  /// One run per owner. A manually cancellable run never joins an existing
  /// enrollment or lets an automatic invocation inherit its result.
  Future<SeedEnrollResult> run({
    required String owner,
    required String installId,
    SeedEnrollGrant? grant,
    int? grantEpoch,
    bool Function()? stillRequested,
  }) {
    final prior = _running[owner];
    if (prior != null) {
      return prior.fenced || stillRequested != null
          ? Future.value(_r(SeedEnrollOutcome.notCurrent))
          : prior.result;
    }
    final result = _run(
      owner,
      installId,
      grant,
      grantEpoch,
      stillRequested,
    ).whenComplete(() => _running.remove(owner));
    _running[owner] = (fenced: stillRequested != null, result: result);
    return result;
  }

  /// Already enrolled: link the current session to [keyId] with the sign-in's
  /// grant, so the session list marks it Works offline now instead of after a
  /// later sync. No prompt and no enrollment. True only when confirmed.
  Future<bool> linkSessionWithGrant({
    required String owner,
    required String keyId,
    required SeedEnrollGrant grant,
  }) async {
    if (!await _current(owner)) return false;
    try {
      return await api.linkSessionWithGrant(
        keyId: keyId,
        grant: grant.grant,
        secret: grant.secret,
      );
    } catch (_) {
      return false;
    }
  }

  Future<bool> _current(String owner, [bool Function()? stillRequested]) async {
    try {
      return (stillRequested?.call() ?? true) &&
          await isCurrent(owner) &&
          (stillRequested?.call() ?? true);
    } catch (_) {
      return false;
    }
  }

  SeedEnrollResult _r(SeedEnrollOutcome o, [String? key]) =>
      SeedEnrollResult(o, keyId: key);

  Future<SeedEnrollResult> _run(
    String owner,
    String installId,
    SeedEnrollGrant? grant,
    int? grantEpoch,
    bool Function()? stillRequested,
  ) async {
    if ((grant == null) != (grantEpoch == null) ||
        stillRequested?.call() == false) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    SeedEnrollmentJournal? journal;
    try {
      journal = await native.journal(owner);
    } catch (_) {
      return _r(SeedEnrollOutcome.nativeUnavailable);
    }
    if (!await _current(owner, stillRequested)) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    if (journal == null) {
      final int generation;
      try {
        generation = await api.context();
      } catch (_) {
        return _r(SeedEnrollOutcome.serverUnavailable);
      }
      if (!await _current(owner, stillRequested)) {
        return _r(SeedEnrollOutcome.notCurrent);
      }
      try {
        await native.prepare(
          owner: owner,
          installId: installId,
          generation: generation,
          grantEpoch: grantEpoch,
        );
      } on SeedSyncFailure catch (e) {
        // A lost reply may still have created the key. Read the journal and go on
        // from whatever is durable. Never call prepare a second time.
        if (e.kind != SeedSyncFailureKind.unknownOutcome) {
          return _r(SeedEnrollOutcome.nativeUnavailable);
        }
      } catch (_) {
        return _r(SeedEnrollOutcome.nativeUnavailable);
      }
      try {
        journal = await native.journal(owner);
      } catch (_) {
        return _r(SeedEnrollOutcome.nativeUnavailable);
      }
      if (journal == null) return _r(SeedEnrollOutcome.nativeUnavailable);
    }
    if (stillRequested?.call() == false) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    if (journal.installId != installId) {
      return _r(SeedEnrollOutcome.installMismatch, journal.keyId);
    }
    return switch (journal.phase) {
      SeedEnrollmentPhase.confirmed => _r(
        SeedEnrollOutcome.alreadyConfirmed,
        journal.keyId,
      ),
      SeedEnrollmentPhase.signed => _reconcile(
        owner,
        journal,
        grantEpoch: grantEpoch,
        stillRequested: stillRequested,
      ),
      SeedEnrollmentPhase.prepared => _enroll(
        owner,
        journal,
        grant: grant,
        grantEpoch: grantEpoch,
        stillRequested: stillRequested,
      ),
    };
  }

  /// Signed: the signature may have reached the server. Never sign or finish again.
  Future<SeedEnrollResult> _reconcile(
    String owner,
    SeedEnrollmentJournal j, {
    int? grantEpoch,
    bool Function()? stillRequested,
  }) async {
    if (stillRequested?.call() == false) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    final SeedServerKeyState state;
    try {
      state = await api.keyStatus(owner: owner, keyId: j.keyId);
    } catch (_) {
      return _r(SeedEnrollOutcome.pendingServerOutcome, j.keyId);
    }
    switch (state) {
      case SeedServerKeyState.active:
        if (!await _current(owner, stillRequested)) {
          return _r(SeedEnrollOutcome.notCurrent);
        }
        return _confirm(
          owner,
          j.keyId,
          j.actionDigest!,
          grantEpoch: grantEpoch,
        );
      case SeedServerKeyState.revoked:
        return _r(SeedEnrollOutcome.revokedUnconfirmed, j.keyId);
      case SeedServerKeyState.generationChanged:
        return _r(SeedEnrollOutcome.generationChangedUnconfirmed, j.keyId);
      case SeedServerKeyState.unknown:
        // Not provably committed and not provably absent. Retry the same key.
        return grantEpoch == null
            ? _enroll(owner, j, resumed: true, stillRequested: stillRequested)
            : _r(SeedEnrollOutcome.pendingServerOutcome, j.keyId);
    }
  }

  Future<SeedEnrollResult> _confirm(
    String owner,
    String keyId,
    String digest, {
    int? grantEpoch,
  }) async {
    try {
      final ok = await native.confirm(
        owner: owner,
        keyId: keyId,
        actionDigest: digest,
        grantEpoch: grantEpoch,
      );
      return ok
          ? _r(SeedEnrollOutcome.confirmed, keyId)
          : _r(SeedEnrollOutcome.pendingServerOutcome, keyId);
    } catch (_) {
      // Server accepted but native could not record it. The journal stays signed
      // and the next run reconciles through status again.
      return _r(SeedEnrollOutcome.pendingServerOutcome, keyId);
    }
  }

  Future<SeedEnrollResult> _enroll(
    String owner,
    SeedEnrollmentJournal j, {
    bool resumed = false,
    SeedEnrollGrant? grant,
    int? grantEpoch,
    bool Function()? stillRequested,
  }) async {
    if (stillRequested?.call() == false) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    final jwk = seedPublicJwk(j.publicKey);
    final int generation;
    try {
      generation = await api.context();
    } catch (_) {
      return _r(SeedEnrollOutcome.serverUnavailable, j.keyId);
    }
    if (generation != j.generation) {
      return _r(SeedEnrollOutcome.staleGeneration, j.keyId);
    }
    if (!await _current(owner, stillRequested)) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    // With a sign-in grant there is no step-up and so no prompt. A grant that is
    // refused or spent never falls back to a prompt: the user can still set up
    // offline from settings, which asks as before.
    SeedStepUpBegin? step;
    Object? assertion;
    if (grant == null) {
      try {
        fixtureDiagnostic?.call('starting seed step-up');
        step = await api.stepUpBegin(
          installId: j.installId,
          keyId: j.keyId,
          publicJwk: jwk,
        );
        fixtureDiagnostic?.call(
          'seed step-up HTTP response matched expected schema',
        );
        if (!await _current(owner, stillRequested)) {
          return _r(SeedEnrollOutcome.notCurrent, j.keyId);
        }
        assertion = await passkey.assertStepUp(step.options);
        fixtureDiagnostic?.call('synthetic assertion passed Dart validation');
      } catch (e) {
        fixtureDiagnostic?.call('seed step-up halted (${e.runtimeType})');
        return _r(SeedEnrollOutcome.serverUnavailable, j.keyId);
      }
      if (!await _current(owner, stillRequested)) {
        return _r(SeedEnrollOutcome.notCurrent);
      }
    }
    final SeedEnrollChallenge challenge;
    try {
      challenge = grant != null
          ? await api.enrollBeginWithGrant(
              installId: j.installId,
              keyId: j.keyId,
              publicJwk: jwk,
              grant: grant.grant,
              secret: grant.secret,
            )
          : await api.enrollBegin(
              installId: j.installId,
              keyId: j.keyId,
              publicJwk: jwk,
              assertion: assertion!,
              token: step!.token,
            );
    } catch (_) {
      // On a resume the refusal can mean the earlier attempt did commit (the server
      // refuses a key id that already exists). Stay pending, reconcile by status.
      return _r(
        resumed
            ? SeedEnrollOutcome.pendingServerOutcome
            : SeedEnrollOutcome.serverUnavailable,
        j.keyId,
      );
    }
    if (challenge.ownerId != owner ||
        challenge.keyId != j.keyId ||
        challenge.installId != j.installId ||
        challenge.generation != j.generation) {
      return _r(SeedEnrollOutcome.challengeMismatch, j.keyId);
    }
    if (!await _current(owner, stillRequested)) {
      return _r(SeedEnrollOutcome.notCurrent);
    }
    final String signature;
    try {
      signature = await native.signEnroll(
        owner: owner,
        keyId: j.keyId,
        challenge: challenge.challenge,
        actionDigest: challenge.actionDigest,
        expiresAt: challenge.expiresAt,
        grantEpoch: grantEpoch,
      );
    } on SeedSyncFailure catch (e) {
      if (e.kind == SeedSyncFailureKind.wire) {
        // Native recomputed the digest and refused. Nothing was journaled or signed.
        return _r(SeedEnrollOutcome.actionMismatch, j.keyId);
      }
      // A lost reply may have journaled "signed". The signature is gone, so the
      // server can never commit this attempt. State is preserved for a reset.
      return _r(
        e.kind == SeedSyncFailureKind.unknownOutcome
            ? SeedEnrollOutcome.pendingServerOutcome
            : SeedEnrollOutcome.nativeUnavailable,
        j.keyId,
      );
    } catch (_) {
      return _r(SeedEnrollOutcome.nativeUnavailable, j.keyId);
    }
    // Signed now. Finish is sent at most once. After sign, every failure is unknown.
    if (!await _current(owner, stillRequested)) {
      return _r(SeedEnrollOutcome.notCurrent, j.keyId);
    }
    bool committed;
    try {
      committed = await api.enrollFinish(
        signature: signature,
        token: challenge.token,
      );
    } catch (_) {
      committed = false;
    }
    if (!committed) return _r(SeedEnrollOutcome.pendingServerOutcome, j.keyId);
    if (!await _current(owner, stillRequested)) {
      return _r(SeedEnrollOutcome.pendingServerOutcome, j.keyId);
    }
    return _confirm(
      owner,
      j.keyId,
      challenge.actionDigest,
      grantEpoch: grantEpoch,
    );
  }
}
