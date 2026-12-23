import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../detail_routes.dart';

typedef CodesDetailView = ({
  String? route,
  Object? workspace,
  String? owner,
  Object ticket,
});

final codesDetails = NotifierProvider<CodesDetails, CodesDetailView>(
  CodesDetails.new,
);

/// The route may be controlled by the host. Local selection and the binding
/// to the opening workspace are per surface, not shared with another owner.
final class CodesDetails extends Notifier<CodesDetailView> {
  String? _localRoute;
  Object? _handledUnavailable;
  ({String route, Object workspace, String? owner})? _pendingHostRoute;

  @override
  CodesDetailView build() =>
      (route: null, workspace: null, owner: null, ticket: Object());

  void sync(String? navigation, Object workspace, String? loadedOwner) {
    final route = navigation ?? _localRoute;
    final pending = _pendingHostRoute;
    if (route != state.route) _pendingHostRoute = null;
    if (pending != null &&
        route == pending.route &&
        identical(workspace, pending.workspace) &&
        pending.owner == loadedOwner) {
      _publish(route, workspace, loadedOwner);
    } else if (route == 'codes') {
      _publish(route, null, null);
    } else if (state.workspace == null &&
        loadedOwner != null &&
        parseDetailRoute(route) != null) {
      _publish(route, workspace, loadedOwner);
    } else {
      _publish(route, state.workspace, state.owner);
    }
  }

  void open(
    String route,
    Object workspace,
    String? owner, {
    required bool controlled,
  }) {
    if (controlled && route != state.route) {
      _pendingHostRoute = (route: route, workspace: workspace, owner: owner);
      return;
    }
    _pendingHostRoute = null;
    if (!controlled) _localRoute = route;
    _publish(route, workspace, owner);
  }

  void closeLocal(String? navigation) {
    cancelPendingOpen();
    _localRoute = null;
    _publish(navigation, null, null);
  }

  void cancelPendingOpen() => _pendingHostRoute = null;

  bool isCurrent(Object ticket) => identical(state.ticket, ticket);

  bool claimUnavailable(Object ticket) {
    if (!isCurrent(ticket) || identical(_handledUnavailable, ticket)) {
      return false;
    }
    _handledUnavailable = ticket;
    return true;
  }

  void _publish(String? route, Object? workspace, String? owner) {
    if (route == state.route &&
        identical(workspace, state.workspace) &&
        owner == state.owner) {
      return;
    }
    state = (
      route: route,
      workspace: workspace,
      owner: owner,
      ticket: Object(),
    );
  }
}
