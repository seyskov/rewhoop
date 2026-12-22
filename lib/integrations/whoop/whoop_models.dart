// Official WHOOP v2 records. Independent from BLE/local analytics outputs.
// Schema: https://api.prod.whoop.com/developer/doc/openapi.json

enum WhoopCollection {
  cycles('/cycle', 'read:cycles'),
  recoveries('/recovery', 'read:recovery'),
  sleeps('/activity/sleep', 'read:sleep'),
  workouts('/activity/workout', 'read:workout');

  const WhoopCollection(this.path, this.scope);
  final String path;
  final String scope;

  static const authorizationScopes = {
    'read:cycles',
    'read:recovery',
    'read:sleep',
    'read:workout',
    'offline',
  };
}

enum WhoopScoreState { scored, pending, unscorable, unknown }

class WhoopFormatException implements Exception {
  const WhoopFormatException(this.field);
  final String field;
  // Never include the response body or offending value in an exception.
  @override
  String toString() => 'Invalid WHOOP field: $field';
}

/// Source-labelled snapshot, never a raw signal or input to local derivation.
class WhoopRecord {
  WhoopRecord._({
    required this.collection,
    required this.externalId,
    required this.userId,
    required this.createdAt,
    required this.updatedAt,
    required this.scoreState,
    required this.rawScoreState,
    required Map<String, double> metrics,
    this.start,
    this.end,
    this.timezoneOffset,
    this.cycleId,
    this.sleepId,
    this.nap,
    this.sportId,
    this.sportName,
    this.userCalibrating,
  }) : metrics = Map.unmodifiable(metrics);

  static const source = 'whoop_api_v2';
  final WhoopCollection collection;
  final String externalId;
  final int userId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? start;
  final DateTime? end;
  final String? timezoneOffset;
  final int? cycleId;
  final String? sleepId;
  final bool? nap;
  final int? sportId;
  final String? sportName;
  final bool? userCalibrating;
  final WhoopScoreState scoreState;
  final String rawScoreState;

  /// Only actual, finite reported values. Absent/pending values stay absent.
  final Map<String, double> metrics;

  String get storageKey => '${collection.name}/$externalId';
  double? metric(String name) => metrics[name];

  factory WhoopRecord.fromJson(
    WhoopCollection collection,
    Map<String, dynamic> json,
  ) {
    final stateName = _string(json, 'score_state');
    final state = switch (stateName) {
      'SCORED' => WhoopScoreState.scored,
      'PENDING_SCORE' => WhoopScoreState.pending,
      'UNSCORABLE' => WhoopScoreState.unscorable,
      _ => WhoopScoreState.unknown,
    };
    final recovery = collection == WhoopCollection.recoveries;
    final cycle = collection == WhoopCollection.cycles;
    final cycleId = cycle
        ? _integer(json, 'id')
        : _optionalInteger(json, 'cycle_id');
    if ((recovery || collection == WhoopCollection.sleeps) && cycleId == null) {
      throw const WhoopFormatException('cycle_id');
    }
    final id = cycle || recovery ? cycleId.toString() : _string(json, 'id');
    final start = recovery ? null : _date(json, 'start');
    final end = recovery ? null : _optionalDate(json, 'end');
    if (!cycle && !recovery && end == null) {
      throw const WhoopFormatException('end');
    }
    if (start != null && end != null && end.isBefore(start)) {
      throw const WhoopFormatException('end_before_start');
    }
    final offset = recovery ? null : _string(json, 'timezone_offset');
    if (offset != null && !_validOffset(offset)) {
      throw const WhoopFormatException('timezone_offset');
    }
    final metrics = <String, double>{};
    // A top-level step count is independent of the scoring state in v2.
    if (cycle) _number(json, 'step_count', metrics);
    Map<String, dynamic>? score;
    if (state == WhoopScoreState.scored && json['score'] != null) {
      score = _object(json['score'], 'score');
      switch (collection) {
        case WhoopCollection.cycles:
          _numbers(score, const [
            'strain',
            'kilojoule',
            'average_heart_rate',
            'max_heart_rate',
          ], metrics);
          break;
        case WhoopCollection.recoveries:
          _numbers(score, const [
            'recovery_score',
            'resting_heart_rate',
            'hrv_rmssd_milli',
            'spo2_percentage',
            'skin_temp_celsius',
          ], metrics);
          break;
        case WhoopCollection.sleeps:
          _numbers(score, const [
            'respiratory_rate',
            'sleep_performance_percentage',
            'sleep_consistency_percentage',
            'sleep_efficiency_percentage',
          ], metrics);
          _nestedNumbers(score, 'stage_summary', const [
            'total_in_bed_time_milli',
            'total_awake_time_milli',
            'total_no_data_time_milli',
            'total_light_sleep_time_milli',
            'total_slow_wave_sleep_time_milli',
            'total_rem_sleep_time_milli',
            'sleep_cycle_count',
            'disturbance_count',
          ], metrics);
          _nestedNumbers(score, 'sleep_needed', const [
            'baseline_milli',
            'need_from_sleep_debt_milli',
            'need_from_recent_strain_milli',
            'need_from_recent_nap_milli',
          ], metrics);
          break;
        case WhoopCollection.workouts:
          _numbers(score, const [
            'strain',
            'average_heart_rate',
            'max_heart_rate',
            'kilojoule',
            'percent_recorded',
            'distance_meter',
            'altitude_gain_meter',
            'altitude_change_meter',
          ], metrics);
          _nestedNumbers(score, 'zone_durations', const [
            'zone_zero_milli',
            'zone_one_milli',
            'zone_two_milli',
            'zone_three_milli',
            'zone_four_milli',
            'zone_five_milli',
          ], metrics);
          break;
      }
    }
    return WhoopRecord._(
      collection: collection,
      externalId: id,
      userId: _integer(json, 'user_id'),
      createdAt: _date(json, 'created_at'),
      updatedAt: _date(json, 'updated_at'),
      start: start,
      end: end,
      timezoneOffset: offset,
      cycleId: cycleId,
      sleepId: recovery ? _string(json, 'sleep_id') : null,
      nap: collection == WhoopCollection.sleeps ? _boolean(json, 'nap') : null,
      sportId: collection == WhoopCollection.workouts
          ? _optionalInteger(json, 'sport_id')
          : null,
      sportName: collection == WhoopCollection.workouts
          ? _string(json, 'sport_name')
          : null,
      userCalibrating: score == null
          ? null
          : _optionalBoolean(score, 'user_calibrating'),
      scoreState: state,
      rawScoreState: stateName,
      metrics: metrics,
    );
  }

