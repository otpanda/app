import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'lost_access_presentation.dart';
import 'otp_notice.dart';
import 'recovery_contract.dart';
import 'recovery_panel.dart' show recoveryDate;

export 'lost_access_presentation.dart' show LostAccessStage;

/// Signed-out "lost all access" flow for the optional email-only escape hatch.
/// Email never signs anyone in: starting only requests a waiting period, and
/// finishing only registers a NEW passkey. Responses never say whether an
/// address has the setting. The wait is enforced by the server.
class LostAccessPage extends StatefulWidget {
  final RecoveryBridge bridge;
  final LostAccessStage initialStage;
  final ValueChanged<String>? onNavigate;
  final VoidCallback? onExit;
  const LostAccessPage({
    super.key,
    required this.bridge,
    this.onNavigate,
    this.onExit,
    this.initialStage = LostAccessStage.choose,
  });
  @override
  State<LostAccessPage> createState() => _LostAccessPageState();
}

class _LostAccessPageState extends State<LostAccessPage> {
  final email = TextEditingController(), code = TextEditingController();
  final _providers = ProviderContainer();
  late LostAccessScope _scope = (
    epoch: Object(),
    initialStage: widget.initialStage,
    availableAt: null,
  );
  LostAccessPresentation get _view =>
      _providers.read(lostAccessPresentation(_scope).notifier);

  @override
  void didUpdateWidget(covariant LostAccessPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final replaced = !identical(oldWidget.bridge, widget.bridge);
    if (replaced || oldWidget.initialStage != widget.initialStage) {
      final previous = replaced
          ? null
          : _providers.read(lostAccessPresentation(_scope)).availableAt;
      _scope = (
        epoch: Object(),
        initialStage: widget.initialStage,
        availableAt: previous,
      );
      code.clear();
      if (replaced) email.clear();
    }
  }

  @override
  void dispose() {
    _providers.dispose();
    email.dispose();
    code.dispose();
    super.dispose();
  }

  static final _mail = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$');
  static final _code = RegExp(r'^[A-HJ-NP-Z2-9]{8}$', caseSensitive: false);
  String get address => email.text.trim();
  String get clean => code.text.replaceAll(' ', '').replaceAll('-', '').trim();

  Future<void> _run<T>(
    Future<T> Function(RecoveryBridge bridge) request,
    void Function(T answer) showResult,
    String failure, {
    bool completion = false,
  }) async {
    if (!mounted || !_view.begin()) return;
    final scope = _scope;
    bool current() => mounted && scope == _scope;
    try {
      final answer = await request(widget.bridge);
      if (current()) showResult(answer);
    } catch (error) {
      if (!current()) return;
      if (completion && error is! RecoveryRefused) {
        // The reply was lost or unreadable: it may have finished.
        go(LostAccessStage.unsure);
      } else {
        _view.fail(failure);
      }
    }
  }

  void go(LostAccessStage s, {DateTime? availableAt}) {
    if (widget.onNavigate != null &&
        [
          LostAccessStage.choose,
          LostAccessStage.startEmail,
          LostAccessStage.finishEmail,
        ].contains(s)) {
      widget.onNavigate!(
        s == LostAccessStage.startEmail
            ? 'recovery/start'
            : s == LostAccessStage.finishEmail
            ? 'recovery/finish'
            : 'recovery',
      );
      return;
    }
    code.clear();
    _view.showStage(s, availableAt: availableAt);
  }

  Future<void> sendStart() async {
    final value = address;
    if (!_mail.hasMatch(value)) {
      _view.fail('Enter your email address.');
      return;
    }
    await _run<void>(
      (bridge) => bridge.emailRecoveryStart(value),
      (_) => go(LostAccessStage.startCode),
      'Could not send a code. Try again in a moment.',
    );
  }

  Future<void> sendFinish() async {
    final value = address;
    if (!_mail.hasMatch(value)) {
      _view.fail('Enter your email address.');
      return;
    }
    await _run<void>(
      (bridge) => bridge.emailRecoverySendCompletionCode(value),
      (_) => go(LostAccessStage.finishCode),
      'Could not send a code. Try again in a moment.',
    );
  }

  Future<void> verify() async {
    final value = clean, mail = address;
    if (!_code.hasMatch(value)) {
      _view.fail('Enter the 8-character code from your email.');
      return;
    }
    await _run<DateTime>(
      (bridge) => bridge.emailRecoveryVerify(mail, value),
      (at) => go(LostAccessStage.requested, availableAt: at),
      'That code did not work. Check it, or start again for a new one.',
    );
  }

  Future<void> complete() async {
    final value = clean, mail = address;
    if (!_code.hasMatch(value)) {
      _view.fail('Enter the 8-character code from your email.');
      return;
    }
    await _run<void>(
      (bridge) => bridge.emailRecoveryComplete(mail, value),
      (_) => go(LostAccessStage.done),
      'That request was not accepted. The code may have expired or already been used. If you created a new passkey, try signing in with it. Otherwise request a fresh code.',
      completion: true,
    );
  }

