// Dynamic, public OpenAI documentation catalog. This client has no API-key input
// and never calls an authenticated models API or changes the selected model.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

final openAiModelCatalogSource = Uri.https(
  'developers.openai.com',
  '/api/docs/models.md',
);
const _maxModels = 12;
final _modelId = RegExp(r'^[a-z0-9][a-z0-9._-]{0,127}$');

class OpenAiCatalogModel {
  OpenAiCatalogModel({
    required this.id,
    required this.displayName,
    this.inputPricePerMillion,
    this.outputPricePerMillion,
  }) {
    if (!_modelId.hasMatch(id) ||
        !_validName(displayName) ||
        !_validPrice(inputPricePerMillion) ||
        !_validPrice(outputPricePerMillion)) {
      throw const FormatException('Invalid official model catalog entry');
    }
  }
  final String id;
  final String displayName;
  final double? inputPricePerMillion;
  final double? outputPricePerMillion;
  Map<String, Object?> toJson() => {
    'id': id,
    'display_name': displayName,
    'input_price_per_million': inputPricePerMillion,
    'output_price_per_million': outputPricePerMillion,
  };
}

class OpenAiModelCatalogSnapshot {
  OpenAiModelCatalogSnapshot({
    required Iterable<OpenAiCatalogModel> entries,
    required DateTime fetchedAt,
    Uri? sourceUri,
    this.schemaVersion = 1,
  }) : entries = List.unmodifiable(entries),
       fetchedAt = fetchedAt.toUtc(),
       sourceUri = sourceUri ?? openAiModelCatalogSource {
    if (schemaVersion != 1 ||
        this.sourceUri != openAiModelCatalogSource ||
        this.entries.isEmpty ||
        this.entries.length > _maxModels ||
        this.entries.map((m) => m.id).toSet().length != this.entries.length) {
      throw const FormatException('Invalid official model catalog snapshot');
    }
  }
  final int schemaVersion;
  final List<OpenAiCatalogModel> entries;
  final DateTime fetchedAt;
  final Uri sourceUri;
  Map<String, Object?> toJson() => {
    'schema_version': schemaVersion,
    'source_uri': sourceUri.toString(),
    'fetched_at': fetchedAt.toIso8601String(),
    'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
  };
  factory OpenAiModelCatalogSnapshot.fromJson(Object? value) {
    try {
      final json = value as Map<String, dynamic>;
      final date = json['fetched_at'] as String;
      final fetched = DateTime.parse(date);
      if (!date.endsWith('Z') || fetched.toIso8601String() != date) {
        throw const FormatException();
      }
      final rows = json['entries'] as List;
      if (rows.isEmpty || rows.length > _maxModels) {
        throw const FormatException();
      }
      return OpenAiModelCatalogSnapshot(
        schemaVersion: json['schema_version'] as int,
        sourceUri: Uri.parse(json['source_uri'] as String),
        fetchedAt: fetched,
        entries: rows.map((Object? row) {
          final model = row as Map<String, dynamic>;
          return OpenAiCatalogModel(
            id: model['id'] as String,
            displayName: model['display_name'] as String,
            inputPricePerMillion: (model['input_price_per_million'] as num?)
                ?.toDouble(),
            outputPricePerMillion: (model['output_price_per_million'] as num?)
                ?.toDouble(),
          );
        }),
      );
    } catch (_) {
      throw const FormatException('Invalid official model catalog cache');
    }
  }
}

enum OpenAiModelCatalogFailure {
  transport,
  timeout,
  response,
  tooLarge,
  document,
  noCompatibleModels,
}

class OpenAiModelCatalogException implements Exception {
  const OpenAiModelCatalogException(this.failure);
  final OpenAiModelCatalogFailure failure;
  @override
  String toString() => 'Official OpenAI model catalog: ${failure.name}';
}

/// Fetches a full verified snapshot or fails. Persistence/last-known cache and
/// retry/TTL policy belong to CoachConfig; this layer never publishes a partial
/// refresh. Model IDs/families are discovered from Featured models, never seeded.
class OpenAiModelCatalogClient {
  OpenAiModelCatalogClient({
    http.Client? transport,
    DateTime Function()? now,
    this.timeout = const Duration(seconds: 20),
    this.maxDocumentBytes = 65536,
    this.maxTotalBytes = 1024 * 1024,
  }) : _http = transport ?? http.Client(),
       _ownsClient = transport == null,
       _now = now ?? DateTime.now {
    if (timeout <= Duration.zero ||
        timeout > const Duration(seconds: 20) ||
        maxDocumentBytes < 1 ||
        maxDocumentBytes > 65536 ||
        maxTotalBytes < 1 ||
        maxTotalBytes > 1024 * 1024) {
      throw ArgumentError('Catalog request bounds exceed the allowed maximum');
    }
  }
  final http.Client _http;
  final bool _ownsClient;
  final DateTime Function() _now;
  final Duration timeout;
  final int maxDocumentBytes, maxTotalBytes;
  Future<OpenAiModelCatalogSnapshot>? _pending;

  Future<OpenAiModelCatalogSnapshot> fetch() =>
      _pending ??= _fetch().whenComplete(() => _pending = null);

