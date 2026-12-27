import 'package:flutter/services.dart';

final class NativeWorkspaceScope {
  const NativeWorkspaceScope(
    this.owner,
    this.install,
    this.epoch,
    this.namespace,
    this.path,
  );
  final String owner, install, namespace, path;
  final int epoch;
  static NativeWorkspaceScope parse(Object? raw) {
    if (raw is! Map ||
        raw.length != 5 ||
        raw['owner'] is! String ||
        raw['install'] is! String ||
        raw['epoch'] is! int ||
        raw['namespace'] is! String ||
        raw['path'] is! String) {
      throw const FormatException('Invalid workspace scope');
    }
    final s = NativeWorkspaceScope(
      raw['owner'],
      raw['install'],
      raw['epoch'],
      raw['namespace'],
      raw['path'],
    );
    if (s.owner.isEmpty ||
        !RegExp(r'^[A-Za-z0-9_-]{22,64}$').hasMatch(s.install) ||
        s.epoch < 0 ||
        !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(s.namespace) ||
        !(s.path.startsWith('/') ||
            RegExp(r'^[A-Za-z]:[\\/]').hasMatch(s.path)) ||
        s.path.replaceAll('\\', '/').split('/').contains('..')) {
      throw const FormatException('Invalid workspace scope');
    }
    return s;
  }

  bool same(NativeWorkspaceScope other) =>
      owner == other.owner &&
      install == other.install &&
      epoch == other.epoch &&
      namespace == other.namespace &&
      path == other.path;
}

enum AutomaticWorkspaceReason {
  revoked('revoked'),
  generationChanged('generation_changed'),
  keyLost('key_lost');

  const AutomaticWorkspaceReason(this.wire);
  final String wire;
}

typedef AutomaticWorkspaceProof = ({
  NativeWorkspaceScope scope,
  AutomaticWorkspaceReason reason,
});

/// Native has an active workspace record whose bootstrap is not confirmed.
/// Not an absent store, and never an authorization to create or erase one.
final class NativeWorkspaceBootstrapPending extends StateError {
  NativeWorkspaceBootstrapPending()
    : super('Local workspace bootstrap pending');
}

/// No bearer or account authority is inferred by this adapter. Admit is called
/// only after an authenticated current-owner read by the native composition.
class NativeWorkspaceAdmission {
  NativeWorkspaceAdmission({MethodChannel? channel})
    : channel =
          channel ?? const MethodChannel('app.otpanda/workspace-admission');
  final MethodChannel channel;
  Future<NativeWorkspaceScope?> discover() async {
    final raw = await channel.invokeMapMethod<Object?, Object?>('discover', {});
    const fields = {'status', 'reason', 'scope', 'createAllowed'};
    if (raw == null ||
        raw.length != fields.length ||
        !fields.every(raw.containsKey) ||
        raw['createAllowed'] != false) {
      throw const FormatException('Invalid discovery');
    }
    if (raw['status'] == 'absent' &&
        raw['scope'] == null &&
        raw['reason'] == null) {
      return null;
    }
    if (raw['status'] == 'unavailable' &&
        raw['reason'] == 'NOT_ADMITTED' &&
        raw['scope'] == null) {
      throw NativeWorkspaceBootstrapPending();
    }
    if (raw['status'] != 'ready' || raw['reason'] != null) {
      throw StateError('Local workspace unavailable');
    }
    return NativeWorkspaceScope.parse(raw['scope']);
  }

