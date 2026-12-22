import 'dart:convert';

import 'package:sqflite_common/sqlite_api.dart';

import 'whoop_models.dart';
import 'whoop_sync.dart';
import 'whoop_api_client.dart';

enum WhoopStoreFailure {
  inactiveConnection,
  staleGeneration,
  checkpointConflict,
  corruptData,
  storage,
}

class WhoopStoreException implements Exception {
  const WhoopStoreException(this.failure);
  final WhoopStoreFailure failure;
  @override
  String toString() => 'WHOOP storage: ${failure.name}';
}

class WhoopConnection {
  const WhoopConnection({
    required this.key,
    required this.enabled,
    required this.generation,
    this.ownerUserId,
    this.lastSuccess,
  });
  final String key;
  final bool enabled;
  final int generation;
  final int? ownerUserId;
  final DateTime? lastSuccess;
  @override
  String toString() => 'WhoopConnection(redacted, enabled=$enabled)';
}

class WhoopRestoreResult {
  const WhoopRestoreResult({
    this.records = const WhoopMergeCounts(),
    this.connectionsCreated = 0,
    this.suppressionsAdded = 0,
  });
  final WhoopMergeCounts records;
  final int connectionsCreated;
  final int suppressionsAdded;
  int get rowsMerged =>
      records.inserted +
      records.updated +
      connectionsCreated +
      suppressionsAdded;
}

/// The generation is captured at opt-in. A disconnect/reconnect invalidates it.
class WhoopSqliteSyncRequest extends WhoopSyncRequest {
  WhoopSqliteSyncRequest({
    required WhoopConnection connection,
    required super.collection,
    required super.window,
    super.cancellation,
  }) : generation = connection.generation,
       super(
         accountConnectionKey: connection.key,
         enabled: connection.enabled,
         expectedUserId: connection.ownerUserId,
       );
  final int generation;
}

/// Inject `() => LocalDb.instance`; this module never opens the app database.
/// It writes exclusively to its four source-specific tables, not local metrics.
class WhoopSqliteStore implements WhoopPageStore {
  WhoopSqliteStore({required Future<Database> Function() database})
    : _database = database;
  final Future<Database> Function() _database;

