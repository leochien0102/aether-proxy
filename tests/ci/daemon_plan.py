#!/usr/bin/env python3
"""Daemon's shared serial manifest and flat full-gate work units."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

SCRIPTS = (
    'raw-log-burst', 'raw-log-dup', 'raw-log-noise', 'raw-log', 'logfilter',
    'supervise-log', 'start-stop', 'stop-state', 'stop-during-xray-restart',
    'pending-requests', 'instance-owner', 'usage-persist', 'usage-lifecycle',
    'stopping-unit', 'version-gate', 'engine-selection', 'engine-upstream-compat',
    'missing-events', 'config-recovery', 'startup-state-lock', 'hup-cleanup-lock',
)
# Original-tree serial measurements supplied by the controller (seconds).
SECONDS = (2.08, 5.33, 2.28, 26.46, .78, 7.48, 40.20, 35.99, 8.48,
           20.81, 26.02, 13.72, 61.97, .11, 76.93, 57.25, 20.90,
           8.86, 3.24, 11.56, 8.34)


def busybox_selected(env):
    return env.get('RAW_LOG_BUSYBOX', '0') == '1' or shutil.which('busybox', path=env.get('PATH')) is not None


def python_tasks(env):
    result = []
    for script in SCRIPTS:
        argv = [sys.executable, '-B', f'tests/daemon/{script}.py']
        if script in SCRIPTS[:2]:
            for variant in range(2 if busybox_selected(env) else 1):
                result.append((f'daemon-{script}-{variant}',
                               ['env', f'RAW_LOG_BUSYBOX={variant}', *argv]))
        else:
            result.append((f'daemon-{script}', argv))
    return result


def expand(plan, env):
    result = []
    for name, argv in plan:
        if name == 'daemon' and argv == ['bash', 'tests/daemon/run.sh']:
            result.extend(python_tasks(env))
            result.append((name, [*argv, '--bash-only']))
        else:
            result.append((name, argv))
    return result


def duration(name):
    if name == 'daemon':
        return 88.53
    for script, seconds in zip(SCRIPTS, SECONDS):
        if name == f'daemon-{script}' or name in (f'daemon-{script}-0', f'daemon-{script}-1'):
            return seconds
    # Controller p2 measurements; monitor, not reload, is the second longest suite.
    return {'update': 189, 'monitor': 173, 'cli': 150, 'reload': 98,
            'unit': 72, 'node': 63, 'luci': 50, 'rpcd': 45, 'probe': 43,
            'sub': 26, 'status': 21, 'schedule': 20, 'daemon_plan': 19,
            'job': 15, 'offline': 8, 'stats': 7, 'full': 6,
            'isolation': 5, 'rules': 4}.get(name, 0)


if __name__ == '__main__':
    root = Path(__file__).resolve().parents[2]
    for _, argv in python_tasks(os.environ):
        rc = subprocess.call(argv, cwd=root)
        if rc:
            sys.exit(rc)
