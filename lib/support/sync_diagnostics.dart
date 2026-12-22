// Opt-in technical sync history. This is a bounded timer, not a wake mechanism.
// The caller owns consent and supplies only technical state; this layer applies
// an independent allow-list before anything is retained or written.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

class SyncDiagnosticsRecorder {
  SyncDiagnosticsRecorder({
    required Future<Map<String, Object?>> Function() sample,
    required Future<File> Function() outputFile,
    DateTime Function()? now,
    void Function()? onChanged,
    this.interval = const Duration(seconds: 60),
    this.maxSnapshots = 1440,
    this.maxEvents = 256,
  }) : _sample = sample,
       _outputFile = outputFile,
       _onChanged = onChanged,
       _now = now ?? DateTime.now {
    if (interval <= Duration.zero || interval > const Duration(days: 1)) {
      throw ArgumentError.value(interval, 'interval');
    }
    if (maxSnapshots < 1 || maxSnapshots > 1440) {
      throw ArgumentError.value(maxSnapshots, 'maxSnapshots');
    }
    if (maxEvents < 1 || maxEvents > 256) {
      throw ArgumentError.value(maxEvents, 'maxEvents');
    }
  }

  static const schemaVersion = 1;
  static const maxFileBytes = 2 * 1024 * 1024;
  static const retention = Duration(hours: 24);
  static const _lifecycles = {'foreground', 'background', 'unknown'};
  static const _connections = {
    'disconnected',
    'scanning',
    'connecting',
    'reconnecting',
    'connected',
    'error',
    'unknown',
  };
  static const _events = {'start', 'stop', 'foreground', 'background'};
  static const _coverageKeys = {
    'window_seconds',
    'decoded_rows',
    'distinct_seconds',
    'internal_gap_count',
    'max_internal_gap_seconds',
    'latest_age_seconds',
    'future_rows',
  };
  static const _offloadKeys = {
    'records_seen',
    'batches_acked',
    'buffered_records',
    'queued_frames',
    'crc_failures_total',
    'crc_failures_this_session',
    'gate_dropped_total',
    'history_requests',
    'history_completions',
    'successful_bursts',
    'hello_failures',
    'foreign_records_banked',
    'foreign_claims_deferred',
  };

  final Future<Map<String, Object?>> Function() _sample;
  final Future<File> Function() _outputFile;
  final DateTime Function() _now;
  final void Function()? _onChanged;
  final Duration interval;
  final int maxSnapshots;
  final int maxEvents;
  final List<Map<String, Object?>> _snapshots = [];
  final List<Map<String, Object?>> _lifecycleEvents = [];
  Timer? _timer;
  Future<void>? _inFlight;
  Future<void>? _stopping;
  File? _file;
  bool _loaded = false;
  bool _enabled = false;
  bool _disposed = false;
  int _epoch = 0;
  String? _lastError;

  bool get enabled => _enabled;
  bool get busy => _inFlight != null || _stopping != null;
  int get snapshotCount => _snapshots.length;
  Map<String, Object?>? get lastSnapshot =>
      _snapshots.isEmpty ? null : _snapshots.last;

  /// Fixed codes only. Provider, filesystem and sample exception text is never
  /// retained, logged, or included in the export.
  String? get lastError => _lastError;

  Future<void> start() async {
    final stopping = _stopping;
    if (stopping != null) await stopping;
    if (_disposed) return;
    if (_enabled) {
      await _inFlight;
      return;
    }
    _enabled = true;
    final epoch = ++_epoch;
    _addEvent('start');
    await sampleNow();
    if (!_current(epoch)) return;
    _timer ??= Timer.periodic(interval, (_) {
      unawaited(sampleNow());
    });
  }

  /// Cancel collection immediately, wait for earlier I/O, then atomically mark
  /// the existing export disabled. No sample can publish or write afterwards.
  Future<void> stop() {
    final stopping = _stopping;
    if (stopping != null) return stopping;
    if (!_enabled && _inFlight == null) return Future.value();
    _enabled = false;
    ++_epoch;
    _timer?.cancel();
    _timer = null;
    _addEvent('stop');
    final pending = _inFlight;
    final done = Completer<void>();
    _stopping = done.future;
    _notify();
    unawaited(() async {
      try {
        await pending;
        if (!_disposed && _file != null) {
          await _persist(enabled: false);
        }
      } finally {
        _stopping = null;
        _notify();
        done.complete();
      }
    }());
    return done.future;
  }

  /// Calls while disabled, or unknown/free-form lifecycle strings, are ignored.
  void noteLifecycle(String event) {
    if (!_enabled || _disposed || !_events.contains(event)) return;
    _addEvent(event);
  }

  /// Coalesces overlapping ticks/manual requests into the existing sample.
  Future<void> sampleNow() {
    if (!_enabled || _disposed) return Future.value();
    final pending = _inFlight;
    if (pending != null) return pending;
    final done = Completer<void>();
    _inFlight = done.future;
    final epoch = _epoch;
    _notify();
    unawaited(() async {
      try {
        await _takeSample(epoch);
      } finally {
        _inFlight = null;
        _notify();
        done.complete();
      }
    }());
    return done.future;
  }

  void dispose() {
    _disposed = true;
    _enabled = false;
    ++_epoch;
    _timer?.cancel();
    _timer = null;
  }

  /// Signal state changes without passing payloads or exposing observer errors.
  /// Disposal silences even the completion of already-running I/O.
  void _notify() {
    if (_disposed) return;
    try {
      _onChanged?.call();
    } catch (_) {
      // Rendering/listener failures must not stop collection or disclose text.
    }
  }

  bool _current(int epoch) => !_disposed && _enabled && epoch == _epoch;

