#!/usr/bin/env python3
"""Offline initialized-SDK contract tests (legacy filename; no downloader remains).

Run: python3 tests/ci/test_sdk_download.py
Executes the production verifier and upstream-shaped entrypoint fixture, not a build.
"""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / 'tools/ci/sdk-container.sh'


class InitializedSDK(unittest.TestCase):
    def run_sdk(self, defect=None):
        temporary = tempfile.TemporaryDirectory(prefix='initialized-sdk-')
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        builder = root / 'builder'
        builder.mkdir()
        (builder / 'scripts').mkdir()
        (builder / 'Makefile').write_text('# SDK Makefile\n')
        feeds = builder / 'scripts/feeds'
        feeds.write_text('#!/bin/sh\nexit 0\n')
        feeds.chmod(0o755)
        compiler = builder / 'staging_dir/toolchain-test/bin/x86_64-openwrt-linux-musl-gcc'
        compiler.parent.mkdir(parents=True)
        compiler.write_text('#!/bin/sh\n[ "$1" = --version ]\n')
        compiler.chmod(0o755)
        setup = builder / 'setup.sh'
        setup.write_text('echo unexpected-setup >&2\nexit 99\n')
        (builder / 'setup.sh.bak').write_text('existing backup')
        feed = root / 'feed'
        feed.mkdir()
        (feed / 'Makefile').write_text('# package\n')
        artifacts = root / 'artifacts'
        artifacts.mkdir()
        entrypoint = root / 'entrypoint.sh'
        # Preserve upstream's conditional, feed link and artifact-move semantics;
        # only absolute mount paths and compilation are replaced in this fixture.
        entrypoint.write_text('''#!/bin/bash
set -e
cd "$SDK_DIR"
[ ! -f setup.sh ] || bash setup.sh
echo "src-link $FEEDNAME $FEED/" >> feeds.conf
[ -f "$FEED/Makefile" ]
mkdir bin
printf 'package bytes' > bin/package.ipk
mv bin/ "$ARTIFACTS/"
''')
        env = dict(os.environ, RUN_SETUP='1', SDK_DIR=str(builder), FEED=str(feed),
                   ARTIFACTS=str(artifacts), FEEDNAME='aetherproxy',
                   HELPER=str(HELPER), ENTRYPOINT=str(entrypoint))
        if defect == 'flag':
            env['RUN_SETUP'] = '0'
        elif defect == 'unset_flag':
            del env['RUN_SETUP']
        elif defect == 'makefile':
            (builder / 'Makefile').write_text('')
        elif defect == 'feeds':
            feeds.chmod(0o644)
        elif defect == 'compiler':
            compiler.unlink()
        elif defect == 'broken_compiler':
            compiler.write_text('#!/bin/sh\nexit 1\n')
        elif defect == 'no_setup':
            setup.unlink()
        result = subprocess.run(
            ['bash', '-c', 'source "$HELPER"; cd "$SDK_DIR"; '
             'verify_initialized_sdk; exec /bin/bash "$ENTRYPOINT"'],
            env=env, text=True, capture_output=True, timeout=5)
        return result, builder, artifacts

    def test_verified_sdk_skips_setup_and_preserves_entrypoint_behavior(self):
        result, builder, artifacts = self.run_sdk()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('unexpected-setup', result.stderr)
        self.assertIn('no SDK archive download or repeated setup', result.stdout)
        self.assertFalse((builder / 'setup.sh').exists())
        backups = list(builder.glob('ci-sdk-setup.*/setup.sh'))
        self.assertEqual(len(backups), 1)
        self.assertIn('exit 99', backups[0].read_text())
        self.assertEqual((builder / 'setup.sh.bak').read_text(), 'existing backup')
        self.assertEqual((builder / 'feeds.conf').read_text(),
                         f'src-link aetherproxy {builder.parent}/feed/\n')
        self.assertEqual((artifacts / 'bin/package.ipk').read_text(), 'package bytes')

    def test_incomplete_sdk_fails_before_mutation_or_entrypoint(self):
        for defect in ('flag', 'unset_flag', 'makefile', 'feeds', 'compiler', 'broken_compiler'):
            with self.subTest(defect=defect):
                result, builder, artifacts = self.run_sdk(defect)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('SDK verification failed', result.stderr)
                self.assertTrue((builder / 'setup.sh').is_file())
                self.assertEqual(list(builder.glob('ci-sdk-setup.*')), [])
                self.assertFalse((builder / 'feeds.conf').exists())
                self.assertEqual(list(artifacts.iterdir()), [])

    def test_verified_sdk_without_redundant_setup_is_accepted(self):
        result, builder, artifacts = self.run_sdk('no_setup')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((artifacts / 'bin/package.ipk').is_file())

    def test_pinned_images_and_host_contract(self):
        workflow = (ROOT / '.github/workflows/build.yml').read_text()
        expected = {
            'x86_64-24.10.8': 'b28d5e4087dbd3f815a8bf5440a11e54e6bbd3d7400c3729d872e7940a4a77c1',
            'x86_64-25.12.5': 'e916b7cc555890bdc4725c926e139b888294f0c8f56561b88d8da3a6348616a2',
            'armsr-armv8-24.10.8': '6e63408098ef89036bd7a49ff70101279affc4db212931a8d528b197f7a48681',
            'armsr-armv8-25.12.5': '2f787eb8673ca6bd5b408154486590ad60770f3ac4e8a85de929cf3f76dbe24d',
        }
        actual = re.findall(r'            arch: (\S+)\n'
                            r'            sdk_image: ghcr.io/openwrt/sdk@sha256:([a-f0-9]{64})\n',
                            workflow)
        self.assertEqual(len(actual), 4)
        self.assertEqual(dict(actual), expected)
        self.assertIn('SDK_IMAGE: ${{ matrix.sdk_image }}', workflow)
        host = (ROOT / 'tools/ci/build-sdk.sh').read_text()
        self.assertIn('revision=7fc2640243284ecc44f4a9c3f749a61746ee02cb', host)
        for mount in ('$workspace:/feed', '$workspace:/artifacts',
                      '$upstream/entrypoint.sh:/entrypoint.sh:ro'):
            self.assertIn(f'--volume "{mount}"', host)
        self.assertNotIn('docker build', host)
        self.assertIn('--entrypoint /bin/bash "$SDK_IMAGE" /ci/sdk-container.sh', host)
        self.assertIn('exec /bin/bash /entrypoint.sh', HELPER.read_text())

    def test_shell_syntax(self):
        for script in (HELPER, ROOT / 'tools/ci/build-sdk.sh'):
            subprocess.run(['bash', '-n', str(script)], check=True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
