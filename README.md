# ReWhoop

ReWhoop is an independent Flutter app for wearable data, based on
[OpenStrap Edge](https://github.com/OpenStrap/edge). It displays sleep, recovery,
strain, activity and health trends. The app stores its data on the device.
ReWhoop is unaffiliated with WHOOP, Inc.

## Dashboard

<p>
  <img src="docs/screens/dashboard-en.png" alt="English dashboard with sleep, recovery and strain rings" width="300">
  <img src="docs/screens/dashboard-ru.png" alt="Главный экран на русском языке" width="300">
</p>

The previews use synthetic test values. The sleep percentage compares recorded
duration with calculated sleep need. Without a reliable target the dial shows
duration alone. The overnight stress card requires a measured score for that
night. Tap the center button to open Coach or set it up.

## Try it on an Android emulator

Use Flutter 3.41.6, JDK 17 and Android SDK 36. Start an ARM64 Android emulator.
From the root of this checkout run

```sh
flutter pub get
flutter gen-l10n
flutter build apk --debug --target-platform android-arm64 \
  --dart-define=REWHOOP_DEMO=true --android-project-arg=rewhoopDemo=true
adb -e install -r build/app/outputs/flutter-apk/app-debug.apk
adb -e shell am start -W -n app.seyskov.whooplab.demo/wtf.openstrap.openstrap_edge.MainActivity
```

Choose **Загрузить демо-данные** (Load demo data) on the welcome screen. The demo generates 42 days
of synthetic data on the device and opens the dashboard without Bluetooth or
profile setup. It uses a separate Android package and needs
no band, Firebase configuration, account or release signing key. Keep both demo
flags together. For a regular build without demo data, omit both flags.

## Development

- Flutter entry point in [lib/main.dart](lib/main.dart)
- Main screens and navigation in [lib/ui2](lib/ui2)
- [Band pairing](docs/WHOOP_PAIRING.md) and [sync diagnostics](docs/SYNC_DIAGNOSTICS.md)
- [Optional history import](docs/WHOOP_IMPORT.md) and [OAuth broker](docs/WHOOP_OAUTH_BROKER.md)
- [Optional AI providers](docs/AI_PROVIDERS.md)

Run `flutter analyze` and `flutter test` before contributing. Keep personal
exports, credentials, signing files and local build outputs out of Git.

## Attribution

The source builds on [OpenStrap Edge at 801238b](https://github.com/OpenStrap/edge/tree/801238b).
Changes include independent app identifiers, ReWhoop branding, import tools,
a dashboard and a synthetic demo. See [LICENSE](LICENSE), [NOTICE](NOTICE),
[third-party credits](NOTICE.md) and [trademarks](TRADEMARKS.md).
