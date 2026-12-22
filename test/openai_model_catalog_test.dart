// Public-doc shapes are synthetic fixtures, not a seeded model inventory.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:openstrap_edge/coach/openai_model_catalog.dart';

String index(List<String> ids) =>
    '''
# Models

Introductory [old model](/api/docs/models/old-model.md).

## Featured models

${ids.map((id) => '- [Display $id](/api/docs/models/$id.md): Featured.').join('\n')}

## Browse our full catalog of models
- [Historical alias](/api/docs/models/historical-alias.md)
''';

String card(
  String id, {
  String name = 'Synthetic New Family',
  String output = 'text',
  String responses = 'Supported',
  bool functions = true,
  bool pricing = true,
  String inputPrice = r'$0.50',
  String outputPrice = r'$2.50',
}) =>
    '''
# $name

Model ID: `$id`

## Model details
- Input modalities: text, image
- Output modalities: $output

${pricing ? '''## Pricing

### Text tokens
| Metric | Price | Unit |
| --- | ---: | --- |
| Input | $inputPrice | 1M tokens |
| Cached input | \$0.01 | 1M tokens |
| Output | $outputPrice | 1M tokens |
''' : ''}
## Endpoints
| Endpoint | Route | Support |
| --- | --- | --- |
| Chat Completions | `v1/chat/completions` | Supported |
| Responses | `v1/responses` | $responses |

## Supported features
- streaming
${functions ? '- function_calling' : '- audio_input'}

## Unsupported features
- fine_tuning
''';

http.Response markdown(String body) => http.Response(
  body,
  200,
  headers: {'content-type': 'text/markdown; charset=utf-8'},
);

OpenAiModelCatalogClient clientFor(
  String listing,
  Map<String, String> cards, {
  List<http.Request>? requests,
  DateTime Function()? now,
}) => OpenAiModelCatalogClient(
  now: now,
  transport: MockClient((request) async {
    requests?.add(request);
    if (request.url == openAiModelCatalogSource) return markdown(listing);
    final id = request.url.pathSegments.last.replaceFirst(RegExp(r'\.md$'), '');
    final value = cards[id];
    return value == null
        ? http.Response('synthetic unexpected route', 404)
        : markdown(value);
  }),
);

Matcher failure([OpenAiModelCatalogFailure? kind]) => throwsA(
  kind == null
      ? isA<OpenAiModelCatalogException>()
      : isA<OpenAiModelCatalogException>().having(
          (e) => e.failure,
          'failure',
          kind,
        ),
);

