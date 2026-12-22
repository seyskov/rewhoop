import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_api_client.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_models.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_sqlite_store.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_sync.dart';

import 'whoop_import_core_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temporary;
  late String databasePath;
  late WhoopSqliteStore store;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    temporary = await Directory.systemTemp.createTemp('rewhoop_local_db_');
    LocalDb.dbName =
        'whoop_local_db_${DateTime.now().microsecondsSinceEpoch}.db';
    databasePath = p.join(
      await databaseFactory.getDatabasesPath(),
      LocalDb.dbName,
    );
    store = WhoopSqliteStore(database: () => LocalDb.instance);
  });
  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(databasePath);
    await temporary.delete(recursive: true);
  });

  test(
    'schema 58 upgrades and same-version open repairs WHOOP tables',
    () async {
      var db = await LocalDb.instance;
      await db.execute('CREATE TABLE migration_witness (value TEXT)');
      await db.insert('migration_witness', {'value': 'synthetic-preserved'});
      for (final table in [
        'whoop_connection',
        'whoop_api_summary',
        'whoop_api_checkpoint',
        'whoop_api_suppression',
      ]) {
        await db.execute('DROP TABLE $table');
      }
      await db.setVersion(58);
      await LocalDb.close();
      db = await LocalDb.instance;
      expect(await db.getVersion(), 59);
      expect(
        (await db.query('migration_witness')).single['value'],
        'synthetic-preserved',
      );
      await db.execute('DROP TABLE whoop_api_checkpoint');
      await LocalDb.close();
      db = await LocalDb.instance;
      expect(await db.query('whoop_api_checkpoint'), isEmpty);
    },
  );

  test(
    'export strips consent/cursors; real LocalDb restore preserves summaries only',
    () async {
      final connection = await store.enable(
        key: 'synthetic-backup-connection',
        ownerUserId: 7,
      );
      final client = MockClient(
        (_) async => fixture.pageResponse([fixture.cycle(1)]),
      );
      addTearDown(client.close);
      final request = WhoopSqliteSyncRequest(
        connection: connection,
        collection: WhoopCollection.cycles,
        window: fixture.window,
      );
      await WhoopSyncRunner(
        api: WhoopApiClient(transport: client, tokens: fixture.Tokens()),
        store: store,
      ).sync(request);
      expect(await store.checkpoint(request), isNotNull);
      final path = await LocalDb.exportCopy(into: temporary);
      final copy = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        expect(await copy.query('whoop_api_checkpoint'), isEmpty);
        expect((await copy.query('whoop_connection')).single['enabled'], 0);
        expect(await copy.query('whoop_api_summary'), hasLength(1));
      } finally {
        await copy.close();
      }
      expect((await store.connection(connection.key))!.enabled, isTrue);
      expect(await store.checkpoint(request), isNotNull);
      await store.clearHistory(connection.key);
      final generation = (await store.connection(connection.key))!.generation;
      final counts = await LocalDb.importFromDbFile(path);
      expect(counts['whoop_api_summary'], 1);
      expect(
        (await store.summaries(connection.key)).single.metric('strain'),
        4.5,
      );
      expect((await store.connection(connection.key))!.generation, generation);
      expect(
        await (await LocalDb.instance).query('whoop_api_checkpoint'),
        isEmpty,
      );
    },
  );
}
