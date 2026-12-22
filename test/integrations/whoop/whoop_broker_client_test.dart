// All origins, credentials and payloads in this suite are synthetic.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:fake_async/fake_async.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'package:openstrap_edge/integrations/whoop/whoop_auth.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_broker_client.dart';

const _origin = 'https://broker.example';
const _pairing = 'synthetic-owner-pairing';
const _session = 'synthetic-broker-session-token';
const _verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
const _challenge = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';

Map<String, dynamic> _login() => {
  'session_id': 'synthetic-login-session',
  'authorization_url': Uri.https('api.prod.whoop.com', '/oauth/oauth2/auth', {
    'client_id': 'synthetic-client',
    'response_type': 'code',
    'state': 'synthetic-state',
    'scope': whoopImportScopes.join(' '),
    'redirect_uri': '$_origin/oauth/callback',
  }).toString(),
  'expires_at': DateTime.now()
      .toUtc()
      .add(const Duration(minutes: 10))
      .toIso8601String(),
};

Map<String, dynamic> _grant() => {
  'account_connection_key': 'synthetic-account-connection',
  'broker_session_token': _session,
  'scopes': whoopImportScopes.toList(),
};

Map<String, dynamic> _token({
  String access = 'synthetic-access-1',
  int version = 1,
}) => {
  'access_token': access,
  'expires_at': DateTime.now()
      .toUtc()
      .add(const Duration(hours: 1))
      .toIso8601String(),
  'token_version': version,
  'scopes': whoopImportScopes.toList(),
};

http.Response _json(Object? value, [int status = 200]) => http.Response(
  jsonEncode(value),
  status,
  headers: {'content-type': 'application/json'},
);

Matcher _brokerError(String code) =>
    isA<WhoopBrokerException>().having((e) => e.code, 'safe error code', code);

WhoopBrokerClient _broker(
  Future<http.Response> Function(http.Request) handler,
) {
  final client = MockClient(handler);
  addTearDown(client.close);
  return WhoopBrokerClient(baseUrl: _origin, transport: client);
}

class _StreamClient extends http.BaseClient {
  _StreamClient(this.body);
  final Stream<List<int>> body;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(body, 200);
}

