import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/support/sync_diagnostics_cleanup.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('sync-cleanup-');
  });
  tearDown(() async => root.delete(recursive: true));

  Future<Directory> directory(String name) =>
      Directory('${root.path}/$name').create(recursive: true);

  Future<File> report(Directory directory, [String suffix = '']) => File(
    '${directory.path}/rewhoop_sync_diagnostics.json$suffix',
  ).writeAsString('{}');

  test(
    'removes stale external and Documents reports plus staging files',
    () async {
      final external = await directory('external');
      final documents = await directory('documents');
      final files = [
        await report(external),
        await report(external, '.tmp'),
        await report(documents),
        await report(documents, '.tmp'),
      ];

      expect(await deleteSyncDiagnosticsReports([external, documents]), isTrue);
      for (final file in files) {
        expect(await file.exists(), isFalse);
      }
      expect(await external.exists(), isTrue);
      expect(await documents.exists(), isTrue);
    },
  );

  test('duplicate and normalized directory paths are harmless', () async {
    final documents = await directory('documents');
    final file = await report(documents);
    expect(
      await deleteSyncDiagnosticsReports([
        documents,
        documents,
        Directory('${documents.path}/../documents'),
      ]),
      isTrue,
    );
    expect(await file.exists(), isFalse);
  });

  test('missing directories and empty input do not create anything', () async {
    final missing = Directory('${root.path}/missing/nested');
    expect(await deleteSyncDiagnosticsReports([]), isTrue);
    expect(await deleteSyncDiagnosticsReports([missing]), isTrue);
    expect(await Directory('${root.path}/missing').exists(), isFalse);
  });

  test('preserves unrelated files and similarly named reports', () async {
    final documents = await directory('documents');
    await report(documents);
    final keep = [
      'rewhoop_sync_diagnostics.json.old',
      'rewhoop_sync_diagnostics.json.tmp.old',
      'other.json',
      'backup.db',
    ];
    for (final name in keep) {
      await File('${documents.path}/$name').writeAsString('keep');
    }
    expect(await deleteSyncDiagnosticsReports([documents]), isTrue);
    for (final name in keep) {
      expect(await File('${documents.path}/$name').readAsString(), 'keep');
    }
  });

  test('invalid root reports failure and still cleans other roots', () async {
    final invalid = await File(
      '${root.path}/not-a-directory',
    ).writeAsString('keep');
    final documents = await directory('documents');
    final file = await report(documents);
    expect(
      await deleteSyncDiagnosticsReports([Directory(invalid.path), documents]),
      isFalse,
    );
    expect(await file.exists(), isFalse);
    expect(await invalid.readAsString(), 'keep');
  });

  test(
    'matching directory is a failure and is never recursively deleted',
    () async {
      final documents = await directory('documents');
      final blocking = await Directory(
        '${documents.path}/rewhoop_sync_diagnostics.json',
      ).create();
      final child = await File('${blocking.path}/keep').writeAsString('keep');
      final staging = await report(documents, '.tmp');
      expect(await deleteSyncDiagnosticsReports([documents]), isFalse);
      expect(await child.readAsString(), 'keep');
      expect(await staging.exists(), isFalse);
    },
  );
}
