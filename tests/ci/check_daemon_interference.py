#!/usr/bin/env python3
"""Opt-in real overlap regression; not part of the quick/full gate task list.

Run pending requests alongside real UCI writers and direct-native callers once.
All original assertions run unchanged. This is not a retry or a timing gate.
"""
from contextlib import ExitStack
import json
import os
import subprocess
from pathlib import Path
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from full import ROOT, evidence
from isolation import Process, signal_cleanup, tree_lock


def main():
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1', KEEP_TMP='0',
               AETHER_PROXY_TEST_UCI_ISOLATE=str(ROOT / 'tests/host/prefix/lib/uci-isolate.so'),
               AETHER_PROXY_TEST_LOGFILTER=str(ROOT / 'aether-proxy/files/aether-proxy-logfilter.awk'),
               AETHER_PROXY_TEST_RAW_LOG_COLLECTOR=str(ROOT / 'aether-proxy/files/aether-proxy-rawlog.sh'))
    # Also builds the pinned-ABI test interposer when the host cache predates it.
    subprocess.run([str(ROOT / 'tests/host/ucode'), '-e', "import * as uci from 'uci';"], check=True)
    plan = [('pending', [sys.executable, '-B', 'tests/daemon/pending-requests.py']),
            ('node', ['bash', 'tests/node/run.sh']),
            ('sub', ['bash', 'tests/sub/run.sh']),
            ('upstream', [sys.executable, '-B', 'tests/daemon/engine-upstream-compat.py']),
            ('unit', ['tests/host/ucode', 'tests/run.uc'])]
    with signal_cleanup(), tree_lock(ROOT), tempfile.TemporaryDirectory(prefix='daemon-overlap-') as tmp, ExitStack() as stack:
        active = {}
        for name, argv in plan:
            log = stack.enter_context((Path(tmp) / (name + '.log')).open('wb'))
            owned = stack.enter_context(Process(argv, timeout=180, cwd=ROOT, env=env, stdout=log, stderr=log))
            active[name] = (owned, time.monotonic())
        failed = False
        while active:
            for name, (owned, began) in list(active.items()):
                if owned.process.poll() is None:
                    continue
                rc = owned.wait()
                text = (Path(tmp) / (name + '.log')).read_text(errors='replace')
                print(json.dumps({'name': name, 'exit_code': rc, 'seconds': round(time.monotonic() - began, 3),
                                  'counts': evidence(text)}, ensure_ascii=False), flush=True)
                if rc:
                    print(text, flush=True)
                failed |= rc != 0
                del active[name]
            if failed:
                return 1
            if active:
                time.sleep(.02)
    return 0


if __name__ == '__main__':
    sys.exit(main())
