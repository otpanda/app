import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'pull_reload_presentation.dart';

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
  final _providers = ProviderContainer();
  late final ProviderSubscription<PullReloadView> _view;
  PullReloadPresentation get _gesture =>
      _providers.read(pullReloadPresentation.notifier);

  @override
  void initState() {
    super.initState();
    // This host sits above the navigator. Observe only this overlay without
    // changing the Riverpod scope used when descendant screens initialize.
    _view = _providers.listen(pullReloadPresentation, (_, _) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _view.close();
    _providers.dispose();
    super.dispose();
  }

  bool onNotification(ScrollNotification n) {
    final reload = widget.onReload;
    if (reload == null ||
        _view.read().run != null ||
        n.depth != 0 ||
        n.metrics.axis != Axis.vertical ||
        (n.context != null && ModalRoute.of(n.context!) is! PageRoute)) {
      return false;
    }
    const distance = PullReloadHost.distance;
    if (n is ScrollStartNotification) {
      _gesture.start(atTop: n.metrics.pixels <= n.metrics.minScrollExtent);
    } else if (n is OverscrollNotification && n.dragDetails != null) {
      _gesture.pull(_view.read().pulled - n.overscroll, threshold: distance);
    } else if (n is ScrollUpdateNotification &&
        n.dragDetails != null &&
        n.metrics.pixels < n.metrics.minScrollExtent) {
      _gesture.pull(
        n.metrics.minScrollExtent - n.metrics.pixels,
        threshold: distance,
      );
    } else if (n is ScrollEndNotification) {
      final run = _gesture.end(threshold: distance);
      if (run != null) {
        Future<void>.sync(reload).whenComplete(() {
          if (mounted) _gesture.finished(run);
        });
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onReload == null || !PullReloadHost.isMobile(context)) {
      return widget.child;
    }
    final view = _view.read();
    final reloading = view.run != null;
    final progress = (view.pulled / PullReloadHost.distance).clamp(0.0, 1.0);
    final visible = reloading || view.pulled > 0;
    final top = MediaQuery.paddingOf(context).top;
    return NotificationListener<PullReloadVeto>(
      onNotification: (_) {
        _gesture.veto();
        return true;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: onNotification,
        child: Stack(
          children: [
            Positioned.fill(child: widget.child),
            if (visible)
              Positioned(
                top:
                    top -
                    44 +
                    PullReloadHost.travel * (reloading ? 1 : progress),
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
