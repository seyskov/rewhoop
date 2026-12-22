import 'dart:async';

import 'whoop_api_client.dart';
import 'whoop_auth.dart';
import 'whoop_models.dart';
import 'whoop_sqlite_store.dart';
import 'whoop_sync.dart';

enum WhoopImportPhase { disabled, setupRequired, ready, syncing, error }

enum WhoopImportError {
  authorization,
  permission,
  offline,
  rateLimited,
  providerUnavailable,
  invalidData,
  storage,
  disconnectIncomplete,
  unknown,
}

class WhoopImportStatus {
  WhoopImportStatus({
    required this.phase,
    Map<WhoopCollection, int> counts = const {},
    this.lastSuccess,
    this.error,
    this.retryAfter,
    this.hasMore = false,
  }) : counts = Map.unmodifiable(counts);
  final WhoopImportPhase phase;
  final Map<WhoopCollection, int> counts;
  final DateTime? lastSuccess;
  final WhoopImportError? error;
  final Duration? retryAfter;
  final bool hasMore;
  @override
  String toString() => 'WhoopImportStatus(${phase.name}, error=${error?.name})';
}

/// Foreground-only, opt-in coordinator. It never registers a background task.
/// OAuth is supplied by the owner: no mobile client secret or assumed PKCE.
/// The application owns [api]'s HTTP client and disposes it separately.
class WhoopImportController {
  WhoopImportController({
    required WhoopSqliteStore store,
    WhoopApiClient? api,
    Set<WhoopCollection> collections = const {
      WhoopCollection.cycles,
      WhoopCollection.recoveries,
      WhoopCollection.sleeps,
      WhoopCollection.workouts,
    },
    Future<void> Function()? disconnectCredentials,
    DateTime Function()? now,
  }) : _store = store,
       _api = api,
       _collections = Set.unmodifiable(collections),
       _disconnectCredentials = disconnectCredentials,
       _now = now ?? DateTime.now,
       _runner = api == null ? null : WhoopSyncRunner(api: api, store: store) {
    if (collections.isEmpty) throw ArgumentError('Select a WHOOP collection');
  }
  final WhoopSqliteStore _store;
  final WhoopApiClient? _api;
  final WhoopSyncRunner? _runner;
  final Set<WhoopCollection> _collections;
  final Future<void> Function()? _disconnectCredentials;
  final DateTime Function() _now;
  final StreamController<WhoopImportStatus> _changes =
      StreamController.broadcast(sync: true);
  WhoopImportStatus _status = WhoopImportStatus(
    phase: WhoopImportPhase.disabled,
  );
  WhoopImportStatus get status => _status;
  Stream<WhoopImportStatus> get changes => _changes.stream;
  WhoopConnection? _connection;
  String? _targetKey;
  WhoopSyncCancellation _cancellation = WhoopSyncCancellation();
  WhoopQueryWindow? _window;
  int _epoch = 0;
  bool _busy = false;
  bool _disposed = false;

  void _emit(WhoopImportStatus status) {
    if (_disposed) return;
    _status = status;
    _changes.add(status);
  }

  Future<void> initialize(String? connectionKey) async {
    final epoch = ++_epoch;
    _targetKey = connectionKey;
    _cancellation.cancel();
    _cancellation = WhoopSyncCancellation();
    _window = null;
    _busy = false;
    try {
      final connection = connectionKey == null
          ? null
          : await _store.connection(connectionKey);
      final counts = connection == null
          ? <WhoopCollection, int>{}
          : await _store.counts(connection.key);
      if (epoch != _epoch || _disposed) return;
      _connection = connection;
      _emit(
        WhoopImportStatus(
          phase: connection?.enabled == true
              ? (_api == null
                    ? WhoopImportPhase.setupRequired
                    : WhoopImportPhase.ready)
              : WhoopImportPhase.disabled,
          counts: counts,
          lastSuccess: connection?.lastSuccess,
        ),
      );
    } catch (_) {
      if (epoch == _epoch) {
        _emit(
          WhoopImportStatus(
            phase: WhoopImportPhase.error,
            error: WhoopImportError.storage,
          ),
        );
      }
    }
  }

  /// Caller must complete OAuth and user consent before calling this method.
  /// Merely constructing the controller/initializing it never enables imports.
  Future<void> enableAuthorizedConnection({
    required String key,
    int? ownerUserId,
  }) async {
    if (_disposed) return;
    if (_api == null) {
      _emit(WhoopImportStatus(phase: WhoopImportPhase.setupRequired));
      return;
    }
    final epoch = ++_epoch;
    _targetKey = key;
    _cancellation.cancel();
    _cancellation = WhoopSyncCancellation();
    _window = null;
    _busy = false;
    try {
      final connection = await _store.enable(
        key: key,
        ownerUserId: ownerUserId,
        now: _now(),
      );
      if (epoch != _epoch || _disposed) {
        await _store.disconnectIfCurrent(connection);
        return;
      }
      final counts = await _store.counts(key);
      if (epoch != _epoch || _disposed) {
        await _store.disconnectIfCurrent(connection);
        return;
      }
      _connection = connection;
      _emit(
        WhoopImportStatus(
          phase: WhoopImportPhase.ready,
          counts: counts,
          lastSuccess: connection.lastSuccess,
        ),
      );
    } catch (error) {
      if (epoch == _epoch) _emit(_failure(error));
    }
  }

