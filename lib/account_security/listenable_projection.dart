import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Adapts an authoritative platform/controller lifecycle source into a
/// watched UI projection. Commands still go to that source; the projection
/// cannot make authorization decisions, write to native, or own a second copy.
T watchProjection<T>(Ref ref, Listenable source, T Function() read) {
  var queued = false, disposed = false;
  void changed() {
    if (queued || disposed) return;
    queued = true;
    // An ancestor may be changing the source while its view is rebuilding.
    scheduleMicrotask(() {
      queued = false;
      if (!disposed && ref.mounted) ref.invalidateSelf();
    });
  }

  source.addListener(changed);
  ref.onDispose(() {
    disposed = true;
    source.removeListener(changed);
  });
  return read();
}
