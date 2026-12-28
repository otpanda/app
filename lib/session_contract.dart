import 'dart:convert';

/// Platform adapters own cookies/secure credentials, redirect rejection and
/// no-store policy. This contract never accepts automation tokens as sessions.
abstract interface class SessionTransport {
  Future<SessionResponse> getManagement(String path);
  Future<void> close();
}

class SessionResponse {
  final int status;
  final String body;
  final int? retryAfterSeconds;
  const SessionResponse(this.status, this.body, {this.retryAfterSeconds});
  @override
  String toString() => 'SessionResponse($status, redacted)';
}

/// A saved organization document read from the device, not the server.
final class CachedOrganizationResponse extends SessionResponse {
  const CachedOrganizationResponse(String body) : super(200, body);
}

/// The device kept this change for sync. No server acknowledgement yet.
final class QueuedTagWriteResponse extends SessionResponse {
  const QueuedTagWriteResponse() : super(200, '{}');
}

/// The HTTP adapter could not open a connection to send the request.
final class RequestNotDispatched implements Exception {
  const RequestNotDispatched();
}

/// A local response carries its original custody scope through async fallback
/// and into memory-only display. No wire response can supply this provenance.
final class LocalTotpBatchResponse extends SessionResponse {
  const LocalTotpBatchResponse(String body, this.retired, {this.suspended})
    : super(200, body);
  final bool Function() retired;
  final bool Function()? suspended;
  bool get blocked => retired() || suspended?.call() == true;
}

class ClientFailure implements Exception {
  final int? status;
  final int? retryAfterSeconds;
  const ClientFailure([this.status, this.retryAfterSeconds]);
  bool get signedOut => status == 401;
  @override
  String toString() => signedOut
      ? 'Your session ended. Sign in again.'
      : status == 429
      ? 'Too many requests. Wait before trying again.'
      : 'Could not load codes. Try again.';
}

class ManagedEntry {
  final String id, service, account;
  final bool manage;
  final bool totp;
  final int? expectedDigits;

  /// Server date-added metadata. Unknown on older servers, never inferred.
  final int? createdAt;

  /// The catalogue service id the server stores (its primary domain), kept
  /// for cosmetic logo identity only. Null for custom entries.
  final String? catalogId;

  /// Original issuer parsed from the setup URI. Never changed by a rename.
  final String? issuer;
  const ManagedEntry(
    this.id,
    this.service,
    this.account,
    this.manage, [
    this.totp = false,
    this.catalogId,
    this.issuer,
    this.expectedDigits,
    this.createdAt,
  ]);

  /// An entry made on this device while offline, before the server has seen
  /// it. Its id is local until the server confirms it. Owned, a TOTP key.
  factory ManagedEntry.local(
    String id,
    String service,
    String account,
    int digits, {
    String? issuer,
    String? catalogId,
  }) =>
      ManagedEntry(id, service, account, true, true, catalogId, issuer, digits);

  /// The same entry with a new display label and/or account. Every other
  /// field, including the logo identity, is carried over unchanged.
  ManagedEntry withText({String? service, String? account}) => ManagedEntry(
    id,
    service ?? this.service,
    account ?? this.account,
    manage,
    totp,
    catalogId,
    issuer,
    expectedDigits,
    createdAt,
  );
  factory ManagedEntry.fromJson(Map<String, dynamic> json) {
    final capabilities = json['capabilities'];
    if (capabilities is! Map<String, dynamic> ||
        capabilities['manage'] is! bool) {
      throw const FormatException('Invalid entry capabilities');
    }
    return ManagedEntry(
      _text(json, 'entry_id'),
      _text(json, json.containsKey('label') ? 'label' : 'service_name'),
      json['account_name'] == null || json['account_name'] == ''
          ? ''
          : _text(json, 'account_name'),
      capabilities['manage'] == true,
      json['service_id'] == 'custom-totp',
      // The owner-chosen, untrusted catalogue id wins. Entries created before
      // it existed fall back to the legacy service id, when it is a plain host.
      json['catalogId'] is String &&
              RegExp(r'^[a-z0-9][a-z0-9._-]{0,127}$')
                  .hasMatch(json['catalogId'])
          ? json['catalogId'] as String
          : json['service_id'] is String &&
                RegExp(r'^[a-z0-9-]+(?:\.[a-z0-9-]+)+$')
                    .hasMatch(json['service_id'])
          ? json['service_id'] as String
          : null,
      json['issuer'] is String && (json['issuer'] as String).trim().isNotEmpty
          ? json['issuer'] as String
          : null,
      json['digits'] is int && json['digits'] >= 4 && json['digits'] <= 32
          ? json['digits'] as int
          : null,
      json['createdAt'] is int && json['createdAt'] >= 0
          ? json['createdAt'] as int
          : null,
    );
  }
}

