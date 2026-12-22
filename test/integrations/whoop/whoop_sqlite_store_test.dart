// Synthetic records only; these tests use a REAL temporary SQLite database.
import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';

import 'package:openstrap_edge/integrations/whoop/whoop_api_client.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_import_controller.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_models.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_sqlite_store.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_sync.dart';

import 'whoop_import_core_test.dart' as fixture;

void main() {
  late Directory directory;
  late Database db;
  late String dbPath;
  late WhoopSqliteStore store;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'rewhoop_synthetic_sqlite_',
    );
    dbPath = '${directory.path}/whoop-test.sqlite';
    db = await databaseFactoryFfi.openDatabase(dbPath);
    await db.transaction(WhoopSqliteStore.ensureSchema);
    store = WhoopSqliteStore(database: () async => db);
  });
  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  WhoopSqliteSyncRequest req(
    WhoopConnection connection, {
    WhoopSyncCancellation? cancellation,
    WhoopQueryWindow? window,
  }) => WhoopSqliteSyncRequest(
    connection: connection,
    collection: WhoopCollection.cycles,
    window: window ?? fixture.window,
    cancellation: cancellation,
  );
  WhoopSyncRunner runner(http.Client client) => WhoopSyncRunner(
    store: store,
    api: WhoopApiClient(transport: client, tokens: fixture.Tokens()),
  );

  Future<(Database, WhoopSqliteStore)> backup() async {
    final source = await databaseFactoryFfi.openDatabase(
      '${directory.path}/backup.sqlite',
    );
    await source.transaction(WhoopSqliteStore.ensureSchema);
    return (source, WhoopSqliteStore(database: () async => source));
  }

  Future<void> populate(
    WhoopSqliteStore target,
    String key,
    List<Map<String, dynamic>> rows,
  ) async {
    final connection = await target.enable(key: key, ownerUserId: 7);
    final api = WhoopApiClient(
      transport: MockClient((_) async => fixture.pageResponse(rows)),
      tokens: fixture.Tokens(),
    );
    await WhoopSyncRunner(api: api, store: target).sync(req(connection));
  }

  group('source-labelled backup restore', () {
    test(
      'recovery, sleep and workout normalized fields round-trip through SQLite and backup',
      () async {
        final (source, sourceStore) = await backup();
        try {
          final connection = await sourceStore.enable(
            key: 'all-categories-fixture',
            ownerUserId: 7,
          );
          final common = <String, dynamic>{
            'created_at': '2026-01-02T09:00:00Z',
            'updated_at': '2026-01-02T10:00:00Z',
            'user_id': 7,
            'score_state': 'SCORED',
          };
          final interval = <String, dynamic>{
            'start': '2026-01-01T20:00:00Z',
            'end': '2026-01-02T06:00:00Z',
            'timezone_offset': '+00:00',
          };
          final payloads = <WhoopCollection, Map<String, dynamic>>{
            WhoopCollection.recoveries: {
              ...common,
              'cycle_id': 1,
              'sleep_id': 'synthetic-sleep',
              'score': {
                'recovery_score': 55,
                'user_calibrating': false,
                'hrv_rmssd_milli': 42,
              },
            },
            WhoopCollection.sleeps: {
              ...common,
              ...interval,
              'id': 'synthetic-sleep',
              'cycle_id': 1,
              'nap': false,
              'score': {
                'stage_summary': {'total_rem_sleep_time_milli': 3600000},
                'sleep_needed': {'baseline_milli': 28000000},
              },
            },
            WhoopCollection.workouts: {
              ...common,
              ...interval,
              'id': 'synthetic-workout',
              'sport_id': -1,
              'sport_name': 'Synthetic running',
              'score': {
                'strain': 7.5,
                'zone_durations': {'zone_one_milli': 1000},
              },
            },
          };
          for (final entry in payloads.entries) {
            final api = WhoopApiClient(
              transport: MockClient(
                (_) async => fixture.pageResponse([entry.value]),
              ),
              tokens: fixture.Tokens(),
            );
            await WhoopSyncRunner(api: api, store: sourceStore).sync(
              WhoopSqliteSyncRequest(
                connection: connection,
                collection: entry.key,
                window: fixture.window,
              ),
            );
          }
          final before = {
            for (final r in await sourceStore.summaries(connection.key))
              r.collection: r.toStorageJson(),
          };
          expect((await store.restoreFromDatabase(source)).records.inserted, 3);
          final after = {
            for (final r in await store.summaries(connection.key))
              r.collection: r.toStorageJson(),
          };
          expect(after, before);
        } finally {
          await source.close();
        }
      },
    );

    test(
      'fresh restored namespaces are disabled and no success or cursor is imported',
      () async {
        final (source, sourceStore) = await backup();
        try {
          await populate(sourceStore, 'backup-fixture', [fixture.cycle(1)]);
          await sourceStore.markSuccess(
            (await sourceStore.connection('backup-fixture'))!,
            DateTime.utc(2026, 1, 8),
          );
          final result = await store.restoreFromDatabase(source);
          expect(result.records.inserted, 1);
          final restored = (await store.connection('backup-fixture'))!;
          expect(restored.enabled, false);
          expect(restored.ownerUserId, 7);
          expect(restored.lastSuccess, isNull);
          expect(
            (await store.summaries(restored.key)).single.metric('strain'),
            4.5,
          );
          expect(await db.query('whoop_api_checkpoint'), isEmpty);
          final repeat = await store.restoreFromDatabase(source);
          expect(repeat.records.unchanged, 1);
          expect(repeat.rowsMerged, 0);
        } finally {
          await source.close();
        }
      },
    );

    test(
      'existing active connection, newer records and its private checkpoint are preserved',
      () async {
        final (source, sourceStore) = await backup();
        try {
          await populate(sourceStore, 'shared-fixture', [fixture.cycle(1)]);
          await populate(store, 'shared-fixture', [
            fixture.cycle(1, updated: '2026-01-03T10:00:00Z', strain: 8),
          ]);
          final current = (await store.connection('shared-fixture'))!;
          await store.markSuccess(current, DateTime.utc(2026, 1, 9));
          final checkpoint = (await store.checkpoint(req(current)))!.toJson();
          final result = await store.restoreFromDatabase(source);
          expect(result.records.stale, 1);
          final after = (await store.connection(current.key))!;
          expect(after.enabled, true);
          expect(after.generation, current.generation);
          expect(after.lastSuccess, DateTime.utc(2026, 1, 9));
          expect((await store.checkpoint(req(after)))!.toJson(), checkpoint);
          expect(
            (await store.summaries(current.key)).single.metric('strain'),
            8,
          );
        } finally {
          await source.close();
        }
      },
    );

    test(
      'local and backed-up suppression both win over source summaries',
      () async {
        final (source, sourceStore) = await backup();
        try {
          await populate(sourceStore, 'shared-fixture', [
            fixture.cycle(1),
            fixture.cycle(2),
          ]);
          await sourceStore.suppress(
            'shared-fixture',
            WhoopCollection.cycles,
            '2',
          );
          await populate(store, 'shared-fixture', [
            fixture.cycle(1),
            fixture.cycle(2),
          ]);
          await store.suppress('shared-fixture', WhoopCollection.cycles, '1');
          final result = await store.restoreFromDatabase(source);
          expect(result.suppressionsAdded, 1);
          expect(result.records.suppressed, 1);
          expect(await store.summaries('shared-fixture'), isEmpty);
        } finally {
          await source.close();
        }
      },
    );

    test(
      'owner conflict rolls back even earlier new backup namespaces',
      () async {
        final (source, sourceStore) = await backup();
        try {
          await populate(sourceStore, 'new-fixture', [fixture.cycle(1)]);
          await populate(sourceStore, 'collision-fixture', [fixture.cycle(2)]);
          await store.enable(key: 'collision-fixture', ownerUserId: 8);
          await expectLater(
            store.restoreFromDatabase(source),
            throwsA(isA<WhoopSyncException>()),
          );
          expect(await store.connection('new-fixture'), isNull);
          expect((await store.connection('collision-fixture'))?.ownerUserId, 8);
          expect(await store.summaries('new-fixture'), isEmpty);
        } finally {
          await source.close();
        }
      },
    );

    test(
      'corruption on a later source page rolls back all earlier WHOOP restore writes',
      () async {
        final (source, sourceStore) = await backup();
        try {
          await populate(sourceStore, 'backup-fixture', [
            for (var i = 1; i <= 25; i++) fixture.cycle(i),
          ]);
          final raw = fixture.record(26);
          await source.insert('whoop_api_summary', {
            'connection_key': 'backup-fixture',
            'collection': raw.collection.name,
            'external_id': raw.externalId,
            'user_id': raw.userId,
            'updated_at_ms': raw.updatedAt.millisecondsSinceEpoch,
            'payload_json': '{synthetic bad payload',
          });
          await expectLater(
            store.restoreFromDatabase(source),
            throwsA(isA<WhoopStoreException>()),
          );
          expect(await store.connection('backup-fixture'), isNull);
          expect(await store.summaries('backup-fixture'), isEmpty);
        } finally {
          await source.close();
        }
      },
    );

    test(
      'older backups without these tables are a safe no-op and partial schemas fail closed',
      () async {
        final source = await databaseFactoryFfi.openDatabase(
          '${directory.path}/old-backup.sqlite',
        );
        try {
          await source.execute(
            'CREATE TABLE synthetic_old_data (id INTEGER PRIMARY KEY)',
          );
          expect((await store.restoreFromDatabase(source)).rowsMerged, 0);
          await source.execute(
            'CREATE TABLE whoop_connection (connection_key TEXT)',
          );
          await expectLater(
            store.restoreFromDatabase(source),
            throwsA(isA<WhoopStoreException>()),
          );
        } finally {
          await source.close();
        }
      },
    );
  });

  test('schema is idempotent and creates only four isolated tables', () async {
    await db.transaction(WhoopSqliteStore.ensureSchema);
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    );
    expect(tables.map((r) => r['name']).toSet(), {
      'whoop_connection',
      'whoop_api_summary',
      'whoop_api_checkpoint',
      'whoop_api_suppression',
    });
  });

  test('page and cursor survive a real database close and resume', () async {
    final connection = await store.enable(key: 'synthetic-a', ownerUserId: 7);
    final request = req(connection);
    final first = await runner(
      MockClient(
        (_) async =>
            fixture.pageResponse([fixture.cycle(1)], token: 'next-fixture'),
      ),
    ).sync(request, pageBudget: 1);
    expect(first.outcome, WhoopSyncOutcome.pageBudgetReached);
    await db.close();
    db = await databaseFactoryFfi.openDatabase(dbPath);
    final checkpoint = await store.checkpoint(request);
    expect(checkpoint?.nextToken, 'next-fixture');
    expect(
      (await store.summaries(connection.key)).single.metric('strain'),
      4.5,
    );
    await runner(
      MockClient((r) async {
        expect(r.url.queryParameters['nextToken'], 'next-fixture');
        return fixture.pageResponse([fixture.cycle(2)]);
      }),
    ).sync(request, resume: checkpoint);
    expect((await store.counts(connection.key))[WhoopCollection.cycles], 2);
    expect((await store.checkpoint(request))?.complete, true);
  });

  test(
    'SQLite trigger failure rolls back summaries, owner binding and checkpoint',
    () async {
      final connection = await store.enable(key: 'synthetic-a');
      await db.execute(
        "CREATE TRIGGER fail_checkpoint BEFORE INSERT ON whoop_api_checkpoint BEGIN SELECT RAISE(ABORT, 'synthetic forced failure'); END",
      );
      await expectLater(
        runner(
          MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
        ).sync(req(connection)),
        throwsA(isA<WhoopStoreException>()),
      );
      expect(await store.summaries(connection.key), isEmpty);
      expect((await store.connection(connection.key))?.ownerUserId, isNull);
      expect(await store.checkpoint(req(connection)), isNull);
      await db.execute('DROP TRIGGER fail_checkpoint');
      await runner(
        MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
      ).sync(req(connection));
      expect((await store.connection(connection.key))?.ownerUserId, 7);
    },
  );

  test(
    'competing runners cannot both commit the same expected cursor',
    () async {
      final connection = await store.enable(key: 'synthetic-a', ownerUserId: 7);
      final gate = Completer<http.Response>();
      final staleRun = runner(
        MockClient((_) => gate.future),
      ).sync(req(connection));
      await Future<void>.delayed(Duration.zero);
      await runner(
        MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
      ).sync(req(connection));
      gate.complete(fixture.pageResponse([fixture.cycle(2)]));
      await expectLater(
        staleRun,
        throwsA(
          isA<WhoopStoreException>().having(
            (e) => e.failure,
            'failure',
            WhoopStoreFailure.checkpointConflict,
          ),
        ),
      );
      expect((await store.summaries(connection.key)).single.externalId, '1');
    },
  );

  test(
    'disconnect/re-enable generation rejects an already-fetched old page',
    () async {
      final connection = await store.enable(key: 'synthetic-a', ownerUserId: 7);
      final gate = Completer<http.Response>();
      final first = runner(
        MockClient((_) => gate.future),
      ).sync(req(connection));
      await Future<void>.delayed(Duration.zero);
      await store.disconnect(connection.key);
      final reconnected = await store.enable(
        key: connection.key,
        ownerUserId: 7,
      );
      expect(reconnected.generation, greaterThan(connection.generation));
      gate.complete(fixture.pageResponse([fixture.cycle(1)]));
      await expectLater(
        first,
        throwsA(
          isA<WhoopStoreException>().having(
            (e) => e.failure,
            'failure',
            WhoopStoreFailure.staleGeneration,
          ),
        ),
      );
      expect(await store.summaries(connection.key), isEmpty);
    },
  );

  test(
    'owner binding persists and namespaces prevent cross-account ID collisions',
    () async {
      final a = await store.enable(key: 'synthetic-a', ownerUserId: 7);
      final b = await store.enable(key: 'synthetic-b', ownerUserId: 8);
      await runner(
        MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
      ).sync(req(a));
      await runner(
        MockClient(
          (_) async => fixture.pageResponse([fixture.cycle(1, user: 8)]),
        ),
      ).sync(req(b));
      expect((await store.summaries(a.key)).single.userId, 7);
      expect((await store.summaries(b.key)).single.userId, 8);
      await store.disconnect(a.key);
      await expectLater(
        store.enable(key: a.key, ownerUserId: 8),
        throwsA(isA<WhoopSyncException>()),
      );
    },
  );

  test(
    'later sweeps update corrections, ignore stale records and respect suppression',
    () async {
      final connection = await store.enable(key: 'synthetic-a', ownerUserId: 7);
      Future<void> sweep(int day, Map<String, dynamic> row) async {
        await runner(MockClient((_) async => fixture.pageResponse([row]))).sync(
          req(
            connection,
            window: WhoopQueryWindow(
              start: fixture.window.start,
              end: DateTime.utc(2026, 1, day),
            ),
          ),
        );
      }

      await sweep(8, fixture.cycle(1));
      await sweep(
        9,
        fixture.cycle(1, updated: '2026-01-03T10:00:00Z', strain: 7),
      );
      await sweep(10, fixture.cycle(1));
      expect(
        (await store.summaries(connection.key)).single.metric('strain'),
        7,
      );
      await store.suppress(connection.key, WhoopCollection.cycles, '1');
      await sweep(
        11,
        fixture.cycle(1, updated: '2026-01-04T10:00:00Z', strain: 8),
      );
      expect(await store.summaries(connection.key), isEmpty);
      expect(
        (await store.checkpoint(
          req(
            connection,
            window: WhoopQueryWindow(
              start: fixture.window.start,
              end: DateTime.utc(2026, 1, 11),
            ),
          ),
        ))?.complete,
        true,
      );
    },
  );

  test(
    'corrupt persisted summary blocks a new page before overwrite or cursor advance',
    () async {
      final connection = await store.enable(key: 'synthetic-a', ownerUserId: 7);
      await runner(
        MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
      ).sync(req(connection));
      await db.update('whoop_api_summary', {
        'payload_json': '{synthetic-corrupt',
      });
      final nextWindow = WhoopQueryWindow(
        start: fixture.window.start,
        end: DateTime.utc(2026, 1, 9),
      );
      await expectLater(
        runner(
          MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
        ).sync(req(connection, window: nextWindow)),
        throwsA(
          isA<WhoopStoreException>().having(
            (e) => e.failure,
            'failure',
            WhoopStoreFailure.corruptData,
          ),
        ),
      );
      expect(
        await store.checkpoint(req(connection, window: nextWindow)),
        isNull,
      );
    },
  );

  test(
    'explicit history clearing invalidates in-flight generations and preserves owner',
    () async {
      final connection = await store.enable(key: 'synthetic-a', ownerUserId: 7);
      await runner(
        MockClient((_) async => fixture.pageResponse([fixture.cycle(1)])),
      ).sync(req(connection));
      await store.markSuccess(connection, DateTime.utc(2026, 1, 8));
      await store.clearHistory(connection.key);
      final current = (await store.connection(connection.key))!;
      expect(current.enabled, true);
      expect(current.ownerUserId, 7);
      expect(current.lastSuccess, isNull);
      expect(current.generation, greaterThan(connection.generation));
      expect(await store.summaries(connection.key), isEmpty);
      await expectLater(
        store.checkpoint(req(connection)),
        throwsA(isA<WhoopStoreException>()),
      );
    },
  );

  group('foreground controller', () {
    test(
      'background pause drops an in-flight page without revoking consent and can resume',
      () async {
        final response = Completer<http.Response>();
        var calls = 0;
        final controller = WhoopImportController(
          store: store,
          api: WhoopApiClient(
            transport: MockClient((_) {
              calls++;
              return calls == 1
                  ? response.future
                  : Future.value(fixture.pageResponse([fixture.cycle(1)]));
            }),
            tokens: fixture.Tokens(),
          ),
          collections: {WhoopCollection.cycles},
        );
        await controller.enableAuthorizedConnection(
          key: 'synthetic-a',
          ownerUserId: 7,
        );
        final first = controller.refreshForeground(window: fixture.window);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        controller.pauseForeground();
        response.complete(fixture.pageResponse([fixture.cycle(1)]));
        await first;
        expect((await store.connection('synthetic-a'))?.enabled, true);
        expect(await store.summaries('synthetic-a'), isEmpty);
        expect(controller.status.hasMore, true);
        await controller.refreshForeground();
        expect(controller.status.phase, WhoopImportPhase.ready);
        expect(controller.status.hasMore, false);
        expect(controller.status.counts[WhoopCollection.cycles], 1);
        await controller.dispose();
      },
    );

    test(
      'disconnect during pending enable cannot leave durable opt-in behind',
      () async {
        final gate = Completer<void>();
        var opens = 0;
        final delayedStore = WhoopSqliteStore(
          database: () async {
            if (++opens == 1) await gate.future;
            return db;
          },
        );
        final controller = WhoopImportController(
          store: delayedStore,
          api: WhoopApiClient(
            transport: MockClient((_) async => fixture.pageResponse([])),
            tokens: fixture.Tokens(),
          ),
          disconnectCredentials: () async {},
        );
        final enabling = controller.enableAuthorizedConnection(
          key: 'synthetic-a',
          ownerUserId: 7,
        );
        await Future<void>.delayed(Duration.zero);
        await controller.disconnect();
        gate.complete();
        await enabling;
        expect(controller.status.phase, WhoopImportPhase.disabled);
        expect((await store.connection('synthetic-a'))?.enabled, false);
        await controller.dispose();
      },
    );

    test(
      'cancelled enable cleanup cannot disable a newer authorized generation',
      () async {
        final old = await store.enable(key: 'synthetic-a', ownerUserId: 7);
        final current = await store.enable(key: 'synthetic-a', ownerUserId: 7);
        await store.disconnectIfCurrent(old);
        expect((await store.connection('synthetic-a'))?.enabled, true);
        expect(
          (await store.connection('synthetic-a'))?.generation,
          current.generation,
        );
      },
    );

    test(
      'initialization never enables a connection or reads the network',
      () async {
        var requests = 0;
        final controller = WhoopImportController(
          store: store,
          api: WhoopApiClient(
            transport: MockClient((_) async {
              requests++;
              return fixture.pageResponse([]);
            }),
            tokens: fixture.Tokens(),
          ),
        );
        await controller.initialize(null);
        await controller.refreshForeground();
        expect(controller.status.phase, WhoopImportPhase.disabled);
        expect(requests, 0);
        expect(await store.connection('synthetic-a'), isNull);
        await controller.dispose();
      },
    );

    test(
      'missing broker API remains setupRequired without enabling the store',
      () async {
        final controller = WhoopImportController(store: store);
        await controller.enableAuthorizedConnection(key: 'synthetic-a');
        expect(controller.status.phase, WhoopImportPhase.setupRequired);
        expect(await store.connection('synthetic-a'), isNull);
        await controller.dispose();
      },
    );

    test(
      'first owner binding propagates to later empty collections and success persists',
      () async {
        var calls = 0;
        final controller = WhoopImportController(
          store: store,
          now: () => DateTime.utc(2026, 1, 8),
          collections: {WhoopCollection.cycles, WhoopCollection.recoveries},
          api: WhoopApiClient(
            transport: MockClient((r) async {
              calls++;
              return fixture.pageResponse(
                r.url.path.endsWith('/cycle') ? [fixture.cycle(1)] : [],
              );
            }),
            tokens: fixture.Tokens(),
          ),
        );
        await controller.enableAuthorizedConnection(key: 'synthetic-a');
        expect(calls, 0);
        await controller.refreshForeground(window: fixture.window);
        expect(controller.status.phase, WhoopImportPhase.ready);
        expect(controller.status.counts[WhoopCollection.cycles], 1);
        expect(controller.status.lastSuccess, DateTime.utc(2026, 1, 8));
        expect(calls, 2);
        await controller.dispose();
      },
    );

    test(
      'unfinished window and page cursor resume after controller restart',
      () async {
        final seen = <http.Request>[];
        final api = WhoopApiClient(
          transport: MockClient((r) async {
            seen.add(r);
            return r.url.queryParameters['nextToken'] == null
                ? fixture.pageResponse([fixture.cycle(1)], token: 'page-two')
                : fixture.pageResponse([fixture.cycle(2)]);
          }),
          tokens: fixture.Tokens(),
        );
        final first = WhoopImportController(
          store: store,
          api: api,
          collections: {WhoopCollection.cycles},
        );
        await first.enableAuthorizedConnection(
          key: 'synthetic-a',
          ownerUserId: 7,
        );
        await first.refreshForeground(
          window: fixture.window,
          pageBudgetPerCollection: 1,
        );
        expect(first.status.hasMore, true);
        expect(first.status.lastSuccess, isNull);
        await first.dispose();
        final second = WhoopImportController(
          store: store,
          api: api,
          now: () => DateTime.utc(2026, 2, 1),
          collections: {WhoopCollection.cycles},
        );
        await second.initialize('synthetic-a');
        await second.refreshForeground();
        expect(second.status.phase, WhoopImportPhase.ready);
        expect(second.status.hasMore, false);
        expect(second.status.counts[WhoopCollection.cycles], 2);
        expect(
          seen.last.url.queryParameters['end'],
          fixture.window.end.toIso8601String(),
        );
        expect(seen.last.url.queryParameters['nextToken'], 'page-two');
        await second.dispose();
      },
    );

    test(
      'disconnect cancels in-flight import and preserves displayed history',
      () async {
        final response = Completer<http.Response>();
        var revoked = 0;
        final controller = WhoopImportController(
          store: store,
          api: WhoopApiClient(
            transport: MockClient((_) => response.future),
            tokens: fixture.Tokens(),
          ),
          collections: {WhoopCollection.cycles},
          disconnectCredentials: () async {
            revoked++;
          },
        );
        await controller.enableAuthorizedConnection(
          key: 'synthetic-a',
          ownerUserId: 7,
        );
        final sync = controller.refreshForeground(window: fixture.window);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await controller.disconnect();
        response.complete(fixture.pageResponse([fixture.cycle(1)]));
        await sync;
        expect(controller.status.phase, WhoopImportPhase.disabled);
        expect((await store.connection('synthetic-a'))?.enabled, false);
        expect(await store.summaries('synthetic-a'), isEmpty);
        expect(revoked, 1);
        await controller.dispose();
      },
    );

    test(
      'rate-limit status is redacted and does not set last successful sync',
      () async {
        final controller = WhoopImportController(
          store: store,
          api: WhoopApiClient(
            transport: MockClient(
              (_) async => http.Response(
                'synthetic-private-body',
                429,
                headers: {'retry-after': '30'},
              ),
            ),
            tokens: fixture.Tokens(),
          ),
          collections: {WhoopCollection.cycles},
        );
        await controller.enableAuthorizedConnection(
          key: 'synthetic-a',
          ownerUserId: 7,
        );
        await controller.refreshForeground(window: fixture.window);
        expect(controller.status.phase, WhoopImportPhase.error);
        expect(controller.status.error, WhoopImportError.rateLimited);
        expect(controller.status.retryAfter, const Duration(seconds: 30));
        expect(controller.status.lastSuccess, isNull);
        expect(controller.status.toString(), isNot(contains('private-body')));
        await controller.dispose();
      },
    );

    test(
      'failed credential revocation remains explicitly incomplete while durable opt-out succeeds',
      () async {
        final controller = WhoopImportController(
          store: store,
          api: WhoopApiClient(
            transport: MockClient((_) async => fixture.pageResponse([])),
            tokens: fixture.Tokens(),
          ),
          disconnectCredentials: () async =>
              throw StateError('synthetic revoke failure'),
        );
        await controller.enableAuthorizedConnection(
          key: 'synthetic-a',
          ownerUserId: 7,
        );
        await controller.disconnect();
        expect(controller.status.phase, WhoopImportPhase.disabled);
        expect(controller.status.error, WhoopImportError.disconnectIncomplete);
        expect((await store.connection('synthetic-a'))?.enabled, false);
        await controller.dispose();
      },
    );
  });
}
