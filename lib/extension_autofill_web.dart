import 'dart:convert';
import 'dart:js_interop';

import 'package:material_ui/material_ui.dart';

import 'extension_autofill_dialog.dart';
import 'extension_autofill_feedback.dart';
import 'extension_autofill_presentation.dart';

@JS('OTPandaAutofill')
external JSAny? get _autofill;
bool get extensionAutofillAvailable => _autofill.isDefinedAndNotNull;

@JS('OTPandaAutofill.status')
external JSPromise<JSAny?> _status();
@JS('OTPandaAutofill.request')
external JSPromise<JSString> _request();
@JS('OTPandaAutofill.revoke')
external JSPromise<JSAny?> _revoke();

void showExtensionAutofill(BuildContext context) {
  showDialog<void>(
    context: context,
    builder: (_) => ExtensionAutofillDialog(
      readStatus: _readStatus,
      allowSites: _allowSites,
      revokeSites: _revokeSites,
    ),
  );
}

Future<ExtensionAutofillStatus> _readStatus() async {
  final raw = (await _status().toDart).dartify();
  final data = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
  final total = (data['total'] as num?)?.toInt() ?? 0;
  final granted =
      (data['grantedCount'] as num?)?.toInt() ??
      (data['granted'] == true ? total : 0);
  final error = data['error'];
  final feedback = data['truncated'] == true
      ? AutofillFeedback.truncated(data['requested'] ?? 500, total)
      : error != null && error != false && error != ''
      ? AutofillFeedback.loadFailed
      : null;
  return (total: total, granted: granted, feedback: feedback);
}

Future<String> _allowSites() {
  // Do not async-wrap this call: request must run on the browser gesture's
  // original stack, and a synchronous unavailable error stays distinguishable.
  final pending = _request();
  return pending.toDart.then((result) => result.toDart);
}

Future<Object?> _revokeSites() async => (await _revoke().toDart).dartify();
