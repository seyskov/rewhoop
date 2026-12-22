import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/support/sync_diagnostics.dart';
import 'package:openstrap_edge/support/sync_diagnostics_session.dart';

class _Rig {
  _Rig(
    Directory directory, {
    required DateTime Function() now,
    int? savedUntil,
    Future<int?> Function()? load,
    Future<bool> Function(int?)? save,
    Future<Map<String, Object?>> Function()? sample,
  }) : storedUntil = savedUntil,
       file = File('${directory.path}/report-${_next++}.json') {
    recorder = SyncDiagnosticsRecorder(
      now: now,
      outputFile: () async => file,
      sample: () {
        sampleCalls++;
        return sample?.call() ?? Future.value({'connection': 'connected'});
      },
    );
    session = SyncDiagnosticsSession(
      recorder: recorder,
      now: now,
      loadUntil: load ?? () async => storedUntil,
      saveUntil: (value) async {
        writes.add(value);
        if (save != null) return save(value);
        storedUntil = value;
        return true;
      },
    );
  }

  static int _next = 0;
  int? storedUntil;
  final File file;
  final List<int?> writes = [];
  int sampleCalls = 0;
  late final SyncDiagnosticsRecorder recorder;
  late final SyncDiagnosticsSession session;
}

void main() {
  late Directory directory;
  final rigs = <_Rig>[];
  final now = DateTime.utc(2026, 11, 2, 14);
  final tomorrow = now.add(const Duration(hours: 24)).millisecondsSinceEpoch;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('safe-sync-session-');
  });
  tearDown(() async {
    for (final rig in rigs) {
      rig.session.dispose();
      await rig.recorder.stop();
    }
    rigs.clear();
    await directory.delete(recursive: true);
  });

  _Rig make({
    DateTime Function()? clock,
    int? savedUntil,
    Future<int?> Function()? load,
    Future<bool> Function(int?)? save,
    Future<Map<String, Object?>> Function()? sample,
  }) {
    final rig = _Rig(
      directory,
      now: clock ?? () => now,
      savedUntil: savedUntil,
      load: load,
      save: save,
      sample: sample,
    );
    rigs.add(rig);
    return rig;
  }

  test('report contents never grant collection consent', () async {
    {
      final rig = make();
      await rig.file.writeAsString(
        jsonEncode({
          'schema': 1,
          'enabled': true,
          'interval_seconds': 60,
          'snapshots': [],
          'lifecycle_events': [],
        }),
      );
      await rig.session.restore();
      expect(rig.session.enabled, isFalse);
      expect(rig.session.untilMs, isNull);
      expect(rig.sampleCalls, 0);
      expect(rig.writes, isEmpty);
      await rig.session.sampleNow();
      expect(rig.sampleCalls, 0);
    }
  });

  test('explicit start persists consent before collecting', () async {
    {
      final gate = Completer<bool>();
      final entered = Completer<void>();
      final rig = make(
        save: (_) {
          entered.complete();
          return gate.future;
        },
      );
      final start = rig.session.start();
      await entered.future;
      expect(rig.writes, [tomorrow]);
      expect(rig.session.enabled, isFalse);
      expect(rig.sampleCalls, 0);
      gate.complete(true);
      await start;
      expect(rig.session.enabled, isTrue);
      expect(rig.session.untilMs, tomorrow);
      expect(rig.sampleCalls, 1);
    }
  });

  test('restore accepts only the original bounded unexpired grant', () async {
    {
      final until = now.add(const Duration(hours: 2)).millisecondsSinceEpoch;
      final rig = make(savedUntil: until);
      await rig.session.restore();
      expect(rig.session.enabled, isTrue);
      expect(rig.session.untilMs, until);
      expect(rig.writes, isEmpty);
      expect(rig.sampleCalls, 1);
    }
    {
      final rig = make(savedUntil: tomorrow);
      await rig.session.restore();
      expect(rig.session.enabled, isTrue);
      expect(rig.session.untilMs, tomorrow);
      expect(rig.writes, isEmpty);
    }
    {
      for (final invalid in [
        now.millisecondsSinceEpoch - 1,
        now.millisecondsSinceEpoch,
        tomorrow + 1,
        -1,
      ]) {
        final rig = make(savedUntil: invalid);
        await rig.session.restore();
        expect(rig.session.enabled, isFalse);
        expect(rig.session.untilMs, isNull);
        expect(rig.storedUntil, isNull);
        expect(rig.writes, [null]);
        expect(rig.sampleCalls, 0);
      }
    }
  });

  test(
    'restoring removed or invalid consent closes an active RAM session',
    () async {
      {
        final rig = make();
        await rig.session.start();
        rig.storedUntil = tomorrow + 1;
        await rig.session.restore();
        expect(rig.session.enabled, isFalse);
        expect(rig.session.untilMs, isNull);
        expect(rig.storedUntil, isNull);
        final calls = rig.sampleCalls;
        await rig.session.sampleNow();
        expect(rig.sampleCalls, calls);
      }
      {
        final rig = make();
        await rig.session.start();
        rig.storedUntil = null;
        await rig.session.restore();
        expect(rig.session.enabled, isFalse);
        expect(rig.session.untilMs, isNull);
        expect(rig.writes, [tomorrow]);
      }
    },
  );

  test(
    'settings and sample failures expose safe codes and leave the queue usable',
    () async {
      {
        final rig = make(
          load: () async => throw StateError('token-secret HR72'),
        );
        await rig.session.restore();
        expect(rig.session.lastError, 'settings_unavailable');
        expect(rig.session.enabled, isFalse);
        expect(rig.sampleCalls, 0);
        expect(rig.writes, isEmpty);
      }
      {
        for (final throwsRaw in [false, true]) {
          final rig = make(
            save: (_) async {
              if (throwsRaw) throw StateError('sk-private patient-secret');
              return false;
            },
          );
          await expectLater(
            rig.session.start(),
            throwsA(
              predicate(
                (Object e) => e.toString() == 'Bad state: settings_unavailable',
              ),
            ),
          );
          expect(rig.session.lastError, 'settings_unavailable');
          expect(rig.session.enabled, isFalse);
          expect(rig.session.untilMs, isNull);
          expect(rig.sampleCalls, 0);
        }
      }
      {
        final rig = make(save: (until) async => until != null);
        await rig.session.start();
        await expectLater(rig.session.stop(), throwsStateError);
        expect(rig.session.enabled, isFalse);
        expect(rig.session.untilMs, isNull);
        expect(rig.session.lastError, 'stop_settings_unavailable');
        final calls = rig.sampleCalls;
        await rig.session.sampleNow();
        expect(rig.sampleCalls, calls);
      }
      {
        var fail = true;
        final rig = make(save: (_) async => !fail);
        await expectLater(rig.session.start(), throwsStateError);
        fail = false;
        await rig.session.stop();
        await rig.session.start();
        expect(rig.session.enabled, isTrue);
        expect(rig.session.lastError, isNull);
        expect(rig.writes, [tomorrow, null, tomorrow]);
      }
      {
        final rig = make(
          sample: () async => throw StateError('HR72 sk-private'),
        );
        await rig.session.start();
        expect(rig.session.lastError, 'sample_unavailable');
        expect(rig.session.enabled, isTrue);
        expect(rig.session.untilMs, tomorrow);
      }
    },
  );

  test('stop closes RAM before waiting for slow persisted removal', () async {
    {
      final removal = Completer<bool>();
      final entered = Completer<void>();
      final rig = make(
        save: (until) {
          if (until == null) {
            entered.complete();
            return removal.future;
          }
          return Future.value(true);
        },
      );
      await rig.session.start();
      final stopped = rig.session.stop();
      expect(rig.session.enabled, isFalse);
      expect(rig.session.untilMs, isNull);
      await entered.future;
      expect(rig.session.enabled, isFalse);
      final calls = rig.sampleCalls;
      await rig.session.sampleNow();
      expect(rig.sampleCalls, calls);
      removal.complete(true);
      await stopped;
      expect(rig.writes, [tomorrow, null]);
    }
  });

  test(
    'stop supersedes pending grant writes and grant reads without late enable',
    () async {
      {
        final grant = Completer<bool>();
        final entered = Completer<void>();
        final rig = make(
          save: (until) {
            if (until != null) {
              entered.complete();
              return grant.future;
            }
            return Future.value(true);
          },
        );
        final started = rig.session.start();
        await entered.future;
        final stopped = rig.session.stop();
        grant.complete(true);
        await Future.wait([started, stopped]);
        expect(rig.writes, [tomorrow, null]);
        expect(rig.session.enabled, isFalse);
        expect(rig.session.untilMs, isNull);
        expect(rig.sampleCalls, 0);
      }
      {
        final loading = Completer<int?>();
        final entered = Completer<void>();
        final rig = make(
          load: () {
            entered.complete();
            return loading.future;
          },
        );
        final restored = rig.session.restore();
        await entered.future;
        final stopped = rig.session.stop();
        loading.complete(tomorrow);
        await Future.wait([restored, stopped]);
        expect(rig.session.enabled, isFalse);
        expect(rig.session.untilMs, isNull);
        expect(rig.sampleCalls, 0);
        expect(rig.writes, [null]);
      }
    },
  );

  test(
    'serialized start-stop-start preserves latest intent and persistence order',
    () async {
      {
        final grant = Completer<bool>();
        final entered = Completer<void>();
        var firstWrite = true;
        final rig = make(
          save: (until) {
            if (firstWrite) {
              firstWrite = false;
              entered.complete();
              return grant.future;
            }
            return Future.value(true);
          },
        );
        final first = rig.session.start();
        await entered.future;
        final stopped = rig.session.stop();
        final latest = rig.session.start();
        grant.complete(true);
        await Future.wait([first, stopped, latest]);
        expect(rig.writes, [tomorrow, null, tomorrow]);
        expect(rig.session.enabled, isTrue);
        expect(rig.session.untilMs, tomorrow);
        expect(rig.sampleCalls, 1);
      }
    },
  );

  test('expired wall-clock grants cannot start or continue a sample', () async {
    {
      var clock = now;
      final entered = Completer<void>();
      final grant = Completer<bool>();
      final rig = make(
        clock: () => clock,
        save: (until) {
          if (until != null) {
            entered.complete();
            return grant.future;
          }
          return Future.value(true);
        },
      );
      final started = rig.session.start();
      await entered.future;
      clock = now.add(const Duration(hours: 25));
      grant.complete(true);
      await started;
      await rig.session.stop();
      expect(
        rig.sampleCalls,
        0,
        reason: 'an already-expired grant must never open the collection gate',
      );
      expect(rig.session.enabled, isFalse);
      expect(rig.session.untilMs, isNull);
    }
    {
      var clock = now;
      final rig = make(clock: () => clock);
      await rig.session.start();
      clock = now.add(const Duration(hours: 25));
      await rig.session.sampleNow();
      expect(rig.sampleCalls, 1);
      expect(rig.session.enabled, isFalse);
      expect(rig.storedUntil, isNull);
      expect(rig.writes, [tomorrow, null]);
    }
  });

  test('automatic expiry is independent of first sample completion', () async {
    {
      final removed = Completer<void>();
      final until = DateTime.now().add(const Duration(milliseconds: 500));
      final rig = make(
        clock: DateTime.now,
        savedUntil: until.millisecondsSinceEpoch,
        save: (until) async {
          if (until == null) removed.complete();
          return true;
        },
      );
      await rig.session.restore();
      expect(rig.session.enabled, isTrue);
      await removed.future.timeout(const Duration(seconds: 3));
      expect(rig.session.enabled, isFalse);
      expect(rig.session.untilMs, isNull);
      expect(rig.writes, [null]);
    }
    {
      final entered = Completer<void>();
      final sampling = Completer<Map<String, Object?>>();
      final until = DateTime.now().add(const Duration(milliseconds: 500));
      final rig = make(
        clock: DateTime.now,
        savedUntil: until.millisecondsSinceEpoch,
        sample: () {
          entered.complete();
          return sampling.future;
        },
      );
      final restored = rig.session.restore();
      await entered.future;
      // The deadline must already be armed; it cannot depend on sample/file I/O.
      await Future<void>.delayed(const Duration(milliseconds: 650));
      final enabledAfterDeadline = rig.session.enabled;
      sampling.complete({
        'offload': {'records_seen': 999},
      });
      await restored;
      await rig.session.stop();
      expect(enabledAfterDeadline, isFalse);
      expect(rig.recorder.snapshotCount, 0);
      expect(rig.session.untilMs, isNull);
      expect(rig.writes, everyElement(isNull));
    }
  });

  test(
    'repeat controls and clock rollback cannot extend the monotonic deadline',
    () async {
      {
        final wall = DateTime.now();
        var clock = wall;
        final until = wall
            .add(const Duration(milliseconds: 500))
            .millisecondsSinceEpoch;
        final removed = Completer<void>();
        final rig = make(
          clock: () => clock,
          savedUntil: until,
          save: (value) async {
            if (value != null) throw StateError('repeat write must not happen');
            removed.complete();
            return true;
          },
        );
        await rig.session.restore();
        // Moving the wall clock backwards must not extend this process's timer.
        clock = wall.subtract(const Duration(minutes: 1));
        await rig.session.start();
        await rig.session.restore();
        expect(rig.writes, isEmpty);
        expect(rig.sampleCalls, 1);
        expect(rig.session.untilMs, until);
        await removed.future.timeout(const Duration(seconds: 3));
        expect(rig.session.enabled, isFalse);
        expect(rig.writes, [null]);
      }
      {
        final wall = DateTime.now();
        var clock = wall;
        final until = wall
            .add(const Duration(milliseconds: 500))
            .millisecondsSinceEpoch;
        final entered = Completer<void>();
        final sampling = Completer<Map<String, Object?>>();
        final removed = Completer<void>();
        final rig = make(
          clock: () => clock,
          savedUntil: until,
          sample: () {
            entered.complete();
            return sampling.future;
          },
          save: (_) async {
            removed.complete();
            return true;
          },
        );
        final restore = rig.session.restore();
        await entered.future;
        clock = wall.subtract(const Duration(minutes: 1));
        sampling.complete({'connection': 'connected'});
        await restore;
        await removed.future.timeout(const Duration(seconds: 3));
        expect(rig.session.enabled, isFalse);
        expect(rig.writes, [null]);
      }
    },
  );

  test(
    'dispose cancels expiry and rejects pending loads and writes without rearm',
    () async {
      {
        final entered = Completer<void>();
        final loading = Completer<int?>();
        final rig = make(
          load: () {
            entered.complete();
            return loading.future;
          },
        );
        final restored = rig.session.restore();
        await entered.future;
        rig.session.dispose();
        loading.complete(tomorrow);
        await restored;
        await rig.session.start();
        expect(rig.session.enabled, isFalse);
        expect(rig.sampleCalls, 0);
        expect(rig.writes, isEmpty);
      }
      {
        final entered = Completer<void>();
        final grant = Completer<bool>();
        final rig = make(
          save: (_) {
            entered.complete();
            return grant.future;
          },
        );
        final started = rig.session.start();
        await entered.future;
        rig.session.dispose();
        grant.complete(true);
        await started;
        expect(rig.session.enabled, isFalse);
        expect(rig.sampleCalls, 0);
        expect(rig.session.untilMs, isNull);
      }
      {
        final until = DateTime.now().add(const Duration(milliseconds: 500));
        final rig = make(
          clock: DateTime.now,
          savedUntil: until.millisecondsSinceEpoch,
        );
        await rig.session.restore();
        rig.session.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 650));
        expect(rig.session.enabled, isFalse);
        expect(
          rig.writes,
          isEmpty,
          reason: 'disposed expiry cannot mutate consent',
        );
        expect(rig.sampleCalls, 1);
        await rig.session.sampleNow();
        expect(rig.sampleCalls, 1);
      }
      {
        final entered = Completer<void>();
        final sampling = Completer<Map<String, Object?>>();
        final rig = make(
          sample: () {
            entered.complete();
            return sampling.future;
          },
        );
        final started = rig.session.start();
        await entered.future;
        rig.session.dispose();
        var cleared = false;
        final stopped = rig.session.stop().then((_) => cleared = true);
        expect(
          cleared,
          isFalse,
          reason: 'reset must await old sampler I/O before removing consent',
        );
        expect(rig.session.enabled, isFalse);
        expect(rig.writes, [tomorrow]);
        sampling.complete({
          'offload': {'records_seen': 999},
        });
        await Future.wait([started, stopped]);
        expect(cleared, isTrue);
        expect(rig.writes, [tomorrow, null]);
        expect(rig.recorder.snapshotCount, 0);
        expect(rig.session.untilMs, isNull);
        expect(await rig.file.exists(), isFalse);
      }
    },
  );
}
