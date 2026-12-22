import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('explicit sync clears the handshake pause without requiring re-pairing', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.device.helloRetryPaused = true;
    app.device.autoReconnectPaused = true;
    await app.syncNow();
    expect(app.engine.helloRetryPaused, isFalse);
    expect(app.device.autoReconnectPaused, isFalse);
    expect(app.paired, isNull, reason: 'manual retry does not invent a device');
  });

  test('automatic session entry preserves the handshake pause', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.device.helloRetryPaused = true;
    app.device.autoReconnectPaused = true;
    await app.openSession();
    expect(app.engine.helloRetryPaused, isTrue);
    expect(app.device.autoReconnectPaused, isTrue);
  });
}
