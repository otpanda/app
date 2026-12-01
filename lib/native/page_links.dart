import 'dart:async';

import 'package:flutter/services.dart';

import '../detail_routes.dart';
import '../settings_hub.dart';

/// Page links: `https://otpanda.github.io/app/#/page`. A link only ever opens a
/// page; it never carries or runs an action. Anything that is not an exact
/// known page maps to the Codes page, never to a free-form destination.
///
/// [fragment] is what follows the `#` (the native side passes only that).
/// Returns the route id, or `codes` for a missing, unknown or malformed one.
String pageRouteFromFragment(String? fragment) {
  if (fragment == null || !fragment.startsWith('/')) return 'codes';
  final route = fragment.substring(1);
  if (route.isEmpty || route.length > 1500) return 'codes';
  if (route == 'codes') return 'codes';
  // The API's Gmail return still uses the old '#/sources' spelling.
  if (route == 'sources') return 'settings/sources';
  if (isSettingsRoute(route)) return route;
  if (parseDetailRoute(route) != null) return route;
  return 'codes';
}

/// Receives page links from the Android host: pushed while the app runs
/// (`pageLink`), or taken once at start (`takePageLink`, kept natively until
/// taken, which covers a cold start and a late engine).
class PageLinkInbox {
  PageLinkInbox({
    MethodChannel channel = const MethodChannel('app.otpanda/links'),
    required this.onRoute,
  }) : _c = channel {
    _c.setMethodCallHandler((call) async {
      if (call.method == 'pageLink') {
        final a = call.arguments;
        if (a is String?) onRoute(pageRouteFromFragment(a));
      }
    });
  }

  final MethodChannel _c;
  final void Function(String route) onRoute;

  Future<void> takePending() async {
    try {
      final l = await _c.invokeMethod<String>('takePageLink');
      if (l != null) onRoute(pageRouteFromFragment(l));
    } on PlatformException {
      // No host support (for example a test engine): nothing to open.
    } on MissingPluginException {
      // Same.
    }
  }

  void dispose() => _c.setMethodCallHandler(null);
}
