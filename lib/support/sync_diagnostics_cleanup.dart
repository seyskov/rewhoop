import 'dart:io';

import 'package:path/path.dart' as p;

/// Removes only the app-owned diagnostic report and its atomic-write staging
/// file. Call after collection and pending writes have stopped. Both Android's
/// external root and its Documents fallback can contain an earlier report.
/// Missing directories are harmless; none are created. Failure in one location
/// does not prevent cleanup elsewhere, and no paths or exception text escape.
Future<bool> deleteSyncDiagnosticsReports(
  Iterable<Directory> directories,
) async {
  var deleted = true;
  final visited = <String>{};
  for (final directory in directories) {
    try {
      final root = p.normalize(directory.absolute.path);
      if (!visited.add(root)) continue;
      final kind = await FileSystemEntity.type(root);
      if (kind != FileSystemEntityType.directory &&
          kind != FileSystemEntityType.notFound) {
        deleted = false;
        continue;
      }
      for (final name in const [
        'rewhoop_sync_diagnostics.json',
        'rewhoop_sync_diagnostics.json.tmp',
      ]) {
        try {
          final path = p.join(root, name);
          final kind = await FileSystemEntity.type(path, followLinks: false);
          if (kind == FileSystemEntityType.link) {
            await Link(path).delete();
          } else if (kind == FileSystemEntityType.file ||
              kind == FileSystemEntityType.notFound) {
            // type() also returns notFound for some inaccessible paths. Try
            // deletion so permission failures are not mistaken for absence.
            await File(path).delete();
          } else {
            // Never recursively delete a directory with a matching basename.
            deleted = false;
          }
        } on FileSystemException catch (error) {
          final code = error.osError?.errorCode;
          if (code != 2 && !(Platform.isWindows && code == 3)) deleted = false;
        } catch (_) {
          deleted = false;
        }
      }
    } catch (_) {
      deleted = false;
    }
  }
  return deleted;
}
