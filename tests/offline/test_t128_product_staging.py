#!/usr/bin/env python3
"""Read/write-only staging checks; never start ucode, Xray, namespaces or sockets."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import t128_product_netns as product
import t128_stock_netns as stock


class Staging(unittest.TestCase):
    def test_real_modules_and_native_import_without_constant_patches(self):
        original_destinations = list(stock.DESTS)
        with tempfile.TemporaryDirectory(prefix='t128-stage-test-') as temporary:
            root = Path(temporary)
            guard = root / 'guard.so'
            guard.write_bytes(b'not loaded: staging-only fixture')
            staged = root / 'staged'
            worker = product.stage(staged, guard)
            manifest = json.loads((staged / 'manifest.json').read_text())
            self.assertEqual(manifest['guard_sha256'], hashlib.sha256(guard.read_bytes()).hexdigest())
            source = product.ROOT / 'aether-proxy/src/lib'
            self.assertEqual((staged / 'aetherproxy/const.uc').read_bytes(), (source / 'const.uc').read_bytes())
            for name in manifest['modules']:
                self.assertEqual(manifest['source_sha256'][name],
                                 hashlib.sha256((source / f'{name}.uc').read_bytes()).hexdigest())
                self.assertTrue((staged / f'aetherproxy/{name}.uc').exists())
            code = worker.read_text()
            self.assertIn('revoke.create(native,', code)
            self.assertIn(json.dumps(guard.stem), code)
            self.assertEqual(manifest['guard'], str(guard))
            self.assertNotIn('@T128_GUARD@', code)
            self.assertNotIn('native.tcp_commit(', code)
            self.assertNotIn('native.tcp_capture(', code)
            self.assertNotIn("from 'aetherproxy.", code)
            with self.assertRaises(FileExistsError):
                product.stage(staged, guard)  # do not overwrite an existing staging tree
        self.assertEqual(stock.DESTS, original_destinations)
        self.assertEqual(stock.DESTS, ['203.0.113.19', '203.0.113.20', '203.0.113.21'])

    def test_rollback_uses_one_nft_transaction(self):
        class Capture:
            def __init__(self):
                self.calls = []

            def run(self, *argv, input=None):
                self.calls.append((argv, input))

        capture = Capture()
        stock.policy(capture, tightened=False, replace=True)
        self.assertEqual(len(capture.calls), 1)
        argv, body = capture.calls[0]
        self.assertEqual(argv, ('nft', '-f', '-'))
        self.assertTrue(body.startswith('delete table ip t128\n'))
        self.assertIn(f'ip saddr {{ {stock.A}, {stock.B} }}', body)
        legacy = Capture()
        stock.policy(legacy)
        self.assertFalse(legacy.calls[0][1].startswith('delete table'))

    def test_context_uses_actual_lab_sources_and_interface(self):
        old, fresh = product.contexts()
        self.assertEqual(old['snapshot']['main']['lan_ifaces'], ['r'])
        self.assertEqual(old['snapshot']['hosts'][0]['ip'], [stock.A, stock.B])
        self.assertEqual(fresh['snapshot']['hosts'][0]['ip'], [stock.A])
        self.assertEqual(fresh['snapshot']['hosts'][0]['policy'], 'direct')
        self.assertEqual(fresh['snapshot']['hosts'][1]['ip'], [stock.B])
        self.assertEqual(fresh['snapshot']['hosts'][1]['policy'], 'proxy')
        self.assertEqual(old['runtime']['node_ip'], stock.E)


if __name__ == '__main__':
    unittest.main()
