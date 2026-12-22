import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../../data/db.dart';
import 'whoop_api_client.dart';
import 'whoop_broker_client.dart';
import 'whoop_import_controller.dart';
import 'whoop_models.dart';
import 'whoop_sqlite_store.dart';

/// Foreground-only automatic import. Credentials/pending verifier are keychain
/// values, not preferences, database rows, exports or compiled defines.
class WhoopMobileImport extends ChangeNotifier {
  WhoopMobileImport._()
    : this.testing(
        readCredentials: () => _secure.read(key: _credentialKey),
        writeCredentials: (value) =>
            _secure.write(key: _credentialKey, value: value),
        deleteCredentials: () => _secure.delete(key: _credentialKey),
        transport: http.Client(),
        store: WhoopSqliteStore(database: () => LocalDb.instance),
        openAuthorization: (uri) =>
            launchUrl(uri, mode: LaunchMode.externalApplication),
      );

  @visibleForTesting
  WhoopMobileImport.testing({
    required Future<String?> Function() readCredentials,
    required Future<void> Function(String) writeCredentials,
    required Future<void> Function() deleteCredentials,
    required http.Client transport,
    required this.store,
    required Future<bool> Function(Uri) openAuthorization,
  }) : _readCredentials = readCredentials,
       _writeCredentials = writeCredentials,
       _deleteCredentials = deleteCredentials,
       _http = transport,
       _openAuthorization = openAuthorization;

  static final instance = WhoopMobileImport._();
  static const _credentialKey = 'rewhoop.whoop.broker.v1';
  static const _secure = FlutterSecureStorage();
  final Future<String?> Function() _readCredentials;
  final Future<void> Function(String) _writeCredentials;
  final Future<void> Function() _deleteCredentials;
  final Future<bool> Function(Uri) _openAuthorization;
  final http.Client _http;
  final WhoopSqliteStore store;
  Map<String, dynamic> _saved = {};
  Future<void>? _initializing;
  Future<void> _writes = Future.value();
  Completer<void>? _disconnectCompletion;
  int _epoch = 0;
  bool disconnecting = false;
  bool _loaded = false, _active = false, _polling = false, _syncing = false;
  Timer? _pollTimer;
  WhoopImportController? _controller;
  WhoopQueryWindow? _inFlightWindow;
  StreamSubscription<WhoopImportStatus>? _subscription;
  String? error;
  bool connecting = false;
  WhoopImportStatus get status =>
      _controller?.status ??
      WhoopImportStatus(phase: WhoopImportPhase.disabled);
  String get baseUrl => _saved['base'] as String? ?? '';
  String? get connectionKey => _saved['connection'] as String?;
  bool get connected =>
      _saved['token'] is String && _saved['disconnect_pending'] != true;
  bool get pending => _saved['pending'] is Map;
  bool get disconnectPending => _saved['disconnect_pending'] == true;
  bool get automatic => _saved['automatic'] == true;
  DateTime get historyStart =>
      DateTime.tryParse(_saved['history_start'] as String? ?? '') ??
      DateTime.utc(2010);

  WhoopBrokerClient get _broker =>
      WhoopBrokerClient(baseUrl: baseUrl, transport: _http);

  Future<void> initialize() {
    if (_loaded) return Future.value();
    return _initializing ??= _load().whenComplete(() => _initializing = null);
  }

  Future<void> _load() async {
    final epoch = _epoch;
    try {
      final text = await _readCredentials();
      if (epoch != _epoch) return;
      _saved = text == null ? {} : jsonDecode(text) as Map<String, dynamic>;
      if (connected) await _attach(enable: false);
      _loaded = true;
      notifyListeners();
    } catch (_) {
      // Plugin/keychain unavailable at a locked launch: retry on foreground.
      error = 'secure_storage_unavailable';
    }
  }

