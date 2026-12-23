import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'codes/filter_panel_presentation.dart';
import 'pull_to_refresh.dart';

/// Observes real list scrolls without consuming a gesture or overscroll.
/// Place below the fixed app bar. A drag with the filters hidden only reveals
/// them: it tells the app-wide [PullReloadHost] not to reload.
/// Desktop is always visible; mobile starts with no row space reserved.
class RevealedFilterList extends StatefulWidget {
  const RevealedFilterList({
    super.key,
    required this.mobile,
    required this.filters,
    required this.child,
  });
  final bool mobile;
  final Widget filters, child;
  @override
  State<RevealedFilterList> createState() => _RevealedFilterListState();
}

class _RevealedFilterListState extends State<RevealedFilterList> {
  final _providers = ProviderContainer();
  double travel = 0;

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildList(context, ref.watch(filterPanelRevealed)),
    ),
  );

  Widget _buildList(BuildContext context, bool revealed) => Column(
    children: [
      if (!widget.mobile || revealed) widget.filters,
      Expanded(
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (!widget.mobile ||
                n.depth != 0 ||
                n.metrics.axis != Axis.vertical) {
              return false;
            }
            // Multiple drag notifications can arrive before the next build.
            final shown = _providers.read(filterPanelRevealed);
            if (n is ScrollStartNotification) {
              travel = 0;
              // A pull with the filters hidden only reveals them.
              if (!shown) const PullReloadVeto().dispatch(context);
            }
            if ((n is ScrollUpdateNotification && n.dragDetails != null) ||
                (n is OverscrollNotification && n.dragDetails != null)) {
              final delta = n is OverscrollNotification
                  ? n.overscroll
                  : (n as ScrollUpdateNotification).scrollDelta ?? 0;
              if (delta != 0) {
                if (travel.sign != delta.sign) travel = 0;
                travel += delta;
                if (!shown && travel <= -16) {
                  _providers.read(filterPanelRevealed.notifier).show(true);
                  travel = 0;
                } else if (shown && travel >= 16) {
                  _providers.read(filterPanelRevealed.notifier).show(false);
                  travel = 0;
                }
              }
            }
            // The scrollable and the page reload host still receive it.
            return false;
          },
          child: widget.child,
        ),
      ),
    ],
  );
}
