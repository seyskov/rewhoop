import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart'
    as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/ble/ble_state.dart';

base class _DiscoveryPlatform extends p.FlutterBluePlusPlatform {
  final ads = StreamController<p.BmScanResponse>.broadcast();
  final adapter = StreamController<p.BmBluetoothAdapterState>.broadcast();
  List<p.BmBluetoothDevice> bonded = [], system = [];
  List<p.BmScanAdvertisement> advertisements = [];
  Object? scanError, bondedError, systemError;
  bool scanStreamFails = false;
  final scans = <p.BmScanSettings>[];
  int bondedReads = 0, systemReads = 0, connects = 0, bondWrites = 0;
  p.BmAdapterStateEnum adapterState = p.BmAdapterStateEnum.on;

  void reset() {
    bonded = [];
    system = [];
    advertisements = [];
    scanError = bondedError = systemError = null;
    scanStreamFails = false;
    scans.clear();
    bondedReads = systemReads = connects = bondWrites = 0;
    adapterState = p.BmAdapterStateEnum.on;
    adapter.add(p.BmBluetoothAdapterState(adapterState: adapterState));
  }

  @override
  Stream<p.BmScanResponse> get onScanResponse => ads.stream;
  @override
  Stream<p.BmBluetoothAdapterState> get onAdapterStateChanged => adapter.stream;
  @override
  Future<p.BmBluetoothAdapterState> getAdapterState(
    p.BmBluetoothAdapterStateRequest request,
  ) async => p.BmBluetoothAdapterState(adapterState: adapterState);
  @override
  Future<bool> startScan(p.BmScanSettings request) async {
    scans.add(request);
    if (scanError != null) throw scanError!;
    Timer(const Duration(milliseconds: 2), () {
      ads.add(
        p.BmScanResponse(
          advertisements: advertisements,
          success: !scanStreamFails,
          errorCode: scanStreamFails ? 6 : 0,
          errorString: scanStreamFails ? 'SCANNING_TOO_FREQUENTLY' : '',
        ),
      );
    });
    return true;
  }

  @override
  Future<bool> stopScan(p.BmStopScanRequest request) async => true;
  @override
  Future<p.BmDevicesList> getBondedDevices(
    p.BmBondedDevicesRequest request,
  ) async {
    bondedReads++;
    if (bondedError != null) throw bondedError!;
    return p.BmDevicesList(devices: bonded);
  }

  @override
  Future<p.BmDevicesList> getSystemDevices(
    p.BmSystemDevicesRequest request,
  ) async {
    systemReads++;
    if (systemError != null) throw systemError!;
    return p.BmDevicesList(devices: system);
  }

  @override
  Future<bool> connect(p.BmConnectRequest request) async {
    connects++;
    return true;
  }

  @override
  Future<bool> createBond(p.BmCreateBondRequest request) async {
    bondWrites++;
    return true;
  }

  @override
  Future<bool> removeBond(p.BmRemoveBondRequest request) async {
    bondWrites++;
    return true;
  }
}

p.BmBluetoothDevice _known(String id, String name) =>
    p.BmBluetoothDevice(remoteId: p.DeviceIdentifier(id), platformName: name);

