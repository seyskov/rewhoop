import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'helpers/openai_catalog_fixture.dart';

Finder _field(String label) => find.descendant(
  of: find.ancestor(
    of: find.text(label.toUpperCase()),
    matching: find.byType(OsTextField),
  ),
  matching: find.byType(TextField),
);
Future<void> _reveal(WidgetTester t, Finder target) async {
  if (target.evaluate().isEmpty) {
    await t.scrollUntilVisible(
      target,
      200,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await t.ensureVisible(target);
  await t.pumpAndSettle();
}

Future<void> _enter(WidgetTester t, String label, String text) async {
  await _reveal(t, _field(label));
  await t.enterText(_field(label), text);
  await t.pumpAndSettle();
}

Future<void> _mount(WidgetTester t, CoachConfig cfg) async {
  t.view.physicalSize = const Size(1170, 2532);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    ChangeNotifierProvider<CoachConfig>.value(
      value: cfg,
      child: MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const CoachSetup(),
      ),
    ),
  );
  await t.pumpAndSettle();
  await _settleRequests(t);
}

Future<void> _settleRequests(WidgetTester t) async {
  for (var i = 0; i < 100; i++) {
    await t.pump(const Duration(milliseconds: 20));
    if (find.text('Asking…').evaluate().isEmpty &&
        find.text('Updating the OpenAI model catalogue…').evaluate().isEmpty) {
      return;
    }
  }
  expect(find.text('Asking…'), findsNothing);
}

Future<void> _list(WidgetTester t) async {
  await _reveal(t, find.text('List models'));
  await t.tap(find.text('List models'));
  await t.pumpAndSettle();
  await _settleRequests(t);
}

Future<void> _save(WidgetTester t) async {
  t.testTextInput.hide();
  await _reveal(t, find.text('Save'));
  await t.tap(find.text('Save'));
  await t.pumpAndSettle();
}

