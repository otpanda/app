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

class _State extends State<NativeSessionPage> {
  bool busy = false;

  @override
  void initState() {
    super.initState();
    widget.controller.start();
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() => busy = true);
    try {
      await f();
    } finally {
      if (mounted) setState(() => busy = false);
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final c = widget.controller;
      if (c.protectedLogoutBlocking) {
        return Scaffold(
          appBar: AppBar(title: const Text('OTPanda')),
          body: Center(
            child: Text(_error(c.lastError) ?? 'Local cleanup is pending.'),
          ),
        );
      }
      if (c.phase == NativeSessionPhase.signedIn &&
          widget.signedInBuilder != null) {
        return widget.signedInBuilder!(context);
      }
      // A kept session with no connection, or one still starting with a saved
      // copy on this device, is still the regular screen: it shows the saved
      // copy and reconnects in the background.
      if (widget.signedInBuilder != null &&
          widget.hasLocalView != null &&
          (c.phase == NativeSessionPhase.offline ||
              (c.phase == NativeSessionPhase.unknown &&
                  widget.hasLocalView!()))) {
        return widget.signedInBuilder!(context);
      }
      final err = _error(c.lastError);
      final shared = widget.authBridge;
      if (shared != null &&
          (c.phase == NativeSessionPhase.signedOut ||
              c.phase == NativeSessionPhase.signInRequired)) {
        return Scaffold(
          appBar: AppBar(title: const Text('OTPanda')),
          body: AuthEntry(
            bridge: shared,
            status: _authStatus(shared.status),
            message: err ?? '',
            messageResetToken: c.errorVersion,
            busy: busy,
            showRemember: false,
            onPhoneSignIn: widget.onPhoneSignIn == null
                ? null
                : (_) => widget.onPhoneSignIn!(context),
            onLostAccess:
                shared is RecoveryBridge &&
                    (shared as RecoveryBridge).recoveryAvailable
                ? () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        appBar: AppBar(title: const Text('OTPanda')),
                        body: LostAccessPage(
                          bridge: shared as RecoveryBridge,
                          onExit: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                    ),
                  )
                : null,
            run: _run,
          ),
        );
      }
      final (title, body) = switch (c.phase) {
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
                    if (c.phase == NativeSessionPhase.signedOut ||
                        c.phase == NativeSessionPhase.signInRequired) ...[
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
                                : () => _run(c.signInWithGoogle),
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
                                  : () => _run(c.signInWithBrowser),
                              child: const Text('Sign in with browser'),
                            ),
                      ),
                    ],
                    if (c.phase == NativeSessionPhase.offline)
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const Key('native-retry'),
                          style: FilledButton.styleFrom(
                            backgroundColor: context.pal.brand,
                          ),
                          onPressed: busy ? null : () => _run(c.start),
                          child: const Text('Try again'),
                        ),
                      ),
                    if (c.phase == NativeSessionPhase.signedIn)
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton(
                          key: const Key('native-signout'),
                          onPressed: busy ? null : () => _run(c.signOut),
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
                        style: TextStyle(
                          color: context.pal.muted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
