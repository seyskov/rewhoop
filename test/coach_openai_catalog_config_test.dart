import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/coach/openai_model_catalog.dart';
import 'helpers/openai_catalog_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
    'no verified cache means no current-model claim or outbound request',
    () async {
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      expect(cfg.configured, isFalse);
      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        return http.Response('{}', 200);
      });
      addTearDown(client.close);
      await expectLater(
        CoachEngine.postChat(cfg, {
          'model': cfg.model,
          'messages': [],
        }, client: client),
        throwsA(
          isA<CoachException>().having(
            (e) => e.message,
            'safe explanation',
            openAiCatalogUnavailableMessage,
          ),
        ),
      );
      expect(calls, 0);
    },
  );

  test(
    'cache intersection ranks cost first and never invents availability',
    () async {
      SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.load();
      expect(
        cfg.selectableOpenAiModels([
          'gpt-4.1',
          ...syntheticCurrentModels.reversed,
          'gpt-6-luna-2026-01-01',
          'gpt-image-x',
          'unknown-future',
        ]),
        syntheticCurrentModels,
      );
      expect(cfg.selectableOpenAiModels(['gpt-4o', 'gpt-image-x']), isEmpty);
      expect(cfg.model, isEmpty);
    },
  );

  test(
    'a saved legacy model is preserved as a draft, never silently upgraded',
    () async {
      SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-4.1-mini', apiKey: 'synthetic-key');
      expect(cfg.model, 'gpt-4.1-mini');
      expect(cfg.configured, isFalse);
      expect(cfg.openAiModelIssue(cfg.model), openAiReselectModelMessage);
    },
  );

  test(
    'future verified family becomes usable through refresh without static code changes',
    () async {
      SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
      final cfg = CoachConfig(
        catalogClient: syntheticCatalogClient(ids: ['gpt-7-example']),
      );
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      expect(cfg.configured, isTrue);
      await cfg.refreshOpenAiCatalog(force: true);
      expect(cfg.openAiCatalog!.entries.single.id, 'gpt-7-example');
      expect(cfg.model, 'gpt-6-luna');
      expect(cfg.configured, isFalse);
      await cfg.save(model: 'gpt-7-example');
      expect(cfg.configured, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(
        OpenAiModelCatalogSnapshot.fromJson(
          jsonDecode(prefs.getString(CoachConfig.openAiCatalogPreferenceKey)!),
        ).entries.single.id,
        'gpt-7-example',
      );
    },
  );

  test(
    'fresh metadata cache avoids network; forced refresh fetches it',
    () async {
      SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
      var calls = 0;
      final client = OpenAiModelCatalogClient(
        transport: MockClient((_) async {
          calls++;
          throw StateError('synthetic offline');
        }),
      );
      final cfg = CoachConfig(catalogClient: client);
      addTearDown(cfg.dispose);
      await cfg.refreshOpenAiCatalog();
      expect(calls, 0);
      expect(cfg.openAiCatalogStale, isFalse);
      await cfg.refreshOpenAiCatalog(force: true);
      expect(calls, 1);
      expect(cfg.openAiCatalogStale, isTrue);
      expect(cfg.openAiCatalog!.entries, hasLength(4));
    },
  );

  test(
    'expired cache refresh failure retains a visible last-good snapshot and selected model',
    () async {
      SharedPreferences.setMockInitialValues(
        syntheticCatalogPreferences(
          at: DateTime.now().toUtc().subtract(const Duration(days: 2)),
        ),
      );
      final cfg = CoachConfig(
        catalogClient: OpenAiModelCatalogClient(
          transport: MockClient(
            (_) async => http.Response('not markdown', 500),
          ),
        ),
      );
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      await cfg.refreshOpenAiCatalog();
      expect(cfg.openAiCatalogStale, isTrue);
      expect(cfg.configured, isTrue);
      expect(cfg.model, 'gpt-6-luna');
    },
  );

  test(
    'failed metadata without cache does not fall back to authenticated model IDs',
    () async {
      final cfg = CoachConfig(
        catalogClient: OpenAiModelCatalogClient(
          transport: MockClient(
            (_) async => http.Response('not markdown', 500),
          ),
        ),
      );
      addTearDown(cfg.dispose);
      expect(await cfg.refreshOpenAiCatalog(), isNull);
      expect(cfg.selectableOpenAiModels(syntheticCurrentModels), isEmpty);
    },
  );

  test(
    'other compatible providers retain arbitrary model IDs and chosen transport',
    () async {
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(
        baseUrl: 'https://provider.example/v1',
        model: 'legacy-or-local',
        apiKey: 'synthetic-key',
        api: CoachApi.chatCompletions,
      );
      expect(cfg.configured, isTrue);
      expect(cfg.openAiModelIssue('anything'), isNull);
    },
  );

  test(
    'official current models use Responses and strip unsupported sampling even after a saved Chat override',
    () async {
      SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', api: CoachApi.chatCompletions);
      final client = MockClient((request) async {
        expect(request.url.path, '/v1/responses');
        final body = jsonDecode(request.body) as Map;
        for (final key in [
          'temperature',
          'top_p',
          'top_logprobs',
          'logprobs',
        ]) {
          expect(body, isNot(contains(key)));
        }
        return http.Response(
          '{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"synthetic"}]}]}',
          200,
        );
      });
      addTearDown(client.close);
      await CoachEngine.postChat(cfg, {
        'model': cfg.model,
        'messages': [
          {'role': 'user', 'content': 'synthetic'},
        ],
        'temperature': 0.5,
        'top_p': 0.8,
        'top_logprobs': 3,
        'logprobs': true,
      }, client: client);
    },
  );
}
