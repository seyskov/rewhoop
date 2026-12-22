// The tab bar speaks the user's language, visibly and to a screen reader.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester tester, Locale locale) => tester.pumpWidget(
  MaterialApp(
    theme: buildTheme(Brightness.light),
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: AppShell(builder: (c, d) => const SizedBox.shrink()),
  ),
);

void main() {
  testWidgets('large Russian text keeps all tabs named and reachable', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final semantics = tester.ensureSemantics();
    ShellDomain? selected;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        locale: const Locale('ru'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: AppShell(
          onSelect: (domain) => selected = domain,
          builder: (c, d) => const SizedBox.shrink(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final label in ['Сегодня', 'Сон', 'Активность', 'Здоровье']) {
      expect(find.bySemanticsLabel(RegExp('^$label')), findsWidgets);
    }
    await tester.tap(find.bySemanticsLabel(RegExp('^Активность')).first);
    await tester.pumpAndSettle();
    expect(selected, ShellDomain.activity);
    expect(find.text('Активность'), findsOneWidget);
    expect(find.text('Сегодня'), findsNothing);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('a German user gets a German tab bar', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, const Locale('de'));
    await tester.pumpAndSettle();
    for (final de in ['Heute', 'Schlaf', 'Aktivität', 'Gesundheit']) {
      expect(find.text(de), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('^${RegExp.escape(de)}')),
        findsWidgets,
      );
    }
    expect(find.text('Today'), findsNothing);
    expect(find.text('Activity'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('Today|Activity')), findsNothing);
    semantics.dispose();
  });

  testWidgets('no two tabs share a label in any locale', (tester) async {
    for (final locale in AppLocalizations.supportedLocales) {
      await _pump(tester, locale);
      await tester.pumpAndSettle();
      final c = tester.element(find.byType(AppShell));
      final labels = ShellDomain.values.map((d) => d.title(c)).toList();
      expect(
        labels.toSet().length,
        ShellDomain.values.length,
        reason: '$locale: $labels',
      );
    }
  });
}
