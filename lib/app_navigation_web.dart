import 'dart:js_interop';

import 'package:flutter/foundation.dart';

@JS('OTPandaNavigation')
external _Navigation get _navigation;

extension type _Navigation(JSObject _) implements JSObject {
  external JSString current();
  external void go(JSString route);
  external void listen(JSFunction callback);
  external void unlisten(JSFunction callback);
}

class AppNavigation extends ChangeNotifier {
  late final JSFunction _listener;
  AppNavigation() {
    _listener = (() {
      notifyListeners();
    }).toJS;
    _navigation.listen(_listener);
  }
  String get current => _navigation.current().toDart;
  void go(String route) => _navigation.go(route.toJS);
  @override
  void dispose() {
    _navigation.unlisten(_listener);
    super.dispose();
  }
}
