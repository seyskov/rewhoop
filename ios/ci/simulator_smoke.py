#!/usr/bin/env python3
"""Boot, install and launch only our empty private app in a fresh CI simulator."""
import argparse, json, os, re, subprocess, time
from pathlib import Path
from simulator_device import select_device

BUNDLE = 'app.seyskov.rewhoop'
def run(*args):
    return subprocess.check_output([str(x) for x in args], text=True, stderr=subprocess.STDOUT).strip()

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('app', type=Path)
    parser.add_argument('--output-dir', type=Path, required=True)
    parser.add_argument('--device-id')
    args = parser.parse_args()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    if args.device_id:
        devices = json.loads(run('xcrun', 'simctl', 'list', 'devices', 'available', '--json'))['devices']
        matches = [(runtime, device) for runtime, group in devices.items() for device in group
                   if device['udid'] == args.device_id and device.get('isAvailable')]
        assert matches, 'Selected simulator is no longer available'
        runtime, device = matches[0]
    else:
        runtime, device = select_device()
    udid = device['udid']
    if device['state'] != 'Booted':
        run('xcrun', 'simctl', 'boot', udid)
    run('xcrun', 'simctl', 'bootstatus', udid, '-b')
    run('xcrun', 'simctl', 'install', udid, args.app.resolve())
    launch = run('xcrun', 'simctl', 'launch', udid, BUNDLE)
    match = re.search(r':\s*(\d+)\s*$', launch)
    assert match, 'simctl did not return an app PID'
    pid = int(match[1])
    # CI-only fresh instance: no account, no band, no personal records.
    time.sleep(8)
    process = run('ps', '-p', pid, '-o', 'comm=')
    assert str(args.app.name) in process or '/Runner' in process, 'App exited before first-screen capture'
    screenshot = args.output_dir / 'rewhoop-ios-first-screen.png'
    run('xcrun', 'simctl', 'io', udid, 'screenshot', screenshot.resolve())
    result = {'simulator': device['name'], 'runtime': runtime, 'bundle': BUNDLE,
              'launch_succeeded': True, 'process_alive_after_seconds': 8,
              'first_screen_screenshot': screenshot.name, 'ble_or_health_data_tested': False}
    (args.output_dir / 'SIMULATOR-SMOKE.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))

if __name__ == '__main__':
    main()