Future<void> _withModels(List<String> models, Future<void> Function() body) =>
    http.runWithClient(
      body,
      () => MockClient((request) async {
        expect(request.url.toString(), 'https://api.openai.com/v1/models');
        expect(request.headers['authorization'], contains('synthetic'));
        return http.Response(
          jsonEncode({
            'data': [
              for (final id in models) {'id': id},
            ],
          }),
          200,
        );
      }),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets(
    'only current available text models appear and typed legacy IDs cannot bypass',
    (t) async {
      final cfg = CoachConfig(catalogClient: SyntheticCatalogClient());
      addTearDown(cfg.dispose);
      await _withModels(
        [
          ...syntheticCurrentModels.reversed,
          'gpt-4.1',
          'gpt-image-2',
          'gpt-6-luna-2026-01-01',
          'unknown-future',
        ],
        () async {
          await _mount(t, cfg);
          await _enter(t, 'API key', 'synthetic-key');
          await _list(t);
          for (final id in syntheticCurrentModels) {
            await _reveal(t, find.text(id));
            expect(find.text(id), findsOneWidget);
          }
          expect(find.text('gpt-4.1'), findsNothing);
          expect(find.text('gpt-image-2'), findsNothing);
          expect(find.text('unknown-future'), findsNothing);
          expect(cfg.model, isEmpty);
          await _enter(t, 'Model', 'gpt-4.1');
          await _save(t);
          expect(cfg.model, isEmpty);
          expect(cfg.configured, isFalse);
        },
      );
    },
  );

  testWidgets(
    'no currently available models has no manual fallback or automatic selection',
    (t) async {
      final cfg = CoachConfig(catalogClient: SyntheticCatalogClient());
      addTearDown(cfg.dispose);
      await _withModels(['gpt-4.1', 'gpt-image-2'], () async {
        await _mount(t, cfg);
        await _enter(t, 'API key', 'synthetic-key');
        await _list(t);
        await _reveal(
          t,
          find.text(
            'Your API key lists none of the current supported OpenAI models.',
          ),
        );
        expect(find.text('gpt-6-luna'), findsNothing);
        await _enter(t, 'Model', 'gpt-6-luna');
        await _save(t);
        expect(cfg.model, isEmpty);
        expect(cfg.configured, isFalse);
      });
    },
  );

  testWidgets('saved obsolete model requires an explicit current selection', (
    t,
  ) async {
    final cfg = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(cfg.dispose);
    await cfg.save(model: 'gpt-4.1-mini', apiKey: 'synthetic-key');
    await _withModels(syntheticCurrentModels, () async {
      await _mount(t, cfg);
      await _list(t);
      expect(cfg.model, 'gpt-4.1-mini');
      expect(cfg.configured, isFalse);
      await _reveal(t, find.text('gpt-6-luna'));
      await t.tap(find.text('gpt-6-luna'));
      await t.pumpAndSettle();
      await _save(t);
      expect(cfg.model, 'gpt-6-luna');
      expect(cfg.configured, isTrue);
      expect(cfg.api, CoachApi.responses);
    });
  });

  testWidgets(
    'a newly featured future family updates without a binary and never auto-selects',
    (t) async {
      final cfg = CoachConfig(
        catalogClient: SyntheticCatalogClient(ids: ['gpt-7-example']),
      );
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      await _withModels(['gpt-7-example', 'gpt-6-luna', 'opaque'], () async {
        await _mount(t, cfg);
        await _list(t);
        await _reveal(t, find.text('gpt-7-example'));
        expect(cfg.model, 'gpt-6-luna');
        expect(cfg.configured, isFalse);
        expect(find.text('gpt-6-luna'), findsNothing);
        await t.tap(find.text('gpt-7-example'));
        await t.pumpAndSettle();
        await _save(t);
        expect(cfg.model, 'gpt-7-example');
        expect(cfg.configured, isTrue);
      });
    },
  );

  testWidgets(
    'setup automatically refreshes expired metadata and account availability',
    (t) async {
      SharedPreferences.setMockInitialValues(
        syntheticCatalogPreferences(
          at: DateTime.now().toUtc().subtract(const Duration(days: 2)),
        ),
      );
      final cfg = CoachConfig(
        catalogClient: SyntheticCatalogClient(ids: ['gpt-7-example']),
      );
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      await _withModels(['gpt-7-example', 'gpt-4.1'], () async {
        await _mount(t, cfg);
        await _reveal(t, find.text('gpt-7-example'));
        expect(cfg.model, 'gpt-6-luna');
        expect(cfg.configured, isFalse);
        expect(cfg.openAiCatalogStale, isFalse);
      });
    },
  );

  testWidgets(
    'failed metadata refresh visibly uses the last verified catalogue',
    (t) async {
      SharedPreferences.setMockInitialValues(
        syntheticCatalogPreferences(
          at: DateTime.now().toUtc().subtract(const Duration(days: 2)),
        ),
      );
      final cfg = CoachConfig(
        catalogClient: SyntheticCatalogClient(fail: true),
      );
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      await _withModels(['gpt-6-luna', 'gpt-4.1'], () async {
        await _mount(t, cfg);
        await _reveal(
          t,
          find.textContaining(
            'Could not update the catalogue. Last verified list:',
          ),
        );
        expect(cfg.model, 'gpt-6-luna');
        expect(cfg.configured, isTrue);
        expect(cfg.openAiCatalogStale, isTrue);
      });
    },
  );

  testWidgets(
    'no cache and failed metadata preserves stored selection with unavailable status',
    (t) async {
      SharedPreferences.setMockInitialValues({});
      final cfg = CoachConfig(
        catalogClient: SyntheticCatalogClient(fail: true),
      );
      addTearDown(cfg.dispose);
      await cfg.save(model: 'gpt-6-luna', apiKey: 'synthetic-key');
      await _mount(t, cfg);
      await _reveal(t, find.text(openAiCatalogUnavailableMessage));
      expect(cfg.model, 'gpt-6-luna');
      expect(cfg.configured, isFalse);
      expect(find.text(openAiReselectModelMessage), findsNothing);
      await _save(t);
      expect(cfg.model, 'gpt-6-luna');
    },
  );
}
