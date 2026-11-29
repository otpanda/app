import 'dart:convert';

/// Versioned phone sign-in rendezvous only. It carries no session or access.
/// The normal import scanner recognizes the family but never opens it.
class PhoneSigninQr {
  const PhoneSigninQr(this.requestId, this.rendezvous);
  final String requestId, rendezvous;

  static bool belongsToFamily(String text) {
    if (text.length > 2048) return false;
    try {
      final v = jsonDecode(text);
      return v is List && v.isNotEmpty && v.first == 'otpanda-phone-signin';
    } on FormatException {
      return false;
    }
  }

  static PhoneSigninQr? parse(String text) {
    if (text.length > 2048) return null;
    try {
      final v = jsonDecode(text);
      if (v is! List ||
          v.length != 4 ||
          v[0] != 'otpanda-phone-signin' ||
          v[1] != 1 ||
          v[2] is! String ||
          v[3] is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{12}$').hasMatch(v[2] as String) ||
          !RegExp(r'^otpda_[A-Za-z0-9_-]{55}$').hasMatch(v[3] as String)) {
        return null;
      }
      return PhoneSigninQr(v[2] as String, v[3] as String);
    } on FormatException {
      return null;
    }
  }
}

/// The server refused because the other device runs an incompatible app version.
class PhoneSigninUpdateRequired implements Exception {
  const PhoneSigninUpdateRequired();
}
