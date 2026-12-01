import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:material_ui/material_ui.dart';

import 'extension_autofill_feedback.dart';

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
  showDialog<void>(context: context, builder: (_) => const _AutofillDialog());
}

class _AutofillDialog extends StatefulWidget {
  const _AutofillDialog();
  @override
  State<_AutofillDialog> createState() => _AutofillDialogState();
}

class _AutofillDialogState extends State<_AutofillDialog> {
  bool busy = true;
  int total = 0, granted = 0;
  AutofillFeedback? feedback;
  Timer? fade;

  /// Sets or clears the dialog's feedback line. Confirmations and plain
  /// information fade by themselves; failures and prompts stay.
  void say(AutofillFeedback? next) {
    fade?.cancel();
    feedback = next;
    if (next != null && !next.sticky) {
      fade = Timer(autofillFeedbackFade, () {
        if (mounted && identical(feedback, next)) {
          setState(() => feedback = null);
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    refresh();
  }

  @override
  void dispose() {
    fade?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    setState(() => busy = true);
    try {
      final raw = (await _status().toDart).dartify();
      final data = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
      if (!mounted) return;
      total = (data['total'] as num?)?.toInt() ?? 0;
      granted =
          (data['grantedCount'] as num?)?.toInt() ??
          (data['granted'] == true ? total : 0);
      if (data['error'] != null &&
          data['error'] != false &&
          data['error'] != '') {
        say(AutofillFeedback.loadFailed);
      }
      if (data['truncated'] == true) {
        say(AutofillFeedback.truncated(data['requested'] ?? 500, total));
      }
    } catch (_) {
      say(AutofillFeedback.loadFailed);
    }
    if (mounted) setState(() => busy = false);
  }

  void allow() {
    // Start the browser permission request directly in the click handler. The
    // status call above has already loaded the exact candidate origins.
    JSPromise<JSString> pending;
    try {
      pending = _request();
    } catch (_) {
      setState(() => say(AutofillFeedback.unavailable));
      return;
    }
    setState(() {
      busy = true;
      say(null);
    });
    () async {
      try {
        final result = (await pending.toDart).toDart;
        say(AutofillFeedback.forAllow(result));
      } catch (_) {
        say(AutofillFeedback.changeFailed);
      }
      if (mounted) refresh();
    }();
  }

  Future<void> revoke() async {
    setState(() {
      busy = true;
      say(null);
    });
    try {
      final result = (await _revoke().toDart).dartify();
      say(AutofillFeedback.forRevoke(result));
    } catch (_) {
      say(AutofillFeedback.removeFailed);
    }
    if (mounted) refresh();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    constraints: const BoxConstraints(maxWidth: 400),
    title: const Text('Automatic code autofill'),
    content: SizedBox(
      width: 320,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Allow OTPanda to fill codes automatically on your saved sites. It only fills an empty code field on the page in front of you, never passwords or text you typed. Sites must match the service\'s listed domains or your own associations.',
            ),
            const SizedBox(height: 12),
            Text(
              busy
                  ? 'Loading website access...'
                  : '$granted of $total matching sites allowed.',
            ),
            const SizedBox(height: 8),
            const Text(
              'Your browser asks before adding access. No click is needed for each fill. Signing out pauses autofill but keeps website access. Turn it off here to remove that access.',
            ),
            if (feedback != null) ...[
              const SizedBox(height: 12),
              AutofillFeedbackNotice(
                feedback: feedback!,
                onDismiss: () => setState(() => say(null)),
              ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : refresh,
        child: const Text('Refresh'),
      ),
      TextButton(
        onPressed: busy ? null : revoke,
        child: const Text('Turn off autofill'),
      ),
      FilledButton(
        onPressed: busy || total == 0 ? null : allow,
        child: const Text('Allow autofill'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Close'),
      ),
    ],
  );
}
