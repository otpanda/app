import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A read-only view of one exact authority scope. Stale cached values can be
/// rendered while loading, but are not proof that controls may be used.
typedef ScopedReadState<T> = ({T? value, bool loading, bool failed});

/// One in-flight read per provider, with a final fresh read if a change arrives
/// during it. No timer, automatic retry, or authority to perform a mutation.
final class ScopedAccountRead<T> extends Notifier<ScopedReadState<T>> {
  ScopedAccountRead({
    required this.read,
    required this.current,
    this.cached,
    this.initiallyLoading = false,
  });

  final Future<T> Function() read;
  final bool Function() current;
  final T? cached;
  final bool initiallyLoading;
  Future<void>? _flight;
  int _revision = 0;

  @override
  ScopedReadState<T> build() =>
      (value: cached, loading: initiallyLoading, failed: false);

  Future<void> refresh() {
    if (!ref.mounted || !current()) return Future.value();
    _revision++;
    if (_flight case final running?) return running;
    // Install the single flight before publishing loading: listeners may ask
    // for another read synchronously when that state changes.
    final done = Completer<void>();
    _flight = done.future;
    state = (value: state.value, loading: true, failed: state.failed);
    unawaited(_readUntilCurrent(done));
    return done.future;
  }

  Future<void> _readUntilCurrent(Completer<void> done) async {
    try {
      while (ref.mounted && current()) {
        final revision = _revision;
        T? next;
        var failed = false;
        try {
          next = await read();
        } catch (_) {
          failed = true;
        }
        if (!ref.mounted || !current()) return;
        if (revision != _revision) continue;
        state = (
          value: failed ? state.value : next,
          loading: false,
          failed: failed,
        );
        // A synchronous listener may have asked for a fresher read after the
        // completion was published, before the flight could be cleared.
        if (revision == _revision) return;
        state = (value: state.value, loading: true, failed: state.failed);
      }
    } finally {
      _flight = null;
      done.complete();
    }
  }
}
