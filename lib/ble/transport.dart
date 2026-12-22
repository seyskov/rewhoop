part of 'ble_engine.dart';

/// Discovery is a suggestion, never a GATT identity or a successful pairing.
enum BandDiscoverySource { advertisement, bonded, systemConnected }

class BandDiscoveryCandidate {
  final BluetoothDevice device;
  final BandDiscoverySource source;
  final String name;

  const BandDiscoveryCandidate({
    required this.device,
    required this.source,
    required this.name,
  });

  String get id => device.remoteId.str;
}

// All discovery shares the process-wide scan owner. Discovery itself never
// connects, creates/removes a bond, or writes to the band.
extension BleEngineTransport on BleEngine {
  // ── scan ─────────────────────────────────────────────────────────────────────
  /// Service-filtered on Apple; Android also considers name-only advertisements.
  /// Start ONE scan, stop early on a match, otherwise let the timeout stop it.
  /// NEVER rapid start/stop (Android throttles → SCANNING_TOO_FREQUENTLY).
  ///
  /// Serialised process-wide through [withScanLock]: the HR-sensor scan shares
  /// this one radio scanner, and the `isScanning == false` await below is
  /// satisfied by ITS `stopScan` too — an unserialised scan silently ends
  /// having seen nothing and reports "No band found".
  Future<BluetoothDevice?> scan({
    Duration timeout = const Duration(seconds: 12),
  }) => withScanLock(() async {
    final found = await _scanLocked(timeout);
    return found.isEmpty ? null : found.first.device;
  });