p.BmScanAdvertisement _ad(
  String id,
  String name, {
  List<String> services = const [],
  String? platformName,
}) => p.BmScanAdvertisement(
  remoteId: p.DeviceIdentifier(id),
  platformName: platformName ?? name,
  advName: name,
  connectable: true,
  txPowerLevel: null,
  appearance: null,
  manufacturerData: {},
  serviceData: {},
  serviceUuids: services.map(p.Guid.new).toList(),
  rssi: -40,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final platform = _DiscoveryPlatform();
  late BleEngine engine;
  const timeout = Duration(milliseconds: 20);
  setUpAll(() async {
    p.FlutterBluePlusPlatform.instance = platform;
    await FlutterBluePlus.setLogLevel(LogLevel.none);
  });
  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    platform.reset();
    // Let the fake adapter's event update FlutterBluePlus's static cache.
    await Future<void>.delayed(Duration.zero);
    engine = BleEngine(onRecord: (_, _) async {}, onState: (_) {});
  });
  tearDown(() async {
    await FlutterBluePlus.stopScan();
    debugDefaultTargetPlatformOverride = null;
    expect(platform.connects, 0, reason: 'discovery must not connect');
    expect(
      platform.bondWrites,
      0,
      reason: 'discovery must preserve all OS bonds',
    );
  });

  test(
    'Android finds a name-only WHOOP and ignores unrelated advertisements',
    () async {
      platform.advertisements = [
        _ad('AA:00:00:00:00:01', 'WHOOP 5 TEST', platformName: ''),
        _ad('AA:00:00:00:00:02', 'Headphones'),
      ];
      final found = await engine.discoverBands(timeout: timeout);
      expect(found.map((d) => d.id), ['AA:00:00:00:00:01']);
      expect(found.single.source, BandDiscoverySource.advertisement);
      expect(found.single.name, 'WHOOP 5 TEST');
      expect(platform.scans.single.withServices, isEmpty);
    },
  );

  test('an empty radio scan can show an existing Android WHOOP bond', () async {
    platform.bonded = [_known('AA:00:00:00:00:03', 'WHOOP MG TEST')];
    final found = await engine.discoverBands(timeout: timeout);
    expect(found.single.id, 'AA:00:00:00:00:03');
    expect(found.single.source, BandDiscoverySource.bonded);
    expect(
      found.single.device.isConnected,
      isFalse,
      reason: 'a saved bond is not a live connection',
    );
  });

  test(
    'system lookup is filtered locally and keeps WHOOPs with no bond entry',
    () async {
      platform.system = [
        _known('AA:00:00:00:00:04', 'WHOOP 5 SYSTEM'),
        _known('AA:00:00:00:00:05', 'Keyboard'),
        _known('AA:00:00:00:00:06', ''),
      ];
      final found = await engine.discoverBands(timeout: timeout);
      expect(found.map((d) => d.id), ['AA:00:00:00:00:04']);
      expect(found.single.source, BandDiscoverySource.systemConnected);
    },
  );

  test(
    'deduplicates by device ID while preserving live discovery evidence',
    () async {
      const id = 'AA:00:00:00:00:07';
      platform.advertisements = [_ad(id, 'WHOOP LIVE')];
      platform.system = [_known(id, 'WHOOP SYSTEM')];
      platform.bonded = [_known(id, 'WHOOP SAVED')];
      final found = await engine.discoverBands(timeout: timeout);
      expect(found, hasLength(1));
      expect(found.single.source, BandDiscoverySource.advertisement);
      expect(found.single.name, 'WHOOP LIVE');
    },
  );

  test(
    'returns every candidate for user selection instead of selecting one',
    () async {
      platform.advertisements = [
        _ad('AA:00:00:00:00:08', 'WHOOP A'),
        _ad('AA:00:00:00:00:09', 'WHOOP B'),
      ];
      platform.bonded = [_known('AA:00:00:00:00:10', 'WHOOP SAVED')];
      expect(await engine.discoverBands(timeout: timeout), hasLength(3));
    },
  );

  test(
    'unavailable cache API does not discard radio or other-cache results',
    () async {
      platform.systemError = UnsupportedError('not available');
      platform.bonded = [_known('AA:00:00:00:00:11', 'WHOOP BONDED')];
      final found = await engine.discoverBands(timeout: timeout);
      expect(found.single.source, BandDiscoverySource.bonded);
    },
  );

  test(
    'permission failure remains a phone blocker even during cached lookup',
    () async {
      platform.bondedError = PlatformException(
        code: 'permission_denied',
        message: 'BLUETOOTH_CONNECT permission denied',
      );
      await expectLater(
        engine.discoverBands(timeout: timeout),
        throwsA(isA<BleUnavailableException>()),
      );
    },
  );

  test(
    'scan failures are not silently reported as no devices in range',
    () async {
      platform.scanError = StateError('scanner unavailable');
      await expectLater(
        engine.discoverBands(timeout: timeout),
        throwsStateError,
      );
      expect(platform.bondedReads, 0);
      expect(platform.systemReads, 0);
    },
  );

  test(
    'asynchronous scan error is surfaced and the next scan still works',
    () async {
      platform.scanStreamFails = true;
      await expectLater(
        engine.discoverBands(timeout: timeout),
        throwsA(anything),
      );
      platform.scanStreamFails = false;
      expect(await engine.discoverBands(timeout: timeout), isEmpty);
    },
  );

  test(
    'Apple keeps service-filtered scan and does not query Android caches',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await engine.discoverBands(timeout: timeout);
      expect(platform.scans.single.withServices, isNotEmpty);
      expect(platform.bondedReads, 0);
      expect(platform.systemReads, 0);
    },
  );

  test(
    'legacy scan never chooses a saved bond after an empty radio scan',
    () async {
      platform.bonded = [_known('AA:00:00:00:00:12', 'WHOOP OLD')];
      expect(await engine.scan(timeout: timeout), isNull);
      expect(platform.bondedReads, 0);
    },
  );
}
