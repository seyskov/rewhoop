import 'helpers/openai_catalog_fixture.dart';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _mount(
  WidgetTester tester,
  CoachConfig config, {
  bool pushed = false,
}) async {
  tester.view.physicalSize = const Size(390 * 3, 844 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ChangeNotifierProvider<CoachConfig>.value(
      value: config,
      child: MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: pushed
            ? const Scaffold(body: Text('Parent screen'))
            : CoachSetup(key: UniqueKey()),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (pushed) {
    Navigator.of(
      tester.element(find.text('Parent screen')),
    ).push(MaterialPageRoute<void>(builder: (_) => const CoachSetup()));
    await tester.pumpAndSettle();
  }
}

Finder get _apiField => find.byType(DropdownButton<CoachApi>);

CoachApi? _selectedApi(WidgetTester tester) =>
    tester.widget<DropdownButton<CoachApi>>(_apiField).value;

Finder _textField(String label) => find.descendant(
  of: find.ancestor(
    of: find.text(label.toUpperCase()),
    matching: find.byType(OsTextField),
  ),
  matching: find.byType(TextField),
);

Future<void> _chooseApi(WidgetTester tester, CoachApi api) async {
  await tester.ensureVisible(_apiField);
  await tester.pumpAndSettle();
  await tester.tap(_apiField);
  await tester.pumpAndSettle();
  await tester.tap(
    find
        .text(api == CoachApi.responses ? 'Responses' : 'Chat Completions')
        .last,
  );
  await tester.pumpAndSettle();
}

Future<void> _preset(WidgetTester tester, String name) async {
  final scrollable = tester.state<ScrollableState>(
    find.byType(Scrollable).first,
  );
  scrollable.position.jumpTo(0);
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(name));
  await tester.pumpAndSettle();
  await tester.tap(find.text(name));
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String label, String value) async {
  await _reveal(tester, _textField(label));
  await tester.pumpAndSettle();
  await tester.enterText(_textField(label), value);
  await tester.pumpAndSettle();
}

Future<void> _reveal(WidgetTester tester, Finder target) async {
  // The settings ListView only builds children around the visible viewport.
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      target,
      200,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await tester.ensureVisible(target);
}

Future<void> _save(WidgetTester tester) async {
  tester.testTextInput.hide();
  await _reveal(tester, find.text('Save'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues(syntheticCatalogPreferences());
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets(
    'cloud discovery is disabled until a key is entered and the key is masked',
    (tester) async {
      final config = CoachConfig(catalogClient: SyntheticCatalogClient());
      addTearDown(config.dispose);
      await _mount(tester, config);
      await _reveal(tester, find.text('List models'));
      await tester.pumpAndSettle();
      BigButton modelsButton() => tester.widget<BigButton>(
        find.ancestor(
          of: find.text('List models'),
          matching: find.byType(BigButton),
        ),
      );
      expect(modelsButton().onTap, isNull);
      expect(
        find.text('Enter your API key for this provider.'),
        findsOneWidget,
      );
      final key = tester.widget<TextField>(_textField('API key'));
      expect(key.obscureText, isTrue);
      expect(key.autocorrect, isFalse);
      expect(key.enableSuggestions, isFalse);
      await _enter(tester, 'API key', 'synthetic-provider-key');
      await tester.ensureVisible(find.text('List models'));
      await tester.pumpAndSettle();
      expect(modelsButton().onTap, isNotNull);
      expect(find.text('Enter your API key for this provider.'), findsNothing);
    },
  );

  testWidgets(
    'a keyless cloud draft is saved without falsely completing setup',
    (tester) async {
      final config = CoachConfig(catalogClient: SyntheticCatalogClient());
      addTearDown(config.dispose);
      await _mount(tester, config, pushed: true);
      await _enter(tester, 'Model', 'gpt-6-luna');
      await _save(tester);
      expect(config.model, 'gpt-6-luna');
      expect(config.configured, isFalse);
      expect(find.byType(CoachSetup), findsOneWidget);
      expect(
        find.text('Enter your API key for this provider.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('a local model still completes setup without a key', (
    tester,
  ) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await _mount(tester, config, pushed: true);
    await _preset(tester, 'Ollama');
    await _enter(tester, 'Base URL', 'http://192.168.1.20:11434/v1');
    await _enter(tester, 'Model', 'synthetic-local-model');
    await _save(tester);
    expect(config.configured, isTrue);
    expect(find.byType(CoachSetup), findsNothing);
    expect(find.text('Parent screen'), findsOneWidget);
  });

  testWidgets('every preset chooses its API without inspecting the model', (
    tester,
  ) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.responses);

    for (final entry in {
      'Ollama': CoachApi.chatCompletions,
      'LM Studio': CoachApi.chatCompletions,
      'OpenAI': CoachApi.responses,
      'Anthropic': CoachApi.chatCompletions,
      'OpenRouter': CoachApi.chatCompletions,
    }.entries) {
      await _preset(tester, 'Ollama');
      if (entry.value == CoachApi.chatCompletions) {
        await _chooseApi(tester, CoachApi.responses);
      }
      await _preset(tester, entry.key);
      expect(_selectedApi(tester), entry.value, reason: entry.key);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('a custom endpoint Responses override survives save and reopen', (
    tester,
  ) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://provider.example/v1',
      model: 'my-provider-model',
    );
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.chatCompletions);

    await _chooseApi(tester, CoachApi.responses);
    await _save(tester);
    expect(config.api, CoachApi.responses);
    expect(config.model, 'my-provider-model');
    expect(config.apiBase, 'https://provider.example/v1');

    final restored = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(restored.dispose);
    await restored.load();
    await _mount(tester, restored);
    expect(_selectedApi(tester), CoachApi.responses);
    expect(restored.apiBase, 'https://provider.example/v1');
    expect(restored.model, 'my-provider-model');
    expect(tester.takeException(), isNull);
  });

  testWidgets('clearing the base saves the default OpenAI Responses endpoint', (
    tester,
  ) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://provider.example/v1',
      model: 'my-model',
    );
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.chatCompletions);

    await _enter(tester, 'Base URL', '');
    expect(_selectedApi(tester), CoachApi.responses);
    await _enter(tester, 'Model', 'gpt-6-luna');
    await _save(tester);
    expect(config.apiBase, CoachConfig.defaultBaseUrl);
    expect(config.api, CoachApi.responses);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'official current OpenAI uses Responses and preserves origin key safety',
    (tester) async {
      final config = CoachConfig(catalogClient: SyntheticCatalogClient());
      addTearDown(config.dispose);
      await config.save(
        model: 'gpt-6-luna',
        api: CoachApi.chatCompletions,
        apiKey: 'placeholder-key',
      );
      await _mount(tester, config);

      expect(_selectedApi(tester), CoachApi.responses);
      await _enter(tester, 'Base URL', 'https://api.openai.com/custom/v1/');
      expect(_selectedApi(tester), CoachApi.responses);
      expect(
        tester.widget<TextField>(_textField('API key')).controller?.text,
        'placeholder-key',
      );
      await _enter(tester, 'Base URL', CoachConfig.defaultBaseUrl);
      await _save(tester);
      expect(config.api, CoachApi.responses);
      expect(config.apiKey, 'placeholder-key');
      await config.load();
      expect(config.apiKey, 'placeholder-key');

      await _mount(tester, config);
      expect(_selectedApi(tester), CoachApi.responses);
      await _enter(tester, 'Base URL', 'https://provider.example/v1');
      expect(_selectedApi(tester), CoachApi.chatCompletions);
      expect(
        tester.widget<TextField>(_textField('API key')).controller?.text,
        '',
      );
      await _save(tester);
      expect(config.apiKey, isNull);
      await config.load();
      expect(config.apiKey, isNull);

      await _mount(tester, config);
      await _enter(tester, 'Base URL', 'https://api.openai.com/v1');
      expect(_selectedApi(tester), CoachApi.responses);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('a model id typed over a saved model is the one saved', (
    tester,
  ) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://provider.example/v1',
      model: 'gpt-4o',
      apiKey: 'placeholder-key',
    );
    await _mount(tester, config);
    // The saved model is visible before anything is typed.
    await tester.scrollUntilVisible(
      find.text('Saving model: gpt-4o'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Saving model: gpt-4o'), findsOneWidget);

    await _enter(tester, 'Model', 'gpt-4.1');
    expect(find.text('Saving model: gpt-4o'), findsNothing);
    await _save(tester);
    expect(config.model, 'gpt-4.1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hand-edited base URL saves the model typed for it', (
    tester,
  ) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://provider.example/v1',
      model: 'gpt-4o',
      apiKey: 'placeholder-key',
    );
    await _mount(tester, config);

    await _enter(tester, 'Base URL', 'http://192.168.1.20:11434/v1');
    await _enter(tester, 'Model', 'llama3.1');
    await _save(tester);
    expect(config.apiBase, 'http://192.168.1.20:11434/v1');
    expect(config.model, 'llama3.1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('saving untouched keeps the saved model', (tester) async {
    final config = CoachConfig(catalogClient: SyntheticCatalogClient());
    addTearDown(config.dispose);
    await config.save(model: 'gpt-6-luna', apiKey: 'placeholder-key');
    await _mount(tester, config);
    // No field was focused, so there is no keyboard for _save to hide, and
    // nothing has scrolled the lazily built Save button into the tree yet.
    await tester.scrollUntilVisible(
      find.text('Save'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(config.model, 'gpt-6-luna');
    expect(tester.takeException(), isNull);
  });
}
