import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../branding.dart';
import '../otp_notice.dart';
import '../app_theme.dart';
import '../theme_controller.dart';
import '../auth_entry.dart';
import '../browser_session_contract.dart';
import '../lost_access_page.dart';
import '../recovery_contract.dart';
import 'native_session.dart';

/// Native shell: renews at start, then shows sign-in, an honest signed-in
/// page, or the offline / sign-in-required states. Account data screens are
/// not native yet, so signed-in shows status and Sign out only.
class NativeApp extends StatelessWidget {
  const NativeApp({
    super.key,
    required this.controller,
    required this.googleAvailable,
    this.version = '',
    this.signedInBuilder,
    this.hasLocalView,
    this.authBridge,
    this.onPhoneSignIn,
    this.appWrapper,
    this.navigatorObservers = const [],
    this.themeController,
  });
  final ThemeController? themeController;
  final List<NavigatorObserver> navigatorObservers;
  final Widget Function(BuildContext, Widget)? appWrapper;
  final NativeSessionController controller;
  final bool googleAvailable;
  final String version;

  /// The shared sign-in screen's bridge. When set, signed-out phases show the
  /// same AuthEntry screen as web.
  final BrowserSessionBridge? authBridge;
  final void Function(BuildContext)? onPhoneSignIn;

  /// Replaces the status page when signed in (the shared account UI).
  final WidgetBuilder? signedInBuilder;

  /// True when this device holds a saved, unlocked copy of the account. The
  /// regular screen then runs from it while the connection is down or the
  /// session is still starting. Never changes phase, bearer or server
  /// authority.
  final bool Function()? hasLocalView;

  @override
  Widget build(BuildContext context) => ThemeScope(
    controller: themeController ?? appThemeController,
    builder: (context, light, dark, mode) => MaterialApp(
      title: 'OTPanda',
      navigatorObservers: navigatorObservers,
      debugShowCheckedModeBanner: false,
      theme: light,
      darkTheme: dark,
      themeMode: mode,
      builder: (context, child) => appWrapper?.call(context, child!) ?? child!,
      home: NativeSessionPage(
        controller: controller,
        googleAvailable: googleAvailable,
        version: version,
        signedInBuilder: signedInBuilder,
        hasLocalView: hasLocalView,
        authBridge: authBridge,
        onPhoneSignIn: onPhoneSignIn,
      ),
    ),
  );
}

class NativeSessionPage extends StatefulWidget {
  const NativeSessionPage({
    super.key,
    required this.controller,
    required this.googleAvailable,
    this.version = '',
    this.signedInBuilder,
    this.hasLocalView,
    this.authBridge,
    this.onPhoneSignIn,
  });
  final NativeSessionController controller;
  final bool googleAvailable;
  final String version;
  final WidgetBuilder? signedInBuilder;

  /// True when this device holds a saved, unlocked copy of the account. The
  /// regular screen then runs from it while the connection is down or the
  /// session is still starting. Never changes phase, bearer or server
  /// authority.
  final bool Function()? hasLocalView;
  final BrowserSessionBridge? authBridge;
  final void Function(BuildContext)? onPhoneSignIn;
  @override
  State<NativeSessionPage> createState() => _State();
}

typedef _NativeSessionView = ({
  NativeSessionPhase phase,
  bool protectedLogoutBlocking,
  bool showWorkspace,
  String? error,
  int errorVersion,
  String? authStatus,
  bool canRecover,
});

final _nativeSessionRead = Provider<_NativeSessionView Function()>(
  (ref) => throw StateError('Native session page scope required'),
  dependencies: const [],
);
final _nativeSessionView = Provider<_NativeSessionView>(
  (ref) => ref.watch(_nativeSessionRead)(),
  dependencies: [_nativeSessionRead],
);
final _nativeSessionBusy = NotifierProvider<_NativeSessionBusy, bool>(
  _NativeSessionBusy.new,
);

final class _NativeSessionBusy extends Notifier<bool> {
  @override
  bool build() => false;

  bool begin() {
    if (state) return false;
    state = true;
    return true;
  }

  void finish() => state = false;
}

class _State extends State<NativeSessionPage> {
  late ProviderContainer _providers;

  ProviderContainer _newScope() => ProviderContainer(
    overrides: [_nativeSessionRead.overrideWithValue(_readView)],
  );

