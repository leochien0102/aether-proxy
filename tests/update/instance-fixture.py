#!/usr/bin/env python3
"""Named procd/proc fixture: package replacement leaves an unhealthy old daemon.

Successful init activation replaces its identity and publishes fresh health. Tests
for healthy package-hook replacements/no hook are in backend-recovery.uc instead.
"""
import json
import os
from pathlib import Path
import sys

root = Path(os.environ['UPDATE_INSTANCE_ROOT'])
state_file = Path(os.environ['UPDATE_STATE_FILE'])
record = root / 'instance-fixture.json'
try:
    saved = json.loads(record.read_text())
except FileNotFoundError:
    saved = {'pid': 1000, 'generation': 10, 'calls': []}
try:
    state = json.loads(state_file.read_text())
except FileNotFoundError:
    state = {'state': 'stopped'}
mode = sys.argv[1]
if mode == 'activate':
    saved['pid'] += 1
    saved['generation'] = max(saved['generation'] + 10,
                              state.get('started_at') or 0,
                              (state.get('last_probe') or {}).get('at') or 0) + 1
    state = {'state': 'running', 'started_at': saved['generation'],
             'last_probe': {'ok': True, 'at': saved['generation'] + 1}}
    state_file.write_text(json.dumps(state))
elif mode == 'list':
    calls_file = Path(os.environ['UPDATE_PACKAGE_CALLS'])
    calls = calls_file.read_text().splitlines() if calls_file.exists() else []
    added = calls[len(saved['calls']):] if calls[:len(saved['calls'])] == saved['calls'] else calls
    if any('/aether-proxy_' in c or '/aether-proxy-' in c or '/new-aether-proxy' in c for c in added):
        if state.get('state') not in ('stopped', 'error'):
            state.update(state='degraded', last_probe={'ok': False, 'at': max(
                saved['generation'] + 2, state.get('last_probe', {}).get('at', 0) + 1)})
            state_file.write_text(json.dumps(state))
    saved['calls'] = calls
    active = state.get('state') not in ('stopped', 'error')
    instance = {'running': False}
    if active:
        pid = saved['pid']
        proc = root / f'root/proc/{pid}'
        proc.mkdir(parents=True, exist_ok=True)
        (proc / 'stat').write_text(f'{pid} (fixture daemon) S ' + '0 ' * 18 + str(pid * 100) + '\n')
        (proc / 'cmdline').write_bytes(b'/usr/bin/ucode\0/usr/bin/aether-proxy\0daemon\0')
        instance = {'running': True, 'pid': pid, 'command': ['/usr/bin/aether-proxy', 'daemon']}
    print(json.dumps({'aether-proxy': {'instances': {'aether-proxy': instance}}}))
else:
    raise AssertionError(mode)
record.write_text(json.dumps(saved))
