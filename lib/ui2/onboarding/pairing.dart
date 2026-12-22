// Pairing.
//
// The failure states are the screen. A hardware app that says "Couldn't pair"
// and offers a Retry button has told the user nothing and given them nowhere
// to go — the audit found exactly that here: a refused bond and a dismissed
// picker fell through to the same dead end. They are different problems with
// different fixes, and neither of them is the user's fault.
//
// There is also always a way out. Someone whose band is flat, or who is
// installing this before the hardware arrives, must be able to reach the app.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../ble/band_status_l10n.dart' show localizedBandStatus;
import '../../ble/ble_engine.dart'
    show BandDiscoveryCandidate, BandDiscoverySource;
import '../../ble/ble_state.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../ui2.dart';

/// Onboarding steps the user deliberately walked past.
///
/// [AppState.route] is derived purely from device + profile state, so a user
/// who skips pairing (band flat, hardware not arrived) or who leaves an
/// optional profile field blank would be bounced back to the same step
/// forever. The bypass is the user's answer to that, and it is theirs to
/// give — so it is recorded here rather than by weakening the conditions
/// AppState uses for everything else.
class OnboardingBypass {
  OnboardingBypass._();

  static const kPairing = 'onboard.skipped_pairing';
  static const kProfile = 'onboard.saw_profile_setup';

  /// Bumped on every skip so the gate — which selects on the AppState route,
  /// not on SharedPreferences — rebuilds.
  static final revision = ValueNotifier<int>(0);

  static bool get pairingSkipped => Prefs.getBool(kPairing, false);
  static bool get profileSeen => Prefs.getBool(kProfile, false);

  static void mark(String key) {
    Prefs.setBool(key, true);
    revision.value++;
  }

  // No `clear`. Un-skipping cannot walk the gate back to pairing: the shell
  // latches `onboarded` on its first frame and the gate sends pairing/profile
  // straight to the shell from then on. "Pair a band" pushes `RePair` instead
  // — see `profile/devices.dart`.
}

enum PairPhase {
  /// Nothing tried yet.
  idle,
  scanning,

  /// The phone's own Bluetooth stack refused us — permission, radio off, or no
  /// BLE at all. Nothing about the band is known yet, and every band-side
  /// instruction ("wake it, hold it close") is a wasted walk around the house.
  bluetoothBlocked,

  /// The scan completed and found nothing in range.
  notFound,

  /// The link came up but the band refused to bond. Distinct because the fix
  /// is in the phone's own Bluetooth settings, not in this app.
  bondRefused,

  /// The system picker was dismissed. Not an error — do not shout.
  cancelled,

  /// Anything else, with the real message attached.
  failed,
  paired,
}

/// The phone-side blocker behind a thrown pairing error, or null when the
/// failure is genuinely about the band.
///
/// [BleUnavailableException] is checked before the string matcher because it
/// carries the verdict already: its `adapterOff` case does not contain any of
/// the phrases the matcher looks for, so classifying it by text alone would
/// silently demote a radio-off to a band fault.
BleBlocker? pairBlocker(Object error) => error is BleUnavailableException
    ? error.blocker
    : classifyBleBlocker(error: error);

/// Classify a thrown pairing error. Pure — this is the whole reason the
/// distinct states exist rather than one "Couldn't pair".
PairPhase classifyPairError(Object error, {int bondRefusals = 0}) {
  // First, because this is the one failure that is not about the band at all.
  // It used to fall through to `failed` (or, via a null scan, to "No band in
  // range"), which sends someone who revoked a permission looking for hardware.
  if (pairBlocker(error) != null) return PairPhase.bluetoothBlocked;
  final s = error.toString().toLowerCase();
  if (s.contains('cancel') || s.contains('dismiss')) return PairPhase.cancelled;
  if (bondRefusals > 0 || s.contains('bond') || s.contains('encrypt')) {
    return PairPhase.bondRefused;
  }
  return PairPhase.failed;
}

class PairingScreen extends StatefulWidget {
  /// Walk past pairing and open the app anyway. Supplied by the router.
  final VoidCallback? onSkip;

  const PairingScreen({super.key, this.onSkip});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  PairPhase _phase = PairPhase.idle;
  String _detail = '';
  BleBlocker? _blocker;
  String? _failureBody;
  int _attempt = 0;
  bool _running = false;

