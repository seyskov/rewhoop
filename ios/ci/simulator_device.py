#!/usr/bin/env python3
"""Select an available iPhone Simulator for Flutter's Watch companion build."""
import json
import re
import subprocess


def select_device():
    devices = json.loads(subprocess.check_output(
        ['xcrun', 'simctl', 'list', 'devices', 'available', '--json'], text=True
    ))['devices']
    candidates = [(runtime, device) for runtime, group in devices.items()
                  if '.iOS-' in runtime for device in group
                  if device.get('isAvailable') and device['name'].startswith('iPhone')]
    assert candidates, 'No available iPhone simulator runtime'
    candidates.sort(key=lambda item: tuple(int(n) for n in re.findall(r'\d+', item[0])), reverse=True)
    return candidates[0]


if __name__ == '__main__':
    print(select_device()[1]['udid'])
