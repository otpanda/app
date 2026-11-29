import 'dart:async';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';

import '../native_auth.dart';
import 'desktop_custody.dart';

const _svc = 'org.freedesktop.secrets';
const _iSvc = 'org.freedesktop.Secret.Service';
const _iCol = 'org.freedesktop.Secret.Collection';
const _iItem = 'org.freedesktop.Secret.Item';
const _iPrompt = 'org.freedesktop.Secret.Prompt';

/// freedesktop.org Secret Service (GNOME Keyring, KWallet, KeePassXC) through
/// the session D-Bus. Secrets are sent with the spec's "plain" session
/// algorithm: they cross the local session bus unencrypted, which any process
/// of the same user could already read from the keyring once it is unlocked.
/// That is why this tier is osEncrypted, not osProtected.
///
/// There is NO file fallback. No D-Bus session, no Secret Service, a locked
/// collection the user declines to unlock, or any other error is reported as
/// NativeAuthException('keyring_unavailable') or ('keyring_locked').
class SecretServiceVault implements DesktopSecretVault {
  SecretServiceVault({
    this.application = 'app.otpanda.desktop',
    this.collection = 'default',
    this.promptTimeout = const Duration(seconds: 90),
    DBusClient Function()? connect,
  }) : _connect = connect ?? DBusClient.session;
  final String application, collection;
  final Duration promptTimeout;
  final DBusClient Function() _connect;

  static const _unavail = NativeAuthException('keyring_unavailable');

  Future<T> _with<T>(
    Future<T> Function(DBusClient c, DBusObjectPath session, DBusObjectPath col)
    f,
  ) async {
    DBusClient? c;
    try {
      c = _connect();
      final service = DBusRemoteObject(
        c,
        name: _svc,
        path: DBusObjectPath('/org/freedesktop/secrets'),
      );
      final open = await service.callMethod(_iSvc, 'OpenSession', [
        DBusString('plain'),
        DBusVariant(DBusString('')),
      ], replySignature: DBusSignature('vo'));
      final session = open.returnValues[1].asObjectPath();
      final alias = await service.callMethod(_iSvc, 'ReadAlias', [
        DBusString(collection),
      ], replySignature: DBusSignature('o'));
      final col = alias.returnValues[0].asObjectPath();
      if (col == DBusObjectPath.root) throw _unavail;
      await _unlock(c, service, col);
      try {
        return await f(c, session, col);
      } finally {
        try {
          await DBusRemoteObject(
            c,
            name: _svc,
            path: session,
          ).callMethod('org.freedesktop.Secret.Session', 'Close', []);
        } catch (_) {}
      }
    } on NativeAuthException {
      rethrow;
    } catch (_) {
      throw _unavail;
    } finally {
      await c?.close();
    }
  }

  Future<void> _unlock(
    DBusClient c,
    DBusRemoteObject service,
    DBusObjectPath col,
  ) async {
    final locked = await DBusRemoteObject(
      c,
      name: _svc,
      path: col,
    ).getProperty(_iCol, 'Locked');
    if (!locked.asBoolean()) return;
    final r = await service.callMethod(_iSvc, 'Unlock', [
      DBusArray.objectPath([col]),
    ], replySignature: DBusSignature('aoo'));
    final prompt = r.returnValues[1].asObjectPath();
    if (prompt != DBusObjectPath.root) {
      final ok = await _prompt(c, prompt);
      if (!ok) throw const NativeAuthException('keyring_locked');
    }
    final again = await DBusRemoteObject(
      c,
      name: _svc,
      path: col,
    ).getProperty('org.freedesktop.Secret.Collection', 'Locked');
    if (again.asBoolean()) throw const NativeAuthException('keyring_locked');
  }

  /// Runs a service-owned prompt (the keyring's own unlock dialog).
  Future<bool> _prompt(DBusClient c, DBusObjectPath prompt) async {
    final done = Completer<bool>();
    final sub =
        DBusSignalStream(
          c,
          path: prompt,
          interface: _iPrompt,
          name: 'Completed',
        ).listen((s) {
          if (!done.isCompleted) done.complete(!s.values[0].asBoolean());
        });
    try {
      await DBusRemoteObject(
        c,
        name: _svc,
        path: prompt,
      ).callMethod(_iPrompt, 'Prompt', [DBusString('')]);
      return await done.future.timeout(promptTimeout, onTimeout: () => false);
    } finally {
      await sub.cancel();
    }
  }

  Map<String, String> _attrs(String name) => {
    'application': application,
    'name': name,
  };

  Future<DBusObjectPath?> _find(
    DBusClient c,
    DBusObjectPath col,
    String name,
  ) async {
    final r = await DBusRemoteObject(c, name: _svc, path: col).callMethod(
      _iCol,
      'SearchItems',
      [_dict(_attrs(name))],
      replySignature: DBusSignature('ao'),
    );
    final items = r.returnValues[0].asObjectPathArray().toList();
    if (items.isEmpty) return null;
    if (items.length > 1) {
      throw const NativeAuthException('keyring_unavailable');
    }
    return items.first;
  }

  @override
  Future<Uint8List?> read(String name) => _with((c, session, col) async {
    final item = await _find(c, col, name);
    if (item == null) return null;
    final r = await DBusRemoteObject(c, name: _svc, path: item).callMethod(
      _iItem,
      'GetSecret',
      [session],
      replySignature: DBusSignature('(oayays)'),
    );
    final s = r.returnValues[0].asStruct();
    return Uint8List.fromList(s[2].asByteArray().toList());
  });

  @override
  Future<void> write(String name, Uint8List value) =>
      _with((c, session, col) async {
        final r = await DBusRemoteObject(c, name: _svc, path: col).callMethod(
          _iCol,
          'CreateItem',
          [
            DBusDict.stringVariant({
              '$_iItem.Label': DBusString('OTPanda desktop custody'),
              '$_iItem.Attributes': _dict(_attrs(name)),
            }),
            DBusStruct([
              session,
              DBusArray.byte(const []),
              DBusArray.byte(value),
              DBusString('application/octet-stream'),
            ]),
            DBusBoolean(true),
          ],
          replySignature: DBusSignature('oo'),
        );
        final prompt = r.returnValues[1].asObjectPath();
        if (prompt != DBusObjectPath.root && !await _prompt(c, prompt)) {
          throw const NativeAuthException('keyring_locked');
        }
        // Read back: never report a write the keyring did not keep.
        final item = await _find(c, col, name);
        if (item == null) throw _unavail;
      });

  @override
  Future<void> delete(String name) => _with((c, session, col) async {
    final item = await _find(c, col, name);
    if (item == null) return;
    final r = await DBusRemoteObject(
      c,
      name: _svc,
      path: item,
    ).callMethod(_iItem, 'Delete', [], replySignature: DBusSignature('o'));
    final prompt = r.returnValues[0].asObjectPath();
    if (prompt != DBusObjectPath.root && !await _prompt(c, prompt)) {
      throw const NativeAuthException('keyring_locked');
    }
  });
}

DBusDict _dict(Map<String, String> m) => DBusDict(
  DBusSignature('s'),
  DBusSignature('s'),
  {for (final e in m.entries) DBusString(e.key): DBusString(e.value)},
);
