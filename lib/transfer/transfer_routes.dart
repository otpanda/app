import 'dart:convert';

/// Exact transfer request shapes. This gate is not authorization, the server
/// independently authenticates owner, device, generation and each UV ceremony.
bool transferRequestAllowed(String path, Map<String, dynamic> body) {
  final keys = body.keys.toSet();
  bool exact(Set<String> expected) =>
      keys.length == expected.length && keys.containsAll(expected);
  final protocol = body['protocol'];
  if (protocol != 2 && protocol != 3) return false;
  final valid = switch (path) {
    // Protocol 3: the begin request itself commits the whole batch, so it
    // carries the client-chosen admission id. No finish ceremony exists.
    '/v1/manage/totp/batch-begin' =>
      protocol == 3 && exact({'protocol', 'admissionId', 'batchNonce', 'items'}),
    // Outcome/recover also serve protocol 2 attempts journaled by older
    // clients, so the fenced admission is replayable across an upgrade.
    '/v1/manage/totp/batch-recover' =>
      exact({'protocol', 'admissionId', 'batchNonce', 'recover'}) &&
          body['recover'] == true,
    '/v1/manage/totp/batch-outcome' =>
      exact({'protocol', 'admissionId', 'batchNonce', 'fence'}) &&
          body['fence'] == true,
    _ => false,
  };
  if (!valid) return false;
  try {
    return utf8.encode(jsonEncode(body)).length <=
        (path.endsWith('batch-begin') ? 262144 : 65536);
  } catch (_) {
    return false;
  }
}