  Future<void> _pair() async {
    if (_running) return;
    _running = true;
    final attempt = ++_attempt;
    final app = context.read<AppState>();
    setState(() {
      _phase = PairPhase.scanning;
      _detail = '';
      _blocker = null;
      _failureBody = null;
    });
    try {
      final systemPicker = await app.accessorySetupSupported();
      if (!mounted || attempt != _attempt) return;
      if (systemPicker) {
        await app.pairViaAccessorySetup();
      } else {
        final candidates = await app.discoverBands();
        if (!mounted || attempt != _attempt) return;
        if (candidates.isEmpty) {
          setState(() => _phase = PairPhase.notFound);
          return;
        }
        // A saved Android bond is only a candidate. Even a single result must
        // be chosen explicitly before pairWith starts a connection.
        final picked = await showModalBottomSheet<BandDiscoveryCandidate>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          backgroundColor: P.of(context).bg,
          builder: (_) => _BandDiscoveryPicker(candidates: candidates),
        );
        if (!mounted || attempt != _attempt) return;
        if (picked == null) {
          setState(() => _phase = PairPhase.cancelled);
          return;
        }
        app.retryHelloConnection();
        await app.pairWith(picked.device);
      }
      if (!mounted || attempt != _attempt) return;
      if (app.engine.helloRetryPaused || !app.isConnected) {
        setState(() {
          _phase = PairPhase.failed;
          _failureBody = PairingCopy.of(context).connectionNotReady;
        });
        return;
      }
      setState(() => _phase = PairPhase.paired);
      // Pushed from the device picker, nothing under this route reacts to
      // `isPaired` — the onboarding gate swaps `home` beneath it — and the
      // only button on "Paired" re-runs the scan. Close it, unless something
      // (RePair) already has.
      final route = ModalRoute.of(context);
      if (route != null && route.isCurrent && !route.isFirst) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _blocker = pairBlocker(e);
        _phase = classifyPairError(e, bondRefusals: app.device.bondRefusals);
        _detail = '$e';
      });
    } finally {
      _running = false;
    }
  }

  @override
  Widget build(BuildContext c) => PairingView(
        phase: _phase,
        detail: _detail,
        blocker: _blocker,
    failureBody: _failureBody,
        onPair: _pair,
    onSkip: widget.onSkip == null
        ? null
        : () {
            _attempt++;
            widget.onSkip!();
          },
      );
}

/// Private pairing copy until these additions enter the shared ARB catalog.
/// Brand/family names are shared with the category picker; real GATT labels
/// remain the registry's generation-specific values.
class PairingCopy {
  const PairingCopy._(this.ru);
  factory PairingCopy.of(BuildContext context) => PairingCopy.forLanguage(
    Localizations.maybeLocaleOf(context)?.languageCode,
  );
  factory PairingCopy.forLanguage(String? language) =>
      PairingCopy._(language?.toLowerCase().startsWith('ru') ?? false);
  final bool ru;
  static const familyLabel = 'WHOOP 4 / 5 / MG';
  String get familyBlurb => ru
      ? 'Браслеты WHOOP 4, WHOOP 5 и WHOOP MG.'
      : 'WHOOP 4, WHOOP 5 and WHOOP MG bands.';
  String get chooseTitle => ru ? 'Выберите свой WHOOP' : 'Choose your WHOOP';
  String get chooseBody => ru
      ? 'Подключение начнётся только после выбора браслета.'
      : 'A connection starts only after you choose a band.';
  String get savedNotice => ru
      ? 'Сохранённый браслет может быть вне радиуса действия. Запись Android '
            'не подтверждает, что он сейчас рядом.'
      : 'A saved band may be out of range. An Android record does not confirm '
            'that it is nearby now.';
  String get otherAppNotice => ru
      ? 'Перед подключением закройте официальное приложение WHOOP.'
      : 'Close the official WHOOP app before connecting.';
  String get unnamed => ru ? 'WHOOP без названия' : 'Unnamed WHOOP';
  String get cancel => ru ? 'Отмена' : 'Cancel';
  String source(BandDiscoverySource source) => switch (source) {
    BandDiscoverySource.advertisement =>
      ru ? 'Найден при поиске' : 'Found by scan',
    BandDiscoverySource.bonded =>
      ru ? 'Сохранён в Android' : 'Saved in Android',
    BandDiscoverySource.systemConnected =>
      ru ? 'Подключён в системе' : 'Connected to the system',
  };
  String get prepare => ru
      ? 'Снимите WHOOP с руки и дождитесь, пока погаснут зелёные индикаторы. '
            'Держите браслет за боковые стороны и непрерывно, уверенно '
            'постукивайте двумя пальцами по верхней части, пока не начнёт '
            'мигать синий индикатор. Затем начните поиск.'
      : 'Take WHOOP off your wrist and wait for the green lights to turn off. '
            'Hold it by the sides and tap the top firmly and continuously '
            'with two fingers until the blue light flashes. Then start searching.';
  String get scanning => ru
      ? 'Ищем браслеты. Сохранённые в Android устройства тоже появятся в списке; '
            'вы сами выберете нужный WHOOP.'
      : 'Looking for bands. Devices saved in Android can also appear; '
            'you will choose which WHOOP to connect.';
  String get notFound => ru
      ? 'Поиск не обнаружил WHOOP. Включите режим сопряжения и закройте '
            'официальное приложение WHOOP, затем повторите поиск.'
      : 'No WHOOP was discovered. Enable pairing mode and close the official '
            'WHOOP app, then search again.';
  String get cancelledBody => ru
      ? 'Выбор браслета отменён. Можно открыть список ещё раз.'
      : 'Band selection was cancelled. You can open the picker again.';
  String get pairingModeTitle =>
      ru ? 'Режим сопряжения WHOOP' : 'WHOOP pairing mode';
  String get connectionNotReady => ru
      ? 'Браслет не ответил на установление связи. Сопряжение сохранено. '
            'Закройте официальное приложение WHOOP и повторите попытку.'
      : 'The band did not respond during connection setup. Pairing is retained. '
            'Close the official WHOOP app and try again.';
}

