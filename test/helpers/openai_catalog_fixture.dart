// Synthetic metadata, never a production seed or live OpenAI account.
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/openai_model_catalog.dart';

const syntheticCurrentModels = [
  'gpt-6-luna',
  'gpt-6.1-terra',
  'gpt-6.1-sol',
  'gpt-6-astra',
];

// Widget tests stub the catalogue service boundary. Its streamed HTTP client
// and parser are exercised separately with real async scheduling.
class SyntheticCatalogClient extends OpenAiModelCatalogClient {
  SyntheticCatalogClient({this.ids = syntheticCurrentModels, this.fail = false})
    : super(
        transport: MockClient(
          (_) async => throw StateError('Unused widget catalogue transport'),
        ),
      );
  final List<String> ids;
  final bool fail;
  @override
  Future<OpenAiModelCatalogSnapshot> fetch() async {
    if (fail) {
      throw const OpenAiModelCatalogException(
        OpenAiModelCatalogFailure.transport,
      );
    }
    return syntheticCatalog(ids: ids);
  }
}

OpenAiModelCatalogSnapshot syntheticCatalog({
  List<String> ids = syntheticCurrentModels,
  DateTime? at,
}) => OpenAiModelCatalogSnapshot(
  fetchedAt: at ?? DateTime.now().toUtc(),
  entries: [
    for (var i = 0; i < ids.length; i++)
      OpenAiCatalogModel(
        id: ids[i],
        displayName: ids[i],
        inputPricePerMillion: (i + 1).toDouble(),
        outputPricePerMillion: (i + 1) * 5.0,
      ),
  ],
);

Map<String, Object> syntheticCatalogPreferences({
  Map<String, Object> values = const {},
  List<String> ids = syntheticCurrentModels,
  DateTime? at,
}) => {
  ...values,
  CoachConfig.openAiCatalogPreferenceKey: jsonEncode(
    syntheticCatalog(ids: ids, at: at).toJson(),
  ),
};

OpenAiModelCatalogClient syntheticCatalogClient({
  List<String> ids = syntheticCurrentModels,
}) => OpenAiModelCatalogClient(
  transport: MockClient((request) async {
    if (request.headers.containsKey('authorization')) {
      throw StateError('Credentials must not reach docs');
    }
    if (request.url.path == '/api/docs/models.md') {
      return http.Response(
        '# Models\n\n## Featured models\n\n${ids.map((id) => '- [$id](/api/docs/models/$id.md)').join('\n')}\n\n## Browse our full catalog of models\n',
        200,
        headers: {'content-type': 'text/markdown'},
      );
    }
    final id = request.url.path.split('/').last.replaceAll('.md', '');
    final index = ids.indexOf(id);
    if (index < 0) throw StateError('Unexpected synthetic card');
    return http.Response(
      '''# $id

Model ID: `$id`

## Model details

- Output modalities: text

## Pricing

### Text tokens

| Metric | Price | Unit |
| --- | --- | --- |
| Input | \$${index + 1} | 1M tokens |
| Output | \$${(index + 1) * 5} | 1M tokens |

## Endpoints

| Endpoint | Route | Support |
| --- | --- | --- |
| Responses | `v1/responses` | Supported |

## Supported features

- function_calling

## Unsupported features

- audio
''',
      200,
      headers: {'content-type': 'text/markdown'},
    );
  }),
);
