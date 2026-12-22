#!/usr/bin/env python3
"""Verify CI's private Simulator bundle. No health records or signing secrets."""
from __future__ import annotations
import argparse, json, plistlib, re, subprocess
from pathlib import Path

EXPECTED_BUNDLE = 'app.seyskov.rewhoop'
EXPECTED_GROUP = 'group.app.seyskov.rewhoop'

def plist(path):
    with path.open('rb') as stream:
        return plistlib.load(stream)

def check(app: Path, expected_version: str, expected_build: str):
    info = plist(app / 'Info.plist')
    assert info['CFBundleIdentifier'] == EXPECTED_BUNDLE, 'Main bundle ID mismatch'
    assert info['CFBundleDisplayName'] == 'ReWhoop', 'App display name mismatch'
    assert info['CFBundleShortVersionString'] == expected_version, 'Version mismatch'
    assert str(info['CFBundleVersion']) == expected_build, 'Build number mismatch'
    assert info['OpenStrapAppGroupIdentifier'] == EXPECTED_GROUP, 'App Group mismatch'
    assert 'iPhoneSimulator' in info.get('CFBundleSupportedPlatforms', []), 'Not a simulator bundle'
    exe = app / info['CFBundleExecutable']
    arch = subprocess.check_output(['lipo', '-archs', str(exe)], text=True).strip().split()
    assert 'arm64' in arch, 'Apple Silicon architecture missing'
    platform = subprocess.check_output(['xcrun', 'vtool', '-show-build', str(exe)], text=True)
    assert 'IOSSIMULATOR' in platform, 'Executable is not built for iOS Simulator'
    embedded = []
    for base, suffix in ((app / 'PlugIns', '.appex'), (app / 'Watch', '.app')):
        assert base.exists(), f'Embedded target directory absent: {base.name}'
        targets = sorted(base.glob('*' + suffix))
        assert targets, f'No embedded targets under {base.name}'
        for target in targets:
            meta = plist(target / 'Info.plist')
            assert meta['CFBundleIdentifier'].startswith(EXPECTED_BUNDLE + '.'), 'Extension ID outside app namespace'
            assert meta['CFBundleShortVersionString'] == expected_version, 'Extension version mismatch'
            assert str(meta['CFBundleVersion']) == expected_build, 'Extension build mismatch'
            if suffix == '.appex':
                assert meta['OpenStrapAppGroupIdentifier'] == EXPECTED_GROUP, 'Widget App Group mismatch'
            if suffix == '.app':
                assert meta['WKCompanionAppBundleIdentifier'] == EXPECTED_BUNDLE, 'Watch companion mismatch'
            embedded.append({'bundle': meta['CFBundleIdentifier'], 'version': meta['CFBundleShortVersionString'], 'build': str(meta['CFBundleVersion'])})
    return {'bundle': EXPECTED_BUNDLE, 'name': info['CFBundleDisplayName'], 'version': expected_version,
            'build': expected_build, 'platform': 'iOS Simulator', 'architectures': arch,
            'app_group': EXPECTED_GROUP, 'embedded_targets': embedded,
            'device_installable': False, 'apple_signing_configured': False}

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('app', type=Path)
    parser.add_argument('--version', required=True)
    parser.add_argument('--build', required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    result = check(args.app, args.version, args.build)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))

if __name__ == '__main__':
    main()
