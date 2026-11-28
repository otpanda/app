import 'package:flutter/services.dart';

/// The chooser receives filename metadata only. Plaintext crosses the channel
/// only after the chooser returns and the root rechecks owner/lock/foreground.
/// No URI grant is persisted. A stale selection is cancelled without writing.
class AndroidExportSaver {
  AndroidExportSaver([MethodChannel? channel])
    : channel = channel ?? const MethodChannel('app.otpanda/export-file');
  final MethodChannel channel;
  bool _busy = false;

  Future<bool> save(
    String name,
    String text,
    Future<bool> Function() current,
  ) async {
    if (_busy || !await current()) return false;
    _busy = true;
    String? ticket;
    try {
      ticket = await channel.invokeMethod<String>('choose', {'name': name});
      if (ticket == null || !await current()) return false;
      final result = await channel.invokeMethod<bool>('commit', {
        'ticket': ticket,
        'text': text,
      });
      ticket = null; // Native consumes it exactly once, including failure.
      return result == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } finally {
      if (ticket != null) {
        try {
          await channel.invokeMethod<void>('cancel', {'ticket': ticket});
        } on PlatformException {
          /* no content has been sent */
        } on MissingPluginException {
          /* unavailable adapter */
        }
      }
      _busy = false;
    }
  }
}
