#!/usr/bin/env python3
"""Repeatable quick checks: python3 -B tests/ci/test_isolation.py (no scheduler)."""
import errno
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request
from unittest.mock import patch

sys.dont_write_bytecode = True
from isolation import Process, _freeze, signal_cleanup, tree_lock

ROOT = Path(__file__).resolve().parents[2]
SELF = Path(__file__).resolve()
ISOLATION = SELF.with_name('isolation.py')


def ready(path, process=None):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if path.exists():
            return path.read_text()
        if process is not None and process.poll() is not None:
            raise AssertionError(f'child exited before ready: {process.returncode}')
        time.sleep(.01)
    raise AssertionError(f'readiness timeout: {path}')


def tree_fixture(marker, finish):
    # Deliberately escape the command's session and double-fork. The supervisor
    # must adopt this daemon, not discover it by name or by a global PID scan.
    if os.fork() == 0:
        os.setsid()
        if os.fork() != 0:
            os._exit(0)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        tmp = Path(os.environ['TMPDIR'])
        (tmp / 'daemon-residue').write_text('owned')
        data = json.dumps({'pid': os.getpid(), 'tmp': str(tmp), 'pgid': os.getpgrp()})
        pending = Path(str(marker) + '.new')
        pending.write_text(data)
        pending.replace(marker)
        while True:
            time.sleep(1)
    ready(Path(marker))
    if not finish:
        while True:
            time.sleep(1)


class IsolationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='isolation-check-')
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)

    def assert_clean(self, data):
        self.assertFalse(Path(f'/proc/{data["pid"]}').exists(), data)
        self.assertFalse(Path(data['tmp']).exists(), data)

    def test_freeze_continues_after_each_disappearing_child(self):
        for stage in ('open', 'stop', 'stat'):
            for error in (ProcessLookupError, FileNotFoundError):
                with self.subTest(stage=stage, error=error):
                    handles = {}
                    def open_pid(pid):
                        if pid == 11 and stage == 'open':
                            raise error()
                        return pid + 100
                    def send(fd, sig):
                        self.assertEqual(sig, signal.SIGSTOP)
                        if fd == 111 and stage == 'stop':
                            raise error()
                    def stat(path):
                        if str(path) == '/proc/11/stat' and stage == 'stat':
                            raise error()
                        return '22 (fixture) T'
                    with patch('isolation._children', side_effect=lambda pid: [11, 22] if pid == 1 else []), \
                         patch('isolation.os.pidfd_open', side_effect=open_pid) as opened, \
                         patch('isolation.signal.pidfd_send_signal', side_effect=send) as sent, \
                         patch('isolation.Path.read_text', autospec=True, side_effect=stat), \
                         patch('isolation.os.close') as closed:
                        _freeze(1, handles)
                        self.assertEqual(handles, {22: 122})
                        self.assertEqual([call.args[0] for call in opened.call_args_list], [11, 22])
                        self.assertEqual(sent.call_args_list[-1].args, (122, signal.SIGSTOP))
                        self.assertEqual([call.args[0] for call in closed.call_args_list],
                                         [] if stage == 'open' else [111])

    def test_freeze_does_not_swallow_permission_errors(self):
        for stage in ('open', 'stop', 'stat'):
            with self.subTest(stage=stage):
                handles = {}
                with patch('isolation._children', return_value=[11]), \
                     patch('isolation.os.pidfd_open', side_effect=PermissionError() if stage == 'open' else None,
                           return_value=111), \
                     patch('isolation.signal.pidfd_send_signal',
                           side_effect=PermissionError() if stage == 'stop' else None), \
                     patch('isolation.Path.read_text', side_effect=PermissionError()):
                    with self.assertRaises(PermissionError):
                        _freeze(1, handles)
                # The supervisor's finally owns every successfully opened fd.
                self.assertEqual(handles, {} if stage == 'open' else {11: 111})

    def test_timeout_and_normal_exit_reap_daemons(self):
        for finish, expected in ((False, 124), (True, 0)):
            marker = self.base / str(finish)
            with Process([sys.executable, '-B', SELF, '_tree', marker, str(int(finish))], timeout=1) as owned:
                data = json.loads(ready(marker, owned.process))
                self.assertNotEqual(data['pgid'], owned.process.pid)
                self.assertEqual(owned.wait(), expected)
            self.assert_clean(data)

    def test_int_term_unwind_without_touching_bystander(self):
        bystander = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'], start_new_session=True)
        self.addCleanup(lambda: (bystander.kill(), bystander.wait()) if bystander.poll() is None else None)
        for sig in (signal.SIGINT, signal.SIGTERM):
            marker = self.base / sig.name
            controller = subprocess.Popen([sys.executable, '-B', ISOLATION, 'run', '20',
                                           sys.executable, '-B', SELF, '_tree', marker, '0'], start_new_session=True)
            self.addCleanup(lambda p=controller: (p.kill(), p.wait()) if p.poll() is None else None)
            data = json.loads(ready(marker, controller))
            controller.send_signal(sig)
            self.assertEqual(controller.wait(timeout=8), 128 + sig)
            self.assert_clean(data)
            self.assertIsNone(bystander.poll())

    def test_context_exception_cleans(self):
        marker = self.base / 'exception'
        with self.assertRaisesRegex(ValueError, 'intentional'):
            with Process([sys.executable, '-B', SELF, '_tree', marker, '0'], timeout=10) as owned:
                data = json.loads(ready(marker, owned.process))
                raise ValueError('intentional')
        self.assert_clean(data)

    def test_canonical_lock_contention_and_release(self):
        root = self.base / 'tree'
        root.mkdir()
        alias = self.base / 'alias'
        alias.symlink_to(root, target_is_directory=True)
        marker = self.base / 'locked'
        holder = subprocess.Popen([sys.executable, '-B', SELF, '_lock', root, marker])
        self.addCleanup(lambda: (holder.kill(), holder.wait()) if holder.poll() is None else None)
        ready(marker, holder)
        with self.assertRaisesRegex(RuntimeError, 'already locked'):
            with tree_lock(alias):
                self.fail('alias acquired a held tree')
        with tree_lock(self.base / 'other-tree'):
            pass
        # TMPDIR must not change the lock identity.
        attempt = subprocess.run([sys.executable, '-B', SELF, '_try_lock', alias],
                                 env=dict(os.environ, TMPDIR=str(self.base)), timeout=5)
        self.assertEqual(attempt.returncode, 23)
        holder.send_signal(signal.SIGTERM)
        self.assertEqual(holder.wait(timeout=5), 143)
        with tree_lock(root):
            pass
        holder = subprocess.Popen([sys.executable, '-B', SELF, '_lock', root, self.base / 'locked-again'])
        ready(self.base / 'locked-again', holder)
        holder.kill()
        holder.wait(timeout=5)
        with tree_lock(alias):
            pass

    def test_servers_hold_ports_redirect_and_cleanup_under_noise(self):
        marker = self.base / 'servers'
        noise = subprocess.Popen([sys.executable, '-B', SELF, '_ports'])
        self.addCleanup(lambda: (noise.terminate(), noise.wait()) if noise.poll() is None else None)
        script = r'''
set -eu
ROOT=$1
T=$(mktemp -d "$TMPDIR/http.XXXXXX")
PIDS=()
mkdir "$T/ch"
printf payload > "$T/ch/probe"
source "$ROOT/tests/update/servers.sh"
start_http http1 "$T/ch"
start_http http2 "$T/ch"
start_http http3 "$T/ch" "$PORT1"
printf '%s %s %s %s\n' "$PORT1" "$PORT2" "$PORT3" "$T" > "$2.new"
mv "$2.new" "$2"
while :; do sleep 1; done
'''
        with Process(['bash', '-c', script, 'bash', ROOT, marker], timeout=15) as owned:
            values = ready(marker, owned.process).split()
            ports = list(map(int, values[:3]))
            self.assertEqual(len(set(ports)), 3)
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            for port in ports:
                with opener.open(f'http://127.0.0.1:{port}/probe', timeout=2) as response:
                    self.assertEqual(response.read(), b'payload')
                with socket.socket() as contender:
                    with self.assertRaises(OSError) as error:
                        contender.bind(('127.0.0.1', port))
                    self.assertEqual(error.exception.errno, errno.EADDRINUSE)
            server_tmp = Path(values[3])
        self.assertFalse(server_tmp.exists())
        for port in ports:
            with socket.socket() as released:
                released.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                released.bind(('127.0.0.1', port))
        self.assertIsNone(noise.poll())

    def test_update_entry_signal_removes_servers_and_scratch(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            log = self.base / f'update-{sig.name}.log'
            with log.open('w') as output:
                entry = subprocess.Popen(['bash', str(ROOT / 'tests/update/run.sh')],
                                         cwd=ROOT, env=dict(os.environ, TMPDIR=str(self.base)),
                                         stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
                self.addCleanup(lambda p=entry: (p.kill(), p.wait()) if p.poll() is None else None)
                deadline = time.monotonic() + 8
                while True:
                    fixtures = list(self.base.glob('aether-test-*/aether-update.*/http3.port'))
                    if fixtures:
                        break
                    self.assertIsNone(entry.poll(), log.read_text())
                    self.assertLess(time.monotonic(), deadline, log.read_text())
                    time.sleep(.01)
                fixture = fixtures[0].parent
                scratch = fixture.parent
                ports = [int((fixture / f'http{i}.port').read_text()) for i in (1, 2, 3)]
                self.assertNotIn(ROOT, fixture.parents)
                entry.send_signal(sig)
                self.assertEqual(entry.wait(timeout=8), 128 + sig, log.read_text())
            self.assertFalse(scratch.exists())
            for port in ports:
                with socket.socket() as released:
                    released.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    released.bind(('127.0.0.1', port))

    def test_server_start_failure_is_not_ready(self):
        script = r'''
ROOT=$1; T=$2; PIDS=()
source "$ROOT/tests/update/servers.sh"
python3() { command python3 -c 'raise SystemExit(7)'; }
start_http http1 "$T" && exit 99
for p in "${PIDS[@]}"; do wait "$p" || :; done
'''
        with Process(['bash', '-c', script, 'bash', ROOT, self.base], timeout=5,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as owned:
            self.assertEqual(owned.wait(), 0)
        self.assertFalse((self.base / 'http1.port').exists())

    def test_repo_tmpdir_is_not_used(self):
        marker = self.base / 'tmpdir'
        with Process([sys.executable, '-B', SELF, '_tree', marker, '1'], timeout=5,
                     env=dict(os.environ, TMPDIR=str(ROOT / 'tests'))) as owned:
            data = json.loads(ready(marker, owned.process))
            self.assertNotIn(ROOT, Path(data['tmp']).parents)
            self.assertEqual(owned.wait(), 0)
        self.assert_clean(data)

    def test_real_private_capture_cases_with_global_tmp_noise(self):
        noise = subprocess.Popen([sys.executable, '-B', SELF, '_noise'])
        self.addCleanup(lambda: (noise.terminate(), noise.wait()) if noise.poll() is None else None)
        log = self.base / 'unit.log'
        with log.open('w') as output:
            with Process([ROOT / 'tests/host/ucode', ROOT / 'tests/run.uc', 'unit/sys_run_private'],
                         timeout=45, cwd=ROOT, stdout=output, stderr=subprocess.STDOUT) as owned:
                rc = owned.wait()
        text = log.read_text()
        self.assertEqual(rc, 0, text)
        self.assertIn('7 passed, 0 failed, 0 skipped', text)
        self.assertIsNone(noise.poll())


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '_tree':
        tree_fixture(Path(sys.argv[2]), bool(int(sys.argv[3])))
    elif len(sys.argv) > 1 and sys.argv[1] == '_lock':
        with signal_cleanup(), tree_lock(sys.argv[2]):
            Path(sys.argv[3]).write_text('ready')
            while True:
                time.sleep(1)
    elif len(sys.argv) > 1 and sys.argv[1] == '_try_lock':
        try:
            with tree_lock(sys.argv[2]):
                pass
        except RuntimeError:
            sys.exit(23)
    elif len(sys.argv) > 1 and sys.argv[1] == '_ports':
        while True:
            with socket.socket() as sock:
                sock.bind(('127.0.0.1', 0))
    elif len(sys.argv) > 1 and sys.argv[1] == '_noise':
        with signal_cleanup():
            while True:
                with tempfile.TemporaryDirectory(prefix='aether-proxy-run.noise-', dir='/tmp'), \
                     tempfile.TemporaryDirectory(prefix='aether-proxy-sys.noise-', dir='/tmp'):
                    time.sleep(.002)
    else:
        unittest.main()
