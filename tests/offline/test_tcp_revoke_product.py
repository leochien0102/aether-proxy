#!/usr/bin/env python3
"""Local product controller tests; no network, root, Xray or native destroy.

UCODE=/path/to/ucode python3 -m unittest discover -s tests/offline \
    -p test_tcp_revoke_product.py -v
Native owner/ACK predicates are compiled locally; kernel/netns integration and
OpenWrt package compilation remain separate gates.
"""
import os
import atexit
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
LIB = ROOT / 'aether-proxy/src/lib'


class ProductCalls(unittest.TestCase):
    def test_luci_experimental_tcp(self):
        """Run the related LuCI contracts through the fixed offline gate."""
        node = shutil.which('node')
        self.assertIsNotNone(node, 'Node.js required for LuCI TCP regression')
        result = subprocess.run(
            [node, '--jitless', '--single-threaded', '--v8-pool-size=1',
             '--test', '--test-reporter=tap', '--test-name-pattern=T16\\.128|T16\\.4|T8\\.11b scenario 5',
             str(ROOT / 'tests/luci/advanced.test.js')],
            cwd=ROOT, text=True, capture_output=True, timeout=60)
        if result.returncode:
            atexit.register(print, 'LuCI TCP failure: ' + result.stdout + result.stderr)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertRegex(result.stdout, r'# skipped 0\b')
        self.assertRegex(result.stdout, r'# tests [1-9][0-9]*\b')

    def test_user_event_visibility(self):
        node = shutil.which('node')
        self.assertIsNotNone(node, 'Node.js required for LuCI event regression')
        result = subprocess.run(
            [node, '--jitless', '--max-old-space-size=64', '--single-threaded', '--v8-pool-size=1',
             str(ROOT / 'tests/offline/test_tcp_revoke_events.js')],
            text=True, capture_output=True, timeout=15)
        if result.returncode:
            atexit.register(print, 'event visibility failure: ' +
                            (result.stdout + result.stderr)[:1600].replace('\n', ' | '))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('TCP_REVOKE user event visibility: PASS', result.stdout)

    def test_native_batch_predicates(self):
        compiler = shutil.which('cc') or shutil.which('gcc') or shutil.which('clang')
        if not compiler:
            self.skipTest('C compiler unavailable: native batch tests NOT executed')
        with tempfile.TemporaryDirectory(prefix='tcp-batch-') as temporary:
            binary = Path(temporary) / 'test-tcp-observe'
            compiled = subprocess.run(
                [compiler, '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2',
                 str(ROOT / 'tests/offline/test_tcp_observe.c'), '-o', str(binary)],
                text=True, capture_output=True, timeout=30)
            if compiled.returncode:
                atexit.register(print, 'native compile failure: ' + compiled.stderr[-2000:])
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            result = subprocess.run([str(binary)], text=True, capture_output=True, timeout=10)
            if result.returncode:
                atexit.register(print, 'native predicate failure: ' + result.stdout + result.stderr)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('tcp-observe unit predicates: PASS', result.stdout)
            # The fixed gate can lack namespace privileges: report that evidence
            # explicitly, without mistaking the offline pass for a netns pass.
            compiled = subprocess.run(
                [compiler, '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2',
                 str(ROOT / 'tests/offline/tcp_commit_netns.c'), '-o', str(binary)],
                text=True, capture_output=True, timeout=30)
            if compiled.returncode:
                atexit.register(print, 'netns compile failure: ' + compiled.stderr[-2000:])
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            boxed = os.environ.get('T128_CI_NETNS') == '1'
            argv = [str(binary)]
            if boxed:
                # Only system utilities run as host root. Namespace uid/gid 0
                # map exclusively to the unprivileged runner, with no extra groups.
                uid, gid = os.getuid(), os.getgid()
                self.assertNotIn(0, (uid, gid), 'run unittest as the unprivileged runner')
                argv = ['/usr/bin/sudo', '-n', '/usr/bin/setpriv', '--clear-groups', '--no-new-privs',
                        '/usr/bin/unshare', '--map-users', f'0:{uid}:1', '--map-groups', f'0:{gid}:1',
                        '--setuid', '0', '--setgid', '0', '--net', '--pid', '--fork', '--mount-proc',
                        '--kill-child', str(binary), '--mapped-user']
            result = subprocess.run(argv, text=True, capture_output=True, timeout=20)
            atexit.register(print, result.stdout + result.stderr)
            self.assertIn(result.returncode, (0,) if boxed else (0, 77), result.stdout + result.stderr)
            if result.returncode == 0:
                self.assertIn('NETNS_MEASURED:', result.stdout)
            else:
                self.assertIn('NETNS_UNAVAILABLE:', result.stdout)

    def test_controller_and_proof(self):
        binary = os.environ.get('UCODE') or shutil.which('ucode')
        if not binary:
            self.skipTest('ucode unavailable: product call tests NOT executed')
        with tempfile.TemporaryDirectory(prefix='tcp-revoke-product-') as temporary:
            modules = Path(temporary) / 'aetherproxy'
            modules.mkdir()

            def imports(source):
                return re.sub(r"'aetherproxy\.([a-z0-9_.]+)'",
                              lambda m: "'" + str(modules / (m[1].replace('.', '/') + '.uc')) + "'",
                              source)

            for name in ('const', 'net', 'node_failover', 'schema', 'config', 'tcp_policy', 'tcp_revoke'):
                source = imports((LIB / f'{name}.uc').read_text())
                if name == 'net':
                    source = source.replace(
                        'export function range_parts(s) {',
                        "export function range_parts(s) {\n"
                        "\tif (s == 'T16.132-NO-DESTINATION-SCAN') die('destination table scanned');")
                (modules / f'{name}.uc').write_text(source)
            # Any accidental default reporter invocation fails instead of touching logd.
            (modules / 'log.uc').write_text("export function event() { die('unexpected real log boundary'); };\n")
            script = Path(temporary) / 'calls.uc'
            script.write_text(imports(Path(__file__).with_suffix('.uc').read_text()))
            result = subprocess.run([binary, '-S', str(script)], text=True, capture_output=True, timeout=30)
            if result.returncode:
                atexit.register(print, 'product failure: ' + result.stdout + result.stderr)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('product controller/proof: PASS', result.stdout)
            self.assertIn('T16.132: disable still-proxy, no destination scan', result.stdout)
            atexit.register(print, result.stdout)

    def test_production_wiring_boundaries(self):
        """Source guards, not a claim of executing daemon/uloop integration."""
        supervisor = (LIB / 'supervise.uc').read_text()
        spawn = supervisor.index('pid = proc.pid();')
        pin = supervisor.index('tcp_generation = opts.tcp_revoke.track(')
        self.assertLess(spawn, pin)
        self.assertLess(pin, supervisor.index("emit(cb, 'started'"))
        self.assertIn('opts.tcp_revoke.forget(tcp_generation)', supervisor)
        for filename, caller in (('daemon.uc', 'ctx.tcp_revoke'),
                                 ('reload.uc', 'daemon.ctx.tcp_revoke'),
                                 ('monitor.uc', 'daemon.ctx.tcp_revoke')):
            self.assertIn('tcp_revoke:', (LIB / filename).read_text())
            self.assertIn(caller, (LIB / filename).read_text())
        daemon = (LIB / 'daemon.uc').read_text()
        shutdown = daemon[daemon.index('function shutdown('):daemon.index('function retry_delay(')]
        self.assertLess(shutdown.index('apply.nft_delete('), shutdown.index('ctx.tcp_revoke.stop('))
        self.assertLess(shutdown.index('apply.route_del('), shutdown.index('ctx.tcp_revoke.stop('))
        self.assertLess(shutdown.index('ctx.tcp_revoke.stop('), shutdown.index('stop_children('))
        self.assertIn('if (normal_stop && ctx.tcp_revoke != null)', shutdown)
        self.assertIn('stop(table.ok && deleted.ok && routed.ok)', shutdown)
        reload = (LIB / 'reload.uc').read_text()
        apply_start = reload.index('let ticket = revoker == null')
        region = reload[apply_start:reload.index('steps.actions =', apply_start)]
        self.assertLess(region.index('revoker.prepare('), region.index('applied = apply_plan('))
        self.assertLess(region.index('applied = apply_plan('), region.index('revoker.finish(ticket, applied.ok'))
        self.assertIn('revoker.finish(ticket, false', region)
        native = (ROOT / 'aether-proxy/src/native/ucode-guard.c').read_text()
        self.assertIn('aether_tcp_owner_open(', native)
        self.assertNotIn('pidfd_getfd', native)
        self.assertNotIn('aether_tcp_observe(', native)


if __name__ == '__main__':
    unittest.main()
