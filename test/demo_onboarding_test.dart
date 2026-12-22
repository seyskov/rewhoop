import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/app.dart' show resolveRoute;
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/onboarding/pairing.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  late AppState app;
  setUp(() async {
    await (await SharedPreferences.getInstance()).clear();
    app = AppState.forTesting()..initialized = true;
    addTearDown(app.dispose);
  });

  AppRoute route() => resolveRoute(
    app.route,
    pairingSkipped: OnboardingBypass.pairingSkipped,
    profileSeen: OnboardingBypass.profileSeen,
  );

  const success = ImportOutcome(source: 'Vendor CSV export', days: 42);

  test('demo reaches the dashboard without ever entering pairing', () async {
    final routes = <AppRoute>[];
    app.addListener(() => routes.add(route()));
    expect(await settleOnboardImport(app, success, demo: true), isFalse);
    expect(routes, isNot(contains(AppRoute.pairing)));
    expect(route(), AppRoute.shell);
    expect(app.isPaired, isFalse);
    expect(app.onboardChoice, 'imported');
  });

  test('a picked export with the same data still offers pairing', () async {
    await settleOnboardImport(app, success);
    expect(route(), AppRoute.pairing);
    expect(OnboardingBypass.profileSeen, isFalse);
  });

  test('failed or partial demo never silently skips setup', () async {
    const empty = ImportOutcome(source: 'Demo data', error: 'failed');
    const partial = ImportOutcome(
      source: 'Vendor CSV export',
      days: 41,
      rejectedRows: ['missing day'],
    );
    expect(await settleOnboardImport(app, empty, demo: true), isFalse);
    expect(await settleOnboardImport(app, partial, demo: true), isTrue);
    expect(route(), AppRoute.welcome);
    expect(OnboardingBypass.pairingSkipped, isFalse);
    expect(OnboardingBypass.profileSeen, isFalse);
  });
}