class ReceivedCode {
  final String entryId, value;
  final int receivedAt, expiresAt;
  const ReceivedCode._(
    this.entryId,
    this.value,
    this.receivedAt,
    this.expiresAt,
  );
  factory ReceivedCode.fromJson(Map<String, dynamic> json) {
    final received = json['receivedAt'], expires = json['expiresAt'];
    final value = _text(json, 'code', max: 32);
    if (received is! int ||
        expires is! int ||
        received < 0 ||
        expires <= received) {
      throw const FormatException('Invalid code lifetime');
    }
    return ReceivedCode._(_text(json, 'entryId'), value, received, expires);
  }
  bool active(int now) => receivedAt <= now && now < expiresAt;
  @override
  String toString() => 'ReceivedCode(redacted)';
}

class PrivateSource {
  final String id, kind, label;
  const PrivateSource(this.id, this.kind, this.label);
  factory PrivateSource.fromJson(Map<String, dynamic> j) {
    final kind = _text(j, 'kind');
    if (!['sms', 'gmail', 'outlook'].contains(kind)) {
      throw const FormatException('Invalid source kind');
    }
    return PrivateSource(
      _text(j, 'source_id'),
      kind,
      _text(j, 'label', max: 120),
    );
  }
  @override
  String toString() => 'PrivateSource(redacted)';
}

class UnassignedCode {
  final String sourceId, eventId, value;
  final int receivedAt, expiresAt;
  const UnassignedCode._(
    this.sourceId,
    this.eventId,
    this.value,
    this.receivedAt,
    this.expiresAt,
  );
  factory UnassignedCode.fromJson(Map<String, dynamic> j) {
    final r = j['receivedAt'],
        e = j['expiresAt'],
        v = _text(j, 'code', max: 32);
    if (r is! int ||
        e is! int ||
        r < 0 ||
        e <= r ||
        e - r > 86400000 ||
        !RegExp(r'^[A-Za-z0-9-]{4,32}$').hasMatch(v)) {
      throw const FormatException('Invalid private code');
    }
    return UnassignedCode._(_text(j, 'sourceId'), _text(j, 'eventId'), v, r, e);
  }
  bool active(int now) => receivedAt <= now && now < expiresAt;
  @override
  String toString() => 'UnassignedCode(redacted)';
}

String _text(Map<String, dynamic> json, String key, {int max = 256}) {
  final value = json[key];
  if (value is! String || value.isEmpty || value.length > max) {
    throw const FormatException('Invalid response field');
  }
  return value;
}

/// Immutable rendering payload with the backing view's absolute lifetimes.
/// It offers no mutation, transport, or copy authority.
final class CodeStoreView {
  const CodeStoreView._(
    this.ownerId,
    this.entries,
    this._codes,
    this.sources,
    this._unassigned,
    this._sessionExpiresAt,
  );
  const CodeStoreView.empty()
    : this._(null, const [], const [], const [], const [], null);

  final String? ownerId;
  final List<ManagedEntry> entries;
  final List<ReceivedCode> _codes;
  final List<PrivateSource> sources;
  final List<UnassignedCode> _unassigned;
  final int? _sessionExpiresAt;

  bool _expired(int now) {
    final expiry = _sessionExpiresAt;
    return expiry != null && now >= expiry;
  }

  List<ReceivedCode> visibleCodes(int now) => _expired(now)
      ? const []
      : List.unmodifiable(_codes.where((code) => code.active(now)));
  List<UnassignedCode> visibleUnassigned(int now) => _expired(now)
      ? const []
      : List.unmodifiable(_unassigned.where((code) => code.active(now)));
}

/// In-memory only. UI must call clear on logout, backgrounding and account
/// changes, and use visibleCodes with a live clock before rendering or copying.
/// One version per area the app fetches separately, as the api holds it
/// (app#725). The app sends the versions it holds and refetches only the areas
/// the answer says moved. Absent from the answer means "changed": a device that
/// holds nothing, such as a cold start, refetches everything.
typedef WorkspaceAreaVersions = ({
  int entries,
  int organization,
  int sources,
  int account,
});

const workspaceAreaNames = ['entries', 'organization', 'sources', 'account'];

/// The query the versions read carries, in a fixed order so it is easy to test.
String workspaceVersionsQuery(WorkspaceAreaVersions held) => workspaceAreaNames
    .map((name) => '$name=${_areaValue(held, name)}')
    .join('&');

int _areaValue(WorkspaceAreaVersions held, String name) => switch (name) {
  'entries' => held.entries,
  'organization' => held.organization,
  'sources' => held.sources,
  _ => held.account,
};

