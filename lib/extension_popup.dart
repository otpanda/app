import 'otp_notice.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';

import 'browser_session_contract.dart';
import 'session_contract.dart';
import 'extension_autofill.dart';
import 'extension_popup_presentation.dart';
import 'codes/time_presentation.dart';

/// Marker for the browser-extension popup bridge. Only that bridge says true.
/// The popup reads the two routes an extension session is allowed
/// (entries, active-codes) and offers nothing else: no add, edit, sources,
/// settings or account screens, and no sign-up or provider choices.
abstract interface class ExtensionPopupBridge {
  bool get extensionPopup;
}

bool isExtensionPopup(Object bridge) =>
    bridge is ExtensionPopupBridge && bridge.extensionPopup;

class ExtensionPopupView extends StatelessWidget {
  final BrowserSessionBridge bridge;
  final int Function()? clock;
  const ExtensionPopupView({super.key, required this.bridge, this.clock});

  @override
  Widget build(BuildContext context) =>
      _ExtensionPopup(key: ObjectKey(bridge), bridge: bridge, clock: clock);
}

class _ExtensionPopup extends StatefulWidget {
  final BrowserSessionBridge bridge;
  final int Function()? clock;
  const _ExtensionPopup({super.key, required this.bridge, this.clock});
  @override
  State<_ExtensionPopup> createState() => _ExtensionPopupState();
}

class _ExtensionPopupState extends State<_ExtensionPopup> {
  final _providers = ProviderContainer();
  ExtensionPopupPresentation get _view =>
      _providers.read(extensionPopupPresentation.notifier);
  ExtensionPopupViewState get _state =>
      _providers.read(extensionPopupPresentation);
  Timer? ticker, spacing, metaTimer, _copyTimer;
  bool entriesDirty = true;
  int lastEntries = 0, lastUnknownFetch = -100000;
  Set<String> unresolved = {};
  int nextRead = 0;
  bool pendingRead = false;
  void Function()? unsubscribe;
  int readEpoch = 0, _identityEpoch = 0, _copyEpoch = 0;

  BrowserSessionBridge get bridge => widget.bridge;
  int now() => widget.clock?.call() ?? DateTime.now().millisecondsSinceEpoch;
  bool get signedIn => bridge.status == 'restored';

