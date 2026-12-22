import 'dart:async';

/// No OAuth client secret belongs in this app. A native OAuth/broker adapter
/// must implement these callbacks and persist tokens in platform secure storage.
abstract interface class WhoopTokenProvider {
  Future<String> accessToken(Set<String> requiredScopes);
  Future<String> refreshAfterUnauthorized(
    String rejectedAccessToken,
    Set<String> requiredScopes,
  );
}

enum WhoopAuthFailure {
  notConnected,
  scopeMissing,
  refreshUnavailable,
  refreshFailed,
  persistenceFailed,
}

class WhoopAuthException implements Exception {
  const WhoopAuthException(this.failure);
  final WhoopAuthFailure failure;
  @override
  String toString() => 'WHOOP authorization: ${failure.name}';
}

class WhoopCredentials {
  WhoopCredentials({
    required this.accessToken,
    required this.expiresAt,
    required Set<String> scopes,
    this.refreshToken,
  }) : scopes = Set.unmodifiable(scopes) {
    if (accessToken.trim().isEmpty) {
      throw const WhoopAuthException(WhoopAuthFailure.notConnected);
    }
  }
  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;
  final Set<String> scopes;
  @override
  String toString() => 'WhoopCredentials(redacted)';
}

typedef WhoopCredentialLoader = Future<WhoopCredentials?> Function();
typedef WhoopCredentialSaver = Future<void> Function(WhoopCredentials);
typedef WhoopCredentialRefresher = Future<WhoopCredentials> Function(String);

/// Serializes rotation for one account connection. Concurrent 401 responses
/// cannot both consume the same one-use refresh token. Save completes before a
/// new access token is returned. This class neither logs nor exports secrets.
class SerializedWhoopTokenProvider implements WhoopTokenProvider {
  SerializedWhoopTokenProvider({
    required WhoopCredentialLoader load,
    required WhoopCredentialSaver save,
    required WhoopCredentialRefresher refresh,
    DateTime Function()? now,
    this.expiryLeeway = const Duration(seconds: 30),
  }) : _load = load,
       _save = save,
       _refresh = refresh,
       _now = now ?? DateTime.now;
  final WhoopCredentialLoader _load;
  final WhoopCredentialSaver _save;
  final WhoopCredentialRefresher _refresh;
  final DateTime Function() _now;
  final Duration expiryLeeway;
  Future<void> _tail = Future.value();
  bool _persistenceBroken = false;

  @override
  Future<String> accessToken(Set<String> requiredScopes) =>
      _serialized(() => _get(requiredScopes));

  @override
  Future<String> refreshAfterUnauthorized(
    String rejectedAccessToken,
    Set<String> requiredScopes,
  ) => _serialized(() => _get(requiredScopes, rejected: rejectedAccessToken));

  Future<T> _serialized<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<String> _get(Set<String> scopes, {String? rejected}) async {
    if (_persistenceBroken) {
      throw const WhoopAuthException(WhoopAuthFailure.persistenceFailed);
    }
    WhoopCredentials? current;
    try {
      current = await _load();
    } catch (_) {
      throw const WhoopAuthException(WhoopAuthFailure.notConnected);
    }
    if (current == null) {
      throw const WhoopAuthException(WhoopAuthFailure.notConnected);
    }
    if (!current.scopes.containsAll(scopes)) {
      throw const WhoopAuthException(WhoopAuthFailure.scopeMissing);
    }
    final expired = !current.expiresAt.isAfter(_now().add(expiryLeeway));
    final wasRejected = rejected != null && current.accessToken == rejected;
    if (!expired && !wasRejected) return current.accessToken;
    final refreshToken = current.refreshToken;
    if (refreshToken == null || refreshToken.trim().isEmpty) {
      throw const WhoopAuthException(WhoopAuthFailure.refreshUnavailable);
    }
    WhoopCredentials fresh;
    try {
      fresh = await _refresh(refreshToken);
    } on WhoopAuthException {
      rethrow;
    } catch (_) {
      throw const WhoopAuthException(WhoopAuthFailure.refreshFailed);
    }
    if (fresh.refreshToken == null ||
        fresh.refreshToken!.trim().isEmpty ||
        !fresh.scopes.containsAll(scopes) ||
        !fresh.expiresAt.isAfter(_now().add(expiryLeeway))) {
      throw const WhoopAuthException(WhoopAuthFailure.refreshFailed);
    }
    try {
      await _save(fresh);
    } catch (_) {
      // WHOOP has already rotated the refresh token. Do not keep retrying the
      // invalid previous token or hand out a credential that was not saved.
      _persistenceBroken = true;
      throw const WhoopAuthException(WhoopAuthFailure.persistenceFailed);
    }
    return fresh.accessToken;
  }
}
