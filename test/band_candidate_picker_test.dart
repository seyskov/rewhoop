// Widget-level selection contract only. No radio, platform bond or device I/O.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' show BluetoothDevice;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/onboarding/pairing.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

BandDiscoveryCandidate candidate(
  String id,
  BandDiscoverySource source, {
  String name = 'WHOOP fixture',
}) => BandDiscoveryCandidate(
  device: BluetoothDevice.fromId(id),
  source: source,
  name: name,
);

class _DiscoveryApp extends AppState {
  _DiscoveryApp({
    this.candidates = const [],
    this.systemPicker = false,
    this.ready = true,
    this.pauseAfterPair = false,
    this.pending,
  }) : super.forTesting();
  final List<BandDiscoveryCandidate> candidates;
  final bool systemPicker, ready, pauseAfterPair;
  final Future<List<BandDiscoveryCandidate>>? pending;
  final picked = <String>[];
  int discoveries = 0, systemPicks = 0, retries = 0;

  @override
  Future<bool> accessorySetupSupported() async => systemPicker;
  @override
  Future<List<BandDiscoveryCandidate>> discoverBands() async {
    discoveries++;
    return pending == null ? candidates : await pending!;
  }

  @override
  void retryHelloConnection() {
    retries++;
    device.helloRetryPaused = false;
  }

  @override
  Future<void> pairWith(BluetoothDevice d, {String? serial}) async {
    picked.add(d.remoteId.str);
    device.connection = ready ? 'connected' : 'disconnected';
    device.helloRetryPaused = pauseAfterPair;
  }

  @override
  Future<void> pairViaAccessorySetup({String? serial}) async {
    systemPicks++;
    device.connection = ready ? 'connected' : 'disconnected';
  }
}

