import 'package:material_ui/material_ui.dart';

/// Sent by a page that wants the current drag to be its own (for example the
/// account list revealing its filters first). The host then ignores that drag.
class PullReloadVeto extends Notification {
  const PullReloadVeto();
}

/// App-wide pull-down reload for touch browsers.
///
/// Wraps the whole app, so every full page gets the same gesture: a downward
/// drag that starts with the page scrolled to the top. The indicator comes
/// out from the top edge of the screen and travels well below the app bar. Dialogs and
/// sheets never trigger it. This widget only reports the gesture through
/// [onReload]; with a null [onReload] or on desktop it adds nothing.
class PullReloadHost extends StatefulWidget {
  const PullReloadHost({
    super.key,
    required this.onReload,
    required this.child,
  });

  final Future<void> Function()? onReload;
  final Widget child;

  /// Overscroll distance (logical pixels) that arms the reload.
  static const distance = 90.0;

  /// How far the indicator travels down from its start, in logical pixels.
  /// Long enough to clear the app bar and sit over the page content, like
  /// the native Firefox reloader.
  static const travel = 150.0;

  /// Touch platforms only. Desktop browsers have no pull gesture.
  static bool isMobile(BuildContext context) =>
      switch (Theme.of(context).platform) {
        TargetPlatform.android ||
        TargetPlatform.iOS ||
        TargetPlatform.fuchsia => true,
        _ => false,
      };

  @override
  State<PullReloadHost> createState() => _PullReloadHostState();
}

class _PullReloadHostState extends State<PullReloadHost> {
  double pulled = 0;
  bool armedStart = false, vetoed = false, reloading = false;

  void setPulled(double v) {
    if (v != pulled) setState(() => pulled = v);
  }

  bool onNotification(ScrollNotification n) {
    if (reloading ||
        n.depth != 0 ||
        n.metrics.axis != Axis.vertical ||
        (n.context != null && ModalRoute.of(n.context!) is! PageRoute)) {
      return false;
    }
    if (n is ScrollStartNotification) {
      armedStart = n.metrics.pixels <= n.metrics.minScrollExtent;
      // A veto is sent by the page while this same start bubbles up, before
      // it reaches us, so it is cleared when the gesture ends, not here.
      pulled = 0;
    } else if (armedStart && !vetoed) {
      if (n is OverscrollNotification && n.dragDetails != null) {
        setPulled(
          (pulled - n.overscroll).clamp(0, PullReloadHost.distance * 2),
        );
      } else if (n is ScrollUpdateNotification &&
          n.dragDetails != null &&
          n.metrics.pixels < n.metrics.minScrollExtent) {
        setPulled(
          (n.metrics.minScrollExtent - n.metrics.pixels).clamp(
            0,
            PullReloadHost.distance * 2,
          ),
        );
      }
    }
    if (n is ScrollEndNotification) {
      final fire = armedStart && !vetoed && pulled >= PullReloadHost.distance;
      armedStart = false;
      vetoed = false;
      if (fire) {
        setState(() => reloading = true);
        widget.onReload!.call().whenComplete(() {
          if (mounted) setState(() => reloading = false);
        });
        setState(() => pulled = 0);
      } else {
        setPulled(0);
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onReload == null || !PullReloadHost.isMobile(context)) {
      return widget.child;
    }
    final progress = (pulled / PullReloadHost.distance).clamp(0.0, 1.0);
    final visible = reloading || pulled > 0;
    final top = MediaQuery.paddingOf(context).top;
    return NotificationListener<PullReloadVeto>(
      onNotification: (_) {
        vetoed = true;
        if (pulled != 0) setPulled(0);
        return true;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: onNotification,
        child: Stack(
          children: [
            Positioned.fill(child: widget.child),
            if (visible)
              Positioned(
                top: top - 44 + PullReloadHost.travel * (reloading ? 1 : progress),
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: Material(
                      key: const Key('pull-reload-indicator'),
                      elevation: 3,
                      shape: const CircleBorder(),
                      color: Theme.of(context).colorScheme.surface,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 3,
                            value: reloading ? null : progress,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
