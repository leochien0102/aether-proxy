#!/usr/bin/env python3
"""Offline tests of the production wget adapter; no network or SDK required.

Run: python3 tests/ci/test_sdk_download.py
The fake curl records arguments and writes partial bytes even on failure.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
ADAPTER = ROOT / 'tools/ci/sdk-wget.sh'
RELATIVE = ('releases/24.10.8/targets/x86/64/'
            'openwrt-sdk-24.10.8-x86-64_gcc-13.3.0_musl.Linux-x86_64.tar.zst')
ORIGIN = 'https://downloads.openwrt.org/' + RELATIVE
MIRROR = 'https://mirrors.tuna.tsinghua.edu.cn/openwrt/' + RELATIVE


class SDKDownload(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='sdk-download-')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.log = self.directory / 'calls.jsonl'
        self.env = dict(os.environ, PATH=str(self.directory) + os.pathsep + os.environ['PATH'],
                        CALL_LOG=str(self.log), FAIL_SOURCES='none')
        curl = self.directory / 'curl'
        curl.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ['CALL_LOG'], 'a') as stream:
    stream.write(json.dumps(args) + '\\n')
url = args[-1]
fail = os.environ['FAIL_SOURCES'] == 'all' or (
    os.environ['FAIL_SOURCES'] == 'origin' and url.startswith('https://downloads.openwrt.org/'))
pathlib.Path(args[args.index('--output') + 1]).write_bytes(b'partial' if fail else b'sdk bytes')
sys.exit(28 if fail else 0)
''')
        curl.chmod(0o755)
        wget = self.directory / 'real-wget'
        wget.write_text('''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['CALL_LOG'], 'a') as stream:
    stream.write(json.dumps(['wget'] + sys.argv[1:]) + '\\n')
sys.exit(7)
''')
        wget.chmod(0o755)
        self.env['SDK_REAL_WGET'] = str(wget)

    def run_adapter(self, *args, failure='none'):
        self.env['FAIL_SOURCES'] = failure
        return subprocess.run(['bash', str(ADAPTER), *args], cwd=self.directory,
                              env=self.env, text=True, capture_output=True, timeout=5)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def assert_downloads(self, sources):
        calls = self.calls()
        self.assertEqual([call[-1] for call in calls], sources)
        for call in calls:
            for option, value in (('--connect-timeout', '15'), ('--max-time', '240'),
                                  ('--speed-limit', '65536'), ('--speed-time', '30'),
                                  ('--retry', '0'), ('--proto', '=https'),
                                  ('--proto-redir', '=https')):
                self.assertEqual(call[call.index(option) + 1], value)
            self.assertIn('--fail', call)
            self.assertIn('--location', call)
            self.assertIn('--progress-bar', call)
        self.assertEqual(list(self.directory.glob('*.part.*')), [])

    def test_success(self):
        result = self.run_adapter('-nv', ORIGIN)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_downloads([ORIGIN])
        self.assertEqual((self.directory / Path(RELATIVE).name).read_bytes(), b'sdk bytes')
        self.assertIn('upstream GPG/SHA256', result.stderr)

    def test_first_source_failure_falls_back(self):
        result = self.run_adapter('-nv', ORIGIN, failure='origin')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_downloads([ORIGIN, MIRROR])
        self.assertEqual((self.directory / Path(RELATIVE).name).read_bytes(), b'sdk bytes')
        self.assertIn('source failed', result.stderr)

    def test_all_sources_fail_closed(self):
        result = self.run_adapter('-nv', ORIGIN, failure='all')
        self.assertNotEqual(result.returncode, 0)
        self.assert_downloads([ORIGIN, MIRROR])
        self.assertFalse((self.directory / Path(RELATIVE).name).exists())
        self.assertIn('all sources failed', result.stderr)

    def test_other_wget_calls_unchanged_including_exit_status(self):
        args = ['-nv', 'https://downloads.openwrt.org/releases/24.10.8/sha256sums.asc']
        result = self.run_adapter(*args)
        self.assertEqual(result.returncode, 7)
        self.assertEqual(self.calls(), [['wget', *args]])

    def test_archive_invocation_drift_fails_closed(self):
        for args in (['-q', ORIGIN], ['-nv', ORIGIN, '-O', 'sdk.tar.zst'],
                     ['-nv', ORIGIN.replace('downloads.openwrt.org', 'unknown.example')],
                     ['-nv', ORIGIN.replace('https:', 'http:')]):
            with self.subTest(args=args):
                result = self.run_adapter(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('refusing unbounded wget', result.stderr)
                self.assertFalse(self.log.exists())

    def test_shell_syntax(self):
        for name in ('build-sdk.sh', 'sdk-container.sh', 'sdk-wget.sh'):
            subprocess.run(['bash', '-n', str(ROOT / 'tools/ci' / name)], check=True)

    def test_workflow_uses_adapter_and_pinned_upstream(self):
        workflow = (ROOT / '.github/workflows/build.yml').read_text()
        self.assertIn('run: bash tools/ci/build-sdk.sh', workflow)
        self.assertIn('run: python3 tests/ci/test_sdk_download.py', workflow)
        host = (ROOT / 'tools/ci/build-sdk.sh').read_text()
        self.assertIn('revision=7fc2640243284ecc44f4a9c3f749a61746ee02cb', host)
        self.assertIn('mktemp -d "$RUNNER_TEMP/', host)
        container = (ROOT / 'tools/ci/sdk-container.sh').read_text()
        self.assertIn('exec /bin/bash "$1"', container)
        self.assertNotIn('sha256sum', container)  # No copied or bypassed verification.
        self.assertNotIn('make ', container)  # No copied compilation process.


if __name__ == '__main__':
    unittest.main(verbosity=2)