void main() {
  test(
    'future unknown families come from Featured, verified cards and immutable metadata',
    () async {
      final requested = <http.Request>[];
      final timestamp = DateTime.utc(2030, 2, 3, 4, 5);
      final client = clientFor(
        index(['future-focus', 'new-family-plus']),
        {
          'future-focus': card('future-focus', name: 'Future Focus'),
          'new-family-plus': card('new-family-plus', name: 'New Family Plus'),
        },
        requests: requested,
        now: () => timestamp,
      );
      final snapshot = await client.fetch();
      expect(snapshot.entries.map((e) => e.id), [
        'future-focus',
        'new-family-plus',
      ]);
      expect(snapshot.entries.first.displayName, 'Future Focus');
      expect(snapshot.entries.first.inputPricePerMillion, 0.5);
      expect(snapshot.entries.first.outputPricePerMillion, 2.5);
      expect(snapshot.fetchedAt, timestamp);
      expect(snapshot.sourceUri, openAiModelCatalogSource);
      expect(snapshot.schemaVersion, 1);
      expect(() => snapshot.entries.clear(), throwsUnsupportedError);
      expect(requested.length, 3);
      expect(
        OpenAiModelCatalogSnapshot.fromJson(
          jsonDecode(jsonEncode(snapshot.toJson())),
        ).toJson(),
        snapshot.toJson(),
      );
    },
  );

  test(
    'only Featured section is followed; old catalog and introduction are not fetched',
    () async {
      final requested = <http.Request>[];
      await clientFor(index(['nova-9']), {
        'nova-9': card('nova-9'),
      }, requests: requested).fetch();
      expect(requested.map((r) => r.url.path), [
        '/api/docs/models.md',
        '/api/docs/models/nova-9.md',
      ]);
    },
  );

  test(
    'capability filtering requires text output, Responses and supported function calling',
    () async {
      final snapshot = await clientFor(
        index(['text-tool', 'audio-only', 'chat-only', 'no-tools']),
        {
          'text-tool': card('text-tool'),
          'audio-only': card('audio-only', output: 'audio'),
          'chat-only': card('chat-only', responses: 'Not supported'),
          'no-tools': card('no-tools', functions: false),
        },
      ).fetch();
      expect(snapshot.entries.map((e) => e.id), ['text-tool']);
      await expectLater(
        clientFor(index(['audio-only']), {
          'audio-only': card('audio-only', output: 'audio'),
        }).fetch(),
        failure(OpenAiModelCatalogFailure.noCompatibleModels),
      );
    },
  );

  test(
    'no compatible result or card failure never publishes a partial snapshot',
    () async {
      final client = clientFor(index(['valid', 'wrong-id']), {
        'valid': card('valid'),
        'wrong-id': card('other-id'),
      });
      await expectLater(
        client.fetch(),
        failure(OpenAiModelCatalogFailure.document),
      );
    },
  );

  test(
    'missing, duplicate, empty Featured and more than twelve candidates fail before card reads',
    () async {
      for (final listing in [
        '# Models\n## All\n',
        '## Featured models\n\n',
        '${index(['a'])}\n## Featured models\n- [b](/api/docs/models/b.md)',
        index(List.generate(13, (i) => 'candidate-$i')),
        index(['duplicate', 'duplicate']),
      ]) {
        final requested = <http.Request>[];
        await expectLater(
          clientFor(listing, {}, requests: requested).fetch(),
          failure(OpenAiModelCatalogFailure.document),
        );
        expect(requested.length, 1);
      }
    },
  );

  test(
    'model links reject foreign origins, fragments, encoded and normalized path tricks',
    () async {
      for (final href in [
        'https://synthetic.invalid/api/docs/models/a.md',
        'http://developers.openai.com/api/docs/models/a.md',
        '/api/docs/models/a.md?key=private',
        '/api/docs/models/a.md#fragment',
        '/api/docs/models/%61.md',
        '/api/docs/models/../models/a.md',
        '//developers.openai.com/api/docs/models/a.md',
        'https://user@developers.openai.com/api/docs/models/a.md',
      ]) {
        final requested = <http.Request>[];
        await expectLater(
          clientFor('## Featured models\n- [a]($href)', {
            'a': card('a'),
          }, requests: requested).fetch(),
          failure(OpenAiModelCatalogFailure.document),
        );
        expect(requested.length, 1);
      }
    },
  );

  test('canonical absolute official card links are accepted', () async {
    final snapshot = await clientFor(
      '## Featured models\n- [a](https://developers.openai.com/api/docs/models/a.md)',
      {'a': card('a')},
    ).fetch();
    expect(snapshot.entries.single.id, 'a');
  });

  test('missing or conflicting required card evidence fails closed', () async {
    final complete = card('a');
    for (final document in [
      complete.replaceFirst('Model ID: `a`', 'Model ID: `b`'),
      complete.replaceFirst('Model ID: `a`', ''),
      '$complete\nModel ID: `a`',
      complete.replaceFirst('## Endpoints', '## Other endpoints'),
      complete.replaceFirst(
        '| Responses | `v1/responses` | Supported |',
        '| Responses | `v1/responses` | Maybe |',
      ),
      complete.replaceFirst(
        '- Output modalities: text',
        '- Output modalities: text or audio',
      ),
      complete.replaceFirst('## Supported features', '## Other features'),
    ]) {
      await expectLater(
        clientFor(index(['a']), {'a': document}).fetch(),
        failure(OpenAiModelCatalogFailure.document),
      );
    }
  });

  test(
    'code fences cannot supply fake headings, IDs or supported features',
    () async {
      final listing =
          '```md\n## Featured models\n- [fake](/api/docs/models/fake.md)\n```\n${index(['a'])}';
      final withFence =
          '${card('a')}\n```\nModel ID: `wrong`\n# Wrong title\n```';
      expect(
        (await clientFor(listing, {'a': withFence}).fetch()).entries.single.id,
        'a',
      );
      final hiddenId = card(
        'a',
      ).replaceFirst('Model ID: `a`', '```\nModel ID: `a`\n```');
      await expectLater(
        clientFor(index(['a']), {'a': hiddenId}).fetch(),
        failure(OpenAiModelCatalogFailure.document),
      );
    },
  );

  test(
    'optional pricing may be absent or unrecognized without inventing a price',
    () async {
      final snapshot = await clientFor(index(['a', 'b']), {
        'a': card('a', pricing: false),
        'b': card('b', inputPrice: 'contact sales', outputPrice: r'$0'),
      }).fetch();
      expect(snapshot.entries.first.inputPricePerMillion, isNull);
      expect(snapshot.entries.first.outputPricePerMillion, isNull);
      expect(snapshot.entries.last.inputPricePerMillion, isNull);
      expect(snapshot.entries.last.outputPricePerMillion, 0);
    },
  );

  test(
    'public documentation requests have no credentials and never follow redirects',
    () async {
      var requests = 0;
      final client = OpenAiModelCatalogClient(
        transport: MockClient((request) async {
          requests++;
          expect(request.method, 'GET');
          expect(request.url.scheme, 'https');
          expect(request.url.host, 'developers.openai.com');
          expect(request.followRedirects, false);
          expect(
            request.headers.keys.map((k) => k.toLowerCase()),
            isNot(contains('authorization')),
          );
          expect(
            request.headers.keys.map((k) => k.toLowerCase()),
            isNot(contains('cookie')),
          );
          return http.Response(
            'synthetic-private-response',
            302,
            headers: {'location': 'https://synthetic.invalid'},
          );
        }),
      );
      await expectLater(
        client.fetch(),
        failure(OpenAiModelCatalogFailure.response),
      );
      expect(requests, 1);
    },
  );

  test(
    'HTML, malformed UTF-8 and non-200 responses fail without response-body echo',
    () async {
      for (final response in [
        http.Response(
          '<html>synthetic private</html>',
          200,
          headers: {'content-type': 'text/html'},
        ),
        http.Response('synthetic-private-response', 503),
        http.Response.bytes(
          [0xff],
          200,
          headers: {'content-type': 'text/markdown'},
        ),
      ]) {
        try {
          await OpenAiModelCatalogClient(
            transport: MockClient((_) async => response),
          ).fetch();
          fail('Expected invalid public docs to fail');
        } catch (error) {
          expect(error, isA<OpenAiModelCatalogException>());
          expect(error.toString(), isNot(contains('synthetic-private')));
        }
      }
    },
  );

  test(
    'streamed per-document body bound cancels reading without accumulating oversized chunks',
    () async {
      var cancelled = false;
      final stream = StreamController<List<int>>();
      stream.onListen = () {
        stream.add(List.filled(100, 65));
      };
      stream.onCancel = () {
        cancelled = true;
      };
      final client = OpenAiModelCatalogClient(
        maxDocumentBytes: 64,
        transport: MockClient.streaming(
          (_, _) async => http.StreamedResponse(stream.stream, 200),
        ),
      );
      await expectLater(
        client.fetch(),
        failure(OpenAiModelCatalogFailure.tooLarge),
      );
      expect(cancelled, true);
      await stream.close();
    },
  );

  test(
    'aggregate catalog byte bound is enforced across index and cards',
    () async {
      final listing = index(['a', 'b']);
      final docs = {'a': card('a'), 'b': card('b')};
      final oneCardBudget =
          utf8.encode(listing).length + utf8.encode(docs['a']!).length + 10;
      final client = OpenAiModelCatalogClient(
        maxTotalBytes: oneCardBudget,
        transport: MockClient(
          (r) async => markdown(
            r.url == openAiModelCatalogSource
                ? listing
                : docs[r.url.pathSegments.last.replaceAll('.md', '')]!,
          ),
        ),
      );
      await expectLater(
        client.fetch(),
        failure(OpenAiModelCatalogFailure.tooLarge),
      );
    },
  );

  test(
    'one deadline bounds stalled headers across the whole catalog refresh',
    () async {
      final client = OpenAiModelCatalogClient(
        timeout: const Duration(milliseconds: 25),
        transport: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return markdown(index(['a']));
        }),
      );
      await expectLater(
        client.fetch(),
        failure(OpenAiModelCatalogFailure.timeout),
      );
    },
  );

  test(
    'model card parallelism never exceeds four and Featured order is stable',
    () async {
      final ids = List.generate(9, (i) => 'future-$i');
      var active = 0, peak = 0;
      final client = OpenAiModelCatalogClient(
        transport: MockClient((request) async {
          if (request.url == openAiModelCatalogSource) {
            return markdown(index(ids));
          }
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          active--;
          return markdown(
            card(request.url.pathSegments.last.replaceAll('.md', '')),
          );
        }),
      );
      expect((await client.fetch()).entries.map((e) => e.id), ids);
      expect(peak, 4);
    },
  );

  test(
    'a new fetch discovers a changed featured family without any static seed or stale in-memory result',
    () async {
      var listing = index(['first-family']);
      final client = OpenAiModelCatalogClient(
        transport: MockClient(
          (r) async => markdown(
            r.url == openAiModelCatalogSource
                ? listing
                : card(r.url.pathSegments.last.replaceAll('.md', '')),
          ),
        ),
      );
      expect((await client.fetch()).entries.single.id, 'first-family');
      listing = index(['new-generation']);
      expect((await client.fetch()).entries.single.id, 'new-generation');
    },
  );

  test(
    'snapshot cache rejects unknown versions, bad origin, malformed date and invalid entries',
    () {
      final valid = OpenAiModelCatalogSnapshot(
        entries: [OpenAiCatalogModel(id: 'a', displayName: 'A')],
        fetchedAt: DateTime.utc(2030),
      ).toJson();
      final invalid = <Object?>[
        null,
        [],
        {},
        {...valid, 'schema_version': 2},
        {...valid, 'source_uri': 'https://synthetic.invalid/models.md'},
        {...valid, 'fetched_at': '2030-02-30T00:00:00.000Z'},
        {...valid, 'fetched_at': '2030-01-01T00:00:00'},
        {...valid, 'entries': []},
        {
          ...valid,
          'entries': [
            {'id': 'a', 'display_name': 'A'},
            {'id': 'a', 'display_name': 'Duplicate'},
          ],
        },
        {
          ...valid,
          'entries': [
            {
              'id': 'a',
              'display_name': 'A',
              'input_price_per_million': double.nan,
            },
          ],
        },
        {
          ...valid,
          'entries': [
            {'id': 'a', 'display_name': 'A', 'output_price_per_million': -1},
          ],
        },
        {
          ...valid,
          'entries': [
            {'id': '../private', 'display_name': 'A'},
          ],
        },
        {
          ...valid,
          'entries': [
            {'id': 'a', 'display_name': 'bad\nname'},
          ],
        },
      ];
      for (final value in invalid) {
        expect(
          () => OpenAiModelCatalogSnapshot.fromJson(value),
          throwsFormatException,
        );
      }
    },
  );

  test('bounds cannot be widened beyond fixed public-source safety limits', () {
    expect(
      () => OpenAiModelCatalogClient(timeout: const Duration(seconds: 21)),
      throwsArgumentError,
    );
    expect(
      () => OpenAiModelCatalogClient(maxDocumentBytes: 65537),
      throwsArgumentError,
    );
    expect(
      () => OpenAiModelCatalogClient(maxTotalBytes: 1048577),
      throwsArgumentError,
    );
  });
}
