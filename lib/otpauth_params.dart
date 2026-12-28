// One reading of a Key URI's query string, shared by the app's two parsers -
// the prefill validator in `otpauth.dart` and the offline importer in
// `offline_totp/otpauth_uri.dart` - so a rule cannot change in one and be left
// behind in the other. It mirrors the API's `src/totp-uri.js`.

/// The parameters the Key URI format defines. Anything else in a link is a
/// vendor extension.
const otpauthStandardParams = {
  'secret',
  'issuer',
  'algorithm',
  'digits',
  'period',
};

/// What went wrong while reading the query of a Key URI.
enum OtpauthParamProblem {
  /// A pair that is not `key=value`, a broken percent-escape, a duplicate of a
  /// standard parameter, or a standard parameter with an empty value.
  malformed,

  /// A counter-based code: a kind OTPanda does not do, rather than a broken
  /// link.
  counter,
}

class OtpauthParamException implements Exception {
  final OtpauthParamProblem problem;
  const OtpauthParamException(this.problem);
  @override
  String toString() => 'OtpauthParamException(${problem.name})';
}

final _badEscape = RegExp(r'%(?![0-9a-fA-F]{2})');

/// Percent-decodes one component of a Key URI, refusing a broken escape.
String decodeOtpauthComponent(String value) {
  if (_badEscape.hasMatch(value)) {
    throw const OtpauthParamException(OtpauthParamProblem.malformed);
  }
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    throw const OtpauthParamException(OtpauthParamProblem.malformed);
  }
}

/// Splits the query of a totp link into the parameters the format defines.
///
/// A parameter the format does not define is dropped, duplicates included: a
/// site that appends an icon address, a colour or a lock flag still describes a
/// usable code, and refusing it would cost someone the account over a field we
/// never read. A duplicate of a parameter we do use stays malformed, because
/// two secrets or two periods are ambiguous rather than merely extra.
///
/// A counter parameter is refused whatever the link claims and however it is
/// spelled - case and percent-encoding do not turn it into a vendor extra - and
/// it is checked before the empty-value skip for the same reason.
Map<String, String> parseOtpauthParams(String query) {
  final params = <String, String>{};
  for (final pair in query.split('&')) {
    final i = pair.indexOf('=');
    if (i < 1) throw const OtpauthParamException(OtpauthParamProblem.malformed);
    final k = decodeOtpauthComponent(pair.substring(0, i));
    final v = decodeOtpauthComponent(pair.substring(i + 1));
    if (k.toLowerCase() == 'counter') {
      throw const OtpauthParamException(OtpauthParamProblem.counter);
    }
    if (!otpauthStandardParams.contains(k)) continue;
    if (params.containsKey(k) || v.isEmpty) {
      throw const OtpauthParamException(OtpauthParamProblem.malformed);
    }
    params[k] = v;
  }
  return params;
}
