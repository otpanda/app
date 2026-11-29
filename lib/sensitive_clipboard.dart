import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Copies a secret (invite link, machine token) to the clipboard.
///
/// Android only: the host (tool/android-native/SensitiveClipboardHost.kt)
/// flags the clip as sensitive so the system can hide its preview. Every other
/// platform, and any Android host failure, falls back to a plain copy. That
/// copy is NOT marked sensitive, and nothing here claims otherwise.
const sensitiveClipboardChannel = MethodChannel('app.otpanda/clipboard');

Future<void> copySensitive(String text) async {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      if (await sensitiveClipboardChannel.invokeMethod<bool>('copy', {
            'text': text,
          }) ==
          true) {
        return;
      }
    } on MissingPluginException {
      // Host without the sensitive-clipboard plugin: plain copy below.
    } on PlatformException {
      // Host refused: plain copy below, so the copy the owner asked for happens.
    }
  }
  await Clipboard.setData(ClipboardData(text: text));
}