  _NativeSessionView _readView() {
    final c = widget.controller;
    final phase = c.phase;
    final shared = widget.authBridge;
    final canEnter =
        phase == NativeSessionPhase.signedOut ||
        phase == NativeSessionPhase.signInRequired;
    final blocked = c.protectedLogoutBlocking;
    return (
      phase: phase,
      protectedLogoutBlocking: blocked,
      showWorkspace:
          !blocked &&
          widget.signedInBuilder != null &&
          (phase == NativeSessionPhase.signedIn ||
              (widget.hasLocalView != null &&
                  (phase == NativeSessionPhase.offline ||
                      (phase == NativeSessionPhase.unknown &&
                          widget.hasLocalView!())))),
      error: _error(c.lastError),
      errorVersion: c.errorVersion,
      authStatus: !blocked && canEnter && shared != null
          ? _authStatus(shared.status)
          : null,
      canRecover:
          !blocked &&
          canEnter &&
          shared is RecoveryBridge &&
          (shared as RecoveryBridge).recoveryAvailable,
    );
  }

  @override
  void initState() {
    super.initState();
    _providers = _newScope();
    widget.controller.addListener(_controllerChanged);
    unawaited(widget.controller.start());
  }

  void _controllerChanged() {
    if (!mounted) return;
    _providers.invalidate(_nativeSessionView);
    setState(() {});
  }

  @override
  void didUpdateWidget(NativeSessionPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerChanged = !identical(
      oldWidget.controller,
      widget.controller,
    );
    if (controllerChanged) {
      oldWidget.controller.removeListener(_controllerChanged);
      widget.controller.addListener(_controllerChanged);
    }
    if (controllerChanged ||
        !identical(oldWidget.authBridge, widget.authBridge)) {
      _providers.dispose();
      _providers = _newScope();
      if (controllerChanged) unawaited(widget.controller.start());
    } else {
      _providers.invalidate(_nativeSessionView);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_controllerChanged);
    _providers.dispose();
    super.dispose();
  }

  Future<void> _run(
    ProviderContainer scope,
    int identity,
    NativeSessionPhase phase,
    Future<void> Function() f,
  ) async {
    if (!mounted ||
        !identical(scope, _providers) ||
        identity != widget.controller.identityEpoch ||
        phase != widget.controller.phase) {
      return;
    }
    final operation = scope.read(_nativeSessionBusy.notifier);
    if (!operation.begin()) return;
    setState(() {});
    try {
      await f();
    } finally {
      if (mounted && identical(scope, _providers)) {
        operation.finish();
        setState(() {});
      }
    }
  }

  // Only the signup stages change the shared screen; everything else is the
  // plain welcome screen.
  String _authStatus(String s) =>
      const {
        'email-code',
        'code-invalid',
        'signup-ready',
        'google-link',
        'extra-verification',
      }.contains(s)
      ? s
      : 'sign-in-required';

  String? _error(String? k) => switch (k) {
    'signup_existing' =>
      'An account already uses this email. Sign in with your passkey instead.',
    'signup_unconfirmed' => 'Sign-up did not finish. If your account was created, sign in with your passkey.',
    'protection_passkey_failed' => 'The passkey could not verify this sign-in. Try again or use another signed-in device.',
    'passkey_failed' => 'The passkey could not be created. Try again.',
    null => null,
    'cancelled' => null,
    'rate_limited' => 'Too many attempts. Try again in a minute.',
    'unavailable' => 'OTPanda could not be reached. Try again later.',
    'network' => 'No connection. Check your network and try again.',
    'logout_cleanup_pending' => 'Signed out. Local cleanup is still pending.',
    'logout_journal_unavailable' =>
      'Could not check the saved sign-out. Reopen the app to retry.',
    'busy' => null,
    'continue_required' => null,
    'verification_required' => null,
    'google_provider_failed' =>
      'Google sign-in did not complete. Try again or sign in with a passkey.',
    'google_link_unconfirmed' =>
      'Google may now be connected. Sign in with your passkey.',
    'platform_unsupported' => 'Signing in is not available in the OTPanda desktop app yet. Use the web app or the Android app.',
    'browser_required' => 'This account needs sign-in in the browser.',
    _ => 'Sign-in did not complete. Try again.',
  };