Future<void> frames(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Future<void> _mount(
  WidgetTester tester,
  _DiscoveryApp app, {
  Locale locale = const Locale('en'),
  double scale = 1,
  VoidCallback? onSkip,
}) async {
  tester.view.physicalSize = const Size(390 * 3, 844 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  addTearDown(app.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: PairingScreen(onSkip: onSkip),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> discover(WidgetTester tester, {bool ru = false}) async {
  final button = find.text(ru ? 'Найти браслет' : 'Find my band');
  await tester.scrollUntilVisible(
    button,
    300,
    scrollable: find.byType(Scrollable).first,
    maxScrolls: 50,
  );
  await tester.tap(button);
  await frames(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final source in BandDiscoverySource.values) {
    testWidgets(
      'a single ${source.name} candidate requires explicit selection',
      (tester) async {
        const id = 'AA:BB:CC:DD:EE:01';
        final app = _DiscoveryApp(candidates: [candidate(id, source)]);
        app.device.helloRetryPaused = true;
        await _mount(tester, app);
        await discover(tester);
        expect(find.text('Choose your WHOOP'), findsOneWidget);
        expect(find.text('WHOOP fixture'), findsOneWidget);
        expect(find.textContaining('ID: $id'), findsOneWidget);
        expect(app.picked, isEmpty);
        expect(app.retries, 0, reason: 'discovery must retain the HELLO pause');
        expect(app.engine.helloRetryPaused, true);
        if (source != BandDiscoverySource.advertisement) {
          expect(
            find.textContaining('A saved band may be out of range.'),
            findsOneWidget,
          );
        }
        await tester.tap(find.byKey(const ValueKey('band-candidate-$id')));
        await tester.pumpAndSettle();
        expect(app.picked, [id]);
        expect(app.retries, 1);
        expect(app.engine.helloRetryPaused, false);
        expect(find.text('Paired'), findsOneWidget);
      },
    );
  }

  testWidgets('Cancel retains the bond/pause and never starts pairing', (
    tester,
  ) async {
    final app = _DiscoveryApp(
      candidates: [candidate('AA:01', BandDiscoverySource.bonded)],
    );
    app.device.helloRetryPaused = true;
    await _mount(tester, app);
    await discover(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.picked, isEmpty);
    expect(app.retries, 0);
    expect(app.engine.helloRetryPaused, true);
    expect(find.text('Pairing was cancelled'), findsOneWidget);
    expect(find.text('Choose your WHOOP'), findsNothing);
  });

  testWidgets('system back dismisses the candidate list without connecting', (
    tester,
  ) async {
    final app = _DiscoveryApp(
      candidates: [candidate('AA:01', BandDiscoverySource.systemConnected)],
    );
    await _mount(tester, app);
    await discover(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(app.picked, isEmpty);
    expect(app.retries, 0);
    expect(find.text('Pairing was cancelled'), findsOneWidget);
  });

  testWidgets(
    'same-name bands show distinct IDs and connect only the selected row',
    (tester) async {
      final app = _DiscoveryApp(
        candidates: [
          candidate('AA:BB:CC:DD:EE:01', BandDiscoverySource.advertisement),
          candidate('AA:BB:CC:DD:EE:02', BandDiscoverySource.bonded),
        ],
      );
      await _mount(tester, app);
      await discover(tester);
      expect(find.text('WHOOP fixture'), findsNWidgets(2));
      expect(find.textContaining('ID: AA:BB:CC:DD:EE:01'), findsOneWidget);
      expect(find.textContaining('ID: AA:BB:CC:DD:EE:02'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('band-candidate-AA:BB:CC:DD:EE:02')),
      );
      await tester.pumpAndSettle();
      expect(app.picked, ['AA:BB:CC:DD:EE:02']);
    },
  );

  testWidgets(
    'an empty discovery offers pairing-mode instructions without a bond-reset instruction',
    (tester) async {
      final app = _DiscoveryApp();
      await _mount(tester, app);
      await discover(tester);
      expect(find.text('Choose your WHOOP'), findsNothing);
      expect(find.text('No band in range'), findsOneWidget);
      expect(find.text('WHOOP pairing mode'), findsOneWidget);
      expect(find.textContaining('Take WHOOP off your wrist'), findsOneWidget);
      expect(find.textContaining('Forget the band'), findsNothing);
      expect(app.picked, isEmpty);
      expect(app.retries, 0);
    },
  );

  testWidgets(
    'a late discovery result after Skip never opens the picker or connects',
    (tester) async {
      final pending = Completer<List<BandDiscoveryCandidate>>();
      final app = _DiscoveryApp(pending: pending.future);
      var skips = 0;
      await _mount(tester, app, onSkip: () => skips++);
      await discover(tester);
      await tester.ensureVisible(find.text('Skip for now'));
      await tester.tap(find.text('Skip for now'));
      await tester.pump();
      pending.complete([candidate('AA:01', BandDiscoverySource.bonded)]);
      await frames(tester);
      expect(skips, 1);
      expect(app.picked, isEmpty);
      expect(app.retries, 0);
      expect(find.text('Choose your WHOOP'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a discovery finishing after the screen closes never connects', (
    tester,
  ) async {
    final pending = Completer<List<BandDiscoveryCandidate>>();
    final app = _DiscoveryApp(pending: pending.future);
    await _mount(tester, app);
    await discover(tester);
    await tester.pumpWidget(const SizedBox());
    pending.complete([candidate('AA:01', BandDiscoverySource.bonded)]);
    await frames(tester);
    expect(app.picked, isEmpty);
    expect(app.retries, 0);
    expect(tester.takeException(), isNull);
  });

  for (final paused in [false, true]) {
    testWidgets(
      'a non-ready connection is never shown as Paired (HELLO pause=$paused)',
      (tester) async {
        final app = _DiscoveryApp(
          candidates: [candidate('AA:01', BandDiscoverySource.bonded)],
          ready: false,
          pauseAfterPair: paused,
        );
        await _mount(tester, app);
        await discover(tester);
        await tester.tap(find.byKey(const ValueKey('band-candidate-AA:01')));
        await tester.pumpAndSettle();
        expect(app.picked, ['AA:01']);
        expect(find.text('Paired'), findsNothing);
        expect(find.text('Pairing did not complete'), findsOneWidget);
        expect(find.textContaining('Pairing is retained.'), findsOneWidget);
        expect(find.textContaining('Forget the band'), findsNothing);
      },
    );
  }

  testWidgets('iOS AccessorySetup keeps its own system picker path', (
    tester,
  ) async {
    final app = _DiscoveryApp(systemPicker: true);
    await _mount(tester, app);
    await discover(tester);
    await tester.pumpAndSettle();
    expect(app.systemPicks, 1);
    expect(app.discoveries, 0);
    expect(app.picked, isEmpty);
    expect(app.retries, 0);
    expect(find.text('Choose your WHOOP'), findsNothing);
    expect(find.text('Paired'), findsOneWidget);
  });

  testWidgets(
    'Russian copy distinguishes saved/system candidates and starts off-wrist',
    (tester) async {
      final app = _DiscoveryApp(
        candidates: [candidate('AA:01', BandDiscoverySource.bonded)],
      );
      await _mount(tester, app, locale: const Locale('ru'));
      expect(find.textContaining('Снимите WHOOP с руки'), findsOneWidget);
      await discover(tester, ru: true);
      expect(find.text('Выберите свой WHOOP'), findsOneWidget);
      expect(find.textContaining('Сохранён в Android'), findsOneWidget);
      expect(
        find.textContaining('Сохранённый браслет может быть вне радиуса'),
        findsOneWidget,
      );
      expect(find.text('Choose your WHOOP'), findsNothing);
      expect(app.picked, isEmpty);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(app.retries, 0);
    },
  );

  testWidgets('long names and large text remain scrollable at a phone width', (
    tester,
  ) async {
    final app = _DiscoveryApp(
      candidates: [
        candidate(
          'AA:BB:CC:DD:EE:01',
          BandDiscoverySource.bonded,
          name: 'WHOOP ${'long name ' * 12}',
        ),
      ],
    );
    await _mount(tester, app, scale: 3.1);
    await discover(tester);
    expect(find.text('Choose your WHOOP'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.scrollUntilVisible(
      find.text('Cancel'),
      300,
      scrollable: find.byType(Scrollable).last,
      maxScrolls: 50,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.picked, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
