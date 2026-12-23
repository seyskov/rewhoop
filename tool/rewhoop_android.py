"""ReWhoop local Android updater and screen recording helper (Python 3.9+).

Run from a checkout with Flutter, Git, Android SDK 36 and Java 17 available:
    python tool/rewhoop_android.py
    python tool/rewhoop_android.py --update-only
    python tool/rewhoop_android.py --demo-only
    python tool/rewhoop_android.py --record-only

No video upload, clearing app data, uninstall, downgrade or signing-key changes.
The videos stay in ~/ReWhoop. Only share a video after reviewing it.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import time

APP = 'app.seyskov.whooplab'
DEMO = APP + '.demo'
ACTIVITY = 'wtf.openstrap.openstrap_edge.MainActivity'
ROOT = Path(__file__).resolve().parent.parent


def fail(message):
    raise SystemExit(message)


def executable(name):
    command = shutil.which(name)
    if not command and name == 'adb':
        for sdk in [os.getenv('ANDROID_HOME'), os.getenv('ANDROID_SDK_ROOT'),
                    Path.home() / 'AppData/Local/Android/Sdk',
                    Path.home() / 'Library/Android/sdk', Path.home() / 'Android/Sdk']:
            if sdk:
                command = shutil.which(name, path=str(Path(sdk) / 'platform-tools'))
                if command:
                    break
    return command or fail(f'Missing {name}. Check your PATH and Android SDK.')


def output(*args):
    return sp.check_output(args, text=True, encoding='utf-8', errors='replace').strip()


def usb_device(adb):
    devices = [line.split() for line in output(adb, 'devices').splitlines()[1:] if line.strip()]
    candidates = [s for s in devices if len(s) >= 2 and not s[0].startswith('emulator-')
                  and ':' not in s[0] and '._adb-tls-' not in s[0]]
    if len(candidates) != 1 or candidates[0][1] != 'device':
        fail('Connect one unlocked USB phone and allow USB debugging. Check adb devices.')
    return [adb, '-s', candidates[0][0]]


def version(device, package):
    packages = output(*device, 'shell', 'pm', 'list', 'packages', '--user', 'current', package)
    if 'package:' + package not in packages.splitlines():
        return None
    data = output(*device, 'shell', 'dumpsys', 'package', package)
    code = re.search(r'\bversionCode=(\d+)', data)
    if not code:
        fail('Cannot verify installed version of ' + package)
    return int(code[1]), bool(re.search(r'\bDEBUGGABLE\b', data))


def build_install(device, flutter, package, code, installed):
    if installed and installed[0] > code:
        print('Skipping newer package:', package, installed[0])
        return False
    mode = '--debug' if not installed or installed[1] else '--release'
    args = [flutter, 'build', 'apk', mode, '--target-platform', 'android-arm64']
    if package == DEMO:
        args += ['--dart-define=REWHOOP_DEMO=true', '--android-project-arg=rewhoopDemo=true']
    sp.run(args, cwd=ROOT, check=True)
    apk = ROOT / 'build/app/outputs/flutter-apk' / ('app-' + mode[2:] + '.apk')
    result = sp.run([*device, 'install', '-r', str(apk)], capture_output=True, text=True)
    if result.returncode or 'Success' not in result.stdout:
        print(result.stdout, result.stderr)
        print('Install failed. Keep the existing app. An update needs the original signing key.')
        return False
    after = version(device, package)
    if not after or after[0] != code:
        fail('Version could not be verified after install: ' + package)
    print(package, 'installed and verified, versionCode', code)
    return True


def record(device):
    if not version(device, DEMO):
        fail('ReWhoop Demo is not installed.')
    sp.run([*device, 'shell', 'am', 'start', '-W', '-n', DEMO + '/' + ACTIVITY], check=True)
    print('Enable Do Not Disturb. This records the entire screen for 40 seconds.')
    print('Load demo data, pause on Today, tap the previous day, then return to Today.')
    print('If the history was loaded earlier, start with Today. Do not clear any data.')
    if input('Type REC to start, or press Enter to skip: ').strip() != 'REC':
        return
    active = output(*device, 'shell', 'dumpsys', 'activity', 'activities')
    if not any(DEMO + '/' in s and 'resumedactivity' in s.lower() for s in active.splitlines()):
        fail('ReWhoop Demo is not in the foreground. No recording started.')
    dest = Path.home() / 'ReWhoop'
    dest.mkdir(exist_ok=True)
    name = 'ReWhoop-' + time.strftime('%Y%m%d-%H%M%S') + '.mp4'
    remote = '/sdcard/Movies/' + name
    print('Recording now...')
    sp.run([*device, 'shell', 'screenrecord', '--time-limit', '40', '--bit-rate', '6000000', remote], check=True)
    sp.run([*device, 'pull', remote, str(dest / name)], check=True)
    with (dest / name).open('rb') as f:
        if b'ftyp' not in f.read(64) or (dest / name).stat().st_size < 4096:
            fail('Check the video file on the phone: ' + remote)
    print('Review your local video:', dest / name)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--record-only', action='store_true')
    group.add_argument('--demo-only', action='store_true')
    group.add_argument('--update-only', action='store_true',
                       help='Update the installed regular app without installing the demo or recording.')
    args = parser.parse_args()
    device = usb_device(executable('adb'))
    if args.record_only:
        return record(device)
    if 'arm64-v8a' not in output(*device, 'shell', 'getprop', 'ro.product.cpu.abilist').split(','):
        fail('An ARM64 Android phone is required.')
    flutter = executable('flutter')
    source = (ROOT / 'pubspec.yaml').read_text(encoding='utf-8')
    match = re.search(r'^version:\s*([\d.]+)\+(\d+)', source, re.M)
    if not match:
        fail('Cannot verify source version.')
    code = int(match[2])
    current = version(device, APP)
    demo = version(device, DEMO)
    print('Source', match[1], 'build', code)
    print('Current versionCode (regular / demo):', current and current[0], '/', demo and demo[0])
    update = bool(current and not args.demo_only)
    if args.update_only:
        if not current:
            fail('The regular app is not installed for this user. Nothing changed.')
        if current[0] > code:
            fail('A newer version is installed. Nothing changed.')
        print('Updating the regular app only.')
    elif update:
        print('Updating existing ReWhoop and installing the separate demo.')
    else:
        print('Only the separate demo will be installed or updated.')
    if input('Type YES to build and install: ').strip() != 'YES':
        return
    for cmd in (['pub', 'get'], ['gen-l10n']):
        sp.run([flutter, *cmd], cwd=ROOT, check=True)
    failed = False
    if args.update_only:
        if not build_install(device, flutter, APP, code, current):
            fail('The update did not complete.')
        return
    if update:
        try:
            failed = not build_install(device, flutter, APP, code, current)
        except sp.CalledProcessError:
            print('Regular build failed. Trying the independent demo.')
            failed = True
    if build_install(device, flutter, DEMO, code, demo):
        record(device)
    else:
        failed = True
    if failed:
        fail('At least one update did not complete. See details above.')


if __name__ == '__main__':
    try:
        main()
    except (OSError, sp.CalledProcessError) as exc:
        sys.exit(str(exc))