  Widget field(
    TextEditingController c,
    String label, {
    required bool busy,
    bool upper = false,
  }) => TextField(
    controller: c,
    enabled: !busy,
    autocorrect: false,
    textCapitalization: upper
        ? TextCapitalization.characters
        : TextCapitalization.none,
    keyboardType: upper ? TextInputType.text : TextInputType.emailAddress,
    decoration: InputDecoration(
      labelText: label,
      border: const OutlineInputBorder(),
    ),
  );

  VoidCallback _action(LostAccessStage stage, VoidCallback run) {
    final scope = _scope;
    return () {
      if (!mounted || scope != _scope) return;
      final view = _providers.read(lostAccessPresentation(scope));
      if (!view.busy && view.stage == stage) run();
    };
  }

  List<Widget> body(LostAccessView view) {
    final (:stage, :busy, :availableAt, error: _) = view;
    switch (stage) {
      case LostAccessStage.choose:
        return [
          const Text(
            'This only works if you turned on email-only recovery earlier. It always waits 7 days, and you can cancel it from a signed-in passkey device.',
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _action(stage, () => go(LostAccessStage.startEmail)),
            child: const Text('Start recovery'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _action(stage, () => go(LostAccessStage.finishEmail)),
            child: const Text('I already waited 7 days'),
          ),
        ];
      case LostAccessStage.startEmail:
      case LostAccessStage.finishEmail:
        final start = stage == LostAccessStage.startEmail;
        return [
          Text(
            start
                ? 'Enter your account email. If email-only recovery is on for it, we send a code.'
                : 'Enter your account email. If a recovery is ready to finish, we send a fresh code.',
          ),
          const SizedBox(height: 16),
          field(email, 'Email', busy: busy),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: busy
                ? null
                : _action(stage, start ? sendStart : sendFinish),
            child: const Text('Send code'),
          ),
        ];
      case LostAccessStage.startCode:
        return [
          const Text(
            'If that address can recover this way, a code is on its way. Enter it here.',
          ),
          const SizedBox(height: 16),
          field(code, 'Code', busy: busy, upper: true),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: busy ? null : _action(stage, verify),
            child: const Text('Request recovery'),
          ),
        ];
      case LostAccessStage.requested:
        return [
          const Text(
            'Recovery requested',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
          ),
          const SizedBox(height: 8),
          Text(
            availableAt == null
                ? 'You can finish it after 7 days.'
                : 'You can finish it from ${recoveryDate(availableAt.millisecondsSinceEpoch)}. Come back here and choose "I already waited 7 days". Nothing is opened until then.',
          ),
          const SizedBox(height: 8),
          const Text(
            'If this was not you, sign in on any device with a passkey and cancel it in Recovery.',
          ),
        ];
      case LostAccessStage.finishCode:
        return [
          const Text(
            'Enter the code from your email, then create a new passkey on this device.',
          ),
          const SizedBox(height: 12),
          const Card(
            child: Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                'Finishing signs out every other device and retires your old passkeys, recovery keys and automation tokens. '
                'Your entries, shared entries and linked Google account stay. You then sign in with the new passkey.',
              ),
            ),
          ),
          const SizedBox(height: 12),
          field(code, 'Code', busy: busy, upper: true),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: busy ? null : _action(stage, complete),
            child: const Text('Create new passkey'),
          ),
        ];
      case LostAccessStage.unsure:
        return [
          const Text(
            'We could not confirm the result',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
          ),
          const SizedBox(height: 8),
          const Text(
            'Recovery may have finished. If you created a new passkey, try signing in with it. Otherwise request a fresh code. '
            'If signing in does not work, send a fresh code and try again.',
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: _action(stage, () => go(LostAccessStage.finishEmail)),
            child: const Text('Send a fresh code'),
          ),
        ];
      case LostAccessStage.done:
        return [
          const Text(
            'Recovery finished',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
          ),
          const SizedBox(height: 8),
          const Text(
            'Your new passkey is ready. Sign in with it now. Your old passkeys and devices no longer work.',
          ),
        ];
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(ref.watch(lostAccessPresentation(_scope))),
    ),
  );

  Widget _build(LostAccessView view) {
    final (:stage, :busy, :error, availableAt: _) = view;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recover your account'),
        leading: widget.onExit == null
            ? null
            : IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back to sign in',
                onPressed: busy ? null : _action(stage, widget.onExit!),
              ),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              if (busy) const LinearProgressIndicator(),
              ...body(view),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: OtpNotice(
                    message: error,
                    key: const Key('lost-error'),
                    dismiss: OtpNoticeDismiss.manual,
                  ),
                ),
              if (stage != LostAccessStage.choose &&
                  stage != LostAccessStage.done)
                TextButton(
                  onPressed: busy
                      ? null
                      : _action(stage, () => go(LostAccessStage.choose)),
                  child: const Text('Back'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
