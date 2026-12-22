// Mechanical build derivatives of the approved imagegen masters. No new art.
//   dart run tool/generate_rewhoop_branding.dart
//   dart run tool/generate_rewhoop_branding.dart --verify
//
// Uses the pinned flutter_launcher_icons generator, restoring the exact Xcode
// project bytes because 0.13.1 rewrites unrelated ASSETCATALOG_* settings.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

// Already pinned transitively by flutter_launcher_icons; do not alter its pin.
// ignore: depend_on_referenced_packages
import 'package:image/image.dart' as img;

const _primary = 'assets/images/icon.png';
const _bw = 'assets/images/icon_bw.png';
const _adaptive = 'assets/launcher/icon_adaptive.png';
const _runnerIcons = 'ios/Runner/Assets.xcassets/AppIcon.appiconset';
const _alternateIcons = 'ios/Runner/Assets.xcassets/AppIconBW.appiconset';
const _watchIcon =
    'ios/OpenStrapWatch Watch App/Assets.xcassets/AppIcon.appiconset/icon_1024.png';
const _sizes = {
  'mdpi': 48,
  'hdpi': 72,
  'xhdpi': 96,
  'xxhdpi': 144,
  'xxxhdpi': 192,
};

img.Image _read(String path) {
  final result = img.decodePng(File(path).readAsBytesSync());
  if (result == null) throw StateError('Invalid PNG: $path');
  return result;
}

void _write(String path, img.Image image) {
  File(path).parent.createSync(recursive: true);
  File(path).writeAsBytesSync(img.encodePng(image.convert(numChannels: 3)));
}

img.Image _resize(img.Image image, int size) => img.copyResize(
  image,
  width: size,
  height: size,
  interpolation: img.Interpolation.average,
);

Iterable<Map<String, dynamic>> _slots(String directory) =>
    ((jsonDecode(File('$directory/Contents.json').readAsStringSync())
                as Map)['images']
            as List)
        .cast<Map<String, dynamic>>()
        .where((slot) => slot['filename'] is String);

int _slotSize(Map<String, dynamic> slot) =>
    (double.parse((slot['size'] as String).split('x').first) *
            double.parse(
              (slot['scale'] as String? ?? '1x').replaceAll('x', ''),
            ))
        .round();

Future<void> main(List<String> arguments) async {
  if (arguments.contains('--verify')) {
    _verify();
    return;
  }
  final colour = _read('assets/branding/rewhoop-icon-source.png');
  final bw = _read('assets/branding/rewhoop-icon-bw-source.png');
  for (final source in [colour, bw]) {
    if (source.width != source.height ||
        source.width < 1024 ||
        source.any((pixel) => pixel.a != pixel.maxChannelValue)) {
      throw StateError(
        'Approved masters must be square, opaque and at least 1024px.',
      );
    }
  }
  _write(_primary, _resize(colour, 1024));
  _write(_bw, _resize(bw, 1024));
  final corner = colour.getPixel(0, 0);
  final background = [corner.r.toInt(), corner.g.toInt(), corner.b.toInt()];
  final canvas = img.Image(width: 1024, height: 1024, numChannels: 3);
  img.fill(
    canvas,
    color: img.ColorRgb8(background[0], background[1], background[2]),
  );
  // This approved master already includes generous internal margins. An 88dp
  // tile keeps its actual R/orbit inside the central 66dp safe region while
  // retaining a readable mark height; geometry is verified below.
  final tile = _resize(colour, (1024 * 88 / 108).floor());
  img.compositeImage(
    canvas,
    tile,
    dstX: (1024 - tile.width) ~/ 2,
    dstY: (1024 - tile.height) ~/ 2,
  );
  _write(_adaptive, canvas);

  final hex = background
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();
  final pubspec = File('pubspec.yaml');
  pubspec.writeAsStringSync(
    pubspec.readAsStringSync().replaceFirst(
      RegExp(r'adaptive_icon_background: "#[0-9A-Fa-f]{6}"'),
      'adaptive_icon_background: "#$hex"',
    ),
  );

  final project = File('ios/Runner.xcodeproj/project.pbxproj');
  final originalProject = project.readAsBytesSync();
  try {
    final packageConfig =
        jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
            as Map;
    final launcher = (packageConfig['packages'] as List)
        .cast<Map>()
        .singleWhere((p) => p['name'] == 'flutter_launcher_icons');
    final configUri = File('.dart_tool/package_config.json').absolute.uri;
    final root = launcher['rootUri'] as String;
    final launcherRoot = configUri.resolve(
      root.endsWith('/') ? root : '$root/',
    );
    final result = await Process.run(Platform.resolvedExecutable, [
      '--packages=${File('.dart_tool/package_config.json').absolute.path}',
      launcherRoot.resolve('bin/flutter_launcher_icons.dart').toFilePath(),
    ]);
    stdout.write(result.stdout);
    stderr.write(result.stderr);
    if (result.exitCode != 0) {
      throw StateError('Launcher icon generation failed.');
    }
  } finally {
    project.writeAsBytesSync(originalProject, flush: true);
  }
  final restored = project.readAsBytesSync();
  if (restored.length != originalProject.length ||
      List.generate(
        restored.length,
        (i) => restored[i] == originalProject[i],
      ).contains(false)) {
    throw StateError('Xcode project restoration failed.');
  }

  // Preserve the alternate catalog name used by the native method channel.
  for (final slot in _slots(_alternateIcons)) {
    _write(
      '$_alternateIcons/${slot['filename']}',
      _resize(bw, _slotSize(slot)),
    );
  }
  _write(_watchIcon, _resize(colour, 1024));
  for (final entry in _sizes.entries) {
    // Kept as a legacy resource even though the manifest uses launcher_icon.
    File(
      'android/app/src/main/res/mipmap-${entry.key}/launcher_icon.png',
    ).copySync('android/app/src/main/res/mipmap-${entry.key}/ic_launcher.png');
  }
  // Optional visual evidence, ignored with all other build outputs.
  for (final size in [48, 192]) {
    _write(
      'dist/branding-preview/rewhoop-colour-$size.png',
      _resize(colour, size),
    );
    _write('dist/branding-preview/rewhoop-bw-$size.png', _resize(bw, size));
  }
  _verify();
  stdout.writeln(
    'ReWhoop icon derivatives generated; Xcode project preserved exactly.',
  );
}

