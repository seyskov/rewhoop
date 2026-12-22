import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/support/sync_diagnostics.dart';
import 'package:openstrap_edge/support/sync_diagnostics_session.dart';
import 'package:openstrap_edge/ui2/profile/sync_diagnostics.dart';

class _DiagnosticApp extends AppState {
  _DiagnosticApp(this.session, this.file) : super.forTesting();
  final SyncDiagnosticsSession session;
  final File file;
  @override
  SyncDiagnosticsSession get syncDiagnostics => session;
  @override
  Future<File> syncDiagnosticsOutputFile() async => file;
  @override
  void dispose() {
    session.dispose();
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<_DiagnosticApp> fixture() async {
    final dir = await Directory.systemTemp.createTemp('rewhoop-diag-ui-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/diagnostics.json');
    final recorder = SyncDiagnosticsRecorder(
      outputFile: () async => file,
      sample: () async => {
        'connection': 'disconnected',
        'lifecycle': 'foreground',
        'coverage': {
          'window_seconds': 900,
          'decoded_rows': 0,
          'distinct_seconds': 0,
          'internal_gap_count': 0,
          'max_internal_gap_seconds': null,
          'latest_age_seconds': null,
          'future_rows': 0,
        },
      },
    );
    final app = _DiagnosticApp(
      SyncDiagnosticsSession(
        recorder: recorder,
        loadUntil: () async => null,
        saveUntil: (_) async => true,
      ),
      file,
    );
    addTearDown(app.dispose);
    return app;
  }

  Future<void> mount(WidgetTester tester, AppState app) => tester.pumpWidget(
    ChangeNotifierProvider<AppState>.value(
      value: app,
      child: const MaterialApp(home: SyncDiagnosticsScreen()),
    ),
  );

  testWidgets('a diagnostic screen stays opt-in and does not create a file', (
    tester,
  ) async {
    final app = await tester.runAsync(fixture);
    await mount(tester, app!);
    expect(find.text('Collection off'), findsOneWidget);
    expect(find.text('Start a 24-hour check'), findsOneWidget);
    expect(app.session.enabled, isFalse);
    expect(await tester.runAsync(() => app.file.exists()), isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('missing record age remains absent after an explicit start', (
    tester,
  ) async {
    final app = await tester.runAsync(fixture);
    await tester.runAsync(() => app!.session.start());
    await mount(tester, app!);
    expect(find.text('Collection on'), findsOneWidget);
    expect(app.session.recorder.snapshotCount, 1);
    await tester.scrollUntilVisible(
      find.text('Latest record age, s: —'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Latest record age, s: —'), findsOneWidget);
    expect(find.text('Largest gap, s: —'), findsOneWidget);
    expect(find.text('Records: 0'), findsOneWidget);
    await tester.runAsync(app.session.stop);
    await tester.pumpWidget(const SizedBox());
  });
}