  @override
  void initState() {
    super.initState();
    () async {
      try {
        await bridge.ready;
      } catch (_) {}
      if (!mounted) return;
      _view.ready();
      if (signedIn) {
        refresh();
        listen();
      }
    }();
    // Only the visible clock. Data is fetched on open and on every live hint,
    // never on a timer.
    ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (!signedIn && (_state.loaded || _state.loading)) resetSessionView();
      _providers.read(codesDisplayPulse.notifier).tick();
    });
  }

  void listen() {
    if (unsubscribe != null || bridge is! RealtimeBridge) return;
    _view.connectionLost(true);
    final scope = _identityEpoch;
    unsubscribe = (bridge as RealtimeBridge).realtimeSubscribe((reason) {
      if (mounted && scope == _identityEpoch) onHint(reason);
    });
  }

  void stopListening() {
    unsubscribe?.call();
    unsubscribe = null;
    spacing?.cancel();
    metaTimer?.cancel();
    metaTimer = spacing = null;
    pendingRead = false;
  }

  void onHint(String reason) {
    if (!mounted) return;
    if (reason == 'identity-lost') {
      resetSessionView();
      return;
    }
    if (reason == 'connection-lost' || reason == 'connection-restored') {
      _view.connectionLost(reason == 'connection-lost');
      return;
    }
    if (reason == 'connect' || reason == 'changed') {
      entriesDirty = true;
      if (reason == 'connect') lastEntries = 0;
      requestRefresh();
    }
  }

  /// One refresh in flight, one trailing refresh, at least 1s between batches.
  void requestRefresh() {
    if (!signedIn) return;
    pendingRead = true;
    drain();
  }

  void drain() {
    if (!pendingRead || !mounted || !signedIn || _state.loading) return;
    final wait = nextRead - now();
    if (wait > 0) {
      spacing ??= Timer(Duration(milliseconds: wait), () {
        spacing = null;
        drain();
      });
      return;
    }
    pendingRead = false;
    refresh().then((_) => drain());
  }

  @override
  void dispose() {
    ++readEpoch;
    ++_identityEpoch;
    stopListening();
    ticker?.cancel();
    _copyTimer?.cancel();
    _providers.dispose();
    super.dispose();
  }

  Future<void> signIn() async {
    if (!mounted || signedIn || _state.busy) return;
    resetSessionView();
    final scope = _identityEpoch;
    bool current() => mounted && scope == _identityEpoch;
    _view.busy(true);
    try {
      await bridge.start('extension');
    } catch (_) {
      if (current()) {
        _view.busy(false);
        _view.say('Sign-in did not finish. Try again.');
      }
      return;
    }
    if (!current()) return;
    _view.busy(false);
    await refresh();
    if (current() && signedIn) listen();
  }

  // Every explicit sign-in is a new view generation, even if the worker
  // revoked the old session without the popup's Sign out action.
  void resetSessionView() {
    ++readEpoch;
    ++_identityEpoch;
    ++_copyEpoch;
    _copyTimer?.cancel();
    _copyTimer = null;
    entriesDirty = true;
    lastEntries = 0;
    lastUnknownFetch = -100000;
    unresolved = {};
    nextRead = 0;
    stopListening();
    _view.reset();
  }

  void signOut() {
    if (!mounted || !signedIn) return;
    resetSessionView();
    bridge.logout();
    if (bridge is RealtimeBridge) {
      final scope = _identityEpoch;
      unsubscribe = (bridge as RealtimeBridge).realtimeSubscribe((reason) {
        if (!mounted || scope != _identityEpoch) return;
        if (reason != 'logout-failed' && reason != 'logout-complete') return;
        stopListening();
        if (reason == 'logout-failed') {
          _view.say(
            'Sign out did not complete on this device. Close the extension and try again.',
          );
        }
      });
    }
    _providers.read(codesDisplayPulse.notifier).tick();
  }

  /// Codes lead on every refresh. Entries (names) are fetched on open/connect,
  /// at most once per 30s after a hint, and at once (still coalesced) when a
  /// code names an entry we do not know. The domains route is never read.
  Future<void> refresh() async {
    if (!mounted || _state.loading || !signedIn) return;
    final epoch = ++readEpoch;
    bool current() => mounted && epoch == readEpoch && signedIn;
    _view.loading(true);
    nextRead = now() + 2000;
    try {
      final c = await bridge.read('/v1/manage/active-codes');
      if (!current()) return;
      if (c.status != 200) throw ClientFailure(c.status, c.retryAfterSeconds);
      final cb = jsonDecode(c.body);
      final raw = [
        for (final j in (cb['records'] as List).cast<Map<String, dynamic>>())
          ReceivedCode.fromJson(j),
      ];
      var es = _state.entries;
      final known = es.map((x) => x.id).toSet();
      // A code for an entry we do not know may fetch names once per 10s, and
      // the same unresolved ids never trigger another fetch until entries
      // change (a revoked or deleted entry must not cost 2 reads per hint).
      final unknownIds = {
        for (final x in raw)
          if (!known.contains(x.entryId)) x.entryId,
      };
      final fresh = unknownIds.difference(unresolved).isNotEmpty;
      final unknown = fresh && now() - lastUnknownFetch >= 10000;
      final due = entriesDirty && now() - lastEntries >= 30000;
      if (!_state.loaded || unknown || due) {
        if (unknown) lastUnknownFetch = now();
        final e = await bridge.read('/v1/manage/entries');
        if (!current()) return;
        if (e.status != 200) throw ClientFailure(e.status, e.retryAfterSeconds);
        final eb = jsonDecode(e.body);
        es = [
          for (final j in (eb['entries'] as List).cast<Map<String, dynamic>>())
            ManagedEntry.fromJson(j),
        ];
        lastEntries = now();
        entriesDirty = false;
        unresolved = {
          for (final x in raw)
            if (!es.any((e) => e.id == x.entryId)) x.entryId,
        };
      } else if (entriesDirty || fresh) {
        // Inside a window: one trailing refresh. A new unknown id is waiting on the
        // 10s unknown-entry limit, so its metadata is scheduled at 10s remaining
        // (not 30s) and the new code is not hidden for long.
        final waits = [
          if (fresh) 10000 - (now() - lastUnknownFetch),
          if (entriesDirty) 30000 - (now() - lastEntries),
        ];
        final wait = waits.reduce((x, y) => x < y ? x : y);
        metaTimer ??= Timer(Duration(milliseconds: wait < 0 ? 0 : wait), () {
          metaTimer = null;
          requestRefresh();
        });
      }
      final ids = es.map((x) => x.id).toSet();
      final cs = raw.where((x) => ids.contains(x.entryId)).toList()
        ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
      if (!current()) return;
      _view.rows(es, cs);
    } catch (error) {
      if (!current()) return;
      final status = error is ClientFailure ? error.status : 0;
      final after = error is ClientFailure ? error.retryAfterSeconds : null;
      if (status == 429) {
        nextRead = now() + ((after ?? 60).clamp(1, 3600)) * 1000;
      }
      if (status == 503 || status == 0) nextRead = now() + 10000;
      _view.say(signedIn ? 'Could not load your codes. Retrying shortly.' : '');
    } finally {
      if (mounted && epoch == readEpoch) _view.loading(false);
    }
  }

  Future<void> copy(ReceivedCode code) async {
    if (!mounted ||
        !signedIn ||
        !code.active(now()) ||
        !_state.codes.contains(code)) {
      return;
    }
    final scope = _identityEpoch, attempt = ++_copyEpoch;
    bool current() =>
        mounted && scope == _identityEpoch && attempt == _copyEpoch && signedIn;
    await Clipboard.setData(ClipboardData(text: code.value));
    if (!current()) return;
    _view.rowCopied(code.entryId);
    _copyTimer?.cancel();
    _copyTimer = Timer(const Duration(seconds: 2), () {
      _copyTimer = null;
      if (mounted && scope == _identityEpoch && signedIn) _view.rowCopied('');
    });
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) {
        final view = ref.watch(extensionPopupPresentation);
        // Session status may stay equal on a pulse while row time advances.
        ref.watch(codesDisplayPulse);
        final signedIn = ref.watch(extensionPopupSignedIn(bridge));
        final rows = signedIn && !view.booting
            ? ref.watch(extensionPopupRows(now()))
            : const <ExtensionPopupRow>[];
        return _build(context, view, signedIn, rows);
      },
    ),
  );

  Widget _build(
    BuildContext context,
    ExtensionPopupViewState view,
    bool signedIn,
    List<ExtensionPopupRow> active,
  ) {
    final (
      :booting,
      :busy,
      :message,
      :liveLost,
      :loaded,
      :copiedFor,
      loading: _,
      entries: _,
      codes: _,
    ) = view;
    final title = Text(
      'OTPanda',
      style: TextStyle(
        fontFamily: 'BricolageGrotesque',
        fontWeight: FontWeight.w800,
        color: context.pal.ink,
      ),
    );
    if (booting) {
      return Scaffold(
        appBar: AppBar(title: title),
        body: const Center(child: Text('Loading...')),
      );
    }
    if (!signedIn) {
      return Scaffold(
        appBar: AppBar(title: title),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Sign in with your OTPanda account',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: 'BricolageGrotesque',
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: context.pal.ink,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'A browser window opens on OTPanda to confirm this '
                'extension. Your codes then appear here.',
                textAlign: TextAlign.center,
                style: TextStyle(color: context.pal.muted),
              ),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: busy ? null : signIn,
                child: Text(busy ? 'Waiting for sign-in...' : 'Sign in'),
              ),
              if (message.isNotEmpty) ...[
                const SizedBox(height: 16),
                OtpNotice(message: message, dismiss: OtpNoticeDismiss.manual),
              ],
            ],
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: title,
        actions: [
          if (extensionAutofillAvailable)
            TextButton(
              onPressed: () => showExtensionAutofill(context),
              child: const Text('Autofill'),
            ),
          TextButton(onPressed: signOut, child: const Text('Sign out')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (liveLost && bridge is RealtimeBridge)
            Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text(
                'Live updates paused. Reconnecting...',
                style: TextStyle(color: context.pal.muted),
              ),
            ),
          if (message.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: OtpNotice(
                message: message,
                dismiss: OtpNoticeDismiss.manual,
              ),
            ),
          if (!loaded && message.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('Loading your codes...')),
            ),
          if (loaded && active.isEmpty)
            Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No codes right now. A new code appears here as soon as it '
                'arrives.',
                textAlign: TextAlign.center,
                style: TextStyle(color: context.pal.muted),
              ),
            ),
          for (final row in active)
            Card(
              child: ListTile(
                title: Text(row.service),
                subtitle: Text(
                  '${row.account}\n'
                  '${_left(row.remaining)} left',
                ),
                isThreeLine: true,
                trailing: TextButton(
                  onPressed: () => copy(row.code),
                  child: Text(
                    copiedFor == row.code.entryId ? 'Copied' : row.code.value,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

String _left(int ms) {
  final s = (ms / 1000).ceil();
  return s >= 60
      ? '${s ~/ 60}m ${(s % 60).toString().padLeft(2, '0')}s'
      : '${s}s';
}