  /// Call on app foreground or explicit refresh only. No timer is installed.
  /// Frozen unfinished windows survive process restart through the store.
  Future<void> refreshForeground({
    WhoopQueryWindow? window,
    int pageBudgetPerCollection = 20,
  }) async {
    if (_disposed || _busy) return;
    final connection = _connection;
    if (connection == null || !connection.enabled) return;
    if (_runner == null) {
      _emit(
        WhoopImportStatus(
          phase: WhoopImportPhase.setupRequired,
          counts: _status.counts,
          lastSuccess: _status.lastSuccess,
        ),
      );
      return;
    }
    final epoch = _epoch;
    final cancellation = _cancellation;
    _busy = true;
    _emit(
      WhoopImportStatus(
        phase: WhoopImportPhase.syncing,
        counts: _status.counts,
        lastSuccess: _status.lastSuccess,
      ),
    );
    try {
      final pending =
          _window ?? await _store.unfinishedWindow(connection, _collections);
      if (window != null && pending != null && !window.sameAs(pending)) {
        throw const WhoopSyncException(WhoopSyncFailure.checkpointMismatch);
      }
      final now = _now().toUtc();
      final range =
          window ??
          pending ??
          WhoopQueryWindow(
            start: now.subtract(const Duration(days: 30)),
            end: now,
          );
      _window = range;
      var hasMore = false;
      for (final collection in _collections) {
        if (cancellation.isCancelled || epoch != _epoch || _disposed) return;
        // The first non-empty collection can bind an initially unknown owner.
        // Refresh that binding before starting the next independent collection.
        final active = await _store.connection(connection.key);
        if (active == null || active.generation != connection.generation) {
          throw const WhoopStoreException(WhoopStoreFailure.staleGeneration);
        }
        final request = WhoopSqliteSyncRequest(
          connection: active,
          collection: collection,
          window: range,
          cancellation: cancellation,
        );
        final resume = await _store.checkpoint(request);
        final result = await _runner.sync(
          request,
          resume: resume,
          pageBudget: pageBudgetPerCollection,
        );
        if (result.outcome == WhoopSyncOutcome.cancelled) return;
        if (result.outcome != WhoopSyncOutcome.complete) hasMore = true;
      }
      if (cancellation.isCancelled || epoch != _epoch || _disposed) return;
      if (!hasMore) {
        await _store.markSuccess(connection, _now());
        _window = null;
      }
      final latest = await _store.connection(connection.key);
      final counts = await _store.counts(connection.key);
      if (cancellation.isCancelled || epoch != _epoch || _disposed) return;
      _connection = latest;
      _emit(
        WhoopImportStatus(
          phase: WhoopImportPhase.ready,
          counts: counts,
          lastSuccess: latest?.lastSuccess,
          hasMore: hasMore,
        ),
      );
    } catch (error) {
      if (epoch == _epoch && !cancellation.isCancelled) _emit(_failure(error));
    } finally {
      if (epoch == _epoch) _busy = false;
    }
  }

  /// Stop this foreground pass without revoking durable user consent. A page
  /// already committed stays committed; the next foreground resumes its cursor.
  void pauseForeground() {
    if (!_busy || _disposed) return;
    _epoch++;
    _cancellation.cancel();
    _cancellation = WhoopSyncCancellation();
    _busy = false;
    _emit(
      WhoopImportStatus(
        phase: WhoopImportPhase.ready,
        counts: _status.counts,
        lastSuccess: _status.lastSuccess,
        hasMore: true,
      ),
    );
  }

  Future<void> disconnect() async {
    final epoch = ++_epoch;
    final key = _connection?.key ?? _targetKey;
    _targetKey = null;
    _cancellation.cancel();
    _window = null;
    _busy = false;
    // The in-memory gate closes immediately; durable disabling precedes any
    // remote revoke so offline/revoke failures cannot keep background access on.
    _connection = null;
    _emit(
      WhoopImportStatus(
        phase: WhoopImportPhase.disabled,
        counts: _status.counts,
        lastSuccess: _status.lastSuccess,
      ),
    );
    try {
      if (key != null) await _store.disconnect(key);
      final cleanup = _disconnectCredentials;
      if (cleanup == null) {
        if (epoch == _epoch) {
          _emit(
            WhoopImportStatus(
              phase: WhoopImportPhase.disabled,
              counts: _status.counts,
              lastSuccess: _status.lastSuccess,
              error: WhoopImportError.disconnectIncomplete,
            ),
          );
        }
      } else {
        await cleanup();
      }
    } catch (_) {
      if (epoch == _epoch) {
        _emit(
          WhoopImportStatus(
            phase: WhoopImportPhase.disabled,
            counts: _status.counts,
            lastSuccess: _status.lastSuccess,
            error: WhoopImportError.disconnectIncomplete,
          ),
        );
      }
    }
  }

  WhoopImportStatus _failure(Object error) {
    final code = switch (error) {
      WhoopAuthException() => WhoopImportError.authorization,
      WhoopApiException(failure: WhoopApiFailure.unauthorized) =>
        WhoopImportError.authorization,
      WhoopApiException(failure: WhoopApiFailure.forbidden) =>
        WhoopImportError.permission,
      WhoopApiException(failure: WhoopApiFailure.transport) =>
        WhoopImportError.offline,
      WhoopApiException(failure: WhoopApiFailure.rateLimited) =>
        WhoopImportError.rateLimited,
      WhoopApiException(failure: WhoopApiFailure.server) =>
        WhoopImportError.providerUnavailable,
      WhoopApiException(failure: WhoopApiFailure.invalidResponse) ||
      WhoopFormatException() ||
      WhoopSyncException() => WhoopImportError.invalidData,
      WhoopStoreException() => WhoopImportError.storage,
      _ => WhoopImportError.unknown,
    };
    return WhoopImportStatus(
      phase: WhoopImportPhase.error,
      counts: _status.counts,
      lastSuccess: _status.lastSuccess,
      error: code,
      retryAfter: error is WhoopApiException ? error.retryAfter : null,
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    _epoch++;
    _cancellation.cancel();
    await _changes.close();
  }
}
