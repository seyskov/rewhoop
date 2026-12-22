// Technical data-availability counts only. No physiological values or device
// identifiers leave this module. The caller owns the open app database.
import 'package:sqflite_common/sqlite_api.dart' show DatabaseExecutor;

class DurableCoverageUnavailable implements Exception {
  const DurableCoverageUnavailable();
  @override
  String toString() => 'Durable coverage is unavailable';
}

/// Read a consistent, read-only SQLite aggregate for one device namespace.
///
/// Let E = floor(observedAtMs / 1000). Window counts use the exact half-open
/// interval [(E - windowSeconds) * 1000, E * 1000): completed epoch seconds
/// only. A record in the currently open second is excluded from window counts.
/// Distinct seconds are floor(ts_ms / 1000); multiple rows within one second
/// increase decoded_rows but do not create additional covered seconds.
///
/// Gaps count missing seconds strictly BETWEEN observed distinct seconds. No
/// leading/trailing coverage is inferred. max_internal_gap_seconds is null
/// with fewer than two distinct seconds, otherwise zero if all are adjacent.
///
/// latest_age_seconds is floor((observedAtMs - latest nonfuture ts_ms) / 1000),
/// including older rows OUTSIDE the window and the current second. It is null
/// if no nonfuture row exists. future_rows counts this device's ts_ms strictly
/// greater than observedAtMs, across the store; equality is not future.
///
/// This counts decoded substrate rows, not valid HR, raw frames, ACKs or a
/// health score. Archive receipt and lifecycle belong to separate diagnostics.
/// A single SELECT gives all fields one SQLite snapshot even while BLE writes
/// continue. Window scans and edge lookups use the (device_id, ts_ms) index;
/// call outside the ingest transaction (its Transaction can see its own
/// uncommitted writes). The caller need not start a write transaction.
/// Missing/corrupt schema
/// throws a sanitized exception rather than inventing empty-data statistics.
Future<Map<String, Object?>> readDurableCoverage(
  DatabaseExecutor db, {
  required int observedAtMs,
  int windowSeconds = 900,
  String deviceId = '',
}) async {
  if (observedAtMs < 0 || windowSeconds < 1 || windowSeconds > 86400) {
    throw ArgumentError(
      'Coverage requires a nonnegative observation and a 1–86400 second window',
    );
  }
  final endMs = (observedAtMs ~/ 1000) * 1000;
  final startMs = endMs - windowSeconds * 1000;
  // SQLite integer division truncates toward zero. The correction preserves
  // mathematical floor for pre-epoch timestamps as well as ordinary dates.
  const bucket =
      '(ts_ms / 1000 - CASE WHEN ts_ms < 0 AND ts_ms % 1000 != 0 THEN 1 ELSE 0 END)';
  try {
    final rows = await db.rawQuery(
      '''
      SELECT 0 AS row_kind, NULL AS second_bucket, NULL AS bucket_rows,
        (SELECT ts_ms FROM decoded_onehz
          WHERE device_id = ? AND ts_ms <= ?
          ORDER BY ts_ms DESC LIMIT 1) AS latest_ms,
        (SELECT COUNT(*) FROM decoded_onehz
          WHERE device_id = ? AND ts_ms > ?) AS future_count
      UNION ALL
      SELECT 1 AS row_kind, $bucket AS second_bucket, COUNT(*) AS bucket_rows,
        NULL AS latest_ms, NULL AS future_count
      FROM decoded_onehz
      WHERE device_id = ? AND ts_ms >= ? AND ts_ms < ?
      GROUP BY $bucket
      ORDER BY row_kind ASC, second_bucket ASC
    ''',
      [
        deviceId,
        observedAtMs,
        deviceId,
        observedAtMs,
        deviceId,
        startMs,
        endMs,
      ],
    );
    if (rows.isEmpty || rows.first['row_kind'] != 0) {
      throw const DurableCoverageUnavailable();
    }
    final latestMs = rows.first['latest_ms'];
    final futureRows = rows.first['future_count'];
    if ((latestMs != null && (latestMs is! int || latestMs > observedAtMs)) ||
        futureRows is! int ||
        futureRows < 0) {
      throw const DurableCoverageUnavailable();
    }
    var decodedRows = 0, distinctSeconds = 0, gaps = 0;
    int? previous;
    int? maxGap;
    for (final row in rows.skip(1)) {
      final second = row['second_bucket'];
      final count = row['bucket_rows'];
      if (row['row_kind'] != 1 ||
          second is! int ||
          count is! int ||
          count < 1 ||
          (previous != null && second <= previous)) {
        throw const DurableCoverageUnavailable();
      }
      decodedRows += count;
      distinctSeconds++;
      if (previous != null) {
        final missing = second - previous - 1;
        if (missing > 0) gaps++;
        if (maxGap == null || missing > maxGap) maxGap = missing;
      }
      previous = second;
    }
    return Map<String, Object?>.unmodifiable({
      'window_seconds': windowSeconds,
      'decoded_rows': decodedRows,
      'distinct_seconds': distinctSeconds,
      'internal_gap_count': gaps,
      'max_internal_gap_seconds': maxGap,
      'latest_age_seconds': latestMs == null
          ? null
          : (observedAtMs - (latestMs as int)) ~/ 1000,
      'future_rows': futureRows,
    });
  } catch (_) {
    // DatabaseException strings can contain SQL parameters. Do not forward an
    // identifier or timestamp through an error surfaced by the export UI.
    throw const DurableCoverageUnavailable();
  }
}
