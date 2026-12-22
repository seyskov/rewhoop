import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/support/sync_diagnostics.dart';

void main() {
  late Directory dir;
  late File output;
  final recorders = <SyncDiagnosticsRecorder>[];
  final at = DateTime.utc(2026, 11, 2, 12);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('safe-sync-diagnostics-');
    output = File('${dir.path}/technical.json');
  });
  tearDown(() async {
    for (final recorder in recorders) {
      await recorder.stop();
      recorder.dispose();
    }
    recorders.clear();
    await dir.delete(recursive: true);
  });

  SyncDiagnosticsRecorder make({
    Future<Map<String, Object?>> Function()? sample,
    Future<File> Function()? file,
    DateTime Function()? now,
    void Function()? onChanged,
    int maxSnapshots = 1440,
    int maxEvents = 256,
    Duration interval = const Duration(seconds: 60),
  }) {
    final recorder = SyncDiagnosticsRecorder(
      sample:
          sample ??
          () async => {
            'lifecycle': 'background',
            'connection': 'connected',
            'coverage': {
              'window_seconds': 900,
              'decoded_rows': 180,
              'distinct_seconds': 175,
              'internal_gap_count': 2,
              'max_internal_gap_seconds': 8,
              'latest_age_seconds': 3,
              'future_rows': 0,
            },
            'offload': {'records_seen': 42, 'batches_acked': 2},
          },
      outputFile: file ?? () async => output,
      now: now ?? () => at,
      onChanged: onChanged,
      maxSnapshots: maxSnapshots,
      maxEvents: maxEvents,
      interval: interval,
    );
    recorders.add(recorder);
    return recorder;
  }

  Future<Map<String, dynamic>> read() async =>
      jsonDecode(await output.readAsString()) as Map<String, dynamic>;

  test(
    'disabled by default; no callbacks or file before explicit start',
    () async {
      var calls = 0;
      final r = make(
        sample: () async {
          calls++;
          return {};
        },
      );
      expect(r.enabled, isFalse);
      expect(r.busy, isFalse);
      r.noteLifecycle('foreground');
      await r.sampleNow();
      await r.stop();
      expect(calls, 0);
      expect(await output.exists(), isFalse);
    },
  );

  test('start takes an immediate snapshot and exports only schema 1', () async {
    final r = make();
    await r.start();
    expect(r.enabled, isTrue);
    expect(r.busy, isFalse);
    expect(r.snapshotCount, 1);
    expect(r.lastSnapshot?['observed_at_ms'], at.millisecondsSinceEpoch);
    final data = await read();
    expect(data.keys.toSet(), {
      'schema',
      'enabled',
      'interval_seconds',
      'snapshots',
      'lifecycle_events',
    });
    expect(data['schema'], 1);
    expect(data['enabled'], isTrue);
    expect(data['interval_seconds'], 60);
    expect((data['snapshots'] as List).single['offload'], {
      'records_seen': 42,
      'batches_acked': 2,
    });
    expect((data['lifecycle_events'] as List).single['event'], 'start');
    expect(await File('${output.path}.tmp').exists(), isFalse);
  });

  test(
    'malicious maps cannot inject raw measurements IDs keys or errors',
    () async {
      final r = make(
        sample: () async => {
          'observed_at_ms': 123,
          'lifecycle': 'secret-life',
          'connection': 'token-secret',
          'hr': 72,
          'raw': [1, 2, 3],
          'token': 'sk-secret-key',
          'device_id': 'AA:BB:CC:DD:EE:FF',
          'error': 'private exception',
          'coverage': {
            'window_seconds': 60,
            'hr': 72,
            'decoded_rows': 'secret-row',
            'distinct_seconds': double.nan,
            'internal_gap_count': double.infinity,
            'max_internal_gap_seconds': -1,
            'latest_age_seconds': null,
            'future_rows': {'raw': 'nested-secret'},
          },
          'offload': {
            'records_seen': 1,
            'batches_acked': true,
            'buffered_records': double.negativeInfinity,
            'queued_frames': 9007199254740992,
            'token': 'sk-nested-secret',
            'hr': 72,
            'raw': [7],
          },
        },
      );
      await r.start();
      final text = await output.readAsString();
      for (final forbidden in [
        'secret',
        'AA:BB',
        '"hr"',
        '"raw"',
        '"token"',
        '"device_id"',
        '"error"',
        'NaN',
        'Infinity',
      ]) {
        expect(text, isNot(contains(forbidden)));
      }
      expect(r.lastSnapshot?['observed_at_ms'], at.millisecondsSinceEpoch);
      expect(r.lastSnapshot?['lifecycle'], 'unknown');
      expect(r.lastSnapshot?['connection'], 'unknown');
      expect(r.lastSnapshot?['coverage'], {'window_seconds': 60});
      expect(r.lastSnapshot?['offload'], {'records_seen': 1});
    },
  );

  test('snapshot maps are deeply immutable', () async {
    final r = make();
    await r.start();
    expect(() => r.lastSnapshot!['token'] = 'private', throwsUnsupportedError);
    final coverage = r.lastSnapshot!['coverage'] as Map;
    expect(() => coverage['hr'] = 72, throwsUnsupportedError);
  });

  test('start is idempotent and concurrent samples coalesce', () async {
    final pending = Completer<Map<String, Object?>>();
    final entered = Completer<void>();
    var calls = 0;
    final r = make(
      sample: () {
        calls++;
        entered.complete();
        return pending.future;
      },
    );
    final first = r.start();
    await entered.future;
    final second = r.start();
    final third = r.sampleNow();
    expect(r.busy, isTrue);
    expect(calls, 1);
    pending.complete({'connection': 'connected'});
    await Future.wait([first, second, third]);
    await r.start();
    expect(calls, 1);
    expect(r.snapshotCount, 1);
    expect((await read())['lifecycle_events'], hasLength(1));
  });

  test('stop waits for in-flight sample and rejects its late result', () async {
    final pending = Completer<Map<String, Object?>>();
    final entered = Completer<void>();
    final r = make(
      sample: () {
        entered.complete();
        return pending.future;
      },
    );
    final start = r.start();
    await entered.future;
    var stopped = false;
    final stop = r.stop().then((_) => stopped = true);
    expect(r.enabled, isFalse);
    expect(stopped, isFalse);
    pending.complete({
      'offload': {'records_seen': 999},
    });
    await Future.wait([start, stop]);
    expect(stopped, isTrue);
    expect(r.busy, isFalse);
    expect(r.snapshotCount, 0);
    final data = await read();
    expect(data['enabled'], isFalse);
    expect(data['snapshots'], isEmpty);
    final text = await output.readAsString();
    await r.sampleNow();
    await r.stop();
    expect(await output.readAsString(), text);
  });

  test('periodic ticks stop without a late timer re-arm or write', () async {
    final ticked = Completer<void>();
    var calls = 0;
    final r = make(
      interval: const Duration(milliseconds: 10),
      sample: () async {
        calls++;
        if (calls == 2) ticked.complete();
        return {'connection': 'connected'};
      },
    );
    await r.start();
    await ticked.future.timeout(const Duration(seconds: 2));
    await r.stop();
    final callsAtStop = calls;
    final savedAtStop = await output.readAsString();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(calls, callsAtStop);
    expect(await output.readAsString(), savedAtStop);
    expect(r.enabled, isFalse);
    expect((await read())['enabled'], isFalse);
  });

  test(
    'explicit restart waits for the prior stop and samples a new run',
    () async {
      final pending = Completer<Map<String, Object?>>();
      final entered = Completer<void>();
      var calls = 0;
      final r = make(
        sample: () {
          calls++;
          if (calls == 1) {
            entered.complete();
            return pending.future;
          }
          return Future.value({'connection': 'connected'});
        },
      );
      final first = r.start();
      await entered.future;
      final stop = r.stop();
      final restart = r.start();
      pending.complete({'connection': 'error'});
      await Future.wait([first, stop, restart]);
      expect(calls, 2);
      expect(r.enabled, isTrue);
      expect(r.snapshotCount, 1);
      expect(r.lastSnapshot?['connection'], 'connected');
      expect((await read())['enabled'], isTrue);
    },
  );

  test('dispose prevents a late sample from creating an export', () async {
    final pending = Completer<Map<String, Object?>>();
    final entered = Completer<void>();
    final r = make(
      sample: () {
        entered.complete();
        return pending.future;
      },
    );
    final start = r.start();
    await entered.future;
    r.dispose();
    pending.complete({
      'offload': {'records_seen': 42},
    });
    await start;
    expect(r.enabled, isFalse);
    expect(r.snapshotCount, 0);
    expect(await output.exists(), isFalse);
    await r.start();
    expect(await output.exists(), isFalse);
  });

  test('history and lifecycle events have hard count bounds', () async {
    final r = make(maxSnapshots: 3, maxEvents: 2);
    await r.start();
    for (var i = 0; i < 8; i++) {
      r.noteLifecycle(i.isEven ? 'background' : 'foreground');
      await r.sampleNow();
    }
    r.noteLifecycle('raw-token-secret');
    expect(r.snapshotCount, 3);
    final data = await read();
    expect(data['snapshots'], hasLength(3));
    expect(data['lifecycle_events'], hasLength(2));
    expect(await output.readAsString(), isNot(contains('secret')));
    await r.stop();
    expect((await read())['lifecycle_events'], hasLength(2));
  });

  test('history older than 24 hours is removed', () async {
    var clock = at;
    final r = make(now: () => clock);
    await r.start();
    clock = clock.add(const Duration(hours: 25));
    await r.sampleNow();
    expect(r.snapshotCount, 1);
    expect((await read())['lifecycle_events'], isEmpty);
  });

  test(
    'reload retains only sanitized history and never restores consent',
    () async {
      final first = make();
      await first.start();
      first.noteLifecycle('background');
      await first.stop();
      first.dispose();
      final data = await read();
      data['enabled'] = true;
      (data['snapshots'] as List).single['raw'] = 'private-wave';
      (data['snapshots'] as List).single['coverage']['token'] = 'sk-private';
      (data['lifecycle_events'] as List).add({
        'at_ms': at.millisecondsSinceEpoch,
        'event': 'private-event',
        'raw': 'private',
      });
      await output.writeAsString(jsonEncode(data));
      final second = make();
      expect(second.enabled, isFalse);
      expect(second.snapshotCount, 0);
      await second.sampleNow();
      expect(second.snapshotCount, 0);
      await second.start();
      expect(second.snapshotCount, 2);
      expect(await output.readAsString(), isNot(contains('private')));
    },
  );

  test('unknown schemas and top-level keys are rejected on reload', () async {
    for (final bad in [
      {'schema': 99},
      {
        'schema': 1,
        'enabled': true,
        'interval_seconds': 60,
        'snapshots': [],
        'lifecycle_events': [],
        'token': 'secret',
      },
    ]) {
      await output.writeAsString(jsonEncode(bad));
      final r = make();
      await r.start();
      expect(r.snapshotCount, 1);
      expect(await output.readAsString(), isNot(contains('secret')));
      await r.stop();
      r.dispose();
    }
  });

  test(
    'oversized prior JSON is ignored and replaced within size cap',
    () async {
      await output.writeAsString(
        'x' * (SyncDiagnosticsRecorder.maxFileBytes + 1),
      );
      final r = make();
      await r.start();
      expect(r.snapshotCount, 1);
      expect(
        await output.length(),
        lessThan(SyncDiagnosticsRecorder.maxFileBytes),
      );
    },
  );

  test('old and future cached observations are discarded', () async {
    await output.writeAsString(
      jsonEncode({
        'schema': 1,
        'enabled': false,
        'interval_seconds': 60,
        'snapshots': [
          {
            'observed_at_ms': at
                .subtract(const Duration(hours: 25))
                .millisecondsSinceEpoch,
          },
          {
            'observed_at_ms': at
                .add(const Duration(days: 1))
                .millisecondsSinceEpoch,
          },
        ],
        'lifecycle_events': [
          {'at_ms': -1, 'event': 'start'},
          {
            'at_ms': at.add(const Duration(days: 1)).millisecondsSinceEpoch,
            'event': 'stop',
          },
        ],
      }),
    );
    final r = make();
    await r.start();
    expect(r.snapshotCount, 1);
    expect((await read())['lifecycle_events'], hasLength(1));
  });

  test('sampling and filesystem failures expose fixed codes only', () async {
    final failed = make(
      sample: () async => throw StateError('sk-secret raw HR72'),
    );
    await failed.start();
    expect(failed.lastError, 'sample_unavailable');
    expect(failed.snapshotCount, 0);
    final blocked = File('${dir.path}/blocked');
    await blocked.writeAsString('parent is a file');
    final unwritable = make(
      file: () async => File('${blocked.path}/output.json'),
    );
    await unwritable.start();
    expect(unwritable.lastError, 'write_unavailable');
    expect(unwritable.lastError, isNot(contains('secret')));
    expect(await File('${blocked.path}/output.json').exists(), isFalse);
  });

  test(
    'observers see completed snapshots and stop but never post-dispose I/O',
    () async {
      final observations =
          <({bool enabled, bool busy, int snapshots, String? error})>[];
      late SyncDiagnosticsRecorder r;
      var failSample = false;
      Completer<Map<String, Object?>>? pending;
      Completer<void>? entered;
      r = make(
        sample: () {
          if (failSample) throw StateError('private provider exception');
          if (pending != null) {
            entered!.complete();
            return pending.future;
          }
          return Future.value({
            'offload': {'records_seen': 42},
          });
        },
        onChanged: () {
          observations.add((
            enabled: r.enabled,
            busy: r.busy,
            snapshots: r.snapshotCount,
            error: r.lastError,
          ));
          if (observations.length == 1) {
            throw StateError('private listener exception');
          }
        },
      );
      await r.start();
      expect(observations.first.enabled, isTrue);
      expect(observations.first.busy, isTrue);
      expect(observations.last, (
        enabled: true,
        busy: false,
        snapshots: 1,
        error: null,
      ));
      expect(r.lastSnapshot?['offload'], {'records_seen': 42});
      failSample = true;
      await r.sampleNow();
      expect(observations.last.error, 'sample_unavailable');
      await r.stop();
      expect(observations.last.enabled, isFalse);
      expect(observations.last.busy, isFalse);
      expect(await output.readAsString(), isNot(contains('private')));

      failSample = false;
      pending = Completer<Map<String, Object?>>();
      entered = Completer<void>();
      final restarting = r.start();
      await entered.future;
      r.dispose();
      final countAtDispose = observations.length;
      pending.complete({
        'offload': {'records_seen': 99},
      });
      await restarting;
      await r.stop();
      await r.sampleNow();
      expect(observations.length, countAtDispose);
    },
  );

  test('invalid bounds cannot enable unbounded collection', () {
    expect(() => make(maxSnapshots: 1441), throwsArgumentError);
    expect(() => make(maxEvents: 257), throwsArgumentError);
    expect(() => make(maxSnapshots: 0), throwsArgumentError);
    expect(() => make(interval: Duration.zero), throwsArgumentError);
  });
}
