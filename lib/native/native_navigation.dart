import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../account_security/listenable_projection.dart';

class NativeNavigationHistory extends ChangeNotifier {
  String route = 'codes';
  bool blocked = false;
  final _history = <String>[];
  bool get atRoot => _history.isEmpty;
  void navigate(String next) {
    if (next == route) return;
    _history.add(route);
    route = next;
    notifyListeners();
  }

  void back() {
    if (atRoot || blocked) return;
    route = _history.removeLast();
    notifyListeners();
  }

  void clear() {
    route = 'codes';
    _history.clear();
    notifyListeners();
  }
}

/// Native account pages share a screen rather than browser URL history.
/// Keep that history here; real Navigator routes and dialogs still pop first.
class NativeNavigation extends StatefulWidget {
  const NativeNavigation({super.key, required this.builder, this.history});
  final NativeNavigationHistory? history;
  final Widget Function(BuildContext, String, ValueChanged<String>) builder;
  @override
  State<NativeNavigation> createState() => _NativeNavigationState();
}

typedef _NativeRouteView = ({String route, bool atRoot});

final _nativeRoutePresentation = Provider.autoDispose
    .family<_NativeRouteView, NativeNavigationHistory>(
      (ref, history) => watchProjection(
        ref,
        history,
        () => (route: history.route, atRoot: history.atRoot),
      ),
    );

class _NativeNavigationState extends State<NativeNavigation> {
  final _providers = ProviderContainer();
  late ProviderSubscription<_NativeRouteView> _route;
  late NativeNavigationHistory history;

  @override
  void initState() {
    super.initState();
    _bindHistory();
  }

  void _bindHistory() {
    history = widget.history ?? NativeNavigationHistory();
    // Observe the rendered projection without changing the provider scope
    // inherited by the app's Settings and Codes screens.
    _route = _providers.listen(_nativeRoutePresentation(history), (_, _) {
      if (mounted) setState(() {});
    });
  }

  @override
  void didUpdateWidget(NativeNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.history, widget.history)) return;
    _route.close();
    if (oldWidget.history == null) history.dispose();
    _bindHistory();
  }

  @override
  void dispose() {
    _route.close();
    _providers.dispose();
    if (widget.history == null) history.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final source = history;
    final view = _route.read();
    bool current() => mounted && identical(history, source);
    return PopScope(
      canPop: view.atRoot,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && current()) source.back();
      },
      child: widget.builder(context, view.route, (route) {
        if (current()) source.navigate(route);
      }),
    );
  }
}
