import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _night = HomeData(
  sleepMin: Metric(value: 432, confidence: 1),
  sleepNeedMin: Metric(value: 480, confidence: 1),
  readiness: Metric(value: 78, confidence: 1),
  strain: Metric(value: 12.5, confidence: 1),
);

void main() {
  testWidgets(
    'a percentage uses actual sleep need and the original duration remains visible',
    (t) async {
      final opened = <HomeRingKind>[];
      Future<void> pump(HomeData data) => t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: RingTrio(d: data, onOpen: opened.add),
          ),
        ),
      );
      await pump(_night);
      expect(find.text('90'), findsOneWidget);
      expect(find.text('7h 12m'), findsOneWidget);
      expect(find.text('%'), findsNWidgets(2));
      for (final value in ['90', '78', '12.5']) {
        await t.tap(find.text(value));
        await t.pumpAndSettle();
      }
      expect(opened, [
        HomeRingKind.sleep,
        HomeRingKind.recovery,
        HomeRingKind.strain,
      ]);
      await pump(const HomeData(sleepMin: Metric(value: 432, confidence: 1)));
      expect(find.text('%'), findsNothing);
      expect(find.text('7h 12m'), findsOneWidget);
      expect(find.text('No target yet'), findsOneWidget);
      await pump(const HomeData(
        sleepMin: Metric(value: 432, confidence: 1),
        sleepNeedMin: Metric(value: 480, confidence: 0),
      ));
      expect(find.text('%'), findsNothing);
    },
  );

  testWidgets(
    'the Coach shortcut leaves all four tabs accessible on narrow displays',
    (t) async {
      await t.binding.setSurfaceSize(const Size(320, 740));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final semantics = t.ensureSemantics();
      final visits = <ShellDomain>[];
      for (final scale in [1.0, 2.0]) {
        await t.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: MediaQuery(
              data: MediaQueryData(
                size: const Size(320, 740),
                textScaler: TextScaler.linear(scale),
              ),
              child: AppShell(
                centerAction: Builder(builder: coachShortcut),
                onSelect: visits.add,
                builder: (_, d) =>
                    const SingleChildScrollView(child: RingTrio(d: _night)),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        for (final tab in ['Сон', 'Активность', 'Здоровье', 'Сегодня']) {
          await t.tap(find.bySemanticsLabel(RegExp('^$tab')).last);
          await t.pumpAndSettle();
        }
        expect(visits.last, ShellDomain.today);
      }
      semantics.dispose();
      expect(visits, [
        ...ShellDomain.values.skip(1),
        ShellDomain.today,
        ...ShellDomain.values.skip(1),
        ShellDomain.today,
      ]);
    },
  );
}