  Future<({NativeWorkspaceScope scope, bool create})> admit(
    String owner,
    int epoch,
  ) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>('admit', {
      'owner': owner,
      'epoch': epoch,
    });
    if (raw == null || raw.length != 2 || raw['createAllowed'] is! bool) {
      throw const FormatException('Invalid admission');
    }
    final scope = NativeWorkspaceScope.parse(raw['scope']);
    if (scope.owner != owner || scope.epoch != epoch) {
      throw StateError('Admission mismatch');
    }
    return (scope: scope, create: raw['createAllowed'] as bool);
  }

  Future<void> confirm(NativeWorkspaceScope scope) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>('confirm', {
      'owner': scope.owner,
      'epoch': scope.epoch,
    });
    if (raw == null ||
        raw.length != 1 ||
        !scope.same(NativeWorkspaceScope.parse(raw['scope']))) {
      throw StateError('Workspace confirmation mismatch');
    }
  }

  Future<void> bindSession(NativeWorkspaceScope scope, String sessionId) =>
      _validateScope('bindSession', scope, {'sessionId': sessionId});

  Future<void> requireBoundSession(NativeWorkspaceScope scope) =>
      _validateScope('requireBoundSession', scope, {'install': scope.install});

  Future<void> requireRenewalBinding(
    NativeWorkspaceScope scope,
    String device,
  ) => _validateScope('requireRenewalBinding', scope, {
    'install': scope.install,
    'device': device,
  });

  Future<void> _validateScope(
    String method,
    NativeWorkspaceScope scope,
    Map<String, Object> fields,
  ) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>(method, {
      'owner': scope.owner,
      'epoch': scope.epoch,
      ...fields,
    });
    if (raw == null ||
        raw.length != 1 ||
        !scope.same(NativeWorkspaceScope.parse(raw['scope']))) {
      throw StateError('Workspace binding mismatch');
    }
  }

  Future<({NativeWorkspaceScope scope, bool discard})?> retiredForUpload(
    String owner,
    String sessionId,
  ) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>(
      'retiredForUpload',
      {'owner': owner, 'sessionId': sessionId},
    );
    if (raw == null) return null;
    final scope = NativeWorkspaceScope.parse(raw['scope']);
    if (raw.length != 2 ||
        scope.owner != owner ||
        !{'keep', 'discard'}.contains(raw['queue'])) {
      throw StateError('Invalid retired workspace');
    }
    return (scope: scope, discard: raw['queue'] == 'discard');
  }

  Future<({NativeWorkspaceScope scope, bool discard})?> prepareRollover(
    String owner,
    int next,
    String sessionId,
  ) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>(
      'prepareRollover',
      {'owner': owner, 'next': next, 'sessionId': sessionId},
    );
    if (raw == null) return null;
    final scope = NativeWorkspaceScope.parse(raw['scope']);
    if (raw.length != 2 ||
        scope.owner != owner ||
        scope.epoch + 1 != next ||
        !{'keep', 'discard'}.contains(raw['queue'])) {
      throw StateError('Invalid workspace predecessor');
    }
    return (scope: scope, discard: raw['queue'] == 'discard');
  }

  Future<NativeWorkspaceScope> finishRollover(
    NativeWorkspaceScope previous,
    int next,
    String sessionId,
  ) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>(
      'finishRollover',
      {
        'owner': previous.owner,
        'previous': previous.epoch,
        'next': next,
        'sessionId': sessionId,
      },
    );
    if (raw == null || raw.length != 1) {
      throw StateError('Workspace rollover unavailable');
    }
    final scope = NativeWorkspaceScope.parse(raw['scope']);
    if (!scope.same(
      NativeWorkspaceScope(
        previous.owner,
        previous.install,
        next,
        previous.namespace,
        previous.path,
      ),
    )) {
      throw StateError('Workspace successor mismatch');
    }
    return scope;
  }

  AutomaticWorkspaceProof? _automaticProof(
    Map<Object?, Object?>? raw,
    String owner, [
    int? next,
  ]) {
    if (raw == null) return null;
    final scope = NativeWorkspaceScope.parse(raw['scope']);
    final reason = AutomaticWorkspaceReason.values
        .where((value) => value.wire == raw['reason'])
        .firstOrNull;
    if (raw.length != 2 ||
        reason == null ||
        scope.owner != owner ||
        (next != null && scope.epoch + 1 != next)) {
      throw StateError('Invalid automatic recovery proof');
    }
    return (scope: scope, reason: reason);
  }

  Future<AutomaticWorkspaceProof?> automaticRecovery(
    String owner,
    String sessionId,
  ) async => _automaticProof(
    await channel.invokeMapMethod<Object?, Object?>('automaticRecovery', {
      'owner': owner,
      'sessionId': sessionId,
    }),
    owner,
  );

  Future<AutomaticWorkspaceProof?> prepareAutomaticRecovery(
    String owner,
    int next,
    String sessionId,
  ) async => _automaticProof(
    await channel.invokeMapMethod<Object?, Object?>(
      'prepareAutomaticRecovery',
      {'owner': owner, 'next': next, 'sessionId': sessionId},
    ),
    owner,
    next,
  );

  Future<NativeWorkspaceScope> finishAutomaticRecovery(
    AutomaticWorkspaceProof previous,
    int next,
    String sessionId,
  ) async {
    final scope = previous.scope;
    if (scope.epoch + 1 != next) {
      throw StateError('Invalid automatic successor');
    }
    final raw = await channel.invokeMapMethod<Object?, Object?>(
      'finishAutomaticRecovery',
      {
        'owner': scope.owner,
        'previous': scope.epoch,
        'next': next,
        'reason': previous.reason.wire,
        'sessionId': sessionId,
      },
    );
    if (raw == null || raw.length != 1) {
      throw StateError('Automatic recovery unavailable');
    }
    final result = NativeWorkspaceScope.parse(raw['scope']);
    if (!result.same(
      NativeWorkspaceScope(
        scope.owner,
        scope.install,
        next,
        scope.namespace,
        scope.path,
      ),
    )) {
      throw StateError('Invalid automatic successor');
    }
    return result;
  }

  Future<bool> captureOrdinarySignOutSelection(
    String ticket,
    String? owner,
    NativeWorkspaceScope? scope,
  ) async =>
      await channel.invokeMethod<bool>('captureOrdinarySignOutSelection', {
        'ticket': ticket,
        'owner': owner,
        'scope': scope == null
            ? null
            : {
                'install': scope.install,
                'epoch': scope.epoch,
                'namespace': scope.namespace,
              },
      }) ==
      true;

  Future<void> invalidate(String owner) async {
    final raw = await channel.invokeMapMethod<Object?, Object?>('invalidate', {
      'owner': owner,
    });
    if (raw == null || raw.length != 1 || raw['invalidated'] is! bool) {
      throw StateError('Workspace invalidation unavailable');
    }
  }
}
