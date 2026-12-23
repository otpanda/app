import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_security/listenable_projection.dart';
import 'app_navigation_stub.dart'
    if (dart.library.js_interop) 'app_navigation_web.dart';

/// Current host route only. This cannot change browser history or grant
/// access to a real workspace on a demo route.
final browserRoutePresentation = Provider.autoDispose
    .family<String, AppNavigation>(
      (ref, navigation) =>
          watchProjection(ref, navigation, () => navigation.current),
    );
