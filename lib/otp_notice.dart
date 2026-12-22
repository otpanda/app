import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_security/modal_draft.dart';
import 'app_theme.dart';
import 'otp_error_message.dart';

import 'package:material_ui/material_ui.dart';

enum OtpNoticeSeverity { error, warning, info, success }

/// How a notice goes away. Errors and warnings default to [manual].
sealed class OtpNoticeDismiss {
  const OtpNoticeDismiss();
  static const OtpNoticeDismiss manual = _Manual();
  static const OtpNoticeDismiss persistent = _Persistent();
  const factory OtpNoticeDismiss.autoAfter(Duration duration) = _Auto;
}

class _Manual extends OtpNoticeDismiss {
  const _Manual();
}

class _Persistent extends OtpNoticeDismiss {
  const _Persistent();
}

class _Auto extends OtpNoticeDismiss {
  const _Auto(this.duration);
  final Duration duration;
}

/// Errors and warnings never vanish on their own: an auto-dismiss request
/// for them becomes [OtpNoticeDismiss.manual].
OtpNoticeDismiss resolveDismiss(
  OtpNoticeSeverity severity,
  OtpNoticeDismiss? requested,
) {
  final mode = requested ?? defaultDismissFor(severity);
  final sticky =
      severity == OtpNoticeSeverity.error ||
      severity == OtpNoticeSeverity.warning;
  return sticky && mode is _Auto ? OtpNoticeDismiss.manual : mode;
}

OtpNoticeDismiss defaultDismissFor(OtpNoticeSeverity severity) =>
    switch (severity) {
      OtpNoticeSeverity.error ||
      OtpNoticeSeverity.warning => OtpNoticeDismiss.manual,
      OtpNoticeSeverity.info || OtpNoticeSeverity.success =>
        const OtpNoticeDismiss.autoAfter(Duration(seconds: 4)),
    };

/// One notice. Inline: build it in a page area. Floating: pass it to
/// [OtpNotices.show].
class OtpNotice extends StatefulWidget {
  const OtpNotice({
    super.key,
    required this.message,
    this.severity = OtpNoticeSeverity.error,
    this.title,
    this.detail,
    this.dismiss,
    this.onDismiss,
    this.actionLabel,
    this.onAction,
    this.resetToken,
  });

  factory OtpNotice.fromError(
    Object error, {
    Key? key,
    String fallback = 'Could not complete that request. Try again.',
    OtpNoticeDismiss? dismiss,
    VoidCallback? onDismiss,
  }) {
    final mapped = OtpErrorMessage.fromError(error, fallback: fallback);
    return OtpNotice(
      key: key,
      message: mapped.message,
      detail: mapped.detail,
      dismiss: dismiss,
      onDismiss: onDismiss,
    );
  }

  final String message;
  final OtpNoticeSeverity severity;
  final String? title;
  final String? detail;

  /// Identifies the attempt this message belongs to. A new token un-hides the
  /// notice even when the message text is unchanged, which is how a dismissed
  /// error reappears when a retry fails the same way without a frame in
  /// between (the message never visibly leaves the tree).
  final Object? resetToken;
  final OtpNoticeDismiss? dismiss;
  final VoidCallback? onDismiss;
  final String? actionLabel;
  final VoidCallback? onAction;

  OtpNoticeDismiss get effectiveDismiss =>
      dismiss ?? defaultDismissFor(severity);

  /// Every notice has a close button unless it is marked persistent (a live
  /// status that clears itself or blocks the page). Without an owner
  /// [onDismiss], the button hides the notice until its message changes.
  bool get _showClose => effectiveDismiss is! _Persistent;

  static IconData iconFor(OtpNoticeSeverity s) => switch (s) {
    OtpNoticeSeverity.error => Icons.error_outline,
    OtpNoticeSeverity.warning => Icons.warning_amber_outlined,
    OtpNoticeSeverity.info => Icons.info_outline,
    OtpNoticeSeverity.success => Icons.check_circle_outline,
  };

  static String labelFor(OtpNoticeSeverity s) => switch (s) {
    OtpNoticeSeverity.error => 'Error',
    OtpNoticeSeverity.warning => 'Warning',
    OtpNoticeSeverity.info => 'Notice',
    OtpNoticeSeverity.success => 'Done',
  };

  @override
  State<OtpNotice> createState() => _OtpNoticeState();
}

class _OtpNoticeState extends State<OtpNotice> {
  // Per-notice view state. Rotating the provider discards a dismissal when a
  // different attempt or message replaces the notice at the same widget key.
  var _dismissed = modalDraft(false);

  @override
  void didUpdateWidget(OtpNotice old) {
    super.didUpdateWidget(old);
    if (old.message != widget.message ||
        old.severity != widget.severity ||
        old.resetToken != widget.resetToken) {
      _dismissed = modalDraft(false);
    }
  }

  void _close(WidgetRef ref) {
    final owner = widget.onDismiss;
    if (owner != null) {
      owner();
    } else {
      ref.read(_dismissed.notifier).update(true);
    }
  }

  @override
  Widget build(BuildContext context) => ProviderScope(
    child: Consumer(
      builder: (context, ref, _) {
        if (ref.watch(_dismissed)) return const SizedBox.shrink();
        return _visible(context, () => _close(ref));
      },
    ),
  );

