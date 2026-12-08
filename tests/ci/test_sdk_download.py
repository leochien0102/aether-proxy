#!/usr/bin/env python3
"""Offline tests of the production wget adapter; no network or SDK required.

Run: python3 tests/ci/test_sdk_download.py
The fake curl records arguments and writes partial bytes even on failure.
"""
import hashlib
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
payload = b'tampered' if os.environ.get('TAMPER') else b'sdk bytes'
pathlib.Path(args[args.index('--output') + 1]).write_bytes(b'partial' if fail else payload)
sys.exit(28 if fail else 0)
''')
        curl.chmod(0o755)
        wget = self.directory / 'real-wget'
        wget.write_text('''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['CALL_LOG'], 'a') as stream:
    stream.write(json.dumps(['wget'] + sys.argv[1:]) + '\\n')
sys.exit(int(os.environ.get('WGET_STATUS', '7')))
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

    def test_official_metadata_host_uses_only_controlled_archive_urls(self):
        url = ORIGIN.replace('downloads.openwrt.org', 'mirror-03.infra.openwrt.org')
        result = self.run_adapter('-nv', url, failure='origin')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_downloads([ORIGIN, MIRROR])
        # Two attempts, each capped at 240 seconds, no curl retries: <=480s.
        self.assertEqual(sum(int(c[c.index('--max-time') + 1]) for c in self.calls()), 480)

    def test_archive_invocation_drift_fails_closed(self):
        for args in (['-q', ORIGIN], ['-nv', ORIGIN, '-O', 'sdk.tar.zst'],
                     ['-nv', ORIGIN.replace('downloads.openwrt.org', 'unknown.example')],
                     ['-nv', ORIGIN.replace('https:', 'http:')]):
            with self.subTest(args=args):
                result = self.run_adapter(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('refusing unbounded wget', result.stderr)
                self.assertFalse(self.log.exists())

    def setup_contract(self, failure='none', gpg_failure=False, tamper=False):
        """Execute the real helper then an entrypoint fixture with upstream's shape.

        Only /builder, /feed and /artifacts are mapped into the temporary directory.
        GPG/network are fakes; SHA256 and shell control flow are real.
        """
        builder = self.directory / 'builder'
        builder.mkdir()
        (builder / 'setup.sh.bak').write_text('keep existing backup')
        feed = self.directory / 'feed'
        feed.mkdir()
        artifacts = self.directory / 'artifacts'
        artifacts.mkdir()
        entrypoint = self.directory / 'entrypoint.sh'
        entrypoint.write_text('''#!/bin/bash
set -e
cd "$BUILDER"
[ ! -f setup.sh ] || bash setup.sh
echo "src-link $FEEDNAME $FEED/" >> feeds.conf
# Represent compilation: it must not see the setup-only wget adapter.
[ "$(command -v wget)" = "$EXPECTED_WGET" ]
wget -nv https://example.invalid/build-metadata
printf 'build\\n' >> "$EVENTS"
mv bin/ "$ARTIFACTS/"
''')
        (builder / 'setup.sh').write_text('''#!/bin/bash
set -eu
printf 'setup\\n' >> "$EVENTS"
wget -nv https://mirror-03.infra.openwrt.org/sha256sums
wget -nv https://mirror-03.infra.openwrt.org/sha256sums.asc
gpg --verify sha256sums.asc sha256sums
wget -nv "$SDK_URL"
sha256sum -c sha256sums
mkdir bin
printf 'package bytes' > bin/package.ipk
''')
        digest = hashlib.sha256(b'sdk bytes').hexdigest()
        (builder / 'sha256sums').write_text(f'{digest}  {Path(RELATIVE).name}\n')
        (builder / 'sha256sums.asc').write_text('fixture signature')
        gpg = self.directory / 'gpg'
        gpg.write_text('''#!/bin/bash
printf 'gpg\\n' >> "$EVENTS"
exit "$GPG_STATUS"
''')
        gpg.chmod(0o755)
        (self.directory / 'wget').symlink_to(self.directory / 'real-wget')
        events = self.directory / 'events'
        self.env.update(BUILDER=str(builder), FEED=str(feed), ARTIFACTS=str(artifacts),
                        ENTRYPOINT=str(entrypoint), FEEDNAME='aetherproxy', EVENTS=str(events),
                        EXPECTED_WGET=str(self.directory / 'wget'),
                        SETUP_HELPER=str(ROOT / 'tools/ci/sdk-setup.sh'), ADAPTER=str(ADAPTER),
                        SDK_URL=ORIGIN.replace('downloads.openwrt.org', 'mirror-03.infra.openwrt.org'),
                        FAIL_SOURCES=failure, WGET_STATUS='0', GPG_STATUS='1' if gpg_failure else '0')
        if tamper:
            self.env['TAMPER'] = '1'
        # Same two-command composition as sdk-container.sh, with fixture paths.
        result = subprocess.run(['bash', '-c', 'set -e; cd "$BUILDER"; '
                                 'bash "$SETUP_HELPER" "$ADAPTER"; '
                                 'exec /bin/bash "$ENTRYPOINT"'], env=self.env,
                                text=True, capture_output=True, timeout=10)
        return result, builder, artifacts, events.read_text().splitlines()

    def test_setup_then_real_shaped_entrypoint_once(self):
        result, builder, artifacts, events = self.setup_contract()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(events, ['setup', 'gpg', 'build'])
        self.assertFalse((builder / 'setup.sh').exists())
        self.assertEqual(len(list(builder.glob('aether-sdk-setup.*/setup.sh'))), 1)
        self.assertEqual((builder / 'setup.sh.bak').read_text(), 'keep existing backup')
        self.assertEqual((artifacts / 'bin/package.ipk').read_text(), 'package bytes')
        self.assertEqual((builder / 'feeds.conf').read_text(),
                         f'src-link aetherproxy {self.directory}/feed/\n')
        metadata = [c for c in self.calls() if c[0] == 'wget']
        self.assertEqual(len(metadata), 3)  # Two setup metadata fetches, one build fetch.
        self.assertEqual(metadata[-1][-1], 'https://example.invalid/build-metadata')

    def test_setup_contract_fallback(self):
        result, builder, artifacts, events = self.setup_contract(failure='origin')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(events, ['setup', 'gpg', 'build'])
        self.assertTrue((artifacts / 'bin/package.ipk').is_file())
        self.assertEqual([c[-1] for c in self.calls() if c[0] != 'wget'], [ORIGIN, MIRROR])

    def test_setup_download_failure_keeps_setup_and_never_builds(self):
        result, builder, artifacts, events = self.setup_contract(failure='all')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(events, ['setup', 'gpg'])
        self.assertTrue((builder / 'setup.sh').is_file())
        self.assertEqual(list(builder.glob('aether-sdk-setup.*')), [])
        self.assertEqual(list(artifacts.iterdir()), [])

    def test_setup_bad_signature_never_downloads_archive_or_builds(self):
        result, builder, artifacts, events = self.setup_contract(gpg_failure=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(events, ['setup', 'gpg'])
        self.assertTrue((builder / 'setup.sh').is_file())
        self.assertTrue(all(c[0] == 'wget' for c in self.calls()))
        self.assertEqual(list(artifacts.iterdir()), [])

    def test_setup_bad_sha256_never_builds(self):
        result, builder, artifacts, events = self.setup_contract(tamper=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(events, ['setup', 'gpg'])
        self.assertTrue((builder / 'setup.sh').is_file())
        self.assertEqual(list(artifacts.iterdir()), [])

    def test_missing_curl_fails_before_setup(self):
        builder = self.directory / 'builder'
        builder.mkdir()
        (builder / 'setup.sh').write_text('touch setup-ran\n')
        only_wget = self.directory / 'only-wget'
        only_wget.mkdir()
        (only_wget / 'wget').symlink_to(self.directory / 'real-wget')
        env = dict(self.env, PATH=str(only_wget))
        result = subprocess.run(['/bin/bash', str(ROOT / 'tools/ci/sdk-setup.sh'),
                                 str(ADAPTER)], cwd=builder, env=env,
                                text=True, capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('curl is required', result.stderr)
        self.assertTrue((builder / 'setup.sh').is_file())
        self.assertFalse((builder / 'setup-ran').exists())
        self.assertEqual(list(builder.glob('aether-sdk-setup.*')), [])

    def test_shell_syntax(self):
        for name in ('build-sdk.sh', 'sdk-container.sh', 'sdk-setup.sh', 'sdk-wget.sh'):
            subprocess.run(['bash', '-n', str(ROOT / 'tools/ci' / name)], check=True)

    def test_workflow_uses_adapter_and_pinned_upstream(self):
        workflow = (ROOT / '.github/workflows/build.yml').read_text()
        self.assertIn('run: bash tools/ci/build-sdk.sh', workflow)
        self.assertIn('run: python3 tests/ci/test_sdk_download.py', workflow)
        host = (ROOT / 'tools/ci/build-sdk.sh').read_text()
        self.assertIn('revision=7fc2640243284ecc44f4a9c3f749a61746ee02cb', host)
        self.assertIn('mktemp -d "$RUNNER_TEMP/', host)
        container = (ROOT / 'tools/ci/sdk-container.sh').read_text()
        self.assertIn('cd /builder\nbash /ci/sdk-setup.sh /ci/sdk-wget.sh\n'
                      'exec /bin/bash /entrypoint.sh', container)
        self.assertNotIn('export -f', container)
        self.assertIn('--volume "$workspace:/feed"', host)
        self.assertIn('--volume "$workspace:/artifacts"', host)
        self.assertNotIn('sha256sum', container)  # No copied or bypassed verification.
        self.assertNotIn('make ', container)  # No copied compilation process.


if __name__ == '__main__':
    unittest.main(verbosity=2)
