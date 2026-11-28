import 'dart:async';

import 'package:flutter/services.dart';

/// One Android system-contact email match. Email plus display name only: the
/// suggestion needs nothing else and nothing else is read.
class ContactEmailSuggestion {
  final String email;
  final String? name;
  const ContactEmailSuggestion(this.email, this.name);
}

/// Android system-contact email lookup. Web and unsupported builds use
/// [UnavailableContactEmails], which hides the suggestion affordance.
abstract interface class ContactEmailSource {
  /// True when reading contacts would first need a runtime permission prompt.
  /// The prompt itself only happens inside [suggest], just in time, so the UI
  /// can offer an explicit affordance instead of surprising the owner.
  Future<bool> needsPermission();

  /// Contacts whose email or name contains [query], capped by the platform.
  /// An empty list when access is denied or nothing matches; denial stays
  /// silent so manual entry keeps working either way.
  Future<List<ContactEmailSuggestion>> suggest(String query);
}

/// MethodChannel bridge to ContactSuggestionsHost (tool/android-native).
class ChannelContactEmails implements ContactEmailSource {
  static const channel = MethodChannel('app.otpanda/contacts');
  const ChannelContactEmails();

  @override
  Future<bool> needsPermission() async =>
      await channel.invokeMethod<bool>('needsPermission') ?? true;

  @override
  Future<List<ContactEmailSuggestion>> suggest(String query) async {
    final r = await channel.invokeMethod<List<Object?>>('suggest', {
      'query': query,
    });
    if (r == null) return const [];
    return [
      for (final x in r)
        if (x is Map && x['email'] is String)
          ContactEmailSuggestion(
            x['email'] as String,
            x['name'] is String ? x['name'] as String : null,
          ),
    ];
  }
}

/// Everywhere contacts cannot be read (web, desktop): no suggestions, no
/// affordance, manual entry only.
class UnavailableContactEmails implements ContactEmailSource {
  const UnavailableContactEmails();
  @override
  Future<bool> needsPermission() async => false;
  @override
  Future<List<ContactEmailSuggestion>> suggest(String query) async => const [];
}