  Widget _visible(BuildContext context, VoidCallback close) {
    final w = widget;
    final scheme = Theme.of(context).colorScheme;
    final (bg, fg) = switch (w.severity) {
      OtpNoticeSeverity.error => (
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
      // Amber, not the theme's tertiary: warnings are amber, errors red.
      OtpNoticeSeverity.warning => (context.pal.notice, context.pal.noticeInk),
      OtpNoticeSeverity.info => (
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
      ),
      OtpNoticeSeverity.success => (
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
      ),
    };
    final style = TextStyle(color: fg);
    final firstLine = w._showClose ? 40.0 : 24.0;
    return Semantics(
      liveRegion: true,
      container: true,
      label: OtpNotice.labelFor(w.severity),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            12,
            w._showClose ? 4 : 8,
            w._showClose ? 3 : 12,
            w._showClose ? 4 : 8,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // The icon and the first text line share one row height so a
              // single-line notice is centered in the box, with or without a
              // close button; longer text keeps the icon on the first line.
              Padding(
                padding: const EdgeInsets.only(right: 10),
                child: SizedBox(
                  height: firstLine,
                  child: Center(
                    child: Icon(
                      OtpNotice.iconFor(w.severity),
                      color: fg,
                      size: 22,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (w.title != null)
                      ConstrainedBox(
                        constraints: BoxConstraints(minHeight: firstLine),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            w.title!,
                            style: style.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight: w.title == null ? firstLine : 0,
                      ),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: SelectableText(w.message, style: style),
                      ),
                    ),
                    if (w.detail != null)
                      Theme(
                        data: Theme.of(context)
                            .copyWith(dividerColor: Colors.transparent),
                        child: ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          dense: true,
                          iconColor: fg,
                          collapsedIconColor: fg,
                          title: Text('Details', style: style),
                          children: [
                            Align(
                              alignment: Alignment.centerLeft,
                              child: SelectableText(w.detail!, style: style),
                            ),
                          ],
                        ),
                      ),
                    if (w.actionLabel != null)
                      // A null onAction renders disabled, not hidden: the
                      // action stays visible while it cannot be used (for
                      // example while the read it triggers is in flight).
                      TextButton(
                        onPressed: w.onAction,
                        style: TextButton.styleFrom(foregroundColor: fg),
                        child: Text(w.actionLabel!),
                      ),
                  ],
                ),
              ),
              if (w._showClose)
                // The close X mirrors the left icon's placement, not its
                // size: same 40px first-line box, centred, with symmetric
                // insets, but smaller ink - the owner rejected 18px ink as
                // way too big, so the X draws at the font's own proportion
                // for the close glyph at the left icon's 22px (~58% em =
                // 12.8px), with the stroke width that size carries (22/12).
                // It is drawn, not the font glyph, because the glyph's
                // metrics made it ride high and misaligned in the first
                // place (#387).
                Tooltip(
                  message: 'Dismiss',
                  child: Semantics(
                    button: true,
                    label: 'Dismiss',
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: close,
                      child: SizedBox(
                        width: firstLine,
                        height: firstLine,
                        child: Center(
                          child: CustomPaint(
                            size: const Size.square(11),
                            painter: _NoticeClosePainter(color: fg),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Floating notices through the built-in SnackBar. Same [id] replaces the
/// notice instead of stacking; the messenger queues the rest.
class OtpNotices {
  const OtpNotices._(this._messenger);
  final ScaffoldMessengerState _messenger;

  static OtpNotices of(BuildContext context) =>
      OtpNotices._(ScaffoldMessenger.of(context));

  static final Map<ScaffoldMessengerState, String> _currentIds = {};

  void show(
    String message, {
    OtpNoticeSeverity severity = OtpNoticeSeverity.error,
    String? title,
    String? detail,
    OtpNoticeDismiss? dismiss,
    String? actionLabel,
    VoidCallback? onAction,
    String? id,
  }) {
    final mode = resolveDismiss(severity, dismiss);
    if (id != null && _currentIds[_messenger] == id) {
      _messenger.removeCurrentSnackBar();
    }
    if (id != null) _currentIds[_messenger] = id;
    final duration = switch (mode) {
      _Auto(:final duration) => duration,
      // Manual and persistent notices stay until hidden (the SnackBar needs a
      // finite duration, so use a day).
      _ => const Duration(days: 1),
    };
    _messenger.showSnackBar(
      SnackBar(
        padding: EdgeInsets.zero,
        backgroundColor: Colors.transparent,
        elevation: 0,
        behavior: SnackBarBehavior.floating,
        duration: duration,
        persist: false,
        content: Builder(
          builder: (context) => OtpNotice(
            message: message,
            severity: severity,
            title: title,
            detail: detail,
            dismiss: mode,
            actionLabel: actionLabel,
            onAction: onAction,
            onDismiss: mode is _Persistent
                ? null
                : () => _messenger.hideCurrentSnackBar(),
          ),
        ),
      ),
    );
  }
}

/// Draws the notice's close X deliberately smaller than the left severity
/// icon: the owner rejected 18px ink as way too big and 12.8px as still too
/// big, so the X draws at 11px. The stroke stays at Material's 2px-on-24-grid
/// width for the icon's 22px (~1.83px) - the thickness was never the problem,
/// only the size. Drawing it keeps it centred in its box instead of riding
/// high as the font glyph did (#387).
class _NoticeClosePainter extends CustomPainter {
  const _NoticeClosePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.83;
    canvas.drawLine(Offset.zero, Offset(size.width, size.height), paint);
    canvas.drawLine(Offset(0, size.height), Offset(size.width, 0), paint);
  }

  @override
  bool shouldRepaint(_NoticeClosePainter old) => old.color != color;
}