/// Reads the versions answer. Null when the body is not one this client
/// understands, so the caller falls back to the full read rather than guessing.
({WorkspaceAreaVersions versions, Set<String> changed})? parseWorkspaceVersions(
  String body,
) {
  try {
    final json = jsonDecode(body);
    if (json is! Map<String, dynamic>) return null;
    final versions = json['versions'], changed = json['changed'];
    if (versions is! Map<String, dynamic> || changed is! List) return null;
    int read(String name) {
      final value = versions[name];
      if (value is! int || value < 0) throw const FormatException('version');
      return value;
    }

    final held = (
      entries: read('entries'),
      organization: read('organization'),
      sources: read('sources'),
      account: read('account'),
    );
    final moved = <String>{
      for (final name in changed)
        if (name is String && workspaceAreaNames.contains(name)) name,
    };
    return (versions: held, changed: moved);
  } catch (_) {
    return null;
  }
}

/// One authenticated read of the five lists, in the shape the offline snapshot
/// needs. The scope and [removals] are the ones the workspace held when the read
/// began: a read that predates a confirmed delete, or one taken before the
/// workspace was admitted again, must not be adopted over the current state.
typedef LiveWorkspaceRead = ({
  String ownerId,
  String installId,
  int epoch,
  int savedAtMs,
  List<ManagedEntry> entries,
  List<ReceivedCode> codes,
  List<PrivateSource> sources,
  List<UnassignedCode> unassigned,
  int removals,
});

class CodeStore {
  final SessionTransport transport;
  int _generation = 0;
  int? _sessionExpiresAt;
  String? _ownerId;
  String? get ownerId => _ownerId;
  void updateSessionExpiry(int expiresAt, int now) {
    if (_sessionExpiresAt != null && expiresAt > now) {
      _sessionExpiresAt = expiresAt;
    }
  }

  bool sessionExpired(int now) =>
      _sessionExpiresAt != null && now >= _sessionExpiresAt!;
  List<ManagedEntry> _entries = const [];
  List<ReceivedCode> _codes = const [];
  List<PrivateSource> _sources = const [];
  List<UnassignedCode> _unassigned = const [];
  List<PrivateSource> get sources => List.unmodifiable(_sources);
  List<UnassignedCode> visibleUnassigned(int now) => List.unmodifiable(
    _unassigned.where((c) => !sessionExpired(now) && c.active(now)),
  );
  CodeStore(this.transport);

  CodeStoreView view() => CodeStoreView._(
    ownerId,
    List.unmodifiable(_entries),
    List.unmodifiable(_codes),
    List.unmodifiable(_sources),
    List.unmodifiable(_unassigned),
    _sessionExpiresAt,
  );

  /// Local UI hydration is not a session or permission grant. The caller must
  /// have unlocked and fenced the encrypted owner/install workspace first.
  /// The saved copy keeps which entries are owned, so the same tiles stay
  /// editable offline. An edit is only ever a queued request: the server still
  /// decides it when the connection is back.
  void hydrateLocalView({
    required String owner,
    required Iterable<ManagedEntry> entries,
    required Iterable<ReceivedCode> codes,
    required Iterable<PrivateSource> sources,
    required Iterable<UnassignedCode> unassigned,
  }) {
    clear();
    _ownerId = owner;
    _entries = List.unmodifiable(
      entries.map(
        (e) => ManagedEntry(
          e.id,
          e.service,
          e.account,
          e.manage,
          e.totp,
          e.catalogId,
          e.issuer,
          e.expectedDigits,
          e.createdAt,
        ),
      ),
    );
    final known = _entries.map((e) => e.id).toSet();
    _codes = List.unmodifiable(codes.where((c) => known.contains(c.entryId)));
    _sources = List.unmodifiable(sources);
    final knownSources = _sources.map((e) => e.id).toSet();
    _unassigned = List.unmodifiable(
      unassigned.where((c) => knownSources.contains(c.sourceId)),
    );
  }

  List<ManagedEntry> get entries => List.unmodifiable(_entries);
  List<ReceivedCode> visibleCodes(int now) => List.unmodifiable(
    _codes.where((code) => !sessionExpired(now) && code.active(now)),
  );

  /// Applies a server-confirmed rename or account change to the loaded list.
  /// Unknown ids change nothing. The next full read replaces the whole list.
  void replaceEntry(String id, {String? service, String? account}) {
    _entries = [
      for (final e in _entries)
        e.id == id
            ? ManagedEntry(
                e.id,
                service ?? e.service,
                account ?? e.account,
                e.manage,
                e.totp,
                e.catalogId,
                e.issuer,
                e.expectedDigits,
                e.createdAt,
              )
            : e,
    ];
  }