class _BandDiscoveryPicker extends StatelessWidget {
  const _BandDiscoveryPicker({required this.candidates});
  final List<BandDiscoveryCandidate> candidates;

  @override
  Widget build(BuildContext context) {
    final copy = PairingCopy.of(context);
    final p = P.of(context);
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(S.x4),
          children: [
            Text(copy.chooseTitle, style: F.t2.copyWith(color: p.ink)),
            const SizedBox(height: S.x3),
            Text(copy.chooseBody, style: F.body.copyWith(color: p.ink2)),
            if (candidates.any(
              (c) => c.source != BandDiscoverySource.advertisement,
            )) ...[
              const SizedBox(height: S.x3),
              Text(copy.savedNotice, style: F.body.copyWith(color: p.ink2)),
            ],
            const SizedBox(height: S.x3),
            Text(copy.otherAppNotice, style: F.cap.copyWith(color: p.ink3)),
            const SizedBox(height: S.x4),
            for (final candidate in candidates)
              ListTile(
                key: ValueKey('band-candidate-${candidate.id}'),
                contentPadding: const EdgeInsets.symmetric(vertical: S.x2),
                title: Text(
                  candidate.name.trim().isEmpty ? copy.unnamed : candidate.name,
                  style: F.body.copyWith(color: p.ink),
                ),
                subtitle: Text(
                  '${copy.source(candidate.source)}\nID: ${candidate.id}',
                  style: F.cap.copyWith(color: p.ink2),
                ),
                trailing: Icon(LucideIcons.chevronRight, color: p.ink3),
                onTap: () => Navigator.of(context).pop(candidate),
              ),
            const SizedBox(height: S.x3),
            BigButton(
              copy.cancel,
              color: C.blue,
              soft: true,
              onTap: () => Navigator.of(context).pop(),
            ),
          ],
        ),
      ),
    );
  }
}

class PairingView extends StatelessWidget {
  final PairPhase phase;
  final String detail;
  final VoidCallback onPair;
  final VoidCallback? onSkip;
  final String? failureBody;

  /// Which phone-side blocker, when [phase] is `bluetoothBlocked`.
  final BleBlocker? blocker;

