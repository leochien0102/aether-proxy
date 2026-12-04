"""Use real host ucode/gzip, replacing only the fixed procfs fixture path."""
import gzip
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MODULE = ROOT / 'aether-proxy/src/lib/tcp_capability.uc'
SYS_MODULE = ROOT / 'aether-proxy/src/lib/sys.uc'
SYMS = b'CONFIG_INET_DIAG=y\nCONFIG_INET_TCP_DIAG=y\nCONFIG_INET_DIAG_DESTROY=y\n'


class CapabilityStream(unittest.TestCase):
    def test_real_decoder(self):
        with tempfile.TemporaryDirectory() as tmp:
            gz = Path(tmp) / 'config.gz'
            script = Path(tmp) / 'probe.uc'
            script.write_text(MODULE.read_text().replace('/proc/config.gz', str(gz))
                              .replace("'aetherproxy.sys'", "'fixture_sys'"))
            (Path(tmp) / 'fixture_sys.uc').write_text(
                SYS_MODULE.read_text().replace('/proc/config.gz', str(gz)))
            for label, payload, expected in [
                ('symbols beyond pipe capacity', gzip.compress(b'# filler\n' * 30000 + SYMS), 'supported'),
                ('duplicate at end', gzip.compress(SYMS + b'# filler\n' * 30000 + SYMS), 'unknown'),
                ('destroy disabled', gzip.compress(SYMS.replace(b'DESTROY=y', b'DESTROY=n')), 'unsupported'),
                ('truncated trailer', gzip.compress(SYMS)[:-5], 'error'),
                ('over size limit', gzip.compress(SYMS + b'x' * 4000000), 'unknown'),
            ]:
                with self.subTest(label=label):
                    gz.write_bytes(payload)
                    got = subprocess.run([ROOT / 'tests/host/ucode', '-L', tmp + '/*.uc', '-e', 'import {current} from "probe"; print(current().status);'], capture_output=True, text=True, timeout=8)
                    self.assertEqual(got.returncode, 0, got.stderr)
                    self.assertEqual(got.stdout, expected, got.stderr)


if __name__ == '__main__':
    unittest.main()
