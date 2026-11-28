/// Pure helpers for the sharing invite deep link. The token only ever travels
/// in the URL fragment, so it never reaches a server, an access log or a
/// Referer header. These helpers never log or persist the token either.
library;

/// Canonical share target of the invite deep link.
const _invitePrefix = 'https://otpanda.github.io/app/#/invite/';

/// Server contract: invite tokens match this exact shape (sharing API).
final _tokenPattern = RegExp(r'^[A-Za-z0-9_-]{32,512}$');

/// Canonical fragment link for [token]. This is the only form the scanner and
/// the accept page recognize; do not invent query or path variants.
Uri sharingInviteLink(String token) => Uri.parse('$_invitePrefix$token');

/// Strict recognizer for a canonical sharing invite link. Returns the opaque
/// invite token, or null when [text] is not exactly one. Only the fragment
/// form is accepted; anything else (query, path, other host or scheme) is not
/// an invite and must keep its existing handling.
String? parseSharingInvite(String text) {
  final trimmed = text.trim();
  if (!trimmed.startsWith(_invitePrefix)) return null;
  final token = trimmed.substring(_invitePrefix.length);
  return _tokenPattern.hasMatch(token) ? token : null;
}