  Future<void> _takeSample(int epoch) async {
    if (!_loaded) await _load();
    if (!_current(epoch)) return;
    final Map<String, Object?> raw;
    try {
      raw = await _sample();
    } catch (_) {
      if (_current(epoch)) _lastError = 'sample_unavailable';
      return;
    }
    if (!_current(epoch)) return;
    try {
      final snapshot = _safeSnapshot(raw, _now().millisecondsSinceEpoch);
      _snapshots.add(snapshot);
      _trim();
      await _persist(enabled: true, epoch: epoch);
    } catch (_) {
      if (_current(epoch)) _lastError = 'sample_unavailable';
    }
  }

  void _addEvent(String event) {
    _lifecycleEvents.add(
      Map.unmodifiable({
        'at_ms': _now().millisecondsSinceEpoch,
        'event': event,
      }),
    );
    _trim();
  }

  void _trim() {
    final cutoff = _now().subtract(retention).millisecondsSinceEpoch;
    _snapshots.removeWhere((s) => (s['observed_at_ms'] as int) < cutoff);
    _lifecycleEvents.removeWhere((e) => (e['at_ms'] as int) < cutoff);
    if (_snapshots.length > maxSnapshots) {
      _snapshots.removeRange(0, _snapshots.length - maxSnapshots);
    }
    if (_lifecycleEvents.length > maxEvents) {
      _lifecycleEvents.removeRange(0, _lifecycleEvents.length - maxEvents);
    }
  }

  Future<void> _load() async {
    _loaded = true;
    try {
      final file = await _outputFile();
      if (_disposed) return;
      _file = file;
      if (!await file.exists()) return;
      if (await file.length() > maxFileBytes) return;
      final bytes = <int>[];
      await for (final chunk in file.openRead()) {
        if (bytes.length + chunk.length > maxFileBytes) return;
        bytes.addAll(chunk);
      }
      if (_disposed) return;
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map ||
          data['schema'] is! int ||
          data['schema'] != schemaVersion ||
          data['enabled'] is! bool ||
          !_safeNumber(data['interval_seconds']) ||
          (data['interval_seconds'] as num) <= 0 ||
          (data['interval_seconds'] as num) > 86400 ||
          data['snapshots'] is! List ||
          data['lifecycle_events'] is! List ||
          (data['snapshots'] as List).length > 1440 ||
          (data['lifecycle_events'] as List).length > 256 ||
          data.keys.any(
            (key) => !const {
              'schema',
              'enabled',
              'interval_seconds',
              'snapshots',
              'lifecycle_events',
            }.contains(key),
          )) {
        return;
      }
      final restored = <Map<String, Object?>>[];
      for (final item in (data['snapshots'] as List).take(1440)) {
        if (item is! Map || !_validTime(item['observed_at_ms'])) continue;
        restored.add(_safeSnapshot(item, item['observed_at_ms'] as int));
      }
      _snapshots.addAll(restored);
      final events = <Map<String, Object?>>[];
      for (final item in (data['lifecycle_events'] as List).take(256)) {
        if (item is! Map ||
            !_validTime(item['at_ms']) ||
            !_events.contains(item['event'])) {
          continue;
        }
        events.add(
          Map.unmodifiable({
            'at_ms': item['at_ms'] as int,
            'event': item['event'] as String,
          }),
        );
      }
      // Keep lifecycle events received while loading; consent is never restored.
      _lifecycleEvents.insertAll(0, events);
      _trim();
    } catch (_) {
      // A corrupt/old/oversized export cannot block collection or disclose its
      // contents. A subsequent safe snapshot replaces it atomically.
      _lastError = 'write_unavailable';
    }
  }

  bool _validTime(Object? value) =>
      value is int &&
      value >= 0 &&
      value <= _now().add(const Duration(minutes: 5)).millisecondsSinceEpoch;

  static bool _safeNumber(Object? value) =>
      value is num && value.isFinite && value >= 0 && value <= 9007199254740991;

  static Map<String, Object?> _numbers(Object? value, Set<String> keys) {
    if (value is! Map) return const {};
    return Map.unmodifiable({
      for (final key in keys)
        if (_safeNumber(value[key])) key: value[key] as num,
    });
  }

  static Map<String, Object?> _safeSnapshot(Map raw, int at) =>
      Map.unmodifiable({
        'observed_at_ms': at,
        'lifecycle': _lifecycles.contains(raw['lifecycle'])
            ? raw['lifecycle'] as String
            : 'unknown',
        'connection': _connections.contains(raw['connection'])
            ? raw['connection'] as String
            : 'unknown',
        'coverage': _numbers(raw['coverage'], _coverageKeys),
        'offload': _numbers(raw['offload'], _offloadKeys),
      });

  Future<void> _persist({required bool enabled, int? epoch}) async {
    if (_disposed || (epoch != null && !_current(epoch))) return;
    File? tmp;
    try {
      final file = _file ??= await _outputFile();
      if (_disposed || (epoch != null && !_current(epoch))) return;
      _trim();
      final data = jsonEncode({
        'schema': schemaVersion,
        'enabled': enabled,
        'interval_seconds': interval.inMicroseconds / 1000000,
        'snapshots': _snapshots,
        'lifecycle_events': _lifecycleEvents,
      });
      if (utf8.encode(data).length > maxFileBytes) {
        _lastError = 'write_unavailable';
        return;
      }
      tmp = File('${file.path}.tmp');
      await file.parent.create(recursive: true);
      if (_disposed || (epoch != null && !_current(epoch))) return;
      await tmp.writeAsString(data, flush: true);
      if (_disposed || (epoch != null && !_current(epoch))) return;
      await tmp.rename(file.path);
      if (!_disposed) _lastError = null;
    } catch (_) {
      if (!_disposed) _lastError = 'write_unavailable';
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }
}