void main() {
  group('origin and handoff proof', () {
    for (final origin in [
      '',
      'not a URL',
      'http://broker.example',
      'ftp://broker.example',
      'https:///missing',
      'https://user:password@broker.example',
      'https://broker.example/path',
      'https://broker.example?secret=x',
      'https://broker.example#fragment',
    ]) {
      test('rejects non-origin before transport: $origin', () {
        final transport = MockClient(
          (_) async => fail('Must not contact server'),
        );
        addTearDown(transport.close);
        expect(
          () => WhoopBrokerClient(baseUrl: origin, transport: transport),
          throwsA(_brokerError('https_origin_required')),
        );
      });
    }

    test('normalizes an HTTPS origin, retaining an explicit owner port', () {
      final transport = MockClient((_) async => fail('No request expected'));
      addTearDown(transport.close);
      final broker = WhoopBrokerClient(
        baseUrl: ' https://broker.example:8443/ ',
        transport: transport,
      );
      expect(broker.base.toString(), 'https://broker.example:8443');
    });

    test(
      'S256 matches RFC 7636 appendix B and random verifiers are URL safe',
      () {
        // https://www.rfc-editor.org/rfc/rfc7636#appendix-B
        expect(whoopChallenge(_verifier), _challenge);
        final values = List.generate(16, (_) => newWhoopVerifier());
        expect(values.toSet(), hasLength(values.length));
        for (final value in values) {
          expect(value.length, inInclusiveRange(43, 128));
          expect(value, matches(RegExp(r'^[A-Za-z0-9_-]+$')));
        }
      },
    );

    test(
      'start sends only challenge and explicit read scopes; never the verifier',
      () async {
        final login = _login();
        final broker = _broker((request) async {
          expect(request.method, 'POST');
          expect(request.url.toString(), '$_origin/v1/auth/sessions');
          expect(request.followRedirects, isFalse);
          expect(request.headers['authorization'], 'Bearer $_pairing');
          final body = jsonDecode(request.body) as Map;
          expect(body.keys.toSet(), {
            'code_challenge',
            'code_challenge_method',
            'scopes',
          });
          expect(body['code_challenge'], _challenge);
          expect(body['code_challenge_method'], 'S256');
          expect((body['scopes'] as List).toSet(), whoopImportScopes);
          expect(request.body, isNot(contains(_verifier)));
          return _json(login, 201);
        });
        expect(await broker.start(_pairing, _verifier), login);
      },
    );

    for (final url in [
      'http://api.prod.whoop.com/oauth/oauth2/auth',
      'https://api.prod.whoop.com.evil.example/oauth/oauth2/auth',
      'https://evil-api.prod.whoop.com/oauth/oauth2/auth',
      'https://api.prod.whoop.com:8443/oauth/oauth2/auth',
      'https://user:password@api.prod.whoop.com/oauth/oauth2/auth',
      'https://api.prod.whoop.com/oauth/not-auth',
    ]) {
      test(
        'refuses an authorization URL outside the exact WHOOP endpoint: $url',
        () async {
          final broker = _broker(
            (_) async => _json({..._login(), 'authorization_url': url}),
          );
          await expectLater(
            broker.start(_pairing, _verifier),
            throwsA(_brokerError('invalid_response')),
          );
        },
      );
    }

    for (final field in ['session_id', 'authorization_url', 'expires_at']) {
      for (final value in [null, '', 42, <Object>[]]) {
        test(
          'malformed auth session $field=$value is a redacted error',
          () async {
            final broker = _broker(
              (_) async => _json({..._login(), field: value}),
            );
            await expectLater(
              broker.start(_pairing, _verifier),
              throwsA(_brokerError('invalid_response')),
            );
          },
        );
      }
    }
  });

  group('bounded authenticated transport', () {
    test('blank pairing/session credentials fail before network', () async {
      final broker = _broker((_) async => fail('No unauthenticated request'));
      await expectLater(
        broker.start('  ', _verifier),
        throwsA(_brokerError('authorization_required')),
      );
      await expectLater(
        broker.token(''),
        throwsA(_brokerError('authorization_required')),
      );
      await expectLater(
        broker.disconnect('  '),
        throwsA(_brokerError('authorization_required')),
      );
    });

    test(
      'redirects are refused and credential requests are not replayed',
      () async {
        var requests = 0;
        final broker = _broker((request) async {
          requests++;
          expect(request.followRedirects, isFalse);
          return http.Response(
            'synthetic secret $_session',
            302,
            headers: {'location': 'https://attacker.example/collect'},
          );
        });
        await expectLater(
          broker.token(_session),
          throwsA(_brokerError('request_rejected')),
        );
        expect(requests, 1);
      },
    );

    for (final entry in {
      400: 'request_rejected',
      401: 'authorization_required',
      403: 'authorization_required',
      409: 'login_expired',
      410: 'login_expired',
      429: 'rate_limited',
      500: 'server_unavailable',
      503: 'server_unavailable',
    }.entries) {
      test(
        'HTTP ${entry.key} never displays reflected credentials/body',
        () async {
          final broker = _broker(
            (_) async => _json({
              'error': '$_pairing $_session synthetic-private-health-content',
            }, entry.key),
          );
          try {
            await broker.token(_session);
            fail('Expected failure');
          } catch (error) {
            expect(error, _brokerError(entry.value));
            expect('$error', isNot(contains(_pairing)));
            expect('$error', isNot(contains(_session)));
            expect(
              '$error',
              isNot(contains('synthetic-private-health-content')),
            );
          }
        },
      );
    }

    test(
      'transport exceptions do not echo a credential or endpoint detail',
      () async {
        final broker = _broker(
          (_) async => throw StateError('$_session private-server-detail'),
        );
        await expectLater(
          broker.token(_session),
          throwsA(_brokerError('connection_failed')),
        );
      },
    );

    for (final body in [
      '[]',
      'null',
      '"text"',
      '<html>synthetic-private</html>',
    ]) {
      test(
        'non-map JSON or non-JSON is refused without response data: $body',
        () async {
          final broker = _broker((_) async => http.Response(body, 200));
          await expectLater(
            broker.token(_session),
            throwsA(isA<WhoopBrokerException>()),
          );
        },
      );
    }

    test('stream is capped at 64 KiB and cancelled on overflow', () async {
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      final transport = _StreamClient(body.stream);
      addTearDown(transport.close);
      final broker = WhoopBrokerClient(baseUrl: _origin, transport: transport);
      final result = broker.token(_session);
      final check = expectLater(
        result,
        throwsA(_brokerError('invalid_response')),
      );
      body.add(List.filled(32768, 32));
      body.add(List.filled(32769, 32));
      await check;
      expect(cancelled, isTrue);
      await body.close();
    });

    test(
      'disconnect posts a session-authenticated request with no token in its body',
      () async {
        final broker = _broker((request) async {
          expect(request.url.path, '/v1/disconnect');
          expect(request.headers['authorization'], 'Bearer $_session');
          expect(jsonDecode(request.body), isEmpty);
          return _json({'disconnected': true, 'revocation_pending': false});
        });
        expect(await broker.disconnect(_session), isTrue);
      },
    );
  });

  test('server pending revocation is not reported as revoked', () async {
    final broker = _broker(
      (_) async => _json({'disconnected': true, 'revocation_pending': true}),
    );
    expect(await broker.disconnect(_session), isFalse);
  });

  test('ambiguous revocation response is refused', () async {
    final broker = _broker((_) async => _json({'disconnected': true}));
    await expectLater(
      broker.disconnect(_session),
      throwsA(_brokerError('invalid_response')),
    );
  });

  test(
    'trickling body has a total deadline and its subscription is cancelled',
    () {
      fakeAsync((clock) {
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );
        final transport = _StreamClient(body.stream);
        final broker = WhoopBrokerClient(
          baseUrl: _origin,
          transport: transport,
        );
        Object? failure;
        unawaited(
          broker
              .token(_session)
              .then<void>(
                (_) => fail('Expected deadline'),
                onError: (Object error) => failure = error,
              ),
        );
        clock.flushMicrotasks();
        body.add([32]);
        clock.flushMicrotasks();
        clock.elapse(const Duration(seconds: 20));
        body.add([32]);
        clock.flushMicrotasks();
        clock.elapse(const Duration(seconds: 6));
        clock.flushMicrotasks();
        expect(failure, _brokerError('connection_failed'));
        expect(cancelled, isTrue);
        unawaited(body.close());
        transport.close();
      });
    },
  );

  group('handoff', () {
    test('202 pending does not produce a connection', () async {
      final broker = _broker((request) async {
        expect(request.url.path, '/v1/auth/handoff');
        expect(request.headers['authorization'], 'Bearer $_pairing');
        expect(jsonDecode(request.body), {
          'session_id': 'synthetic-login-session',
          'code_verifier': _verifier,
        });
        return _json({}, 202);
      });
      expect(
        await broker.handoff(_pairing, 'synthetic-login-session', _verifier),
        isNull,
      );
    });

    test(
      'completed handoff returns only a scoped broker connection fixture',
      () async {
        final grant = _grant();
        final broker = _broker((_) async => _json(grant));
        expect(
          await broker.handoff(_pairing, 'synthetic-login-session', _verifier),
          grant,
        );
      },
    );

    for (final entry in <String, Object?>{
      'missing connection': null,
      'blank connection': '',
      'number connection': 42,
    }.entries) {
      test('handoff rejects ${entry.key}', () async {
        final broker = _broker(
          (_) async =>
              _json({..._grant(), 'account_connection_key': entry.value}),
        );
        await expectLater(
          broker.handoff(_pairing, 'session', _verifier),
          throwsA(_brokerError('invalid_response')),
        );
      });
    }

    for (final fields in <Map<String, Object?>>[
      {'broker_session_token': ''},
      {'broker_session_token': null},
      {'scopes': null},
      {'scopes': 'read:cycles'},
      {
        'scopes': ['read:cycles'],
      },
    ]) {
      test(
        'handoff rejects incomplete session/scope payload: ${fields.keys}',
        () async {
          final broker = _broker((_) async => _json({..._grant(), ...fields}));
          await expectLater(
            broker.handoff(_pairing, 'session', _verifier),
            throwsA(_brokerError('invalid_response')),
          );
        },
      );
    }
  });

  group('serialized versioned access', () {
    test(
      'concurrent access loads once; concurrent same-token 401 refreshes exactly once',
      () async {
        final requests = <Map<String, dynamic>>[];
        final firstGate = Completer<void>();
        final started = Completer<void>();
        final broker = _broker((request) async {
          expect(request.url.path, '/v1/token');
          expect(request.headers['authorization'], 'Bearer $_session');
          requests.add(jsonDecode(request.body) as Map<String, dynamic>);
          if (requests.length == 1) {
            started.complete();
            await firstGate.future;
            return _json(_token());
          }
          return _json(_token(access: 'synthetic-access-2', version: 2));
        });
        final provider = WhoopBrokerTokenProvider(
          broker: broker,
          sessionToken: _session,
        );
        final first = provider.accessToken({'read:cycles'});
        final second = provider.accessToken({'read:sleep'});
        await started.future;
        expect(requests, hasLength(1));
        firstGate.complete();
        expect(await Future.wait([first, second]), [
          'synthetic-access-1',
          'synthetic-access-1',
        ]);
        expect(requests, [isEmpty]);
        expect(
          await Future.wait([
            provider.refreshAfterUnauthorized('synthetic-access-1', {
              'read:cycles',
            }),
            provider.refreshAfterUnauthorized('synthetic-access-1', {
              'read:sleep',
            }),
          ]),
          ['synthetic-access-2', 'synthetic-access-2'],
        );
        expect(requests, [
          isEmpty,
          {'force_refresh': true, 'token_version': 1},
        ]);
        expect(
          await provider.refreshAfterUnauthorized('stale-unknown-token', {
            'read:sleep',
          }),
          'synthetic-access-2',
        );
        expect(requests, hasLength(2));
      },
    );

    test(
      'expiry inside the 30-second leeway fetches another server token',
      () async {
        var calls = 0;
        final broker = _broker((_) async {
          calls++;
          return _json(
            calls == 1
                ? {
                    ..._token(),
                    'expires_at': DateTime.now()
                        .toUtc()
                        .add(const Duration(seconds: 10))
                        .toIso8601String(),
                  }
                : _token(access: 'synthetic-access-2', version: 2),
          );
        });
        final provider = WhoopBrokerTokenProvider(
          broker: broker,
          sessionToken: _session,
        );
        await provider.accessToken({'read:cycles'});
        expect(
          await provider.accessToken({'read:cycles'}),
          'synthetic-access-2',
        );
        expect(calls, 2);
      },
    );

    for (final fields in <Map<String, Object?>>[
      {'access_token': ''},
      {'access_token': '   '},
      {'access_token': 42},
      {'expires_at': 'invalid'},
      {'expires_at': '2000-01-01T00:00:00Z'},
      {'token_version': 0},
      {'token_version': -1},
      {'token_version': '1'},
      {'scopes': null},
      {
        'scopes': [1],
      },
    ]) {
      test(
        'malformed token cannot become an access credential: $fields',
        () async {
          final broker = _broker((_) async => _json({..._token(), ...fields}));
          final provider = WhoopBrokerTokenProvider(
            broker: broker,
            sessionToken: _session,
          );
          await expectLater(
            provider.accessToken({'read:cycles'}),
            throwsA(_brokerError('invalid_response')),
          );
        },
      );
    }

    test(
      'missing read permission is reported without returning an access token',
      () async {
        final broker = _broker(
          (_) async => _json({
            ..._token(),
            'scopes': ['read:cycles'],
          }),
        );
        final provider = WhoopBrokerTokenProvider(
          broker: broker,
          sessionToken: _session,
        );
        await expectLater(
          provider.accessToken({'read:sleep'}),
          throwsA(
            isA<WhoopAuthException>().having(
              (e) => e.failure,
              'failure',
              WhoopAuthFailure.scopeMissing,
            ),
          ),
        );
      },
    );

    test('a failed request does not poison the serialized queue', () async {
      var calls = 0;
      final broker = _broker(
        (_) async =>
            ++calls == 1 ? _json({'error': _session}, 503) : _json(_token()),
      );
      final provider = WhoopBrokerTokenProvider(
        broker: broker,
        sessionToken: _session,
      );
      await expectLater(
        provider.accessToken({'read:cycles'}),
        throwsA(_brokerError('server_unavailable')),
      );
      expect(await provider.accessToken({'read:cycles'}), 'synthetic-access-1');
      expect(calls, 2);
    });
  });
}
