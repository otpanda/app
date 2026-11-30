import 'package:flutter/services.dart';

import 'native_session.dart';
import 'private_executor.dart';

/// Disabled platform preparation. Not imported or installed by the actual app.
/// Only the native host chooses scope and sends commands. No bearer response.
class PrivateRecoveryChannel {
  PrivateRecoveryChannel(
    this.controller,
    this.network, {
    MethodChannel? channel,
  }) : channel =
           channel ?? const MethodChannel('app.otpanda/sensitive-private-v1') {
    _owner?.close();
    _owner = this;
    this.channel.setMethodCallHandler(_receive);
  }
  static PrivateRecoveryChannel? _owner;
  final MethodChannel channel;
  final NativeSessionController controller;
  final BytesPost network;
  PrivateExecutor? _executor;
  bool _closed = false;
  String? _incarnation;
  void close() {
    if (_closed) return;
    _closed = true;
    _executor?.close();
    if (identical(_owner, this)) {
      channel.setMethodCallHandler(null);
      _owner = null;
    }
  }

  Future<Map<String, Object?>> _receive(MethodCall call) async {
    if (_closed || !identical(_owner, this)) return {'kind': 'not-sent'};
    final args = call.arguments;
    if (args is! Map) return {'kind': 'bad-frame'};
    if (call.method == 'attach') {
      final id = args['incarnation'];
      if (id is! String || id.isEmpty || id.length > 128)
        return {'kind': 'bad-frame'};
      // Attach once per owner. A replacement owner is a new instance, not reattach.
      if (_incarnation != null) return {'kind': 'not-sent'};
      _incarnation = id;
      _executor = PrivateExecutor(controller, network, id);
      return {'kind': 'attached', 'incarnation': id};
    }
    if (args['incarnation'] != _incarnation || _executor == null)
      return {'kind': 'not-sent'};
    if (call.method == 'dispose') {
      // Engine-scoped owner survives native-only recreation. Native must dispose
      // before new attach; old callbacks stay bound to their retired executor.
      _executor?.close();
      _executor = null;
      _incarnation = null;
      return {'kind': 'disposed'};
    }
    final executor = _executor!;
    if (call.method == 'authority')
      return {
        'kind': executor.active ? 'authority' : 'not-sent',
        'stamp': executor.stamp,
      };
    if (call.method != 'post') return {'kind': 'bad-frame'};
    final step = args['step'], device = args['deviceId'], body = args['body'];
    if (step is! String ||
        device is! String ||
        body is! Uint8List ||
        body.length > 65536)
      return {'kind': 'bad-frame'};
    try {
      final reply = await executor.execute(step, body, device);
      if (_closed ||
          !identical(_owner, this) ||
          !identical(_executor, executor))
        return {'kind': 'unknown'};
      return {
        'kind': 'response',
        'status': reply.status,
        'body': reply.bytes,
        'sent': reply.sent,
        'received': reply.received,
      };
    } on LinkedUnavailable {
      return {'kind': 'not-sent'};
    } catch (_) {
      return {'kind': 'unknown'};
    }
  }
}
