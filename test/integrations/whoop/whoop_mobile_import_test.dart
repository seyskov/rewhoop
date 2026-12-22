// Synthetic broker/WHOOP transports and a temporary database; no user account.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/integrations/whoop/whoop_broker_client.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_import_controller.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_mobile_import.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_sqlite_store.dart';

const _base = 'https://broker.example';
const _key = 'synthetic-account-connection';
const _session = 'synthetic-broker-session';
final _history = DateTime.utc(2010);

Map<String, dynamic> _pending() => {
  'base': _base,
  'automatic': true,
  'history_start': _history.toIso8601String(),
  'pending': {
    'session': 'synthetic-login-session',
    'verifier': 'synthetic-verifier',
    'owner_key': 'synthetic-pairing',
    'expires_at': DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 10))
        .toIso8601String(),
  },
};
Map<String, dynamic> _connected({bool backfilled = false}) => {
  'base': _base,
  'automatic': true,
  'history_start': _history.toIso8601String(),
  'connection': _key,
  'token': _session,
  'backfilled': backfilled,
};
Map<String, dynamic> _login() => {
  'session_id': 'synthetic-login-session',
  'authorization_url':
      'https://api.prod.whoop.com/oauth/oauth2/auth?state=synthetic-state',
  'expires_at': DateTime.now()
      .toUtc()
      .add(const Duration(minutes: 10))
      .toIso8601String(),
};
Map<String, dynamic> _grant() => {
  'account_connection_key': _key,
  'broker_session_token': _session,
  'scopes': whoopImportScopes.toList(),
};
http.Response _json(Object value) => http.Response(
  jsonEncode(value),
  200,
  headers: {'content-type': 'application/json'},
);
http.Response _revoked({bool pending = false}) =>
    _json({'disconnected': true, 'revocation_pending': pending});

class _Vault {
  String? value;
  Future<void> Function(String)? beforeWrite;
  Future<void> Function()? beforeDelete;
  int writes = 0, activeWrites = 0, maxActiveWrites = 0, deletes = 0;
  final events = <String>[];
  Future<String?> read() async => value;
  Future<void> write(String next) async {
    writes++;
    activeWrites++;
    if (activeWrites > maxActiveWrites) maxActiveWrites = activeWrites;
    try {
      await beforeWrite?.call(next);
      value = next;
      events.add('write');
    } finally {
      activeWrites--;
    }
  }

  Future<void> delete() async {
    deletes++;
    await beforeDelete?.call();
    value = null;
    events.add('delete');
  }

  Map<String, dynamic> get decoded =>
      value == null ? {} : jsonDecode(value!) as Map<String, dynamic>;
}

