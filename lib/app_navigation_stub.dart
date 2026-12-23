import 'package:flutter/foundation.dart';

/// Native navigation keeps the same allowlisted page identifiers.
class AppNavigation extends ChangeNotifier {
  String _current = 'codes';
  String get current => _current;
  void go(String route) {
    if (route == _current) return;
    _current = route;
    notifyListeners();
  }
}
