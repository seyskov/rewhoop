import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  for (final input in <(String, String, CoachConnectionIssue)>[
    ('https://api.openai.com/v1', '', CoachConnectionIssue.missingKey),
    ('https://api.openai.com/v1', '  ', CoachConnectionIssue.missingKey),
    ('not a URL', 'synthetic-key', CoachConnectionIssue.invalidEndpoint),
    (
      'ftp://example.test/v1',
      'synthetic-key',
      CoachConnectionIssue.invalidEndpoint,
    ),
    (
      'https://user:password@example.test/v1',
      'synthetic-key',
      CoachConnectionIssue.invalidEndpoint,
    ),
    (
      'https://example.test/v1?key=example',
      'synthetic-key',
      CoachConnectionIssue.invalidEndpoint,
    ),
    (
      'http://provider.example/v1',
      'synthetic-key',
      CoachConnectionIssue.insecureRemote,
    ),
  ]) {
    test(
      'invalid model discovery is refused before HTTP: ${input.$1}',
      () async {
        var requests = 0;
        final client = MockClient((_) async {
          requests++;
          return http.Response('{"data":[]}', 200);
        });
        addTearDown(client.close);
        expect(
          coachConnectionIssue(baseUrl: input.$1, apiKey: input.$2),
          input.$3,
        );
        await expectLater(
          CoachEngine.fetchModels(input.$1, input.$2, client: client),
          throwsA(
            isA<CoachException>().having(
              (e) => e.message,
              'message',
              input.$3.message,
            ),
          ),
        );
        expect(requests, 0);
      },
    );
  }

  for (final base in [
    'http://192.168.1.2:11434/v1/',
    'http://[::1]:11434/v1',
    'http://100.64.0.2:1234/v1',
  ]) {
    test('local model listing remains keyless: $base', () async {
      final client = MockClient((request) async {
        expect(request.url.path, '/v1/models');
        expect(request.headers, isNot(contains('authorization')));
        return http.Response('{"data":[{"id":"local-model"}]}', 200);
      });
      addTearDown(client.close);
      expect(await CoachEngine.fetchModels(base, '', client: client), [
        'local-model',
      ]);
    });
  }

  test(
    'blank base selects official OpenAI and sends only the trimmed key',
    () async {
      final client = MockClient((request) async {
        expect(request.url.toString(), 'https://api.openai.com/v1/models');
        expect(request.headers['authorization'], 'Bearer synthetic-key');
        return http.Response(
          '{"data":[{"id":"z"},{"id":"a"},{"id":"a"}]}',
          200,
        );
      });
      addTearDown(client.close);
      expect(
        await CoachEngine.fetchModels('  ', ' synthetic-key ', client: client),
        ['a', 'z'],
      );
    },
  );

  for (final payload in [
    '{}',
    '[]',
    '<html>not an API</html>',
    '{"data":null}',
    '{"data":["not a model"]}',
    '{"data":[{"id":42}]}',
    '{"data":[{"id":""}]}',
  ]) {
    test(
      'malformed model list is an error, not fabricated availability: $payload',
      () async {
        final client = MockClient((_) async => http.Response(payload, 200));
        addTearDown(client.close);
        await expectLater(
          CoachEngine.fetchModels(
            'https://provider.example/v1',
            'synthetic-key',
            client: client,
          ),
          throwsA(isA<CoachException>()),
        );
      },
    );
  }

  test('an empty valid list remains empty for manual model entry', () async {
    final client = MockClient((_) async => http.Response('{"data":[]}', 200));
    addTearDown(client.close);
    expect(
      await CoachEngine.fetchModels(
        'https://provider.example/v1',
        'synthetic-key',
        client: client,
      ),
      isEmpty,
    );
  });

  test(
    'Anthropic Models uses native headers and bounded encoded pagination',
    () async {
      var page = 0;
      final client = MockClient((request) async {
        expect(request.headers['x-api-key'], 'synthetic-key');
        expect(request.headers['anthropic-version'], '2023-06-01');
        expect(request.headers, isNot(contains('authorization')));
        if (page++ == 0) {
          expect(request.url.queryParameters['limit'], '1000');
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 'claude-b'},
              ],
              'has_more': true,
              'last_id': 'cursor/with?chars',
            }),
            200,
          );
        }
        expect(request.url.queryParameters['after_id'], 'cursor/with?chars');
        return http.Response(
          '{"data":[{"id":"claude-a"}],"has_more":false}',
          200,
        );
      });
      addTearDown(client.close);
      expect(
        await CoachEngine.fetchModels(
          'https://api.anthropic.com/v1',
          'synthetic-key',
          client: client,
        ),
        ['claude-a', 'claude-b'],
      );
      expect(page, 2);
    },
  );

  test(
    'repeating pagination cursor aborts instead of looping or returning a partial list',
    () async {
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response(
          '{"data":[{"id":"a"}],"has_more":true,"last_id":"same"}',
          200,
        );
      });
      addTearDown(client.close);
      await expectLater(
        CoachEngine.fetchModels(
          'https://api.anthropic.com/v1',
          'synthetic-key',
          client: client,
        ),
        throwsA(isA<CoachException>()),
      );
      expect(requests, 2);
    },
  );

  for (final status in [400, 401, 403, 404, 429, 500]) {
    test(
      'model/chat HTTP $status never exposes a reflected secret or prompt',
      () async {
        const secret = 'synthetic-private-key-do-not-show';
        const privateText = 'synthetic-sensitive-prompt-do-not-show';
        final client = MockClient(
          (_) async => http.Response(
            jsonEncode({
              'error': {'message': '$secret $privateText'},
            }),
            status,
          ),
        );
        addTearDown(client.close);
        void check(Object error) {
          expect(error, isA<CoachException>());
          expect('$error', contains('$status'));
          expect('$error', isNot(contains(secret)));
          expect('$error', isNot(contains(privateText)));
          expect('$error', isNot(contains('"message"')));
        }

        try {
          await CoachEngine.fetchModels(
            'https://api.openai.com/v1',
            secret,
            client: client,
          );
          fail('Expected model-list failure');
        } catch (error) {
          check(error);
        }
        final config = CoachConfig();
        addTearDown(config.dispose);
        await config.save(baseUrl: 'https://provider.example/v1', apiKey: secret, model: 'synthetic-model');
        try {
          await CoachEngine.postChat(config, {
            'model': config.model,
            'messages': [
              {'role': 'user', 'content': privateText},
            ],
          }, client: client);
          fail('Expected chat failure');
        } catch (error) {
          check(error);
        }
      },
    );
  }

  test('unsupported URL schemes cannot crash endpoint-origin comparison', () {
    expect(
      coachEndpointOrigin('ftp://provider.example/v1'),
      'ftp://provider.example/v1',
    );
  });
}
