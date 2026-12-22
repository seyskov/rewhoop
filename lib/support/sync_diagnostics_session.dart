import 'dart:async';

import 'sync_diagnostics.dart';

/// One explicit, persisted diagnostic session, capped at 24 hours. Consent is
/// owned here, separately from the contents of a previously exported report.
class SyncDiagnosticsSession {
  SyncDiagnosticsSession({
    required this.recorder,
    required Future<int?> Function() loadUntil,
    required Future<bool> Function(int?) saveUntil,
    DateTime Function()? now,
  }) : _loadUntil = loadUntil,
       _saveUntil = saveUntil,
       _now = now ?? DateTime.now;

  final SyncDiagnosticsRecorder recorder;
  final Future<int?> Function() _loadUntil;
  final Future<bool> Function(int?) _saveUntil;
  final DateTime Function() _now;
  Future<void> _queue = Future.value();
  Timer? _expiry;
  bool _disposed = false;
  int _generation = 0;
  int? _untilMs;
  String? _lastError;

  bool get enabled => recorder.enabled;
  int? get untilMs => _untilMs;
  String? get lastError => _lastError ?? recorder.lastError;

  Future<void> _serialized(Future<void> Function() action) {
    final next = _queue.then((_) => action());
    _queue = next.catchError((Object _) {});
    return next;
  }

  Future<void> restore() {
    final generation = _generation;
    return _serialized(() async {
      if (_disposed || generation != _generation) return;
      final int? until;
      try {
        until = await _loadUntil();
      } catch (_) {
        _lastError = 'settings_unavailable';
        return;
      }
      if (_disposed || generation != _generation) return;
      final remaining = until == null
          ? 0
          : until - _now().millisecondsSinceEpoch;
      if (remaining <= 0 ||
          remaining > const Duration(hours: 24).inMilliseconds) {
        _expiry?.cancel();
        _expiry = null;
        _untilMs = null;
        await recorder.stop();
        if (until != null) await _save(null);
        return;
      }
      // Re-reading the same grant must not restart its monotonic deadline.
      if (enabled && until == _untilMs) return;
      _untilMs = until;
      _armExpiry();
      if (_disposed || generation != _generation) return;
      await recorder.start();
    });
  }

  Future<void> start() {
    // A repeated tap cannot extend an active grant or remove its expiry while
    // trying to persist another one. Only an explicit stop starts a new run.
    if (_disposed || enabled) return Future.value();
    final generation = ++_generation;
    return _serialized(() async {
      if (_disposed || generation != _generation) return;
      final until = _now()
          .add(const Duration(hours: 24))
          .millisecondsSinceEpoch;
      await _save(until);
      if (_disposed || generation != _generation) return;
      _untilMs = until;
      _armExpiry();
      // A slow settings write (or a clock jump) may have expired the grant;
      // _armExpiry closes RAM synchronously through stop in that case.
      if (_disposed || generation != _generation) return;
      await recorder.start();
    });
  }

  Future<void> stop() {
    ++_generation;
    _expiry?.cancel();
    _expiry = null;
    _untilMs = null;
    // Close the RAM gate now; a slow settings write must not keep collecting.
    final stopped = recorder.stop();
    return _serialized(() async {
      await stopped;
      try {
        await _save(null);
      } catch (_) {
        // RAM is off, but a future process could restore the old grant. Give
        // the UI a fixed, distinct code so the user can retry its removal.
        _lastError = 'stop_settings_unavailable';
        rethrow;
      }
    });
  }

  Future<void> sampleNow() async {
    if (_disposed || !enabled) return;
    if ((_untilMs ?? 0) <= _now().millisecondsSinceEpoch) {
      await stop();
      return;
    }
    await recorder.sampleNow();
  }

  void noteLifecycle(String event) => recorder.noteLifecycle(event);

  Future<void> _save(int? until) async {
    try {
      if (!await _saveUntil(until)) throw StateError('settings_unavailable');
      _lastError = null;
    } catch (_) {
      _lastError = 'settings_unavailable';
      throw StateError('settings_unavailable');
    }
  }

  void _armExpiry() {
    _expiry?.cancel();
    final remaining = (_untilMs ?? 0) - _now().millisecondsSinceEpoch;
    if (remaining <= 0) {
      unawaited(stop().catchError((Object _) {}));
    } else {
      _expiry = Timer(Duration(milliseconds: remaining), () {
        unawaited(stop().catchError((Object _) {}));
      });
    }
  }

  void dispose() {
    _disposed = true;
    ++_generation;
    _expiry?.cancel();
    recorder.dispose();
  }
}
