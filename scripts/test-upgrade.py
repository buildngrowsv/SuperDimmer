#!/usr/bin/env python3
"""Offline 1.0.9 -> 1.0.10 rehearsal. Never open or execute either shipped app.

Run with python3 scripts/test-upgrade.py on macOS with both local repositories.
The product hands off to a browser. This test models a manual replacement and
explicit restore, not an automatic rollback feature or Finder/TCC behavior.
"""
from contextlib import contextmanager
from hashlib import sha256
from pathlib import Path
import json
import os
import plistlib
import shutil
import subprocess
import tempfile

SCRIPTS = Path(__file__).resolve().parent
RELEASES = SCRIPTS.parents[1] / 'SuperDimmer-Website' / 'releases'
IMAGES = {
    '1.0.9': ('17', '8e0fc5d24259dbff737c8df144cd1d0abfb672e1d53a6accea179442ff165b66'),
    '1.0.10': ('18', 'f8d0386f340d470c5a2814147a670ae310594065c7b2e6f7f477dba8c6dfe315'),
}
NAME = 'SuperDimmer.app'
IDENTIFIER = 'com.superdimmer.com'
EXECUTABLE = 'Contents/MacOS/SuperDimmer'


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*args):
    subprocess.run(args, check=True)


def expect_failure(*args):
    result = subprocess.run(args, capture_output=True)
    require(result.returncode > 0, f'Expected rejection from {args[0]}')


@contextmanager
def mounted(image, mount):
    mount.mkdir()
    run('hdiutil', 'attach', '-quiet', '-readonly', '-nobrowse', '-noautoopen',
        '-verify', '-mountpoint', mount, image)
    try:
        yield mount / NAME
    finally:
        run('hdiutil', 'detach', '-quiet', mount)
        mount.rmdir()


def check_app(app, version):
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    require((info['CFBundleShortVersionString'], info['CFBundleVersion'],
             info['CFBundleIdentifier'], info['CFBundleExecutable']) ==
            (version, IMAGES[version][0], IDENTIFIER, 'SuperDimmer'), 'Unexpected app identity')
    run('codesign', '--verify', '--strict', '--deep', app)
    return sha256((app / EXECUTABLE).read_bytes()).digest()


def settings(phase, path):
    run('bash', SCRIPTS / 'test-upgrade-settings.sh', phase, path)


def preferences(path):
    values = plistlib.loads(path.read_bytes())
    # Swift JSONEncoder may reorder object keys across processes. Compare
    # actual profile values while preserving every non-profile plist field.
    for key in ('superdimmer.darkModeProfile', 'superdimmer.lightModeProfile'):
        values[key] = json.loads(values[key])
    return values


def rehearse(root):
    images = {}
    for version, (_, digest) in IMAGES.items():
        filename = f'SuperDimmer-v{version}.dmg'
        image = root / filename
        shutil.copyfile(RELEASES / filename, image)
        require(sha256(image.read_bytes()).hexdigest() == digest, f'Wrong release image {filename}')
        images[version] = image

    # Preferences belong to a synthetic home outside the replaceable app bundle.
    app = root / 'copies' / NAME
    app.parent.mkdir()
    prefs = root / 'synthetic-home' / 'Library' / 'Preferences' / (IDENTIFIER + '.plist')
    prefs.parent.mkdir(parents=True)
    with mounted(images['1.0.9'], root / 'old') as old:
        old_hash = check_app(old, '1.0.9')
        run('ditto', old, app)
    require(check_app(app, '1.0.9') == old_hash, 'Old copy mismatch')
    print('PASS copied shipped 1.0.9 (17) and verified its signature', flush=True)
    settings('write', prefs)
    original = prefs.read_bytes()
    require(plistlib.loads(original), 'Missing test settings')

    # A partial download is unusable. No application replacement should be attempted.
    partial = root / 'incomplete.dmg'
    with images['1.0.10'].open('rb') as source:
        partial.write_bytes(source.read(256 * 1024))
    expect_failure('hdiutil', 'verify', partial)
    require(check_app(app, '1.0.9') == old_hash and prefs.read_bytes() == original,
            'Partial download disturbed the original copy')
    print('PASS truncated DMG rejected with old bundle and preferences intact', flush=True)

    backup = root / 'backup' / NAME
    backup.parent.mkdir()
    with mounted(images['1.0.10'], root / 'new') as new:
        new_hash = check_app(new, '1.0.10')
        require(new_hash != old_hash, 'Release binaries must differ')
        # Model a canceled file copy after the previous bundle has been put aside.
        app.rename(backup)
        (app / EXECUTABLE).parent.mkdir(parents=True)
        shutil.copyfile(new / 'Contents/Info.plist', app / 'Contents/Info.plist')
        with (new / EXECUTABLE).open('rb') as binary:
            (app / EXECUTABLE).write_bytes(binary.read(64 * 1024))
        expect_failure('codesign', '--verify', '--strict', '--deep', app)
        app.rename(root / 'failed-copy')
        backup.rename(app)
        require(check_app(app, '1.0.9') == old_hash and prefs.read_bytes() == original,
                'Explicit restore failed')
        print('PASS incomplete bundle rejected and saved 1.0.9 explicitly restored', flush=True)

        # Retry from the complete local image and retain the previously verified backup.
        app.rename(backup)
        run('ditto', new, app)
    require(check_app(app, '1.0.10') == new_hash, 'New copy mismatch')
    require(check_app(backup, '1.0.9') == old_hash, 'Backup changed')
    require(prefs.read_bytes() == original, 'Bundle replacement changed preferences')
    print('PASS replacement with shipped 1.0.10 (18), unchanged preferences and backup', flush=True)
    settings('read', prefs)
    first = preferences(prefs)
    settings('read', prefs)
    second = preferences(prefs)
    drift = [key for key in first.keys() | second.keys() if first.get(key) != second.get(key)]
    require(not drift, f'Preference drift on second read: {drift}')
    print('PASS two independent settings reloads after replacement', flush=True)


if __name__ == '__main__':
    scratch = Path(tempfile.mkdtemp(prefix='sd-upgrade-'))
    try:
        rehearse(scratch)
    finally:
        # Never traverse a still-mounted disk image if macOS refused to eject it.
        if any(os.path.ismount(scratch / name) for name in ('old', 'new')):
            raise RuntimeError(f'Could not detach read-only test volume under {scratch}')
        shutil.rmtree(scratch)