  Future<OpenAiModelCatalogSnapshot> _fetch() async {
    final budget = _CatalogBudget(timeout);
    Future<OpenAiModelCatalogSnapshot> work() async {
      final candidates = _featured(
        await _read(openAiModelCatalogSource, budget),
      );
      final verified = List<OpenAiCatalogModel?>.filled(
        candidates.length,
        null,
      );
      var next = 0;
      Future<void> worker() async {
        try {
          while (next < candidates.length) {
            budget.check();
            final index = next++;
            final candidate = candidates[index];
            verified[index] = _card(
              candidate.$1,
              await _read(candidate.$2, budget),
            );
          }
        } catch (_) {
          budget.abort();
          rethrow;
        }
      }

      await Future.wait(
        List.generate(candidates.length.clamp(1, 4), (_) => worker()),
      );
      final entries = verified.whereType<OpenAiCatalogModel>().toList();
      if (entries.isEmpty) {
        throw const OpenAiModelCatalogException(
          OpenAiModelCatalogFailure.noCompatibleModels,
        );
      }
      budget.check();
      return OpenAiModelCatalogSnapshot(entries: entries, fetchedAt: _now());
    }

    try {
      return await work().timeout(
        timeout,
        onTimeout: () {
          throw const OpenAiModelCatalogException(
            OpenAiModelCatalogFailure.timeout,
          );
        },
      );
    } on OpenAiModelCatalogException {
      rethrow;
    } on TimeoutException {
      throw const OpenAiModelCatalogException(
        OpenAiModelCatalogFailure.timeout,
      );
    } on FormatException {
      throw const OpenAiModelCatalogException(
        OpenAiModelCatalogFailure.document,
      );
    } catch (_) {
      throw const OpenAiModelCatalogException(
        OpenAiModelCatalogFailure.transport,
      );
    } finally {
      budget.abort();
    }
  }

  Future<String> _read(Uri uri, _CatalogBudget budget) async {
    budget.check();
    final request =
        http.AbortableRequest('GET', uri, abortTrigger: budget.cancelled.future)
          ..followRedirects = false
          ..headers['Accept'] = 'text/markdown, text/plain;q=0.9';
    final response = await _http.send(request).timeout(budget.remaining);
    final iterator = StreamIterator(response.stream);
    try {
      final media = response.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (response.statusCode != 200 ||
          (media != null &&
              !const {
                'text/markdown',
                'text/x-markdown',
                'text/plain',
              }.contains(media))) {
        throw const OpenAiModelCatalogException(
          OpenAiModelCatalogFailure.response,
        );
      }
      if ((response.contentLength ?? 0) > maxDocumentBytes) {
        throw const OpenAiModelCatalogException(
          OpenAiModelCatalogFailure.tooLarge,
        );
      }
      final bytes = <int>[];
      while (await iterator.moveNext().timeout(budget.remaining)) {
        budget.check();
        final chunk = iterator.current;
        budget.bytes += chunk.length;
        if (bytes.length + chunk.length > maxDocumentBytes ||
            budget.bytes > maxTotalBytes) {
          throw const OpenAiModelCatalogException(
            OpenAiModelCatalogFailure.tooLarge,
          );
        }
        bytes.addAll(chunk);
      }
      return utf8.decode(bytes);
    } on TimeoutException {
      throw const OpenAiModelCatalogException(
        OpenAiModelCatalogFailure.timeout,
      );
    } finally {
      await iterator.cancel();
    }
  }

  void close() {
    if (_ownsClient) _http.close();
  }
}

class _CatalogBudget {
  _CatalogBudget(this.timeout) {
    watch.start();
  }
  final Duration timeout;
  final Stopwatch watch = Stopwatch();
  final Completer<void> cancelled = Completer();
  int bytes = 0;
  Duration get remaining {
    check();
    return timeout - watch.elapsed;
  }

  void check() {
    if (cancelled.isCompleted || watch.elapsed >= timeout) {
      throw const OpenAiModelCatalogException(
        OpenAiModelCatalogFailure.timeout,
      );
    }
  }

  void abort() {
    if (!cancelled.isCompleted) cancelled.complete();
  }
}

List<(String, Uri)> _featured(String markdown) {
  final lines = _section(_visible(markdown), 'Featured models', 2);
  final entries = <(String, Uri)>[];
  final seen = <String>{};
  for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final match = RegExp(
      r'^\s*[-*]\s+\[([^\]\r\n]+)\]\(([^)\s]+)\)(?::.*)?\s*$',
    ).firstMatch(line);
    if (match == null || !_validName(match[1]!.trim())) {
      throw const FormatException();
    }
    final href = match[2]!;
    if (href.contains('%') || href.contains('\\')) {
      throw const FormatException();
    }
    final uri = openAiModelCatalogSource.resolve(href);
    final path = RegExp(
      r'^/api/docs/models/([a-z0-9][a-z0-9._-]{0,127})\.md$',
    ).firstMatch(uri.path);
    if (path == null) throw const FormatException();
    final id = path[1]!;
    final canonical = Uri.https(
      'developers.openai.com',
      '/api/docs/models/$id.md',
    );
    if (uri != canonical ||
        (href != canonical.path && href != canonical.toString()) ||
        !seen.add(id) ||
        entries.length >= _maxModels) {
      throw const FormatException();
    }
    entries.add((id, canonical));
  }
  if (entries.isEmpty) throw const FormatException();
  return entries;
}

