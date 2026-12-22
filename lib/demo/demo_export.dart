// demo_export.dart — synthetic WHOOP "My Data" export for the demo build.
//
// The demo APK (`--dart-define=REWHOOP_DEMO=true`, application id
// `app.seyskov.whooplab.demo`) lets someone without a band walk the import →
// dashboard path. It writes three CSVs in the WHOOP export layout and hands
// them to the SAME importer a real export goes through: nothing here writes to
// the database or invents a metric downstream of the import. Every value is
// synthetic, generated from a fixed seed, and the demo build is a separate
// application id, so it never shares storage with a real install.
//
// The export ends on the device's current day so the dashboard has a "today"
// whenever the demo is opened; the shape of the series is the same every run.

import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// True only in the demo build.
const bool kRewhoopDemo = bool.fromEnvironment('REWHOOP_DEMO');

/// Fixed seed: the same series on every device and every run.
const int kDemoSeed = 20261107;

/// Days of history in the demo export.
const int kDemoDays = 42;

/// File names of a WHOOP export, as the importer classifies them by header.
const List<String> kDemoExportFiles = [
  'physiological_cycles.csv',
  'sleeps.csv',
  'workouts.csv',
];

/// Writes the demo export into [dir] and returns the CSV paths.
///
/// [now] fixes "today" (tests); the zone column is [now]'s own UTC offset so
/// every night files under the local date it was lived in.
Future<List<String>> writeDemoWhoopExport(
  Directory dir, {
  DateTime? now,
  int days = kDemoDays,
}) async {
  final csv = buildDemoWhoopCsv(now: now ?? DateTime.now(), days: days);
  final paths = <String>[];
  for (final name in kDemoExportFiles) {
    final f = File(p.join(dir.path, name));
    await f.writeAsString(csv[name]!, flush: true);
    paths.add(f.path);
  }
  return paths;
}

