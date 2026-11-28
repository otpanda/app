import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/sharing_pending_invite.dart';

void main() {
  const token = 'AbC123_-XyZ0123456789abcdefABCDEF_-__';

  (String? Function(), void Function(String), void Function()) mem() {
    String? slot;
    return (() => slot, (v) => slot = v, () => slot = null);
  }

  test('stash accepts a valid token, peek reads it back', () {
    final (r, w, c) = mem();
    final s = PendingInviteStore(read: r, write: w, clear: c);
    expect(s.stash(token), isTrue);
    expect(s.peek(), token);
    expect(s.peek(), token, reason: 'peek does not consume');
  });

  test('stash rejects malformed tokens and stores nothing', () {
    final (r, w, c) = mem();
    final s = PendingInviteStore(read: r, write: w, clear: c);
    expect(s.stash('short'), isFalse);
    expect(s.stash('${'a' * 31}!'), isFalse);
    expect(s.peek(), isNull);
  });

  test('take returns the token once, then clears', () {
    final (r, w, c) = mem();
    final s = PendingInviteStore(read: r, write: w, clear: c);
    s.stash(token);
    expect(s.take(), token);
    expect(
      s.take(),
      isNull,
      reason:
          'one-shot: a consumed invite cannot be accepted twice from this tab',
    );
    expect(s.peek(), isNull);
  });

  test('peek returns null for garbage left in storage', () {
    final s = PendingInviteStore(
      read: () => 'junk',
      write: (_) {},
      clear: () {},
    );
    expect(s.peek(), isNull);
  });
}