  Future<void> _persist([Map<String, dynamic>? candidate]) {
    final snapshot = jsonEncode(candidate ?? _saved);
    final next = _writes.then((_) => _writeCredentials(snapshot));
    _writes = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _attach({required bool enable}) async {
    final epoch = _epoch;
    await _subscription?.cancel();
    await _controller?.dispose();
    if (epoch != _epoch || !connected) return;
    _inFlightWindow = null;
    final tokens = WhoopBrokerTokenProvider(
      broker: _broker,
      sessionToken: _saved['token'] as String,
    );
    final controller = WhoopImportController(
      store: store,
      api: WhoopApiClient(transport: _http, tokens: tokens),
      disconnectCredentials: _revoke,
    );
    _controller = controller;
    _subscription = controller.changes.listen((_) => notifyListeners());
    if (enable) {
      await controller.enableAuthorizedConnection(key: connectionKey!);
    } else {
      await controller.initialize(connectionKey);
    }
  }

  Future<void> foreground(bool active) async {
    _active = active;
    if (!active) {
      _pollTimer?.cancel();
      _controller?.pauseForeground();
      return;
    }
    await initialize();
    if (!_active) return;
    if (pending) {
      _armPolling();
    } else if (connected && automatic && !_syncing) {
      // Throttle successful overlap sweeps; interrupted backfills still resume.
      final last = status.lastSuccess;
      if (_saved['full_history_queued'] == true ||
          _saved['backfilled'] != true ||
          last == null ||
          DateTime.now().toUtc().difference(last) >
              const Duration(minutes: 15)) {
        await sync();
      }
    }
  }

  Future<void> connect({
    required String origin,
    required String pairingKey,
    required DateTime start,
  }) async {
    if (connecting || connected || disconnecting || disconnectPending) return;
    final enteredEpoch = _epoch;
    await initialize();
    if (enteredEpoch != _epoch ||
        !_loaded ||
        connecting ||
        connected ||
        disconnecting ||
        disconnectPending) {
      return;
    }
    final epoch = ++_epoch;
    _pollTimer?.cancel();
    connecting = true;
    error = null;
    notifyListeners();
    try {
      final broker = WhoopBrokerClient(baseUrl: origin, transport: _http);
      final verifier = newWhoopVerifier();
      final session = await broker.start(pairingKey.trim(), verifier);
      if (epoch != _epoch) return;
      final candidate = <String, dynamic>{
        'base': broker.base.toString(),
        'automatic': true,
        'history_start': start.toUtc().toIso8601String(),
        'pending': {
          'session': session['session_id'],
          'verifier': verifier,
          'owner_key': pairingKey.trim(),
          'expires_at': session['expires_at'],
        },
      };
      await _persist(candidate);
      if (epoch != _epoch) return;
      _saved = candidate;
      final launched = await _openAuthorization(
        Uri.parse(session['authorization_url'] as String),
      );
      if (!launched) throw const WhoopBrokerException('browser_unavailable');
      _armPolling();
    } on WhoopBrokerException catch (e) {
      if (epoch == _epoch) error = e.code;
    } catch (_) {
      if (epoch == _epoch) error = 'connection_failed';
    } finally {
      connecting = false;
      notifyListeners();
    }
  }

  void _armPolling() {
    _pollTimer?.cancel();
    if (!pending || !_active) return;
    unawaited(checkLogin());
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!_active || !pending) {
        _pollTimer?.cancel();
        return;
      }
      unawaited(checkLogin());
    });
  }

  Future<void> checkLogin() async {
    if (_polling || connecting || !pending || !_active) return;
    _polling = true;
    final epoch = _epoch;
    try {
      final draft = Map<String, dynamic>.from(_saved['pending'] as Map);
      final expiry = DateTime.tryParse(draft['expires_at'] as String? ?? '');
      if (expiry == null || !expiry.isAfter(DateTime.now().toUtc())) {
        _saved.remove('pending');
        await _persist();
        throw const WhoopBrokerException('login_expired');
      }
      final broker = _broker;
      final grant = await broker.handoff(
        draft['owner_key'] as String,
        draft['session'] as String,
        draft['verifier'] as String,
      );
      if (grant == null) return;
      if (epoch != _epoch) {
        // A late successful handoff must not revive a disconnected app.
        try {
          await broker.disconnect(grant['broker_session_token'] as String);
        } catch (_) {}
        return;
      }
      final candidate = Map<String, dynamic>.from(_saved)..remove('pending');
      candidate['connection'] = grant['account_connection_key'];
      candidate['token'] = grant['broker_session_token'];
      try {
        await _persist(
          candidate,
        ); // Commit before publishing or enabling import.
      } catch (_) {
        // The handoff may be one-use. Do not report an unsaved grant as ready.
        try {
          await broker.disconnect(grant['broker_session_token'] as String);
        } catch (_) {}
        rethrow;
      }
      if (epoch != _epoch) {
        try {
          await broker.disconnect(grant['broker_session_token'] as String);
        } catch (_) {}
        return;
      }
      _saved = candidate;
      await _attach(enable: true);
      error = null;
      if (_active && automatic) unawaited(sync());
    } on WhoopBrokerException catch (e) {
      if (epoch != _epoch) return;
      error = e.code;
      if (e.code == 'login_expired' || e.code == 'authorization_required') {
        _pollTimer?.cancel();
        _saved.remove('pending');
        await _persist();
      }
    } catch (_) {
      if (epoch != _epoch) return;
      error = 'secure_storage_or_connection_failed';
      _pollTimer?.cancel();
    } finally {
      _polling = false;
      notifyListeners();
    }
  }

  Future<void> setAutomatic(bool value) async {
    if (disconnecting) return;
    _saved['automatic'] = value;
    await _persist();
    notifyListeners();
    if (value && _active) unawaited(sync());
  }

  Future<void> sync({bool fullHistory = false}) async {
    if (!connected || disconnecting) return;
    final epoch = _epoch;
    if (fullHistory) {
      // Queue before the busy guard: a user's request must survive an overlap
      // sweep already in flight, interruption, or the next foreground launch.
      _saved['full_history_queued'] = true;
      try {
        await _persist();
      } catch (_) {
        if (epoch == _epoch) {
          error = 'import_failed';
          notifyListeners();
        }
        return;
      }
      if (epoch != _epoch || !connected) return;
    }
    if (_syncing || _controller == null) return;
    _syncing = true;
    error = null;
    notifyListeners();
    final controller = _controller!;
    final key = connectionKey!;
    try {
      // Bound each foreground turn even if a server emits endless cursors.
      // Remaining checkpoints and the queued full-history flag are durable.
      for (var batch = 0; batch < 20; batch++) {
        if (epoch != _epoch || !connected || !_active) break;
        final connection = await store.connection(key);
        if (connection == null || !connection.enabled) break;
        final unfinished =
            _inFlightWindow ??
            await store.unfinishedWindow(
              connection,
              WhoopCollection.values.toSet(),
            );
        if (epoch != _epoch || !connected || !_active) break;
        final requestedFull =
            _saved['backfilled'] != true ||
            _saved['full_history_queued'] == true;
        final now = DateTime.now().toUtc();
        final fullWindow = unfinished == null
            ? requestedFull
            : unfinished.start.isAtSameMomentAs(historyStart);
        final range =
            unfinished ??
            WhoopQueryWindow(
              start: requestedFull
                  ? historyStart
                  : now.subtract(const Duration(days: 14)),
              end: now,
            );
        _inFlightWindow = range;
        await controller.refreshForeground(
          window: unfinished == null ? range : null,
          pageBudgetPerCollection: 5,
        );
        if (epoch != _epoch ||
            !connected ||
            !_active ||
            controller.status.phase != WhoopImportPhase.ready) {
          break;
        }
        if (!controller.status.hasMore) {
          _inFlightWindow = null;
          if (fullWindow) {
            _saved['backfilled'] = true;
            _saved.remove('full_history_queued');
          }
          await _persist();
          if (_saved['full_history_queued'] != true) break;
          // An unfinished overlap was completed. The queued full window starts
          // next, rather than treating the overlap as fulfillment of the tap.
        } else if (!automatic && !fullHistory) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } catch (_) {
      if (epoch == _epoch) error = 'import_failed';
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }

  Future<void> _revoke() async {
    await _persist();
    final token = _saved['token'] as String?;
    if (token != null && !await _broker.disconnect(token)) {
      throw const WhoopBrokerException('disconnect_incomplete');
    }
    _saved.remove('token');
    _saved.remove('disconnect_pending');
    await _persist();
  }

  Future<void> disconnect() async {
    if (disconnecting) {
      await _disconnectCompletion?.future;
      return;
    }
    disconnecting = true;
    final completion = _disconnectCompletion = Completer<void>();
    ++_epoch;
    _inFlightWindow = null;
    try {
      _pollTimer?.cancel();
      _saved['automatic'] = false;
      _saved.remove('pending');
      if (_saved['token'] != null) _saved['disconnect_pending'] = true;
      // Controller closes the RAM lifetime gate and durable connection before
      // remote I/O; a late page cannot commit after disconnect.
      if (_controller != null) {
        await _controller!.disconnect();
      } else {
        if (connectionKey != null) await store.disconnect(connectionKey!);
        try {
          await _revoke();
          error = null;
        } catch (_) {
          error = 'disconnect_incomplete';
        }
      }
      await _persist();
    } finally {
      disconnecting = false;
      connecting = false;
      completion.complete();
      notifyListeners();
    }
  }

  /// Called before the owning app wipes its database. Local credentials must
  /// actually be deleted or the wipe is aborted by the caller. A remote revoke
  /// failure does not prevent local deletion; the false result is user-visible.
  Future<bool> resetCredentialsForDataWipe() async {
    if (disconnecting) await _disconnectCompletion?.future;
    await initialize();
    disconnecting = true;
    final completion = _disconnectCompletion = Completer<void>();
    ++_epoch;
    _inFlightWindow = null;
    _pollTimer?.cancel();
    _saved['automatic'] = false;
    _saved.remove('pending');
    if (_saved['token'] != null) _saved['disconnect_pending'] = true;
    var remoteRevoked = _loaded;
    try {
      if (_controller != null) {
        await _controller!.disconnect();
        remoteRevoked = remoteRevoked && _saved['token'] == null;
      } else {
        // Database wiping removes this row too; a storage error must not skip
        // the mandatory secure-credential deletion below.
        try {
          if (connectionKey != null) await store.disconnect(connectionKey!);
        } catch (_) {
          remoteRevoked = false;
        }
        try {
          await _revoke();
        } catch (_) {
          remoteRevoked = false;
        }
      }
      // Serialize deletion behind every earlier secure write. Do not silently
      // continue to database deletion if platform secure storage refuses it.
      final deletion = _writes.then((_) => _deleteCredentials());
      _writes = deletion.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      );
      await deletion;
      _saved = {};
      _loaded = true;
      await _subscription?.cancel();
      _subscription = null;
      await _controller?.dispose();
      _controller = null;
      error = remoteRevoked ? null : 'disconnect_incomplete';
      return remoteRevoked;
    } finally {
      disconnecting = false;
      connecting = false;
      completion.complete();
      notifyListeners();
    }
  }
}
