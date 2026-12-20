#!/usr/bin/env python3
"""Linux test ownership primitives, not a gate scheduler. See README.md."""
import contextlib
import ctypes
import fcntl
import hashlib
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time


@contextlib.contextmanager
def tree_lock(root):
    """Nonblocking canonical-tree lock. Never unlink a flock inode."""
    key = hashlib.sha256(os.fsencode(Path(root).resolve())).hexdigest()
    directory = Path('/tmp') / f'aether-test-locks-{os.getuid()}'
    directory.mkdir(mode=0o700, exist_ok=True)
    with (directory / key).open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError(f'test tree already locked: {Path(root).resolve()}') from None
        yield


def _children(pid):
    try:
        direct = [int(p) for p in Path(f'/proc/{pid}/task/{pid}/children').read_text().split()]
    except FileNotFoundError:
        return []
    return direct


def _freeze(pid, handles):
    # Parent is already stopped (or is this supervisor, which does not reap
    # during collection). Its children cannot be reaped/reused before pidfd_open.
    for child in _children(pid):
        if child in handles:
            continue
        try:
            fd = os.pidfd_open(child)
            handles[child] = fd
            signal.pidfd_send_signal(fd, signal.SIGSTOP)
            while True:
                state = Path(f'/proc/{child}/stat').read_text().rsplit(')', 1)[1].split()[0]
                if state in ('T', 't', 'Z', 'X'):
                    break
                time.sleep(.001)
        except (ProcessLookupError, FileNotFoundError):
            # Exiting children can disappear even while their parent is stopped.
            fd = handles.pop(child, None)
            if fd is not None:
                os.close(fd)
            continue
        _freeze(child, handles)


def _reap():
    while True:
        try:
            if os.waitpid(-1, os.WNOHANG)[0] == 0:
                return
        except ChildProcessError:
            return


def _supervise(timeout, argv):
    # A dedicated subreaper owns double-fork/setsid daemons, never sibling jobs.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
        raise OSError(ctypes.get_errno(), 'prctl subreaper')
    stopped = []
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda number, frame: stopped.append(number))
    base = Path(os.environ.get('TMPDIR') or '/tmp').resolve()
    root = Path(__file__).resolve().parents[2]
    if base == root or root in base.parents:
        base = Path('/tmp')
    with tempfile.TemporaryDirectory(prefix='aether-test-', dir=base) as tmp:
        env = dict(os.environ, TMPDIR=tmp)
        # Full gate opts in after bootstrap; also cover direct native ucode calls
        # used by fault-injection suites, not only tests/host/ucode's wrapper.
        if env.get('AETHER_PROXY_TEST_UCI_ISOLATE'):
            library = Path(env['AETHER_PROXY_TEST_UCI_ISOLATE'])
            if not library.is_file():
                raise RuntimeError(f'missing host UCI isolation library: {library}')
            delta = Path(tmp) / 'uci-delta'
            delta.mkdir()
            env.update(AETHER_PROXY_TEST_UCI_DIR=str(delta),
                       LD_PRELOAD=str(library) + (':' + env['LD_PRELOAD'] if env.get('LD_PRELOAD') else ''),
                       LD_LIBRARY_PATH=str(library.parent) + (':' + env['LD_LIBRARY_PATH'] if env.get('LD_LIBRARY_PATH') else ''))
        child = subprocess.Popen(argv, env=env, start_new_session=True)
        deadline = time.monotonic() + timeout
        try:
            while child.poll() is None and not stopped and time.monotonic() < deadline:
                time.sleep(.02)
            rc = 128 + stopped[0] if stopped else child.poll()
            if rc is None:
                rc = 124
        finally:
            # Freeze top-down before killing. Never open a pidfd from a stale
            # recursive snapshot: a running parent could reap/reuse that PID.
            while _children(os.getpid()):
                handles = {}
                try:
                    while True:
                        count = len(handles)
                        _freeze(os.getpid(), handles)
                        if len(handles) == count:
                            break
                    for fd in handles.values():
                        try:
                            signal.pidfd_send_signal(fd, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                finally:
                    for fd in handles.values():
                        os.close(fd)
                child.wait()
                _reap()
                time.sleep(.01)
        return rc if rc >= 0 else 128 - rc


class Process:
    """One owned session; stdout/stderr should be files, not undrained PIPEs."""
    def __init__(self, argv, *, timeout, **kwargs):
        self.process = subprocess.Popen(
            [sys.executable, '-B', str(Path(__file__).resolve()), '_supervise', str(timeout), *map(str, argv)],
            start_new_session=True, **kwargs)

    def wait(self):
        return self.process.wait()

    def close(self):
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
        self.process.wait()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


@contextlib.contextmanager
def signal_cleanup():
    """Main-thread scope: unwind contexts on INT/TERM; restore caller handlers."""
    def stop(number, frame):
        raise SystemExit(128 + number)
    previous = {sig: signal.signal(sig, stop) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        yield
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


if __name__ == '__main__':
    if sys.argv[1] == '_supervise':
        sys.exit(_supervise(float(sys.argv[2]), sys.argv[3:]))
    if sys.argv[1] == 'run':
        with signal_cleanup(), Process(sys.argv[3:], timeout=float(sys.argv[2])) as owned:
            sys.exit(owned.wait())
    raise SystemExit('usage: isolation.py run SECONDS COMMAND [ARG ...]')