  /// Removes only a server-confirmed owned entry or recipient access.
  void removeEntry(String id) {
    _entries = _entries.where((entry) => entry.id != id).toList();
    _codes = _codes.where((code) => code.entryId != id).toList();
  }

  void clear({bool keepOwner = false}) {
    _generation++;
    _sessionExpiresAt = null;
    if (!keepOwner) _ownerId = null;
    _entries = const [];
    _codes = const [];
    _sources = const [];
    _unassigned = const [];
  }

  Future<Map<String, dynamic>> _get(String path) async {
    final response = await transport.getManagement(path);
    if (response.status != 200) {
      throw ClientFailure(response.status, response.retryAfterSeconds);
    }
    if (utf8.encode(response.body).length > 512 * 1024) {
      throw const FormatException('Response too large');
    }
    final body = jsonDecode(response.body);
    if (body is! Map<String, dynamic>) {
      throw const FormatException('Object response required');
    }
    return body;
  }

  /// [heldEntries] and [heldSources] let a caller that knows those areas did
  /// not change keep what it holds instead of reading them again (app#725).
  /// Codes are still read, and are filtered against the held entry ids, so a
  /// code for an entry that vanished server-side is dropped by the entries
  /// area having changed and being read anyway.
  Future<void> load(
    int Function() clock, {
    bool includePrivateInbox = false,
    List<ManagedEntry>? heldEntries,
    List<PrivateSource>? heldSources,
  }) async {
    clear();
    final generation = _generation;
    try {
      final session = await _get('/v1/manage/session');
      final owner = _text(session, 'ownerId');
      final expires = session['expiresAt'];
      if (expires is! int || expires <= clock()) {
        throw const ClientFailure(401);
      }
      if (generation != _generation) return;
      final heldEntryList = heldEntries;
      final entries = heldEntryList != null
          ? List<ManagedEntry>.of(heldEntryList)
          : _list(
              await _get('/v1/manage/entries'),
              'entries',
              100,
            ).map(ManagedEntry.fromJson).toList();
      if (generation != _generation) return;
      if (entries.map((e) => e.id).toSet().length != entries.length) {
        throw const FormatException('Duplicate entry');
      }
      final codeBody = await _get('/v1/manage/active-codes');
      if (generation != _generation) return;
      final known = entries.map((entry) => entry.id).toSet();
      final now = clock();
      final codes =
          _list(codeBody, 'records', 100)
              .map(ReceivedCode.fromJson)
              .where((code) => known.contains(code.entryId) && code.active(now))
              .toList()
            ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
      List<PrivateSource> sources = const [];
      List<UnassignedCode> unassigned = const [];
      if (includePrivateInbox) {
        final heldSourceList = heldSources;
        sources = heldSourceList != null
            ? List<PrivateSource>.of(heldSourceList)
            : _list(await _get('/v1/manage/sources'), 'sources', 100)
                  .where((j) => j['revoked_at'] == null)
                  .map(PrivateSource.fromJson)
                  .toList();
        if (generation != _generation) return;
        if (sources.map((s) => s.id).toSet().length != sources.length) {
          throw const FormatException('Duplicate source');
        }
        final inboxBody = await _get('/v1/manage/unassigned');
        if (generation != _generation) return;
        final knownSources = sources.map((s) => s.id).toSet();
        unassigned =
            _list(inboxBody, 'records', 20)
                .map(UnassignedCode.fromJson)
                .where(
                  (c) => knownSources.contains(c.sourceId) && c.active(clock()),
                )
                .toList()
              ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
        if (unassigned
                .map((c) => jsonEncode([c.sourceId, c.eventId]))
                .toSet()
                .length !=
            unassigned.length) {
          throw const FormatException('Duplicate private code');
        }
      }
      if (expires <= clock()) throw const ClientFailure(401);
      _ownerId = owner;
      _sessionExpiresAt = expires;
      _sources = sources;
      _unassigned = unassigned;
      _entries = entries;
      _codes = codes;
    } catch (error) {
      if (generation != _generation) return;
      clear();
      if (error is ClientFailure) rethrow;
      // Never surface response payloads, code values or adapter diagnostics.
      throw const ClientFailure();
    }
  }
}

List<Map<String, dynamic>> _list(
  Map<String, dynamic> body,
  String key,
  int max,
) {
  final list = body[key];
  if (list is! List ||
      list.length > max ||
      list.any((item) => item is! Map<String, dynamic>)) {
    throw const FormatException('Invalid response list');
  }
  return list.cast<Map<String, dynamic>>();
}
