import 'otp_notice.dart';

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'offline_totp/code_format.dart';
import 'totp_read_contract.dart';

/// Fictional demo display, not used by the signed-in product.
/// The caller owns one store for this panel and changes scopeKey on account,
/// session, catalog or permission changes. No clipboard or automatic refresh.
class TotpPreviewPanel extends StatelessWidget {
  final TotpReadStore store;
  final String entryId;
  final Object scopeKey;
  const TotpPreviewPanel({
    super.key,
    required this.store,
    required this.entryId,
    required this.scopeKey,
  });
  @override
  Widget build(BuildContext context) => _TotpPreviewScope(
    key: ValueKey((store, entryId, scopeKey)),
    store: store,
    entryId: entryId,
  );
}

typedef _PreviewFrame = ({
  bool active,
  bool loading,
  String? error,
  GeneratedTotp? code,
  int remaining,
});

final _previewPresentation =
    NotifierProvider<_PreviewPresentation, _PreviewFrame>(
      _PreviewPresentation.new,
    );

final class _PreviewPresentation extends Notifier<_PreviewFrame> {
  @override
  _PreviewFrame build() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return (
      active: lifecycle == null || lifecycle == AppLifecycleState.resumed,
      loading: false,
      error: null,
      code: null,
      remaining: 0,
    );
  }

  void reset(bool active) => state = (
    active: active,
    loading: false,
    error: null,
    code: null,
    remaining: 0,
  );

  bool begin() {
    if (!state.active || state.loading) return false;
    state = (
      active: true,
      loading: true,
      error: null,
      code: null,
      remaining: 0,
    );
    return true;
  }

  void finish(TotpReadStore store, {String? error}) =>
      _sample(store, loading: false, error: error);

  void tick(TotpReadStore store) =>
      _sample(store, loading: state.loading, error: state.error);

  void _sample(TotpReadStore store, {required bool loading, String? error}) {
    if (!state.active) return;
    final remaining = store.remainingSeconds();
    final code = remaining > 0 ? store.visible() : null;
    final next = (
      active: true,
      loading: loading,
      error: error,
      code: code,
      remaining: code == null ? 0 : remaining,
    );
    if (next != state) state = next;
  }
}

class _TotpPreviewScope extends StatefulWidget {
  const _TotpPreviewScope({
    super.key,
    required this.store,
    required this.entryId,
  });
  final TotpReadStore store;
  final String entryId;

  @override
  State<_TotpPreviewScope> createState() => _TotpPreviewPanelState();
}

class _TotpPreviewPanelState extends State<_TotpPreviewScope>
    with WidgetsBindingObserver {
  final _providers = ProviderContainer();
  _PreviewPresentation get _view =>
      _providers.read(_previewPresentation.notifier);
  Timer? _timer;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.store.clear();
    _startTimer();
  }

  void _startTimer() {
    _timer?.cancel();
    if (_providers.read(_previewPresentation).active) {
      _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (mounted) _view.tick(widget.store);
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ++_generation;
    widget.store.clear();
    _view.reset(state == AppLifecycleState.resumed);
    _startTimer();
  }

  @override
  void dispose() {
    ++_generation;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.store.clear();
    _providers.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted || !_view.begin()) return;
    final generation = ++_generation, store = widget.store;
    String? error;
    try {
      await store.load(widget.entryId);
    } catch (_) {
      error = 'Could not load the fictional code. Try again.';
    } finally {
      if (mounted && generation == _generation) {
        _view.finish(store, error: error);
      }
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) => _build(ref.watch(_previewPresentation)),
    ),
  );

  Widget _build(_PreviewFrame view) {
    final (:active, :loading, :error, :code, :remaining) = view;
    final text = code?.value;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Generated code preview',
              style: TextStyle(
                fontFamily: 'BricolageGrotesque',
                fontSize: 22,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'Fictional data only. No account, seed or live service is connected.',
            ),
            const SizedBox(height: 24),
            Semantics(
              label: text == null
                  ? 'No fictional code displayed'
                  : 'Fictional generated code $text',
              excludeSemantics: true,
              child: Text(
                // Grouped like the real digits below it (#366).
                text == null
                    ? spacedCode('------')
                    : '${text.substring(0, text.length ~/ 2)} ${text.substring(text.length ~/ 2)}',
                key: const ValueKey('generated-code'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontFamily: 'Figtree',
                  fontFeatures: [FontFeature.tabularFigures()],
                  fontSize: 36,
                  letterSpacing: 3,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              text == null
                  ? (active
                        ? 'Load a fresh fictional code to preview its expiry.'
                        : 'Preview paused. Return and load a fresh code.')
                  : 'Expires in $remaining ${remaining == 1 ? 'second' : 'seconds'}',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            if (error != null)
              OtpNotice(message: error, dismiss: OtpNoticeDismiss.manual),
            FilledButton(
              onPressed: active && !loading ? _load : null,
              child: Text(loading ? 'Loading...' : 'Load fictional code'),
            ),
            const SizedBox(height: 10),
            const Text(
              'No copy action. Leaving or changing this view clears the code.',
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