Future<void> _until(bool Function() complete) async {
  for (var tick = 0; tick < 100; tick++) {
    if (complete()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('Synthetic asynchronous operation did not settle');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Database db;
  late WhoopSqliteStore store;
  late _Vault vault;
  final apps = <WhoopMobileImport>[];

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'rewhoop_mobile_synthetic_',
    );
    db = await databaseFactoryFfi.openDatabase(
      '${directory.path}/whoop.sqlite',
    );
    await db.transaction(WhoopSqliteStore.ensureSchema);
    store = WhoopSqliteStore(database: () async => db);
    vault = _Vault();
  });
  tearDown(() async {
    for (final app in apps) {
      await app.foreground(false);
      await app.resetCredentialsForDataWipe();
      app.dispose();
    }
    apps.clear();
    await db.close();
    await directory.delete(recursive: true);
  });

  WhoopMobileImport create(
    Future<http.Response> Function(http.Request) handler, {
    Future<bool> Function(Uri)? open,
  }) {
    final client = MockClient(handler);
    addTearDown(client.close);
    final app = WhoopMobileImport.testing(
      readCredentials: vault.read,
      writeCredentials: vault.write,
      deleteCredentials: vault.delete,
      transport: client,
      store: store,
      openAuthorization: open ?? (_) async => true,
    );
    apps.add(app);
    return app;
  }

  test(
    'disconnect during auth-start cannot open browser or restore pending state',
    () async {
      final started = Completer<void>();
      final gate = Completer<void>();
      var browsers = 0;
      final app = create(
        (request) async {
          expect(request.url.path, '/v1/auth/sessions');
          started.complete();
          await gate.future;
          return _json(_login());
        },
        open: (_) async {
          browsers++;
          return true;
        },
      );
      await app.initialize();
      final login = app.connect(
        origin: _base,
        pairingKey: 'synthetic-pairing',
        start: _history,
      );
      await started.future;
      await app.disconnect();
      gate.complete();
      await login;
      expect(browsers, 0);
      expect(app.pending, isFalse);
      expect(app.connected, isFalse);
      expect(vault.decoded, isNot(contains('pending')));
    },
  );

  test(
    'a duplicate connect tap does not invalidate the first auth-start',
    () async {
      final started = Completer<void>();
      final gate = Completer<void>();
      var calls = 0, browsers = 0;
      final app = create(
        (_) async {
          calls++;
          started.complete();
          await gate.future;
          return _json(_login());
        },
        open: (_) async {
          browsers++;
          return true;
        },
      );
      await app.initialize();
      final first = app.connect(
        origin: _base,
        pairingKey: 'synthetic-pairing',
        start: _history,
      );
      await started.future;
      await app.connect(
        origin: _base,
        pairingKey: 'synthetic-pairing',
        start: _history,
      );
      gate.complete();
      await first;
      expect(calls, 1);
      expect(browsers, 1);
      expect(app.pending, isTrue);
    },
  );

  test(
    'replacement login does not poll the previous pending session',
    () async {
      vault.value = jsonEncode(_pending());
      final started = Completer<void>(), gate = Completer<void>();
      var handoffs = 0;
      final app = create((request) async {
        if (request.url.path == '/v1/auth/handoff') {
          handoffs++;
          return http.Response('{}', 202);
        }
        expect(request.url.path, '/v1/auth/sessions');
        started.complete();
        await gate.future;
        return _json({
          ..._login(),
          'session_id': 'synthetic-replacement-session',
        });
      });
      await app.initialize();
      final replacement = app.connect(
        origin: _base,
        pairingKey: 'synthetic-pairing',
        start: _history,
      );
      await started.future;
      await app.foreground(true);
      expect(handoffs, 0);
      gate.complete();
      await replacement;
      expect(
        (vault.decoded['pending'] as Map)['session'],
        'synthetic-replacement-session',
      );
      await app.foreground(false);
    },
  );

  test(
    'late handoff is revoked rather than re-enabling a disconnected app',
    () async {
      vault.value = jsonEncode(_pending());
      final started = Completer<void>(),
          gate = Completer<void>(),
          revoked = Completer<void>();
      final app = create((request) async {
        if (request.url.path == '/v1/auth/handoff') {
          started.complete();
          await gate.future;
          return _json(_grant());
        }
        expect(request.url.path, '/v1/disconnect');
        revoked.complete();
        return _revoked();
      });
      await app.foreground(true);
      await started.future;
      await app.disconnect();
      gate.complete();
      await revoked.future;
      await _until(() => !app.connected && !app.pending);
      expect((await store.connection(_key))?.enabled, isNot(true));
      expect(vault.decoded, isNot(contains('token')));
    },
  );

  test(
    'failed secure handoff persistence cannot publish a ready connection',
    () async {
      vault.value = jsonEncode(_pending());
      vault.beforeWrite = (_) async =>
          throw StateError('synthetic write failure');
      var revokes = 0;
      final app = create((request) async {
        if (request.url.path == '/v1/auth/handoff') return _json(_grant());
        expect(request.url.path, '/v1/disconnect');
        revokes++;
        return _revoked();
      });
      await app.foreground(true);
      await _until(() => app.error != null);
      expect(app.connected, isFalse);
      expect((await store.connection(_key))?.enabled, isNot(true));
      expect(revokes, 1);
      vault.beforeWrite = null;
    },
  );

  test('secure writes are serialized and a later setting wins', () async {
    final started = Completer<void>(), gate = Completer<void>();
    vault.beforeWrite = (_) async {
      if (vault.writes == 1) {
        started.complete();
        await gate.future;
      }
    };
    final app = create((_) async => fail('No network expected'));
    await app.initialize();
    final first = app.setAutomatic(true);
    await started.future;
    final second = app.setAutomatic(false);
    await Future<void>.delayed(Duration.zero);
    expect(vault.writes, 1);
    gate.complete();
    await Future.wait([first, second]);
    expect(vault.maxActiveWrites, 1);
    expect(vault.decoded['automatic'], isFalse);
  });

  test(
    'wipe waits for older writes and secure deletion remains the last operation',
    () async {
      final started = Completer<void>(), gate = Completer<void>();
      vault.beforeWrite = (_) async {
        if (vault.writes == 1) {
          started.complete();
          await gate.future;
        }
      };
      final app = create((_) async => fail('No network expected'));
      await app.initialize();
      final setting = app.setAutomatic(true);
      await started.future;
      final reset = app.resetCredentialsForDataWipe();
      await Future<void>.delayed(Duration.zero);
      expect(vault.deletes, 0);
      gate.complete();
      await setting;
      expect(await reset, isTrue);
      expect(vault.value, isNull);
      expect(vault.events.last, 'delete');
      expect(vault.maxActiveWrites, 1);
    },
  );

  test(
    'disconnect during credential commit wins in RAM and secure storage',
    () async {
      vault.value = jsonEncode(_pending());
      final started = Completer<void>(), gate = Completer<void>();
      vault.beforeWrite = (_) async {
        if (vault.writes == 1) {
          started.complete();
          await gate.future;
        }
      };
      var revokes = 0;
      final app = create((request) async {
        if (request.url.path == '/v1/auth/handoff') return _json(_grant());
        expect(request.url.path, '/v1/disconnect');
        revokes++;
        return _revoked();
      });
      await app.foreground(true);
      await started.future;
      final disconnect = app.disconnect();
      gate.complete();
      await disconnect;
      await _until(() => revokes == 1);
      expect(app.connected, isFalse);
      expect(vault.decoded, isNot(contains('token')));
      expect(vault.decoded['automatic'], isFalse);
      expect(vault.maxActiveWrites, 1);
    },
  );

  for (final pending in [false, true]) {
    test(
      'wipe deletes local credentials; pending=$pending is reported honestly',
      () async {
        vault.value = jsonEncode(_connected());
        await store.enable(key: _key);
        final app = create((request) async {
          expect(request.url.path, '/v1/disconnect');
          return _revoked(pending: pending);
        });
        await app.initialize();
        expect(await app.resetCredentialsForDataWipe(), !pending);
        expect(vault.value, isNull);
        expect(vault.events.last, 'delete');
        expect(app.connected, isFalse);
        expect(app.automatic, isFalse);
        expect((await store.connection(_key))?.enabled, isFalse);
        expect(app.status.phase, WhoopImportPhase.disabled);
      },
    );
  }

  test(
    'normal disconnect retains a pending-revocation credential for retry',
    () async {
      vault.value = jsonEncode(_connected());
      await store.enable(key: _key);
      final app = create((_) async => _revoked(pending: true));
      await app.initialize();
      await app.disconnect();
      expect(app.connected, isFalse);
      expect(app.disconnectPending, isTrue);
      expect(vault.decoded['token'], _session);
      expect(vault.decoded['automatic'], isFalse);
      expect(app.status.error, WhoopImportError.disconnectIncomplete);
    },
  );

  test(
    'offline revoke does not prevent credential deletion or restart imports',
    () async {
      vault.value = jsonEncode(_connected());
      await store.enable(key: _key);
      var requests = 0;
      final app = create((_) async {
        requests++;
        throw StateError('synthetic offline');
      });
      await app.initialize();
      expect(await app.resetCredentialsForDataWipe(), isFalse);
      expect(vault.value, isNull);
      expect((await store.connection(_key))?.enabled, isFalse);
      await app.foreground(true);
      expect(requests, 1);
      expect(app.connected, isFalse);
    },
  );

  test(
    'secure deletion failure propagates before the owning database wipe',
    () async {
      vault.value = jsonEncode(_connected());
      await store.enable(key: _key);
      final app = create((_) async => _revoked());
      await app.initialize();
      vault.beforeDelete = () async =>
          throw StateError('synthetic delete refused');
      await expectLater(app.resetCredentialsForDataWipe(), throwsStateError);
      expect(vault.value, isNotNull);
      expect(app.connected, isFalse);
      expect(await store.connection(_key), isNotNull);
      vault.beforeDelete = null;
    },
  );

  test(
    'foreground pause cancels a late page; next foreground resumes',
    () async {
      vault.value = jsonEncode(_connected());
      await store.enable(key: _key);
      final started = Completer<void>(), gate = Completer<void>();
      var cycles = 0;
      final app = create((request) async {
        if (request.url.path == '/v1/disconnect') return _revoked();
        if (request.url.path == '/v1/token') {
          return _json({
            'access_token': 'synthetic-access',
            'token_version': 1,
            'expires_at': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
            'scopes': whoopImportScopes.toList(),
          });
        }
        if (request.url.path.endsWith('/cycle') && ++cycles == 1) {
          started.complete();
          await gate.future;
        }
        return _json({'records': []});
      });
      final first = app.foreground(true);
      await started.future;
      await app.foreground(false);
      gate.complete();
      await first;
      expect(app.status.hasMore, isTrue);
      expect(vault.decoded['backfilled'], isFalse);
      await app.foreground(true);
      expect(cycles, 2);
      expect(app.status.hasMore, isFalse);
      expect(vault.decoded['backfilled'], isTrue);
    },
  );

  test(
    'full-history request during an overlap is queued and fulfilled afterward',
    () async {
      vault.value = jsonEncode(_connected(backfilled: true));
      await store.enable(key: _key);
      final started = Completer<void>(), gate = Completer<void>();
      final starts = <DateTime>[];
      final app = create((request) async {
        if (request.url.path == '/v1/disconnect') return _revoked();
        if (request.url.path == '/v1/token') {
          return _json({
            'access_token': 'synthetic-access',
            'token_version': 1,
            'expires_at': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
            'scopes': whoopImportScopes.toList(),
          });
        }
        if (request.url.path.endsWith('/cycle')) {
          starts.add(DateTime.parse(request.url.queryParameters['start']!));
          if (starts.length == 1) {
            started.complete();
            await gate.future;
          }
        }
        return _json({'records': []});
      });
      final overlap = app.foreground(true);
      await started.future;
      await app.sync(fullHistory: true);
      expect(vault.decoded['full_history_queued'], isTrue);
      gate.complete();
      await overlap;
      expect(starts, hasLength(2));
      expect(starts.first.isAfter(_history), isTrue);
      expect(starts.last, _history);
      expect(vault.decoded['full_history_queued'], isNot(true));
      expect(app.status.hasMore, isFalse);
    },
  );

  test(
    'a durable full-history queue overrides the recent-success foreground throttle',
    () async {
      vault.value = jsonEncode({
        ..._connected(backfilled: true),
        'full_history_queued': true,
      });
      final connection = await store.enable(key: _key);
      await store.markSuccess(connection, DateTime.now().toUtc());
      final starts = <String>[];
      final app = create((request) async {
        if (request.url.path == '/v1/disconnect') return _revoked();
        if (request.url.path == '/v1/token') {
          return _json({
            'access_token': 'synthetic-access',
            'token_version': 1,
            'expires_at': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
            'scopes': whoopImportScopes.toList(),
          });
        }
        starts.add(request.url.queryParameters['start']!);
        return _json({'records': []});
      });
      await app.foreground(true);
      expect(starts, hasLength(4));
      expect(starts.every((s) => DateTime.parse(s) == _history), isTrue);
      expect(vault.decoded['full_history_queued'], isNot(true));
    },
  );

  test(
    'endless cursors stop at twenty batches with a resumable full-history queue',
    () async {
      vault.value = jsonEncode({
        ..._connected(backfilled: true),
        'full_history_queued': true,
      });
      await store.enable(key: _key);
      var cycles = 0;
      final app = create((request) async {
        if (request.url.path == '/v1/disconnect') return _revoked();
        if (request.url.path == '/v1/token') {
          return _json({
            'access_token': 'synthetic-access',
            'token_version': 1,
            'expires_at': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
            'scopes': whoopImportScopes.toList(),
          });
        }
        if (request.url.path.endsWith('/cycle')) {
          cycles++;
          return _json({
            'records': [],
            'next_token': 'synthetic-cursor-$cycles',
          });
        }
        return _json({'records': []});
      });
      await app.foreground(true);
      expect(
        cycles,
        100,
      ); // 20 batches × 5 pages, rather than an unbounded loop.
      expect(app.status.hasMore, isTrue);
      expect(vault.decoded['full_history_queued'], isTrue);
    },
  );
}