  @override
  Widget build(BuildContext context) {
    // External workspace proof can change without a controller notification,
    // for example after local lock/unlock. Sample it from the current frame.
    _providers.invalidate(_nativeSessionView);
    final scope = _providers;
    final view = scope.read(_nativeSessionView);
    final busy = scope.read(_nativeSessionBusy);
    final c = widget.controller;
    final identity = c.identityEpoch;
    bool current() =>
        mounted &&
        identical(scope, _providers) &&
        c.identityEpoch == identity &&
        c.phase == view.phase &&
        !c.protectedLogoutBlocking;
    Future<void> run(Future<void> Function() f) async {
      if (current()) await _run(scope, identity, view.phase, f);
    }

    if (view.protectedLogoutBlocking) {
      return Scaffold(
        appBar: AppBar(title: const Text('OTPanda')),
        body: Center(child: Text(view.error ?? 'Local cleanup is pending.')),
      );
    }
    if (view.showWorkspace) return widget.signedInBuilder!(context);
    final err = view.error;
    final shared = widget.authBridge;
    final status = view.authStatus;
    if (shared != null && status != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('OTPanda')),
        body: AuthEntry(
          bridge: shared,
          status: status,
          message: err ?? '',
          messageResetToken: view.errorVersion,
          busy: busy,
          showRemember: false,
          onPhoneSignIn: widget.onPhoneSignIn == null
              ? null
              : (_) {
                  if (current()) widget.onPhoneSignIn?.call(context);
                },
          onLostAccess: view.canRecover
              ? () {
                  if (!current()) return;
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        appBar: AppBar(title: const Text('OTPanda')),
                        body: LostAccessPage(
                          bridge: shared as RecoveryBridge,
                          onExit: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                    ),
                  );
                }
              : null,
          run: run,
        ),
      );
    }
    final (title, body) = switch (view.phase) {
      NativeSessionPhase.unknown => ('OTPanda', 'Checking your session...'),
      NativeSessionPhase.signedIn => (
        'You are signed in',
        'Your account screens are not on this device yet. Open OTPanda in the browser for them.',
      ),
      NativeSessionPhase.signInRequired => (
        'Sign in again',
        'This device could not renew its session. Sign in to continue.',
      ),
      NativeSessionPhase.offline => (
        'Cannot reach OTPanda',
        'Your session is kept on this device. Try again when you are online.',
      ),
      NativeSessionPhase.signedOut => (
        'Sign in to OTPanda',
        'Use your Google account or sign in with the browser.',
      ),
    };
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Image.memory(
                    ottyImage,
                    width: 72,
                    height: 72,
                    semanticLabel: 'OTPanda mascot',
                  ),
                  const SizedBox(height: 20),
                  Text(
                    title,
                    style: TextStyle(
                      color: context.pal.ink,
                      fontFamily: 'BricolageGrotesque',
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    body,
                    style: TextStyle(
                      color: context.pal.muted,
                      fontSize: 15,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 20),
                  if (view.phase == NativeSessionPhase.signedOut ||
                      view.phase == NativeSessionPhase.signInRequired) ...[
                    if (widget.googleAvailable)
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const Key('native-google'),
                          style: FilledButton.styleFrom(
                            backgroundColor: context.pal.brand,
                          ),
                          onPressed: busy
                              ? null
                              : () => run(c.signInWithGoogle),
                          child: const Text('Continue with Google'),
                        ),
                      ),
                    if (widget.googleAvailable) const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child:
                          (widget.googleAvailable
                          ? OutlinedButton.new
                          : FilledButton.new)(
                            key: const Key('native-browser'),
                            onPressed: busy
                                ? null
                                : () => run(c.signInWithBrowser),
                            child: const Text('Sign in with browser'),
                          ),
                    ),
                  ],
                  if (view.phase == NativeSessionPhase.offline)
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        key: const Key('native-retry'),
                        style: FilledButton.styleFrom(
                          backgroundColor: context.pal.brand,
                        ),
                        onPressed: busy ? null : () => run(c.start),
                        child: const Text('Try again'),
                      ),
                    ),
                  if (view.phase == NativeSessionPhase.signedIn)
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton(
                        key: const Key('native-signout'),
                        onPressed: busy ? null : () => run(c.signOut),
                        child: const Text('Sign out'),
                      ),
                    ),
                  if (err != null) ...[
                    const SizedBox(height: 12),
                    // The controller owns lastError and clears it on the
                    // next attempt, so the notice has no close button.
                    OtpNotice(
                      key: const Key('native-error'),
                      message: err,
                      dismiss: OtpNoticeDismiss.persistent,
                    ),
                  ],
                  if (widget.version.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    Text(
                      'Version ${widget.version}',
                      style: TextStyle(color: context.pal.muted, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
