import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'reset quiesces local diagnostics and removes reports before the DB wipe',
    () {
      final source = File('lib/state/app_state.dart').readAsStringSync();
      final start = source.indexOf('Future<String?> resetAllData()');
      final end = source.indexOf('BandHost _newPrimaryBandHost()', start);
      final reset = source.substring(start, end);
      final gate = reset.indexOf('ResetGate.enter()');
      final dispose = reset.indexOf('diagnostics?.dispose()');
      final stop = reset.indexOf('await diagnostics?.stop()');
      final remove = reset.indexOf('await _deleteSyncDiagnosticFiles()');
      final wipe = reset.indexOf('await LocalDb.wipeAll()');
      expect(gate, greaterThanOrEqualTo(0));
      expect(dispose, greaterThan(gate));
      expect(stop, greaterThan(dispose));
      expect(remove, greaterThan(stop));
      expect(wipe, greaterThan(remove));
      expect(
        reset,
        isNot(contains('syncDiagnostics.stop()')),
        reason: 'reset must not instantiate a lazy collection session',
      );
      expect(
        reset.indexOf('_localSyncDiagnostics = null'),
        greaterThan(reset.indexOf('ResetGate.leave()')),
      );
    },
  );
}
