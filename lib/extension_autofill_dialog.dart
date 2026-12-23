import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'extension_autofill_feedback.dart';
import 'extension_autofill_presentation.dart';

class ExtensionAutofillDialog extends StatefulWidget {
  final Future<ExtensionAutofillStatus> Function() readStatus;
  final Future<String> Function() allowSites;
  final Future<Object?> Function() revokeSites;
  const ExtensionAutofillDialog({
    super.key,
    required this.readStatus,
    required this.allowSites,
    required this.revokeSites,
  });
  @override
  State<ExtensionAutofillDialog> createState() =>
      _ExtensionAutofillDialogState();
}

class _ExtensionAutofillDialogState extends State<ExtensionAutofillDialog> {
  final _providers = ProviderContainer();
  ExtensionAutofillPresentation get _view =>
      _providers.read(extensionAutofillPresentation.notifier);
  ExtensionAutofillView get _state =>
      _providers.read(extensionAutofillPresentation);
  Timer? fade;

  /// Confirmations and plain information fade; failures and prompts stay.
  void say(AutofillFeedback? next) {
    if (!mounted) return;
    fade?.cancel();
    _view.say(next);
    if (next != null && !next.sticky) {
      fade = Timer(autofillFeedbackFade, () {
        if (mounted && identical(_state.feedback, next)) _view.say(null);
      });
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    fade?.cancel();
    _providers.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    _view.working(true);
    try {
      final status = await widget.readStatus();
      if (!mounted) return;
      _view.counted(status);
      if (status.feedback != null) say(status.feedback);
    } catch (_) {
      say(AutofillFeedback.loadFailed);
    } finally {
      if (mounted) _view.working(false);
    }
  }

  void refresh() {
    if (mounted && !_state.busy) unawaited(_refresh());
  }

  void allow() {
    if (!mounted || _state.busy || _state.total == 0) return;
    // The permission request must start directly in this click callback.
    late Future<String> pending;
    try {
      pending = widget.allowSites();
    } catch (_) {
      say(AutofillFeedback.unavailable);
      return;
    }
    _view.working(true);
    say(null);
    unawaited(_finishAllow(pending));
  }

  Future<void> _finishAllow(Future<String> pending) async {
    try {
      say(AutofillFeedback.forAllow(await pending));
    } catch (_) {
      say(AutofillFeedback.changeFailed);
    }
    if (mounted) await _refresh();
  }

  Future<void> revoke() async {
    if (!mounted || _state.busy) return;
    _view.working(true);
    say(null);
    try {
      say(AutofillFeedback.forRevoke(await widget.revokeSites()));
    } catch (_) {
      say(AutofillFeedback.removeFailed);
    }
    if (mounted) await _refresh();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(extensionAutofillPresentation)),
    ),
  );

  Widget _build(BuildContext context, ExtensionAutofillView view) {
    final (:busy, :granted, :total, :feedback) = view;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: const Text('Automatic code autofill'),
      scrollable: true,
      content: SizedBox(
        width: 320,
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
              _RevealFeedback(
                key: ObjectKey(feedback),
                feedback: feedback,
                onDismiss: () => say(null),
              ),
            ],
          ],
        ),
      ),
      actions: [
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 4,
          children: [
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
        ),
      ],
    );
  }
}

/// Reveal the latest result after its own layout, not ahead of the frame that
/// inserts it. Compact extension windows may need to scroll the disclosure.
class _RevealFeedback extends StatefulWidget {
  final AutofillFeedback feedback;
  final VoidCallback onDismiss;
  const _RevealFeedback({
    super.key,
    required this.feedback,
    required this.onDismiss,
  });

  @override
  State<_RevealFeedback> createState() => _RevealFeedbackState();
}

class _RevealFeedbackState extends State<_RevealFeedback> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        Scrollable.ensureVisible(
          context,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) => AutofillFeedbackNotice(
    feedback: widget.feedback,
    onDismiss: widget.onDismiss,
  );
}