  /// Call from the owning database's create/upgrade/open repair transaction.
  /// No secret or credential is stored in any of these tables.
  static Future<void> ensureSchema(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS whoop_connection (
      connection_key TEXT PRIMARY KEY, owner_user_id INTEGER,
      enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),
      generation INTEGER NOT NULL CHECK(generation >= 0),
      created_at_ms INTEGER NOT NULL, last_success_ms INTEGER)''');
    await db.execute('''CREATE TABLE IF NOT EXISTS whoop_api_summary (
      connection_key TEXT NOT NULL, collection TEXT NOT NULL, external_id TEXT NOT NULL,
      user_id INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, payload_json TEXT NOT NULL,
      PRIMARY KEY(connection_key, collection, external_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS whoop_api_checkpoint (
      connection_key TEXT NOT NULL, collection TEXT NOT NULL,
      window_start TEXT NOT NULL, window_end TEXT NOT NULL, checkpoint_json TEXT NOT NULL,
      PRIMARY KEY(connection_key, collection, window_start, window_end))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS whoop_api_suppression (
      connection_key TEXT NOT NULL, collection TEXT NOT NULL, external_id TEXT NOT NULL,
      PRIMARY KEY(connection_key, collection, external_id))''');
  }

  Future<T> _safe<T>(Future<T> Function(Database) body) async {
    try {
      return await body(await _database());
    } on WhoopStoreException {
      rethrow;
    } on WhoopSyncException {
      rethrow;
    } catch (_) {
      throw const WhoopStoreException(WhoopStoreFailure.storage);
    }
  }

  /// Only call after explicit user consent and successful OAuth account linkage.
  /// A connection key is never recycled for a different WHOOP owner.
  Future<WhoopConnection> enable({
    required String key,
    int? ownerUserId,
    DateTime? now,
  }) => _safe(
    (db) => db.transaction((tx) async {
      if (key.trim().isEmpty) {
        throw const WhoopStoreException(WhoopStoreFailure.corruptData);
      }
      final previous = await _connection(tx, key);
      if (previous?.ownerUserId != null &&
          ownerUserId != null &&
          previous!.ownerUserId != ownerUserId) {
        throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
      }
      final owner = previous?.ownerUserId ?? ownerUserId;
      final generation = (previous?.generation ?? -1) + 1;
      if (previous == null) {
        await tx.insert('whoop_connection', {
          'connection_key': key,
          'owner_user_id': owner,
          'enabled': 1,
          'generation': generation,
          'created_at_ms': (now ?? DateTime.now())
              .toUtc()
              .millisecondsSinceEpoch,
        });
      } else {
        await tx.update(
          'whoop_connection',
          {'owner_user_id': owner, 'enabled': 1, 'generation': generation},
          where: 'connection_key = ?',
          whereArgs: [key],
        );
      }
      return (await _connection(tx, key))!;
    }),
  );

  Future<WhoopConnection?> connection(String key) =>
      _safe((db) => _connection(db, key));

  Future<void> disconnect(String key) => _safe(
    (db) => db.transaction((tx) async {
      final previous = await _connection(tx, key);
      if (previous == null) return;
      await tx.update(
        'whoop_connection',
        {'enabled': 0, 'generation': previous.generation + 1},
        where: 'connection_key = ?',
        whereArgs: [key],
      );
    }),
  );

  /// Undo an enable which completed after its controller operation was cancelled.
  /// A newer explicitly enabled generation must not be disabled by that cleanup.
  Future<void> disconnectIfCurrent(WhoopConnection connection) => _safe(
    (db) => db.transaction((tx) async {
      final current = await _connection(tx, connection.key);
      if (current == null || current.generation != connection.generation) {
        return;
      }
      await tx.update(
        'whoop_connection',
        {'enabled': 0, 'generation': current.generation + 1},
        where: 'connection_key = ?',
        whereArgs: [connection.key],
      );
    }),
  );

  Future<WhoopCheckpoint?> checkpoint(WhoopSqliteSyncRequest request) => _safe(
    (db) => db.transaction((tx) async {
      await _validateConnection(tx, request);
      return _checkpoint(tx, request);
    }),
  );

  /// A restart resumes a frozen unfinished window instead of moving `end=now`.
  Future<WhoopQueryWindow?> unfinishedWindow(
    WhoopConnection connection,
    Set<WhoopCollection> collections,
  ) => _safe((db) async {
    final rows = await db.query(
      'whoop_api_checkpoint',
      where: 'connection_key = ?',
      whereArgs: [connection.key],
      orderBy: 'window_end DESC',
    );
    for (final row in rows) {
      final value = WhoopCheckpoint.fromJson(
        jsonDecode(row['checkpoint_json'] as String) as Map<String, dynamic>,
      );
      if (value.accountConnectionKey != connection.key) {
        throw const WhoopStoreException(WhoopStoreFailure.corruptData);
      }
      if (!value.complete && collections.contains(value.collection)) {
        return value.window;
      }
    }
    return null;
  });

  @override
  Future<WhoopMergeCounts> commitPage({
    required WhoopSyncRequest request,
    required WhoopPage page,
    required WhoopCheckpoint? expected,
    required WhoopCheckpoint next,
  }) => _safe(
    (db) => db.transaction((tx) async {
      final visited = {...?expected?.visitedTokens};
      if (page.nextToken != null && !visited.add(page.nextToken!)) {
        throw const WhoopSyncException(WhoopSyncFailure.cursorLoop);
      }
      if (request is! WhoopSqliteSyncRequest ||
          !next.matches(request) ||
          next.pagesCommitted != (expected?.pagesCommitted ?? 0) + 1 ||
          next.nextToken != page.nextToken ||
          next.complete != (page.nextToken == null) ||
          visited.length != next.visitedTokens.length ||
          !visited.containsAll(next.visitedTokens) ||
          page.records.length > 25 ||
          page.records.any((r) => r.collection != request.collection)) {
        throw const WhoopStoreException(WhoopStoreFailure.corruptData);
      }
      final connection = await _validateConnection(tx, request);
      final current = await _checkpoint(tx, request);
      if (jsonEncode(current?.toJson()) != jsonEncode(expected?.toJson())) {
        throw const WhoopStoreException(WhoopStoreFailure.checkpointConflict);
      }
      final existing = <String, WhoopRecord>{};
      final suppressed = <String>{};
      for (final record in page.records) {
        final args = [
          connection.key,
          record.collection.name,
          record.externalId,
        ];
        final rows = await tx.query(
          'whoop_api_summary',
          where: 'connection_key = ? AND collection = ? AND external_id = ?',
          whereArgs: args,
        );
        if (rows.isNotEmpty) {
          final stored = _decodeRecord(rows.single['payload_json']);
          if (stored.storageKey != record.storageKey ||
              stored.userId != rows.single['user_id'] ||
              stored.updatedAt.millisecondsSinceEpoch !=
                  rows.single['updated_at_ms']) {
            throw const WhoopStoreException(WhoopStoreFailure.corruptData);
          }
          existing[record.storageKey] = stored;
        }
        final deleted = await tx.query(
          'whoop_api_suppression',
          columns: ['external_id'],
          where: 'connection_key = ? AND collection = ? AND external_id = ?',
          whereArgs: args,
        );
        if (deleted.isNotEmpty) suppressed.add(record.storageKey);
      }
      final plan = planWhoopPageMerge(
        existing: existing,
        incoming: page.records,
        suppressedKeys: suppressed,
        expectedUserId: connection.ownerUserId ?? request.expectedUserId,
      );
      if (next.ownerUserId != plan.ownerUserId) {
        throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
      }
      _checkCancellation(request);
      for (final record in plan.upserts.values) {
        await tx.insert('whoop_api_summary', {
          'connection_key': connection.key,
          'collection': record.collection.name,
          'external_id': record.externalId,
          'user_id': record.userId,
          'updated_at_ms': record.updatedAt.millisecondsSinceEpoch,
          'payload_json': jsonEncode(record.toStorageJson()),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      if (plan.ownerUserId != null && connection.ownerUserId == null) {
        await tx.update(
          'whoop_connection',
          {'owner_user_id': plan.ownerUserId},
          where: 'connection_key = ?',
          whereArgs: [connection.key],
        );
      }
      await tx.insert('whoop_api_checkpoint', {
        ..._checkpointValues(request),
        'checkpoint_json': jsonEncode(next.toJson()),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      _checkCancellation(request);
      return plan.counts;
    }),
  );

  Future<void> markSuccess(WhoopConnection connection, DateTime now) => _safe(
    (db) => db.transaction((tx) async {
      final active = await _connection(tx, connection.key);
      if (active == null || !active.enabled) {
        throw const WhoopStoreException(WhoopStoreFailure.inactiveConnection);
      }
      if (active.generation != connection.generation) {
        throw const WhoopStoreException(WhoopStoreFailure.staleGeneration);
      }
      await tx.update(
        'whoop_connection',
        {'last_success_ms': now.toUtc().millisecondsSinceEpoch},
        where: 'connection_key = ?',
        whereArgs: [connection.key],
      );
    }),
  );

  Future<List<WhoopRecord>> summaries(
    String key, {
    WhoopCollection? collection,
    int limit = 200,
  }) => _safe((db) async {
    if (limit < 1 || limit > 1000) {
      throw const WhoopStoreException(WhoopStoreFailure.corruptData);
    }
    final rows = await db.query(
      'whoop_api_summary',
      where: collection == null
          ? 'connection_key = ?'
          : 'connection_key = ? AND collection = ?',
      whereArgs: [key, if (collection != null) collection.name],
      orderBy: 'updated_at_ms DESC, collection ASC, external_id ASC',
      limit: limit,
    );
    return rows
        .map((row) => _decodeRecord(row['payload_json']))
        .toList(growable: false);
  });

  Future<Map<WhoopCollection, int>> counts(String key) => _safe((db) async {
    final rows = await db.rawQuery(
      'SELECT collection, COUNT(*) AS n FROM whoop_api_summary WHERE connection_key = ? GROUP BY collection',
      [key],
    );
    return {
      for (final row in rows)
        WhoopCollection.values.byName(row['collection'] as String):
            row['n'] as int,
    };
  });

  /// Local suppression is separate from provider-side deletion notifications.
  Future<void> suppress(
    String key,
    WhoopCollection collection,
    String externalId,
  ) => _safe(
    (db) => db.transaction((tx) async {
      final values = {
        'connection_key': key,
        'collection': collection.name,
        'external_id': externalId,
      };
      await tx.insert(
        'whoop_api_suppression',
        values,
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await tx.delete(
        'whoop_api_summary',
        where: 'connection_key = ? AND collection = ? AND external_id = ?',
        whereArgs: values.values.toList(),
      );
    }),
  );

  /// Explicit history deletion; does not silently disconnect or remove credentials.
  Future<void> clearHistory(String key) => _safe(
    (db) => db.transaction((tx) async {
      final previous = await _connection(tx, key);
      for (final table in [
        'whoop_api_summary',
        'whoop_api_checkpoint',
        'whoop_api_suppression',
      ]) {
        await tx.delete(table, where: 'connection_key = ?', whereArgs: [key]);
      }
      if (previous != null) {
        await tx.update(
          'whoop_connection',
          {'last_success_ms': null, 'generation': previous.generation + 1},
          where: 'connection_key = ?',
          whereArgs: [key],
        );
      }
    }),
  );

  /// Restore ONLY source-labelled summaries and local suppression from an
  /// immutable, separately opened backup. New namespaces are always disabled.
  /// Never restores credentials, enabled/generation flags, success or cursors.
  /// One target transaction rolls back all WHOOP rows on conflict/corruption.
  Future<WhoopRestoreResult> restoreFromDatabase(Database source) => _safe((
    db,
  ) async {
    if (identical(db, source) || db.path == source.path) {
      throw const WhoopStoreException(WhoopStoreFailure.corruptData);
    }
    final tables = (await source.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('whoop_connection','whoop_api_summary','whoop_api_suppression')",
    )).map((r) => r['name']).toSet();
    if (tables.isEmpty) return const WhoopRestoreResult(); // Older app backup.
    if (tables.length != 3) {
      throw const WhoopStoreException(WhoopStoreFailure.corruptData);
    }
    return db.transaction((tx) async {
      final owners = <String, int?>{};
      var created = 0, suppressions = 0;
      var counts = const WhoopMergeCounts();
      await for (final page in _backupRows(source, 'whoop_connection')) {
        for (final row in page) {
          final key = row['connection_key'];
          final owner = row['owner_user_id'];
          if (key is! String ||
              key.trim().isEmpty ||
              key.length > 512 ||
              (owner != null && owner is! int) ||
              owners.containsKey(key) ||
              owners.length >= 1024) {
            throw const WhoopStoreException(WhoopStoreFailure.corruptData);
          }
          final previous = await _connection(tx, key);
          if (previous?.ownerUserId != null &&
              owner != null &&
              previous!.ownerUserId != owner) {
            throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
          }
          final binding = previous?.ownerUserId ?? owner as int?;
          owners[key] = binding;
          if (previous == null) {
            await tx.insert('whoop_connection', {
              'connection_key': key,
              'owner_user_id': binding,
              'enabled': 0,
              'generation': 0,
              'created_at_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
              'last_success_ms': null,
            });
            created++;
          } else if (previous.ownerUserId == null && binding != null) {
            await tx.update(
              'whoop_connection',
              {'owner_user_id': binding},
              where: 'connection_key = ?',
              whereArgs: [key],
            );
          }
        }
      }
      await for (final page in _backupRows(source, 'whoop_api_suppression')) {
        for (final row in page) {
          final key = row['connection_key'];
          final collectionName = row['collection'];
          final externalId = row['external_id'];
          if (key is! String ||
              !owners.containsKey(key) ||
              collectionName is! String ||
              externalId is! String ||
              externalId.isEmpty) {
            throw const WhoopStoreException(WhoopStoreFailure.corruptData);
          }
          if (!WhoopCollection.values.any((c) => c.name == collectionName)) {
            throw const WhoopStoreException(WhoopStoreFailure.corruptData);
          }
          final args = [key, collectionName, externalId];
          final existing = await tx.query(
            'whoop_api_suppression',
            columns: ['external_id'],
            where: 'connection_key = ? AND collection = ? AND external_id = ?',
            whereArgs: args,
          );
          if (existing.isEmpty) {
            await tx.insert('whoop_api_suppression', {
              'connection_key': key,
              'collection': collectionName,
              'external_id': externalId,
            });
            suppressions++;
          }
          await tx.delete(
            'whoop_api_summary',
            where: 'connection_key = ? AND collection = ? AND external_id = ?',
            whereArgs: args,
          );
        }
      }
      await for (final page in _backupRows(source, 'whoop_api_summary')) {
        for (final row in page) {
          final key = row['connection_key'];
          if (key is! String || !owners.containsKey(key)) {
            throw const WhoopStoreException(WhoopStoreFailure.corruptData);
          }
          final record = _storedRow(row);
          final args = [key, record.collection.name, record.externalId];
          final existing = await tx.query(
            'whoop_api_summary',
            where: 'connection_key = ? AND collection = ? AND external_id = ?',
            whereArgs: args,
          );
          final suppressed = await tx.query(
            'whoop_api_suppression',
            columns: ['external_id'],
            where: 'connection_key = ? AND collection = ? AND external_id = ?',
            whereArgs: args,
          );
          final plan = planWhoopPageMerge(
            existing: {
              if (existing.isNotEmpty)
                record.storageKey: _storedRow(existing.single),
            },
            incoming: [record],
            expectedUserId: owners[key],
            suppressedKeys: {if (suppressed.isNotEmpty) record.storageKey},
          );
          counts = counts + plan.counts;
          if (owners[key] == null && plan.ownerUserId != null) {
            owners[key] = plan.ownerUserId;
            await tx.update(
              'whoop_connection',
              {'owner_user_id': plan.ownerUserId},
              where: 'connection_key = ?',
              whereArgs: [key],
            );
          }
          for (final value in plan.upserts.values) {
            await tx.insert('whoop_api_summary', {
              'connection_key': key,
              'collection': value.collection.name,
              'external_id': value.externalId,
              'user_id': value.userId,
              'updated_at_ms': value.updatedAt.millisecondsSinceEpoch,
              'payload_json': jsonEncode(value.toStorageJson()),
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        }
      }
      return WhoopRestoreResult(
        records: counts,
        connectionsCreated: created,
        suppressionsAdded: suppressions,
      );
    });
  });

  static Future<WhoopConnection?> _connection(
    DatabaseExecutor db,
    String key,
  ) async {
    final rows = await db.query(
      'whoop_connection',
      where: 'connection_key = ?',
      whereArgs: [key],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return WhoopConnection(
      key: row['connection_key'] as String,
      enabled: row['enabled'] == 1,
      generation: row['generation'] as int,
      ownerUserId: row['owner_user_id'] as int?,
      lastSuccess: row['last_success_ms'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              row['last_success_ms'] as int,
              isUtc: true,
            ),
    );
  }

  static void _checkCancellation(WhoopSyncRequest request) {
    if (!request.enabled || request.cancellation?.isCancelled == true) {
      throw const WhoopStoreException(WhoopStoreFailure.inactiveConnection);
    }
  }

  static Future<WhoopConnection> _validateConnection(
    DatabaseExecutor db,
    WhoopSqliteSyncRequest request,
  ) async {
    _checkCancellation(request);
    final active = await _connection(db, request.accountConnectionKey);
    if (active == null || !active.enabled) {
      throw const WhoopStoreException(WhoopStoreFailure.inactiveConnection);
    }
    if (active.generation != request.generation) {
      throw const WhoopStoreException(WhoopStoreFailure.staleGeneration);
    }
    if (active.ownerUserId != null &&
        request.expectedUserId != null &&
        active.ownerUserId != request.expectedUserId) {
      throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
    }
    return active;
  }

  static Map<String, Object?> _checkpointValues(WhoopSyncRequest request) => {
    'connection_key': request.accountConnectionKey,
    'collection': request.collection.name,
    'window_start': request.window.start.toIso8601String(),
    'window_end': request.window.end.toIso8601String(),
  };

  static Future<WhoopCheckpoint?> _checkpoint(
    DatabaseExecutor db,
    WhoopSyncRequest request,
  ) async {
    final rows = await db.query(
      'whoop_api_checkpoint',
      where:
          'connection_key = ? AND collection = ? AND window_start = ? AND window_end = ?',
      whereArgs: _checkpointValues(request).values.toList(),
    );
    if (rows.isEmpty) return null;
    try {
      final decoded = WhoopCheckpoint.fromJson(
        jsonDecode(rows.single['checkpoint_json'] as String)
            as Map<String, dynamic>,
      );
      if (!decoded.matches(request)) throw const FormatException();
      return decoded;
    } catch (_) {
      throw const WhoopStoreException(WhoopStoreFailure.corruptData);
    }
  }
}

WhoopRecord _storedRow(Map<String, Object?> row) {
  final record = _decodeRecord(row['payload_json']);
  if (row['collection'] != record.collection.name ||
      row['external_id'] != record.externalId ||
      row['user_id'] != record.userId ||
      row['updated_at_ms'] != record.updatedAt.millisecondsSinceEpoch) {
    throw const WhoopStoreException(WhoopStoreFailure.corruptData);
  }
  return record;
}

Stream<List<Map<String, Object?>>> _backupRows(
  Database source,
  String table,
) async* {
  const columns = {
    'whoop_connection': 'connection_key, owner_user_id',
    'whoop_api_suppression': 'connection_key, collection, external_id',
    'whoop_api_summary':
        'connection_key, collection, external_id, user_id, updated_at_ms, payload_json',
  };
  if (!columns.containsKey(table)) {
    throw const WhoopStoreException(WhoopStoreFailure.corruptData);
  }
  int? cursor;
  while (true) {
    final rows = await source.rawQuery(
      'SELECT rowid AS _whoop_restore_rowid, ${columns[table]} FROM $table ${cursor == null ? '' : 'WHERE rowid > ?'} ORDER BY rowid ASC LIMIT 25',
      [?cursor],
    );
    if (rows.isEmpty) return;
    cursor = rows.last['_whoop_restore_rowid'] as int;
    yield rows;
  }
}

// Reconstruct only the normalized, whitelisted v2 fields, then validate using
// the same parser as network input. Unknown/corrupt persisted fields fail closed.
WhoopRecord _decodeRecord(Object? payload) {
  try {
    final stored = jsonDecode(payload as String) as Map<String, dynamic>;
    if (stored['source'] != WhoopRecord.source) throw const FormatException();
    final collection = WhoopCollection.values.byName(
      stored['collection'] as String,
    );
    final metrics = stored['metrics'] as Map<String, dynamic>;
    final score = <String, dynamic>{};
    for (final entry in metrics.entries) {
      if (entry.key == 'step_count') continue;
      final parts = entry.key.split('.');
      if (parts.length == 1) {
        score[entry.key] = entry.value;
      } else if (parts.length == 2) {
        (score.putIfAbsent(parts[0], () => <String, dynamic>{})
                as Map<String, dynamic>)[parts[1]] =
            entry.value;
      } else {
        throw const FormatException();
      }
    }
    if (stored['user_calibrating'] != null) {
      score['user_calibrating'] = stored['user_calibrating'];
    }
    final raw = <String, dynamic>{
      ...stored,
      'id': collection == WhoopCollection.cycles
          ? int.parse(stored['external_id'] as String)
          : stored['external_id'],
      'score': score,
      'step_count': metrics['step_count'],
    };
    final record = WhoopRecord.fromJson(collection, raw);
    if (jsonEncode(_sorted(record.toStorageJson())) !=
        jsonEncode(_sorted(stored))) {
      throw const FormatException();
    }
    return record;
  } catch (_) {
    throw const WhoopStoreException(WhoopStoreFailure.corruptData);
  }
}

Object? _sorted(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _sorted(value[key])};
  }
  if (value is List) return value.map(_sorted).toList();
  return value;
}