OpenAiCatalogModel? _card(String expectedId, String markdown) {
  final visible = _visible(markdown);
  final ids = visible
      .map((line) => RegExp(r'^Model ID:\s*`([^`]+)`\s*$').firstMatch(line))
      .whereType<RegExpMatch>()
      .toList();
  if (ids.length != 1 || ids.single[1] != expectedId) {
    throw const FormatException();
  }
  final titles = visible
      .map((line) => RegExp(r'^# ([^#].*)$').firstMatch(line))
      .whereType<RegExpMatch>()
      .toList();
  if (titles.length != 1) throw const FormatException();
  final details = _section(visible, 'Model details', 2);
  final modalities = details
      .map(
        (line) => RegExp(
          r'^\s*[-*]\s+Output modalities:\s*(.+?)\s*$',
        ).firstMatch(line),
      )
      .whereType<RegExpMatch>()
      .toList();
  if (modalities.length != 1) throw const FormatException();
  final output = modalities.single[1]!
      .split(',')
      .map((part) => part.trim())
      .toSet();
  if (output.any((part) => !RegExp(r'^[a-z][a-z0-9_-]*$').hasMatch(part))) {
    throw const FormatException();
  }
  final endpoints = _section(visible, 'Endpoints', 2)
      .map(_tableRow)
      .whereType<List<String>>()
      .where((row) => row.length == 3 && row[0] == 'Responses')
      .toList();
  if (endpoints.length != 1 ||
      endpoints.single[1].replaceAll('`', '') != 'v1/responses' ||
      !const {'Supported', 'Not supported'}.contains(endpoints.single[2])) {
    throw const FormatException();
  }
  final functions = _section(
    visible,
    'Supported features',
    2,
  ).any((line) => RegExp(r'^\s*[-*]\s+function_calling\s*$').hasMatch(line));
  if (!output.contains('text') ||
      endpoints.single[2] != 'Supported' ||
      !functions) {
    return null;
  }
  final prices = _prices(visible);
  return OpenAiCatalogModel(
    id: expectedId,
    displayName: titles.single[1]!.trim(),
    inputPricePerMillion: prices.$1,
    outputPricePerMillion: prices.$2,
  );
}

(double?, double?) _prices(List<String> lines) {
  try {
    final pricing = _section(_section(lines, 'Pricing', 2), 'Text tokens', 3);
    double? price(String metric) {
      final rows = pricing
          .map(_tableRow)
          .whereType<List<String>>()
          .where(
            (row) =>
                row.length == 3 && row[0] == metric && row[2] == '1M tokens',
          )
          .toList();
      if (rows.length != 1) return null;
      final amount = RegExp(
        r'^\$([0-9]+(?:\.[0-9]+)?)$',
      ).firstMatch(rows.single[1]);
      final value = amount == null ? null : double.tryParse(amount[1]!);
      return _validPrice(value) ? value : null;
    }

    return (price('Input'), price('Output'));
  } on FormatException {
    return (null, null);
  }
}

List<String>? _tableRow(String line) {
  final trimmed = line.trim();
  if (!trimmed.startsWith('|') || !trimmed.endsWith('|')) return null;
  return trimmed
      .substring(1, trimmed.length - 1)
      .split('|')
      .map((v) => v.trim())
      .toList();
}

List<String> _section(List<String> lines, String title, int level) {
  final heading = RegExp('^${'#' * level} +${RegExp.escape(title)} *#* *\$');
  final matches = [
    for (var i = 0; i < lines.length; i++)
      if (heading.hasMatch(lines[i])) i,
  ];
  if (matches.length != 1) throw const FormatException();
  final result = <String>[];
  for (var i = matches.single + 1; i < lines.length; i++) {
    final next = RegExp(r'^(#{1,6})\s').firstMatch(lines[i]);
    if (next != null && next[1]!.length <= level) break;
    result.add(lines[i]);
  }
  return result;
}

List<String> _visible(String markdown) {
  final lines = <String>[];
  String? fence;
  var fenceLength = 0;
  for (final line in const LineSplitter().convert(markdown)) {
    final marker = RegExp(r'^ {0,3}(`{3,}|~{3,})').firstMatch(line);
    if (marker != null) {
      final mark = marker[1]!;
      if (fence == null) {
        fence = mark[0];
        fenceLength = mark.length;
      } else if (mark[0] == fence && mark.length >= fenceLength) {
        fence = null;
      }
      continue;
    }
    if (fence == null) lines.add(line);
  }
  if (fence != null) throw const FormatException();
  return lines;
}

bool _validName(String value) =>
    value.isNotEmpty &&
    value.length <= 160 &&
    value == value.trim() &&
    !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);
bool _validPrice(double? value) =>
    value == null || (value.isFinite && value >= 0);
