// The demo build's synthetic WHOOP export (lib/demo/demo_export.dart) must go
// through the real importer unchanged: every file recognised, one day per
// night including today, workouts kept, and a second load replacing rather
// than duplicating — the "load demo twice" case the course reviewer runs.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/substrate.dart' show localDateLabel;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/demo/demo_export.dart';
import 'package:openstrap_edge/import/whoop_import.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_demo_export_test.db';
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    tmp = Directory.systemTemp.createTempSync('openstrap_demo_export');
  });

  setUp(() => SharedPreferences.setMockInitialValues({}));

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('the demo export is the same for the same day', () {
    final now = DateTime(2026, 11, 7, 12);
    final a = buildDemoWhoopCsv(now: now);
    final b = buildDemoWhoopCsv(now: now);
    expect(a, b);
    expect(a.keys, kDemoExportFiles);
    // Header + one row per night.
    expect(a['physiological_cycles.csv']!.trim().split('\n'), hasLength(kDemoDays + 1));
    expect(a['sleeps.csv']!.trim().split('\n'), hasLength(kDemoDays + 1));
    expect(a['workouts.csv']!.trim().split('\n').length, greaterThan(5));
  });

  test('the importer takes every file, every night and today', () async {
    final now = DateTime.now();
    final paths = await writeDemoWhoopExport(tmp, now: now);
    final first = await WhoopImporter.importFiles(paths);
    expect(first.days, kDemoDays);
    expect(first.workouts, greaterThan(5));

    final db = await LocalDb.instance;
    Future<int> count(String sql) async =>
        (await db.rawQuery(sql)).first.values.first as int;
    final days = await count('SELECT COUNT(DISTINCT day_id) FROM day_result');
    final sessions = await count(
        "SELECT COUNT(*) FROM sessions WHERE id LIKE '${WhoopImporter.workoutIdPrefix}%'");
    expect(days, kDemoDays);
    expect(sessions, first.workouts);
    final today = await db.rawQuery(
        'SELECT 1 FROM day_result WHERE day_id = ?', [localDateLabel(now.millisecondsSinceEpoch ~/ 1000)]);
    expect(today, isNotEmpty, reason: 'the dashboard needs a today');

    // Loading the demo a second time replaces, never duplicates.
    final again = await WhoopImporter.importFiles(
        await writeDemoWhoopExport(tmp, now: now));
    expect(again.days, kDemoDays);
    expect(await count('SELECT COUNT(DISTINCT day_id) FROM day_result'), days);
    expect(
        await count(
            "SELECT COUNT(*) FROM sessions WHERE id LIKE '${WhoopImporter.workoutIdPrefix}%'"),
        sessions);
  });
}
