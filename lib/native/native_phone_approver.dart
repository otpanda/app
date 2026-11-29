import 'dart:convert';

import '../phone_signin_qr.dart';
import 'native_bridge.dart';
import 'native_passkey.dart';

/// Bearer/session boundary for the Settings scanner. Captures and rechecks the
/// identity across every async step, including the OS passkey prompt.
class NativePhoneApprover {
  NativePhoneApprover({
    required this.request,
    required this.bearer,
    required this.identity,
    required this.passkeys,
  });
  final BearerRequest request;
  final Future<String?> Function() bearer;
  final Object Function() identity;
  final PasskeyAssertionSource passkeys;
  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body,
    Object epoch,
  ) async {
    final token = await bearer();
    if (token == null || identity() != epoch) {
      throw StateError('session changed');
    }
    final r = await request(
      'POST',
      '/auth/phone-signin/$path',
      body: jsonEncode(body),
      bearer: token,
    );
    if (identity() == epoch && r.status == 426) {
      throw const PhoneSigninUpdateRequired();
    }
    if (identity() != epoch || r.status != 200) {
      throw StateError('request refused');
    }
    final v = jsonDecode(r.body);
    if (v is! Map<String, dynamic>) throw const FormatException();
    return v;
  }

  /// Instant sign-in: scanning the QR with this signed-in phone IS the
  /// approval. One request, no number, no second proof. The session identity is
  /// captured before the request and rechecked after it.
  Future<String> approve(PhoneSigninQr qr) async {
    final epoch = identity();
    final b = await _post('scan-approve', {
      'request_id': qr.requestId,
      'rendezvous': qr.rendezvous,
    }, epoch);
    if (b['status'] != 'approved') throw const FormatException();
    return 'approved';
  }

  String _decision(Map<String, dynamic> result) {
    final status = result['status'];
    if (status != 'approved' && status != 'denied') {
      throw const FormatException();
    }
    return status as String;
  }

  Future<String> decide(PhoneSigninQr qr, String? number) async {
    final epoch = identity();
    if (number == null) {
      final result = await _post('decide', {
        'request_id': qr.requestId,
        'number': null,
        'proof': null,
        'deny': true,
      }, epoch);
      final status = _decision(result);
      if (status != 'denied') throw const FormatException();
      return status;
    }
    if (!passkeys.available || !RegExp(r'^\d{6}$').hasMatch(number)) {
      throw StateError('passkey unavailable');
    }
    final c = await _post('challenge', {'request_id': qr.requestId}, epoch);
    final token = c['token'], options = c['options'];
    if (c['kind'] != 'passkey' ||
        token is! String ||
        !RegExp(r'^otpda_[A-Za-z0-9_-]{55}$').hasMatch(token) ||
        options is! Map<String, dynamic> ||
        options['rpId'] != 'otpanda.github.io' ||
        options['userVerification'] != 'required' ||
        options['timeout'] != 120000 ||
        options['allowCredentials'] is! List ||
        (options['allowCredentials'] as List).length > 50 ||
        options['challenge'] is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(options['challenge'])) {
      throw const FormatException();
    }
    final response = await passkeys.get(jsonEncode(options));
    if (identity() != epoch || response == null) throw StateError('cancelled');
    final parsed = jsonDecode(response);
    if (parsed is! Map<String, dynamic>) throw const FormatException();
    return _decision(
      await _post('decide', {
        'request_id': qr.requestId,
        'number': number,
        'proof': {'kind': 'passkey', 'token': token, 'response': parsed},
        'deny': false,
      }, epoch),
    );
  }

  Future<List<String>> presentation(String requestId) async {
    final b = await _post('presentation', {
      'request_id': requestId,
    }, identity());
    final choices = b['choices'];
    if (choices is! List ||
        choices.length != 3 ||
        choices.toSet().length != 3 ||
        choices.any((v) => v is! String || !RegExp(r'^\d{6}$').hasMatch(v))) {
      throw const FormatException();
    }
    return choices.cast<String>();
  }

  Future<List<String>> pending() async {
    final b = await _post('pending', {}, identity()), rows = b['requests'];
    if (rows is! List || rows.length > 8) throw const FormatException();
    return rows.map((r) {
      if (r is! Map ||
          r['requestId'] is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{12}$').hasMatch(r['requestId'])) {
        throw const FormatException();
      }
      return r['requestId'] as String;
    }).toList();
  }
}
