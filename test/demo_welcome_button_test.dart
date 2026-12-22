// The demo button exists only when the demo build wires it up, and steps
// stays beside the import report so a repeat load can be checked.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';

void main() {
  testWidgets('regular build: no demo button', (tester) async {
    await tester.pumpWidget(
        MaterialApp(home: WelcomeView(onNew: () {}, onImport: () {})));
    expect(find.text('Загрузить демо-данные'), findsNothing);
  });

  testWidgets('demo build: the button loads demo data', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
        home: WelcomeView(onNew: () {}, onImport: () {}, onDemo: () => taps++)));
    await tester.tap(find.text('Загрузить демо-данные'));
    expect(taps, 1);
  });

  testWidgets('demo build: still there beside the report, for a repeat load',
      (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
        home: WelcomeView(
      onNew: () {},
      onImport: () {},
      onDemo: () => taps++,
      onContinue: () {},
      outcome: const ImportOutcome(source: 'Vendor CSV export', days: 42),
    )));
    await tester.tap(find.text('Загрузить демо-данные'));
    expect(taps, 1);
  });

  testWidgets('demo build: no second tap while an import runs', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
        home: WelcomeView(
            onNew: () {}, onImport: () {}, onDemo: () => taps++, busy: true)));
    await tester.tap(find.text('Загрузить демо-данные'), warnIfMissed: false);
    expect(taps, 0);
  });
}
