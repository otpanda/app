import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import 'session_contract.dart';
import 'sharing_contract.dart';
import 'sharing_accept_presentation.dart';

/// Candidate invite-accept page for the sharing deep link (`#/invite/<token>`).
/// Mounted by the authenticated host once its session identity is known.
///
/// A signed-in recipient opening a valid invite accepts once automatically.
/// Failed attempts never loop; any retry is explicit. The token comes
/// from the URL fragment, is sent once in a POST body and is never shown,
/// logged or put back in a URL. The API answers with the granted scope only;
/// it never exposes the owner's identity here.
class SharingAcceptPage extends StatefulWidget {
  final SharingClient? client;
  final Future<InviteAccepted> Function()? acceptPending;
  final bool? pending;
  final bool consumeOnce;
  final String token;
  final bool autoAccept;

  /// Optional "open codes" action for the success state; the host wires the
  /// destination when it mounts this page.
  final void Function()? onOpenCodes;
  const SharingAcceptPage({
    super.key,
    this.client,
    this.token = '',
    this.acceptPending,
    this.pending,
    this.consumeOnce = false,
    this.autoAccept = false,
    this.onOpenCodes,
  });
  @override
  State<SharingAcceptPage> createState() => _SharingAcceptPageState();
}

final _tokenPattern = RegExp(r'^[A-Za-z0-9_-]{32,512}$');

String _scopeText(InviteAccepted a) {
  final scope = switch (a.mode) {
    AccessMode.all => 'All accounts were shared with you.',
    AccessMode.allow => 'Selected accounts were shared with you.',
    AccessMode.deny => 'All except selected accounts were shared with you.',
  };
  return a.canDelegate
      ? '$scope You can also let your own machine profiles read them.'
      : scope;
}

class _SharingAcceptPageState extends State<SharingAcceptPage> {
  final _providers = ProviderContainer();
  SharingAcceptPresentation get _view =>
      _providers.read(sharingAcceptPresentation.notifier);

  @override
  void initState() {
    super.initState();
    if (tokenValid && (widget.acceptPending != null || widget.client != null)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && tokenValid) accept();
      });
    }
  }

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  bool get tokenValid => widget.pending ?? _tokenPattern.hasMatch(widget.token);

  Future<void> accept() async {
    if (!mounted || !tokenValid || !_view.begin(oneUse: widget.consumeOnce)) {
      return;
    }
    try {
      final r =
          await (widget.acceptPending?.call() ??
              widget.client!.acceptInvite(widget.token));
      if (mounted) _view.accept(r);
    } on ClientFailure catch (e) {
      if (!mounted) return;
      _view.fail(switch (e.status) {
        404 => 'This invite link is invalid, expired or revoked. Ask the owner for a new one.',
        401 || 403 => 'Sign in, then open the link again to accept.',
        429 => 'Too many attempts. Wait a moment, then try again.',
        // The on-device guard also answers 503 after the server may have
        // committed the accept, so it keeps the unconfirmed wording.
        503 => 'Could not confirm the accept. Check your codes list before trying again; it may already have worked.',
        _ => 'Could not accept this invite. Try again later.',
      }, unconfirmed: e.status == 503);
    } catch (_) {
      // A network or malformed response can follow a committed accept.
      if (mounted) {
        _view.fail(
          'Could not confirm the accept. Check your codes list before trying again; it may already have worked.',
          unconfirmed: true,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildAccept(context, ref.watch(sharingAcceptPresentation)),
    ),
  );

  Widget _buildAccept(BuildContext context, SharingAcceptView view) {
    final state = view.phase;
    final pal = context.pal;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  state == SharingAcceptPhase.accepted
                      ? 'Shared access added'
                      : 'Accept shared accounts',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: pal.ink,
                  ),
                ),
                const SizedBox(height: 12),
                ...switch (state) {
                  SharingAcceptPhase.accepted => [
                    Text(
                      key: const Key('accept-success'),
                      "You're in. ${_scopeText(view.grant!)} Shared accounts appear in your codes list, read-only. The owner can stop sharing at any time.",
                      style: TextStyle(color: pal.ink),
                    ),
                    if (widget.onOpenCodes != null) ...[
                      const SizedBox(height: 16),
                      FilledButton(
                        key: const Key('accept-done'),
                        onPressed: widget.onOpenCodes,
                        child: const Text('Open codes'),
                      ),
                    ],
                  ],
                  _ when !tokenValid && state == SharingAcceptPhase.ready => [
                    Text(
                      key: const Key('accept-invalid'),
                      widget.pending == false
                          ? 'Open the original invite link again. This tab no longer holds it. If you already accepted, check your codes.'
                          : 'This invite link is incomplete or damaged. Ask the owner for a new one.',
                    ),
                  ],
                  SharingAcceptPhase.failed
                      when widget.consumeOnce && view.unconfirmed =>
                    [
                      Text(
                        "Could not confirm whether this invite was accepted. Check Codes first. If the shared accounts aren't there, reopen the original invite link to try again.",
                        key: const Key('accept-error'),
                        style: TextStyle(color: pal.ink),
                      ),
                    ],
                  SharingAcceptPhase.failed when widget.consumeOnce => [
                    Text(
                      view.error,
                      key: const Key('accept-error'),
                      style: TextStyle(color: pal.ink),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Open the original invite link again to try another acceptance. Check your codes first, since this attempt may already have worked.',
                    ),
                  ],
                  SharingAcceptPhase.failed => [
                    Text(
                      key: const Key('accept-error'),
                      view.error,
                      style: TextStyle(color: pal.ink),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      key: const Key('accept-retry'),
                      onPressed: accept,
                      child: const Text('Try again'),
                    ),
                  ],
                  _ => [
                    Text(
                      'Accepting adds the shared accounts to your codes list, read-only. The owner can stop sharing at any time.',
                      style: TextStyle(color: pal.ink),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      key: const Key('accept-confirm'),
                      onPressed: state == SharingAcceptPhase.accepting
                          ? null
                          : accept,
                      child: Text(
                        state == SharingAcceptPhase.accepting
                            ? 'Accepting…'
                            : 'Accept share',
                      ),
                    ),
                  ],
                },
              ],
            ),
          ),
        ),
      ),
    );
  }
}