/// Pure builder: file name → CSV text. Deterministic for a given [now].
Map<String, String> buildDemoWhoopCsv({required DateTime now, int days = kDemoDays}) {
  final rnd = Random(kDemoSeed);
  final zone = _zone(now.timeZoneOffset);
  final today = DateTime(now.year, now.month, now.day);

  final cycles = StringBuffer(
      'Cycle start time,Cycle end time,Cycle timezone,Recovery score %,'
      'Resting heart rate (bpm),Heart rate variability (ms),Skin temp (celsius),'
      'Blood oxygen %,Day Strain,Energy burned (cal),Max HR (bpm),Average HR (bpm),'
      'Sleep onset,Wake onset,Sleep performance %,Respiratory rate (rpm),'
      'Asleep duration (min),In bed duration (min),Light sleep duration (min),'
      'Deep (SWS) duration (min),REM duration (min),Awake duration (min),'
      'Sleep need (min),Sleep debt (min),Sleep efficiency %,Sleep consistency %\n');
  final sleeps = StringBuffer(
      'Cycle start time,Cycle end time,Cycle timezone,Sleep onset,Wake onset,'
      'Sleep performance %,Respiratory rate (rpm),Asleep duration (min),'
      'In bed duration (min),Light sleep duration (min),Deep (SWS) duration (min),'
      'REM duration (min),Awake duration (min),Sleep need (min),Sleep debt (min),'
      'Sleep efficiency %,Sleep consistency %,Nap\n');
  final workouts = StringBuffer(
      'Cycle start time,Cycle end time,Cycle timezone,Workout start time,'
      'Workout end time,Duration (min),Activity name,Activity Strain,'
      'Energy burned (cal),Max HR (bpm),Average HR (bpm),GPS enabled\n');

  const activities = ['Running', 'Functional Fitness', 'Cycling', 'Yoga'];
  // Sleep onsets first: cycle i runs from onset i to onset i+1.
  final onsets = <DateTime>[
    for (var i = 0; i < days; i++)
      today
          .subtract(Duration(days: days - i))
          .add(Duration(hours: 23, minutes: rnd.nextInt(80) - 40)),
  ];
  var fatigue = 0.0;
  for (var i = 0; i < days; i++) {
    final onset = onsets[i];
    final cycleEnd = i + 1 < days ? _ts(onsets[i + 1]) : '';
    final inBed = 420 + rnd.nextInt(90);
    final awake = 18 + rnd.nextInt(30);
    final asleep = inBed - awake;
    final deep = (asleep * (0.17 + rnd.nextDouble() * 0.06)).round();
    final rem = (asleep * (0.20 + rnd.nextDouble() * 0.06)).round();
    final light = asleep - deep - rem;
    final wake = onset.add(Duration(minutes: inBed));
    const need = 470;
    final debt = max(0, need - asleep);
    final perf = min(100, (asleep / need * 100).round());
    final eff = (asleep / inBed * 100).toStringAsFixed(1);
    final consistency = 70 + rnd.nextInt(25);
    final resp = (14.2 + rnd.nextDouble() * 1.6).toStringAsFixed(1);

    // A weekly rhythm plus the previous day's load: HRV and recovery dip
    // after hard days, which is what makes the trend screens worth looking at.
    final weekly = sin(2 * pi * i / 7);
    final hrv = (64 + 9 * weekly - 6 * fatigue + rnd.nextInt(9) - 4).round();
    final rhr = (54 - 2 * weekly + 2 * fatigue + rnd.nextInt(3) - 1).round();
    final recovery =
        (58 + 22 * weekly - 12 * fatigue + rnd.nextInt(13) - 6).clamp(8, 99).round();
    final skin = (33.4 + rnd.nextDouble() * 0.8).toStringAsFixed(2);
    final spo2 = (95.5 + rnd.nextDouble() * 2.5).toStringAsFixed(1);

    final isToday = i == days - 1;
    final hasWorkout = !isToday && rnd.nextInt(7) < 3;
    final strain = isToday
        ? 3.5 + rnd.nextDouble() * 2
        : (hasWorkout ? 11.5 + rnd.nextDouble() * 5.5 : 6 + rnd.nextDouble() * 4);
    fatigue = ((strain - 9) / 6).clamp(0.0, 1.0);
    final energy = (1900 + strain * 70 + rnd.nextInt(200)).round();
    final maxHr = (120 + strain * 4.5 + rnd.nextInt(8)).round();
    final avgHr = 62 + rnd.nextInt(10);

    final cStart = _ts(onset);
    cycles.writeln([
      cStart, cycleEnd, zone, recovery, rhr, hrv, skin, spo2,
      strain.toStringAsFixed(1), energy, maxHr, avgHr,
      cStart, _ts(wake), perf, resp, asleep, inBed, light, deep, rem, awake,
      need, debt, eff, consistency,
    ].join(','));
    sleeps.writeln([
      cStart, cycleEnd, zone, cStart, _ts(wake), perf, resp, asleep, inBed,
      light, deep, rem, awake, need, debt, eff, consistency, 'false',
    ].join(','));

    if (hasWorkout) {
      final start = DateTime(wake.year, wake.month, wake.day, 18, rnd.nextInt(50));
      final dur = 30 + rnd.nextInt(45);
      final name = activities[rnd.nextInt(activities.length)];
      final wStrain = name == 'Yoga' ? 4 + rnd.nextDouble() * 3 : 9 + rnd.nextDouble() * 6;
      workouts.writeln([
        cStart, cycleEnd, zone, _ts(start), _ts(start.add(Duration(minutes: dur))),
        dur, name, wStrain.toStringAsFixed(1), (dur * (name == 'Yoga' ? 4 : 10)).round(),
        (130 + wStrain * 4).round(), (110 + wStrain * 2.5).round(),
        name == 'Running' || name == 'Cycling' ? 'true' : 'false',
      ].join(','));
    }
  }
  return {
    'physiological_cycles.csv': cycles.toString(),
    'sleeps.csv': sleeps.toString(),
    'workouts.csv': workouts.toString(),
  };
}

String _two(int v) => v.toString().padLeft(2, '0');

/// Wall-clock time as WHOOP writes it; the zone travels in its own column.
String _ts(DateTime t) =>
    '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}:00';

/// "UTC+03:00" — the format the importer's zone parser accepts.
String _zone(Duration off) {
  final sign = off.isNegative ? '-' : '+';
  final m = off.inMinutes.abs();
  return 'UTC$sign${_two(m ~/ 60)}:${_two(m % 60)}';
}