  /// Private-storage representation. Do not log or send to an AI provider.
  Map<String, Object?> toStorageJson() => {
    'source': source,
    'collection': collection.name,
    'external_id': externalId,
    'user_id': userId,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
    'start': start?.toIso8601String(),
    'end': end?.toIso8601String(),
    'timezone_offset': timezoneOffset,
    'cycle_id': cycleId,
    'sleep_id': sleepId,
    'nap': nap,
    'sport_id': sportId,
    'sport_name': sportName,
    'user_calibrating': userCalibrating,
    'score_state': rawScoreState,
    'metrics': metrics,
  };

  @override
  String toString() => 'WhoopRecord(${collection.name}, source=$source)';
}

class WhoopPage {
  WhoopPage({required List<WhoopRecord> records, this.nextToken})
    : records = List.unmodifiable(records);
  final List<WhoopRecord> records;
  final String? nextToken;

  factory WhoopPage.fromJson(
    WhoopCollection collection,
    Map<String, dynamic> json, {
    int maxRecords = 25,
  }) {
    final rows = json['records'];
    if (rows is! List || rows.length > maxRecords) {
      throw const WhoopFormatException('records');
    }
    final token = json['next_token'];
    if (token != null && token is! String) {
      throw const WhoopFormatException('next_token');
    }
    return WhoopPage(
      records: [
        for (final row in rows)
          WhoopRecord.fromJson(collection, _object(row, 'records.item')),
      ],
      nextToken: token == null || token == '' ? null : token as String,
    );
  }
}

Map<String, dynamic> _object(Object? value, String field) {
  if (value is! Map<String, dynamic>) throw WhoopFormatException(field);
  return value;
}

String _string(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) throw WhoopFormatException(key);
  return value;
}

int _integer(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! int) throw WhoopFormatException(key);
  return value;
}

int? _optionalInteger(Map<String, dynamic> json, String key) =>
    json[key] == null ? null : _integer(json, key);
bool _boolean(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! bool) throw WhoopFormatException(key);
  return value;
}

bool? _optionalBoolean(Map<String, dynamic> json, String key) =>
    json[key] == null ? null : _boolean(json, key);
DateTime _date(Map<String, dynamic> json, String key) {
  final value = _string(json, key);
  final parts = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,6})?(Z|[+-]\d\d:\d\d)$',
  ).firstMatch(value);
  if (parts == null) {
    throw WhoopFormatException(key);
  }
  final year = int.parse(parts[1]!);
  final month = int.parse(parts[2]!);
  final day = int.parse(parts[3]!);
  final date = DateTime.utc(year, month, day);
  if (date.year != year ||
      date.month != month ||
      date.day != day ||
      int.parse(parts[4]!) > 23 ||
      int.parse(parts[5]!) > 59 ||
      int.parse(parts[6]!) > 59 ||
      !_validOffset(parts[7]!)) {
    throw WhoopFormatException(key);
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) throw WhoopFormatException(key);
  return parsed.toUtc();
}

bool _validOffset(String value) {
  if (value == 'Z') return true;
  final parts = RegExp(r'^[+-](\d\d):(\d\d)$').firstMatch(value);
  if (parts == null) return false;
  final hours = int.parse(parts[1]!);
  final minutes = int.parse(parts[2]!);
  return hours <= 14 && minutes <= 59 && (hours < 14 || minutes == 0);
}

DateTime? _optionalDate(Map<String, dynamic> json, String key) =>
    json[key] == null ? null : _date(json, key);
void _number(
  Map<String, dynamic> json,
  String key,
  Map<String, double> out, {
  String prefix = '',
}) {
  final value = json[key];
  if (value == null) return;
  if (value is! num || !value.isFinite) {
    throw WhoopFormatException(prefix + key);
  }
  out[prefix + key] = value.toDouble();
}

void _numbers(
  Map<String, dynamic> json,
  List<String> keys,
  Map<String, double> out, {
  String prefix = '',
}) {
  for (final key in keys) {
    _number(json, key, out, prefix: prefix);
  }
}

void _nestedNumbers(
  Map<String, dynamic> score,
  String name,
  List<String> keys,
  Map<String, double> out,
) {
  if (score[name] == null) return;
  _numbers(_object(score[name], name), keys, out, prefix: '$name.');
}
