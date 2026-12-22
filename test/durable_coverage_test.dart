// Actual temporary SQLite, synthetic timestamps only. No hardware/health data.
import 'dart:convert';
import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:openstrap_edge/support/durable_coverage.dart';

const observed = 1700000010500;
const start = 1700000000000;
const end = 1700000010000;

void main() {
  late Directory temporary;
  late String path;
  late Database db;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp(
      'durable_coverage_synthetic_',
    );
    path = '${temporary.path}/coverage.sqlite';
    db = await databaseFactoryFfi.openDatabase(path);
    // The production primary timestamp key, deliberately NO health columns.
    await db.execute('''CREATE TABLE decoded_onehz (
      device_id TEXT NOT NULL DEFAULT '', ts_ms INTEGER NOT NULL,
      PRIMARY KEY(device_id, ts_ms))''');
  });
  tearDown(() async {
    await db.close();
    await temporary.delete(recursive: true);
  });

  Future<void> insert(List<int> timestamps, {String device = ''}) async {
    final batch = db.batch();
    for (final ts in timestamps) {
      batch.insert('decoded_onehz', {'device_id': device, 'ts_ms': ts});
    }
    await batch.commit(noResult: true);
  }

  Future<Map<String, Object?>> read({
    int at = observed,
    int window = 10,
    String device = '',
  }) => readDurableCoverage(
    db,
    observedAtMs: at,
    windowSeconds: window,
    deviceId: device,
  );

  test(
    'empty store distinguishes zero counts from unknown edge and unmeasurable gap',
    () async {
      expect(await read(), {
        'window_seconds': 10,
        'decoded_rows': 0,
        'distinct_seconds': 0,
        'internal_gap_count': 0,
        'max_internal_gap_seconds': null,
        'latest_age_seconds': null,
        'future_rows': 0,
      });
    },
  );

  test(
    'multiple rows per second count once for coverage and internal gaps count missing seconds',
    () async {
      await insert([
        start,
        start + 50,
        start + 1000,
        start + 4000,
        start + 9000,
      ]);
      expect(await read(), {
        'window_seconds': 10,
        'decoded_rows': 5,
        'distinct_seconds': 4,
        'internal_gap_count': 2,
        'max_internal_gap_seconds': 4,
        'latest_age_seconds': 1,
        'future_rows': 0,
      });
    },
  );

  test(
    'window includes its lower bound and excludes the open observation second',
    () async {
      await insert([start - 1, start, start + 999, end - 1, end, observed]);
      final result = await read();
      expect(result['decoded_rows'], 3);
      expect(result['distinct_seconds'], 2);
      expect(result['internal_gap_count'], 1);
      expect(result['max_internal_gap_seconds'], 8);
      expect(
        result['latest_age_seconds'],
        0,
        reason:
            'the current second may be a valid latest edge without being a completed window second',
      );
      expect(
        result['future_rows'],
        0,
        reason: 'observation equality is not future',
      );
    },
  );

  test(
    'unobserved leading and trailing time does not become fabricated internal gaps',
    () async {
      await insert([start + 3000, start + 4000]);
      final result = await read();
      expect(result['decoded_rows'], 2);
      expect(result['distinct_seconds'], 2);
      expect(result['internal_gap_count'], 0);
      expect(result['max_internal_gap_seconds'], 0);
      expect(result['latest_age_seconds'], 6);
    },
  );

  test('one distinct second has no measurable maximum internal gap', () async {
    await insert([start + 1000, start + 1001, start + 1999]);
    final result = await read();
    expect(result['decoded_rows'], 3);
    expect(result['distinct_seconds'], 1);
    expect(result['internal_gap_count'], 0);
    expect(result['max_internal_gap_seconds'], isNull);
    expect(result['latest_age_seconds'], 8);
  });

  test(
    'old data outside the window still supplies an age instead of pretending the store is empty',
    () async {
      await insert([start - 5500]);
      final result = await read();
      expect(result['decoded_rows'], 0);
      expect(result['distinct_seconds'], 0);
      expect(result['latest_age_seconds'], 16);
      expect(result['max_internal_gap_seconds'], isNull);
    },
  );

  test(
    'future rows are counted separately and cannot make an unknown edge look fresh',
    () async {
      await insert([observed + 1, observed + 5000]);
      final result = await read();
      expect(result['decoded_rows'], 0);
      expect(result['future_rows'], 2);
      expect(result['latest_age_seconds'], isNull);
      await insert([observed]);
      expect((await read())['latest_age_seconds'], 0);
      expect((await read())['future_rows'], 2);
    },
  );

  test(
    'primary namespace excludes other devices from rows, gaps, age and future count',
    () async {
      await insert([start, start + 1000]);
      await insert([
        start + 3000,
        start + 6000,
        observed + 2000,
      ], device: 'synthetic-other-device');
      final primary = await read();
      expect(primary['decoded_rows'], 2);
      expect(primary['distinct_seconds'], 2);
      expect(primary['max_internal_gap_seconds'], 0);
      expect(primary['latest_age_seconds'], 9);
      expect(primary['future_rows'], 0);
      final other = await read(device: 'synthetic-other-device');
      expect(other['decoded_rows'], 2);
      expect(other['internal_gap_count'], 1);
      expect(other['max_internal_gap_seconds'], 2);
      expect(other['latest_age_seconds'], 4);
      expect(other['future_rows'], 1);
    },
  );

  test(
    'identifiers are bound as parameters and never appear in the strict output whitelist',
    () async {
      const id = "synthetic' OR 1=1 --";
      await insert([start], device: id);
      final result = await read(device: id);
      expect(result['decoded_rows'], 1);
      expect(result.keys.toSet(), {
        'window_seconds',
        'decoded_rows',
        'distinct_seconds',
        'internal_gap_count',
        'max_internal_gap_seconds',
        'latest_age_seconds',
        'future_rows',
      });
      expect(
        result.values.every((value) => value == null || value is int),
        true,
      );
      for (final forbidden in [
        id,
        'device_id',
        'ts_ms',
        'hrv',
        'ppg',
        'serial',
        'hr',
      ]) {
        expect(jsonEncode(result), isNot(contains(forbidden)));
      }
      expect(() => result['unexpected'] = 1, throwsUnsupportedError);
      expect((await read())['decoded_rows'], 0);
    },
  );

  test(
    'persisted aggregate survives reopen and works with SQLite query_only enabled',
    () async {
      await insert([start, start + 2000]);
      final before = await read();
      await db.close();
      db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      await db.execute('PRAGMA query_only = ON');
      expect(await read(), before);
      expect(
        (await db.rawQuery(
          'SELECT COUNT(*) AS n FROM decoded_onehz',
        )).single['n'],
        2,
      );
      expect((await db.rawQuery('PRAGMA query_only')).single.values.single, 1);
    },
  );

  test(
    'coverage query never evaluates a physiological column even when one is present',
    () async {
      await insert([start, start + 1000]);
      await db.execute('ALTER TABLE decoded_onehz RENAME TO timestamps_only');
      // SELECT * would raise integer overflow while selected timestamps/counts
      // remain readable. This makes accidental sample-value reads observable.
      await db.execute('''CREATE VIEW decoded_onehz AS SELECT device_id, ts_ms,
      abs(-9223372036854775808) AS hr FROM timestamps_only''');
      expect((await read())['decoded_rows'], 2);
      await expectLater(
        db.rawQuery('SELECT hr FROM decoded_onehz'),
        throwsA(isA<DatabaseException>()),
      );
    },
  );

  test(
    'missing schema reports sanitized unavailability rather than fabricated zeros',
    () async {
      await db.execute('DROP TABLE decoded_onehz');
      try {
        await read(device: 'synthetic-private-identifier');
        fail('Expected missing schema to fail');
      } catch (error) {
        expect(error, isA<DurableCoverageUnavailable>());
        expect(error.toString(), 'Durable coverage is unavailable');
        expect(error.toString(), isNot(contains('identifier')));
        expect(error.toString(), isNot(contains('1700000')));
      }
    },
  );

  test(
    'pre-epoch timestamps use floor buckets rather than truncation',
    () async {
      await insert([-2999, -1999, -1]);
      final result = await read(at: 500, window: 3);
      expect(result['decoded_rows'], 3);
      expect(result['distinct_seconds'], 3);
      expect(result['internal_gap_count'], 0);
      expect(result['max_internal_gap_seconds'], 0);
      expect(result['latest_age_seconds'], 0);
    },
  );

  test(
    'invalid observations or unbounded windows fail before reading data',
    () async {
      await expectLater(read(at: -1), throwsArgumentError);
      await expectLater(read(window: 0), throwsArgumentError);
      await expectLater(read(window: 86401), throwsArgumentError);
    },
  );
}