  const PairingView({
    super.key,
    required this.phase,
    required this.onPair,
    this.detail = '',
    this.blocker,
    this.onSkip,
    this.failureBody,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final busy = phase == PairPhase.scanning;
    // The copy for this one lives in the BLE layer, so this screen and the
    // Devices screen cannot drift into two different accounts of one state.
    final blocked = phase == PairPhase.bluetoothBlocked
        ? localizedBandStatus(
            c,
            bandStatusFor(connection: 'disconnected', blocker: blocker),
          )
        : null;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(S.x4, S.x8, S.x4, S.x8),
          children: [
            Icon(
                blocked == null
                    ? LucideIcons.bluetooth
                    : LucideIcons.bluetoothOff,
                size: 36,
              color: p.on(C.blue),
            ),
            const SizedBox(height: S.x5),
            Text(_title(c, phase, blocker), style: F.t1.copyWith(color: p.ink)),
            const SizedBox(height: S.x3),
            Text(
              phase == PairPhase.failed && failureBody != null
                  ? failureBody!
                  : _body(c, phase, blocker),
              style: F.body.copyWith(color: p.ink2),
            ),
            if (blocked?.fix != null) ...[
              const SizedBox(height: S.x3),
              Text(
                blocked!.fix!,
                  style: F.body.copyWith(
                  color: p.on(C.blue),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            if (busy) ...[
              const SizedBox(height: S.x8),
              Center(child: CircularProgressIndicator(color: p.on(C.blue))),
            ],
            if (failureBody == null) ..._advice(c, phase, detail),
            const SizedBox(height: S.x8),
            BigButton(
              _cta(c, phase),
                icon: LucideIcons.radio,
                color: C.blue,
              onTap: busy ? null : onPair,
            ),
            if (onSkip != null && phase != PairPhase.paired) ...[
              const SizedBox(height: S.x3),
              // Never disabled, not even mid-scan: waiting out a scan you
              // already know will fail is exactly the trap this exists for.
              BigButton(
                AppLocalizations.of(c)?.pairingSkipForNow ?? 'Skip for now',
                color: C.blue,
                soft: true,
                onTap: onSkip,
              ),
              const SizedBox(height: S.x2),
              Text(
                AppLocalizations.of(c)?.pairingSkipNote ??
                    'The app opens without a band. Nothing is measured until one '
                        'is paired.',
                style: F.cap.copyWith(color: p.ink3),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String _title(BuildContext c, PairPhase phase, [BleBlocker? blocker]) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.bluetoothBlocked => localizedBandStatus(
        c,
        bandStatusFor(connection: 'disconnected', blocker: blocker),
      ).title,
      PairPhase.idle =>
        l?.pairingIdleTitle ?? 'Wake the band and hold it close',
      PairPhase.scanning => l?.pairingScanningTitle ?? 'Looking for your band',
      PairPhase.notFound => l?.pairingNotFoundTitle ?? 'No band in range',
      PairPhase.bondRefused =>
        l?.pairingBondRefusedTitle ?? 'The band refused the pairing',
      PairPhase.cancelled =>
        l?.pairingCancelledTitle ?? 'Pairing was cancelled',
      PairPhase.failed => l?.pairingFailedTitle ?? 'Pairing did not complete',
      PairPhase.paired => l?.pairingPairedTitle ?? 'Paired',
    };
  }

  static String _body(BuildContext c, PairPhase phase, [BleBlocker? blocker]) {
    final l = AppLocalizations.of(c);
    final copy = PairingCopy.of(c);
    return switch (phase) {
      PairPhase.bluetoothBlocked => localizedBandStatus(
        c,
        bandStatusFor(connection: 'disconnected', blocker: blocker),
      ).reason,
      PairPhase.idle => copy.prepare,
      PairPhase.scanning => copy.scanning,
      PairPhase.notFound => copy.notFound,
      PairPhase.bondRefused =>
        l?.pairingBondRefusedBody ??
          'The band connected but refused the encryption key. That usually means an old pairing record on this phone, not a fault in the band.',
      PairPhase.cancelled => copy.cancelledBody,
      PairPhase.failed =>
        l?.pairingFailedBody ??
          'The band was reachable but the session did not finish.',
      PairPhase.paired => l?.pairingPairedBody ?? 'Setting up the first sync.',
    };
  }

  static String _cta(BuildContext c, PairPhase phase) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.idle => l?.pairingFindMyBand ?? 'Find my band',
      PairPhase.scanning => l?.pairingSearching ?? 'Searching…',
      PairPhase.cancelled =>
        l?.pairingOpenPickerAgain ?? 'Open the picker again',
      PairPhase.paired => l?.actionContinue ?? 'Continue',
      _ => l?.pairingTryAgain ?? 'Try again',
    };
  }

  /// The fix, spelled out, for the states that have one.
  List<Widget> _advice(BuildContext c, PairPhase phase, String detail) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.notFound => [
          const SizedBox(height: S.x6),
          StatusCard(
          PairingCopy.of(c).pairingModeTitle,
          PairingCopy.of(c).prepare,
          fix: PairingCopy.of(c).otherAppNotice,
            icon: LucideIcons.searchX,
          ),
        ],
      PairPhase.bondRefused => [
          const SizedBox(height: S.x6),
          StatusCard(
            l?.pairingBondRefusedAdviceTitle ??
                'Forget the band in Bluetooth settings first',
            l?.pairingBondRefusedAdviceBody ??
                'In the phone’s Bluetooth settings, forget the band, then scan again here. Only the system can clear the old pairing record.',
            // Advice, not a link: there is no public way to open the
            // Bluetooth pane on iOS, and a blue "Open Bluetooth settings" with
            // nothing behind it was a dead tap on the screen meant to unstick.
          fix:
              l?.pairingBondRefusedAdviceFix ??
                'Then come back and tap Try again',
            icon: LucideIcons.unlink,
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            _Detail(detail),
          ],
        ],
      PairPhase.failed => [
          const SizedBox(height: S.x6),
          StatusCard(
            l?.pairingFailedAdviceTitle ??
                'The band was found but the session did not finish',
            l?.pairingFailedAdviceBody ??
                'Scanning again from a metre away normally works.',
            icon: LucideIcons.triangleAlert,
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            _Detail(detail),
          ],
        ],
      _ => const [],
    };
  }
}

/// The raw error, kept but demoted. It is useless to most people and the only
/// thing that helps in a bug report.
class _Detail extends StatelessWidget {
  final String text;
  const _Detail(this.text);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Surface(
      elevation: 0,
      color: p.card2,
      child: Text(text, style: F.cap.copyWith(color: p.ink3)),
    );
  }
}
