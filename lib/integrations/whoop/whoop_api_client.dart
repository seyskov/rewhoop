import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;

import 'whoop_auth.dart';
import 'whoop_models.dart';

enum WhoopApiFailure {
  unauthorized,
  forbidden,
  rateLimited,
  server,
  transport,
  invalidResponse,
  otherStatus,
}

class WhoopApiException implements Exception {
  const WhoopApiException(this.failure, {this.statusCode, this.retryAfter});
  final WhoopApiFailure failure;
  final int? statusCode;
  final Duration? retryAfter;
  // Health responses, bearer tokens, pagination tokens and URLs are omitted.
  @override
  String toString() => 'WHOOP API: ${failure.name}';
}

class WhoopQueryWindow {
  WhoopQueryWindow({required DateTime start, required DateTime end})
    : start = start.toUtc(),
      end = end.toUtc() {
    if (!this.start.isBefore(this.end)) {
      throw ArgumentError('WHOOP history window must have start before end');
    }
  }
  final DateTime start;
  final DateTime end;
  bool sameAs(WhoopQueryWindow other) =>
      start == other.start && end == other.end;
}

/// Read-only v2 client, fixed to WHOOP's official HTTPS API origin. It has no
/// background scheduler, account discovery or token-exchange client secret.
class WhoopApiClient {
  WhoopApiClient({
    required http.Client transport,
    required WhoopTokenProvider tokens,
    this.timeout = const Duration(seconds: 20),
    this.maxBodyBytes = 1024 * 1024,
  }) : _http = transport,
       _tokens = tokens {
    if (timeout <= Duration.zero || maxBodyBytes <= 0) {
      throw ArgumentError('WHOOP request bounds must be positive');
    }
  }
  final http.Client _http;
  final WhoopTokenProvider _tokens;
  final Duration timeout;
  final int maxBodyBytes;

  Future<WhoopPage> fetchPage(
    WhoopCollection collection,
    WhoopQueryWindow window, {
    String? nextToken,
    int limit = 25,
  }) async {
    if (limit < 1 || limit > 25) throw RangeError.range(limit, 1, 25, 'limit');
    final scopes = {collection.scope};
    final token = await _tokens.accessToken(scopes);
    var response = await _send(
      collection,
      window,
      token,
      nextToken: nextToken,
      limit: limit,
    );
    if (response.statusCode == 401) {
      final fresh = await _tokens.refreshAfterUnauthorized(token, scopes);
      response = await _send(
        collection,
        window,
        fresh,
        nextToken: nextToken,
        limit: limit,
      );
    }
    final status = response.statusCode;
    if (status != 200) {
      final retrySeconds = int.tryParse(response.headers['retry-after'] ?? '');
      throw WhoopApiException(
        switch (status) {
          401 => WhoopApiFailure.unauthorized,
          403 => WhoopApiFailure.forbidden,
          429 => WhoopApiFailure.rateLimited,
          >= 500 => WhoopApiFailure.server,
          _ => WhoopApiFailure.otherStatus,
        },
        statusCode: status,
        retryAfter: retrySeconds != null && retrySeconds >= 0
            ? Duration(seconds: retrySeconds)
            : null,
      );
    }
    if (response.bodyBytes.length > maxBodyBytes) {
      throw const WhoopApiException(WhoopApiFailure.invalidResponse);
    }
    final contentType = response.headers['content-type'];
    if (contentType != null &&
        !contentType.toLowerCase().split(';').first.trim().endsWith('/json')) {
      throw const WhoopApiException(WhoopApiFailure.invalidResponse);
    }
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body is! Map<String, dynamic>) {
        throw const WhoopFormatException('response');
      }
      return WhoopPage.fromJson(collection, body, maxRecords: limit);
    } on WhoopFormatException {
      rethrow;
    } catch (_) {
      throw const WhoopApiException(WhoopApiFailure.invalidResponse);
    }
  }

  Future<http.Response> _send(
    WhoopCollection collection,
    WhoopQueryWindow window,
    String token, {
    String? nextToken,
    required int limit,
  }) async {
    if (token.trim().isEmpty) {
      throw const WhoopAuthException(WhoopAuthFailure.notConnected);
    }
    final uri =
        Uri.https('api.prod.whoop.com', '/developer/v2${collection.path}', {
          'start': window.start.toIso8601String(),
          'end': window.end.toIso8601String(),
          'limit': limit.toString(),
          if (nextToken != null && nextToken.isNotEmpty) 'nextToken': nextToken,
        });
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
        });
      final response = await _http.send(request).timeout(timeout);
      return await http.Response.fromStream(response).timeout(timeout);
    } catch (_) {
      throw const WhoopApiException(WhoopApiFailure.transport);
    }
  }
}