  /// Interactive pairing uses all candidates and asks the user which to use.
  /// Android keeps WHOOPs in its bond/system cache even while they are not
  /// advertising. A cached device is not evidence that it is nearby or free.
  Future<List<BandDiscoveryCandidate>> discoverBands({
    Duration timeout = const Duration(seconds: 12),
  }) => withScanLock(() async {
    final found = await _scanLocked(timeout, stopAfterFirst: false);
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return found;
    }
    final byId = {for (final candidate in found) candidate.id: candidate};
    for (final source in [
      BandDiscoverySource.systemConnected,
      BandDiscoverySource.bonded,
    ]) {
      try {
        final devices =
            await (source == BandDiscoverySource.bonded
                    ? FlutterBluePlus.bondedDevices
                    : FlutterBluePlus.systemDevices(whoopScanServiceUuids()))
                .timeout(const Duration(seconds: 2));
        for (final device in devices) {
          final name = device.platformName;
          // Android's systemDevices ignores the service filter. A name is
          // only a candidate hint; the connect path still validates GATT.
          if (!advertisementLooksLikeWhoop(
            platformName: name,
            serviceUuids: const [],
          )) {
            continue;
          }
          byId.putIfAbsent(
            device.remoteId.str,
            () => BandDiscoveryCandidate(
              device: device,
              source: source,
              name: name,
            ),
          );
        }
      } catch (e) {
        final blocker = classifyBleBlocker(error: e);
        if (blocker != null && blocker != BleBlocker.unsupported) {
          _noteBlocker(blocker);
          throw BleUnavailableException(blocker);
        }
        // Do not log exception text: native errors can contain device IDs.
        _log('[BLE discovery] ${source.name} lookup unavailable.');
      }
    }
    return List.unmodifiable(byId.values);
  });

  Future<List<BandDiscoveryCandidate>> _scanLocked(
    Duration timeout, {
    bool stopAfterFirst = true,
  }) async {
    // A phone-level blocker is NOT "nothing answered". Returning null for a
    // revoked Bluetooth permission classified it as `notFound` upstream, which
    // told the user to walk closer to a band that was never the problem — the
    // one fix that cannot work. Check the adapter BEFORE scanning and throw,
    // so the reason reaches the caller instead of being flattened into a null.
    final pre = await _detectBlocker();
    if (pre != null) {
      _noteBlocker(pre);
      _setPhase(BleConnState.idle);
      throw BleUnavailableException(pre);
    }
    if (FlutterBluePlus.isScanningNow) {
      await FlutterBluePlus.stopScan();
    }
    _setPhase(BleConnState.scanning);
    // Advertise-filter on every FRAMED band's service UUID plus the 16-bit
    // WHOOP member UUID fallback. This is an OS-LEVEL filter: a device whose
    // service is not in this list is invisible to the callback below, so the
    // registry — not a literal here — is what decides which bands can be seen
    // at all. The actual band is pinned later at discovery.
    //
    // [kFramedBands], not the whole registry: this is the "find my band" scan,
    // and a notify-only sensor that matched here would be handed to
    // `_doConnect`, which would then talk WHOOP at it.
    //
    // The 16-bit member UUID (kWhoopMemberUuid16) is a WHOOP-only fallback for
    // a 128-bit vendor UUID hidden in the scan-response overflow area — see
    // [whoopScanServiceUuids] / [advertisementLooksLikeWhoop]'s doc comment.
    final wanted = [
      for (final e in kFramedBands) Guid(e.service),
      Guid(kWhoopMemberUuid16),
    ];
    // ACCEPTANCE stays broad (#255) — the match below. The GENERATION HINT is
    // narrower: only an advertised 128-bit service names a generation
    // ([ScanAcceptPolicy]); a name-only or 16-bit-only match records no hint,
    // and the connect path then probes the official gen5 order first and lets
    // GATT discovery pin the truth.
    final found = <String, BandDiscoveryCandidate>{};
    Object? streamError;
    final sub = FlutterBluePlus.onScanResults.listen(
      (results) {
        for (final r in results) {
          final name = r.advertisementData.advName.isNotEmpty
              ? r.advertisementData.advName
              : r.device.platformName;
          final advNames = r.advertisementData.serviceUuids.map(
            (g) => g.str.toLowerCase(),
          );
          // A per-entry name matcher (`BandEntry.nameMatcher`) is the registry
          // sweep replacing the old single `name.contains('whoop')` literal —
          // WHOOP 4 supplies one because it sometimes advertises its name but
          // not a matchable service UUID; WHOOP 5's `fd4b` member UUID needs no
          // such fallback, so it supplies none.
          if ((!stopAfterFirst || found.isEmpty) &&
              (kFramedBands.any(
                    (e) => e.nameMatcher?.call(name.toLowerCase()) ?? false,
                  ) ||
                  advNames.any(
                    (s) =>
                        s == kWhoopMemberUuid16 ||
                        s.startsWith('0000fd4b') ||
                        kFramedBands.any((e) => s.startsWith(e.servicePrefix)),
                  ))) {
            found[r.device.remoteId.str] = BandDiscoveryCandidate(
              device: r.device,
              source: BandDiscoverySource.advertisement,
              name: name,
            );
            final adv = ScanAcceptPolicy.accepts(
              r.advertisementData.serviceUuids.map((g) => g.str),
            );
            if (adv != null) {
              _advertisedGeneration[r.device.remoteId.str] = adv;
            }
            if (stopAfterFirst) {
              unawaited(
                FlutterBluePlus.stopScan().catchError(
                  (Object _) => _log('stopScan after match failed.'),
                ),
              );
            }
          }
        }
      },
      onError: (Object error) {
        streamError = error;
      },
    );
    try {
      // Android needs an unfiltered radio scan so the existing name fallback
      // can actually see name-only advertisements. Filter locally below.
      // Apple keeps its required service filter (including overflow UUIDs).
      final android =
          !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
      await FlutterBluePlus.startScan(
        withServices: android ? const [] : wanted,
        timeout: timeout,
      );
      await FlutterBluePlus.isScanning.where((on) => on == false).first;
      // FBP emits scan errors and the stopped event on separate async streams.
      // Deliver queued errors before deciding that an empty scan succeeded.
      await Future<void>.delayed(Duration.zero);
      if (streamError != null) throw streamError!;
    } catch (e) {
      // Android reports a missing runtime permission by throwing here rather
      // than through the adapter state, so the pre-check above cannot catch it.
      final blocker = classifyBleBlocker(error: e);
      if (blocker != null) {
        _noteBlocker(blocker);
        _setPhase(BleConnState.idle);
        throw BleUnavailableException(blocker);
      }
      _setPhase(BleConnState.idle);
      // A scanner failure is not evidence that the band is out of range.
      rethrow;
    } finally {
      await sub.cancel();
      _setPhase(BleConnState.idle);
    }
    if (found.isEmpty) {
      _setPhase(BleConnState.idle);
      // The remedy in this line is still WHOOP-specific ("the official app").
      // Per-band copy needs the per-entry discovery/label of D9; the registry
      // does not make it fixable on its own.
      _log('No band found (force-quit the official app; band must be free).');
    } else {
      _clearBlocker();
    }
    return List.unmodifiable(found.values);
  }
}
