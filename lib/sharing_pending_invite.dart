/// Pending invite continuation across signup (user decision: an invite the
/// visitor explicitly opened is accepted automatically right after signup,
/// with no second tap).
///
/// Pure contract: storage is injected by the host (web: sessionStorage, so the
/// token survives the signup reloads but never persists beyond the tab, never
/// touches a URL, a log or a server). This type owns only the token shape check
/// and the one-shot take. The server stays the authority on expiry and on
/// single-use consumption; a bound invite still only accepts for the addressed
/// mailbox, and a generic link stays freely shareable.
library;

final _tokenPattern = RegExp(r'^[A-Za-z0-9_-]{32,512}$');

/// One-shot holder for an invite token carried through signup.
final class PendingInviteStore {
  PendingInviteStore({
    required String? Function() read,
    required void Function(String) write,
    required void Function() clear,
  }) : _read = read,
       _write = write,
       _clear = clear;

  final String? Function() _read;
  final void Function(String) _write;
  final void Function() _clear;

  /// Stash a token just parsed from an invite link (see sharing_invite_link.dart).
  /// Returns false for a malformed token and stores nothing.
  bool stash(String token) {
    if (!_tokenPattern.hasMatch(token)) return false;
    _write(token);
    return true;
  }

  /// The stashed token without consuming it, or null when absent or malformed.
  /// Used to mount the pending invite page for a signed-out visitor.
  String? peek() {
    final t = _read();
    return t != null && _tokenPattern.hasMatch(t) ? t : null;
  }

  /// One-shot read for the post-signup accept; clears regardless of validity,
  /// so a consumed invite can never be accepted twice from this tab.
  String? take() {
    final t = peek();
    _clear();
    return t;
  }
}