void _check(String path, int size, {bool opaque = true}) {
  final image = _read(path);
  if (image.width != size ||
      image.height != size ||
      (opaque && image.hasAlpha)) {
    throw StateError('Unexpected icon size/alpha: $path');
  }
}

void _verify() {
  _check(_primary, 1024);
  _check(_bw, 1024);
  _check(_adaptive, 1024);
  _check(_watchIcon, 1024);
  for (final catalog in [_runnerIcons, _alternateIcons]) {
    for (final slot in _slots(catalog)) {
      _check('$catalog/${slot['filename']}', _slotSize(slot));
    }
  }
  for (final entry in _sizes.entries) {
    _check(
      'android/app/src/main/res/mipmap-${entry.key}/launcher_icon.png',
      entry.value,
    );
    _check(
      'android/app/src/main/res/mipmap-${entry.key}/ic_launcher.png',
      entry.value,
    );
    _check(
      'android/app/src/main/res/drawable-${entry.key}/ic_launcher_foreground.png',
      entry.value * 108 ~/ 48,
    );
  }
  final adaptive = _read(_adaptive);
  var minX = adaptive.width, minY = adaptive.height, maxX = -1, maxY = -1;
  var maxRadiusSquared = 0.0;
  for (final pixel in adaptive) {
    // Approved master is emerald/mint on ink. This includes its dark folds,
    // excluding the neutral/navy plate; it is not a background-removal step.
    if (pixel.g > 40 && pixel.g > pixel.r * 1.15 && pixel.g > pixel.b * 1.15) {
      minX = math.min(minX, pixel.x);
      minY = math.min(minY, pixel.y);
      maxX = math.max(maxX, pixel.x);
      maxY = math.max(maxY, pixel.y);
      final dx = pixel.x + 0.5 - adaptive.width / 2;
      final dy = pixel.y + 0.5 - adaptive.height / 2;
      maxRadiusSquared = math.max(maxRadiusSquared, dx * dx + dy * dy);
    }
  }
  final inset = adaptive.width * (108 - 66) / (108 * 2);
  if (maxX < 0 ||
      minX < inset ||
      minY < inset ||
      maxX >= adaptive.width - inset ||
      maxY >= adaptive.height - inset ||
      maxRadiusSquared > math.pow(adaptive.width * 33 / 108, 2)) {
    throw StateError('R/orbit extends beyond the adaptive 66/108 safe region.');
  }
  stdout.writeln(
    'Icon size/opaque RGB catalogs and adaptive safe region: PASS',
  );
}
