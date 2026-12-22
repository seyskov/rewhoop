import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'whoop_auth.dart';

class WhoopBrokerException implements Exception {
  const WhoopBrokerException(this.code);
  final String code;
  @override
  String toString() => 'WHOOP connection: $code';
}

const whoopImportScopes = {
  'read:cycles',
  'read:recovery',
  'read:sleep',
  'read:workout',
};

String newWhoopVerifier() => base64UrlEncode(
  List.generate(48, (_) => Random.secure().nextInt(256)),
).replaceAll('=', '');

String whoopChallenge(String verifier) => base64UrlEncode(
  sha256.convert(ascii.encode(verifier)).bytes,
).replaceAll('=', '');

/// The owner controls this origin. No client secret or refresh token is mobile.
/// Redirects are refused so owner/session credentials cannot follow Location.
class WhoopBrokerClient {
  WhoopBrokerClient({required String baseUrl, required http.Client transport})
    : _http = transport,
      base = _validateBase(baseUrl);
  final Uri base;
  final http.Client _http;

  static Uri _validateBase(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw const WhoopBrokerException('https_origin_required');
    }
    return uri.replace(path: '');
  }

  Future<Map<String, dynamic>> _post(
    String path,
    String token,
    Map<String, Object?> body, {
    bool pendingAllowed = false,
  }) async {
    if (token.trim().isEmpty) {
      throw const WhoopBrokerException('authorization_required');
    }
    try {
      final request = http.Request('POST', base.resolve(path))
        ..followRedirects = false
        ..headers.addAll({
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        })
        ..body = jsonEncode(body);
      final response = await _http
          .send(request)
          .timeout(const Duration(seconds: 25));
      final bytes = await _readBody(response.stream);
      if (response.statusCode == 202 && pendingAllowed) {
        return {'status': 'pending'};
      }
      if (response.statusCode != 200 && response.statusCode != 201) {
        throw WhoopBrokerException(switch (response.statusCode) {
          401 || 403 => 'authorization_required',
          409 || 410 => 'login_expired',
          429 => 'rate_limited',
          >= 500 => 'server_unavailable',
          _ => 'request_rejected',
        });
      }
      final value = jsonDecode(utf8.decode(bytes));
      if (value is! Map<String, dynamic>) {
        throw const WhoopBrokerException('invalid_response');
      }
      return value;
    } on WhoopBrokerException {
      rethrow;
    } catch (_) {
      throw const WhoopBrokerException('connection_failed');
    }
  }

  Future<List<int>> _readBody(Stream<List<int>> stream) async {
    final done = Completer<List<int>>();
    final bytes = <int>[];
    late StreamSubscription<List<int>> subscription;
    final timer = Timer(const Duration(seconds: 25), () {
      if (!done.isCompleted) {
        done.completeError(const WhoopBrokerException('connection_failed'));
        unawaited(subscription.cancel());
      }
    });
    subscription = stream.listen(
      (chunk) {
        if (done.isCompleted) return;
        if (bytes.length + chunk.length > 65536) {
          done.completeError(const WhoopBrokerException('invalid_response'));
          unawaited(subscription.cancel());
        } else {
          bytes.addAll(chunk);
        }
      },
      onDone: () {
        if (!done.isCompleted) done.complete(bytes);
      },
      onError: (Object _) {
        if (!done.isCompleted) {
          done.completeError(const WhoopBrokerException('connection_failed'));
        }
      },
      cancelOnError: true,
    );
    try {
      return await done.future;
    } finally {
      timer.cancel();
    }
  }

  Future<Map<String, dynamic>> start(String pairingKey, String verifier) async {
    final value = await _post('/v1/auth/sessions', pairingKey, {
      'code_challenge': whoopChallenge(verifier),
      'code_challenge_method': 'S256',
      'scopes': whoopImportScopes.toList(),
    });
    final urlValue = value['authorization_url'];
    final expiryValue = value['expires_at'];
    final url = urlValue is String ? Uri.tryParse(urlValue) : null;
    final expiry = expiryValue is String
        ? DateTime.tryParse(expiryValue)
        : null;
    if (value['session_id'] is! String ||
        (value['session_id'] as String).trim().isEmpty ||
        expiry == null ||
        !expiry.isAfter(DateTime.now().toUtc()) ||
        url == null ||
        url.scheme != 'https' ||
        url.host != 'api.prod.whoop.com' ||
        url.userInfo.isNotEmpty ||
        url.port != 443 ||
        url.path != '/oauth/oauth2/auth') {
      throw const WhoopBrokerException('invalid_response');
    }
    return value;
  }

  Future<Map<String, dynamic>?> handoff(
    String pairingKey,
    String session,
    String verifier,
  ) async {
    final value = await _post('/v1/auth/handoff', pairingKey, {
      'session_id': session,
      'code_verifier': verifier,
    }, pendingAllowed: true);
    if (value['status'] == 'pending') return null;
    if (value['account_connection_key'] is! String ||
        (value['account_connection_key'] as String).isEmpty ||
        value['broker_session_token'] is! String ||
        (value['broker_session_token'] as String).isEmpty ||
        value['scopes'] is! List ||
        !Set.from(value['scopes'] as List).containsAll(whoopImportScopes)) {
      throw const WhoopBrokerException('invalid_response');
    }
    return value;
  }

  Future<Map<String, dynamic>> token(
    String sessionToken, {
    int? rejectedVersion,
  }) => _post('/v1/token', sessionToken, {
    if (rejectedVersion != null) ...{
      'force_refresh': true,
      'token_version': rejectedVersion,
    },
  });

  Future<bool> disconnect(String sessionToken) async {
    final value = await _post('/v1/disconnect', sessionToken, {});
    if (value['disconnected'] != true || value['revocation_pending'] is! bool) {
      throw const WhoopBrokerException('invalid_response');
    }
    return value['revocation_pending'] == false;
  }
}

