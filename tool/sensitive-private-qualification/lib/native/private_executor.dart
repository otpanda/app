import 'dart:typed_data';
import 'dart:async';

import 'native_session.dart';

class LinkedUnknown implements Exception {}

class LinkedUnavailable implements Exception {}

class StreamReply {
  StreamReply(this.status, this.stream);
  final int status;
  final Stream<List<int>> stream;
}

class NetworkCall {
  NetworkCall(this.response, this.cancel);
  final Future<StreamReply> response;
  final void Function() cancel;
}

typedef BytesPost = NetworkCall Function(
  String path,
  String bearer,
  Uint8List body,
);

/// Unregistered trusted executor. Per-operation deadline covers token renewal and stream.
class PrivateExecutor {
  PrivateExecutor(
    this.controller,
    this.network,
    this.incarnation, {
    this.total = const Duration(seconds: 25),
  });
  final NativeSessionController controller;
  final BytesPost network;
  final String incarnation;
  final Duration total;
  bool _closed = false, _busy = false;
  int _revision = 0;
  NetworkCall? _call;
  StreamSubscription<List<int>>? _stream;
  void close() {
    if (!_closed) {
      _closed = true;
      _revision++;
    }
    _call?.cancel();
    _stream?.cancel();
  }

  bool get active => !_closed;
  Map<String, Object> get stamp => {
    'incarnation': incarnation,
    'identityEpoch': controller.identityEpoch,
    'revision': _revision,
  };
  Future<
    ({
      int status,
      Uint8List bytes,
      Map<String, Object> sent,
      Map<String, Object> received,
    })
  >
  execute(String step, Uint8List body, String device) async {
    if (_closed ||
        _busy ||
        !{
          'session-context',
          'enroll-final-state',
          'enroll-cancel-begin',
          'enroll-cancel-finish',
        }.contains(step))
      throw LinkedUnavailable();
    _busy = true;
    var sentRequest = false;
    final epoch = controller.identityEpoch, revision = _revision;
    bool live() =>
        !_closed &&
        controller.identityEpoch == epoch &&
        controller.session?.deviceId == device &&
        controller.phase == NativeSessionPhase.signedIn &&
        _revision == revision;
    Future<
      ({
        int status,
        Uint8List bytes,
        Map<String, Object> sent,
        Map<String, Object> received,
      })
    >
    run() async {
      String? bearer;
      try {
        bearer = await controller.accessToken();
      } catch (_) {
        throw LinkedUnavailable();
      }
      if (!live() || bearer == null) throw LinkedUnavailable();
      final sent = stamp;
      // network factory may start sending immediately, classify conservatively from here.
      sentRequest = true;
      _call = network(
        '/v1/scratch-android-sensitive/$step',
        bearer,
        Uint8List.fromList(body),
      );
      final response = await _call!.response;
      if (!live()) throw LinkedUnknown();
      final bytes = BytesBuilder(copy: true);
      final done = Completer<void>();
      _stream = response.stream.listen(
        (chunk) {
          if (bytes.length + chunk.length > 65536) {
            _call?.cancel();
            _stream?.cancel();
            if (!done.isCompleted) done.completeError(LinkedUnknown());
            return;
          }
          bytes.add(chunk);
        },
        onError: (Object error) {
          if (!done.isCompleted) done.completeError(error);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
      if (!live()) throw LinkedUnknown();
      final received = stamp;
      if (response.status == 401 || response.status == 403) close();
      return (
        status: response.status,
        bytes: bytes.takeBytes(),
        sent: sent,
        received: received,
      );
    }

    try {
      return await run().timeout(
        total,
        onTimeout: () {
          close();
          if (sentRequest) throw LinkedUnknown();
          throw LinkedUnavailable();
        },
      );
    } catch (e) {
      if (e is LinkedUnavailable && !sentRequest) rethrow;
      close();
      if (e is LinkedUnknown) rethrow;
      throw LinkedUnknown();
    } finally {
      _busy = false;
      _call = null;
      _stream = null;
    }
  }
}