/// Refresh is server-owned. Versioned 401 retry and serial access avoid consuming
/// a rotated server token twice; the short access token is held only in RAM.
class WhoopBrokerTokenProvider implements WhoopTokenProvider {
  WhoopBrokerTokenProvider({required this.broker, required this.sessionToken});
  final WhoopBrokerClient broker;
  final String sessionToken;
  String? _access;
  DateTime? _expiry;
  int? _version;
  Set<String> _scopes = {};
  Future<void> _tail = Future.value();

  Future<String> _serialized(Set<String> scopes, [String? rejected]) {
    final next = _tail.then((_) async {
      final force = rejected != null && rejected == _access;
      if (_access == null ||
          force ||
          _expiry == null ||
          !_expiry!.isAfter(
            DateTime.now().toUtc().add(const Duration(seconds: 30)),
          )) {
        final value = await broker.token(
          sessionToken,
          rejectedVersion: force ? _version : null,
        );
        try {
          final access = value['access_token'] as String;
          final expiry = DateTime.parse(value['expires_at'] as String).toUtc();
          final version = value['token_version'] as int;
          final granted = (value['scopes'] as List).cast<String>().toSet();
          if (access.trim().isEmpty ||
              version < 1 ||
              !expiry.isAfter(DateTime.now().toUtc())) {
            throw const FormatException();
          }
          _access = access;
          _expiry = expiry;
          _version = version;
          _scopes = granted;
        } catch (_) {
          throw const WhoopBrokerException('invalid_response');
        }
      }
      if (!_scopes.containsAll(scopes)) {
        throw const WhoopAuthException(WhoopAuthFailure.scopeMissing);
      }
      return _access!;
    });
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  @override
  Future<String> accessToken(Set<String> requiredScopes) =>
      _serialized(requiredScopes);
  @override
  Future<String> refreshAfterUnauthorized(
    String rejectedAccessToken,
    Set<String> requiredScopes,
  ) => _serialized(requiredScopes, rejectedAccessToken);
}
