#!/usr/bin/env python3
"""Activation timestamps must stay newer than probes written by the Xray fixture."""
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile

# Removed policy anchors must not survive in any source-slicing fixture.
repository = Path(__file__).resolve().parents[2]
moved = ('wait_seconds', 'poll_seconds', 'wait_limit', 'monotonic_seconds',
         'wait_for', 'service_state', 'backend_instance', 'backend_diagnostic',
         'backend_healthy', 'backend_same', 'backend_preserve', 'backend_check',
         'backend_verify')
for fixture in (repository / 'tests').rglob('*'):
    if fixture.suffix not in ('.uc', '.py', '.sh') or not fixture.is_file():
        continue
    text = fixture.read_text()
    for name in moved:
        anchor = re.compile(r'''['"](?:\\n)?function ''' + name + r'\(')
        assert not anchor.search(text), (fixture, 'stale recovery policy anchor', name)
makefile = (repository / 'aether-proxy/Makefile').read_text()
assert '$(CP) $(PKG_BUILD_DIR)/lib/. $(1)/usr/share/ucode/aetherproxy/' in makefile
assert (repository / 'aether-proxy/src/lib/update_recovery.uc').is_file()
print('PASS backend module: no stale policy anchors; package installs the complete lib directory')

with tempfile.TemporaryDirectory(prefix='aether-update-instance-') as directory:
    root = Path(directory)
    state_file = root / 'state.json'
    previous = {'state': 'running', 'started_at': 1_700_000_000,
                'last_probe': {'ok': True, 'at': 1_800_000_000}}
    state_file.write_text(json.dumps(previous))
    env = dict(os.environ, UPDATE_INSTANCE_ROOT=str(root), UPDATE_STATE_FILE=str(state_file))
    for _ in range(3):
        subprocess.run(['python3', str(Path(__file__).with_name('instance-fixture.py')), 'activate'],
                       env=env, check=True, capture_output=True)
        current = json.loads(state_file.read_text())
        assert current['started_at'] > previous['started_at'], (previous, current)
        assert current['started_at'] > previous['last_probe']['at'], (previous, current)
        assert current['last_probe']['at'] >= current['started_at'], current
        previous = current
print('PASS backend fixture: epoch probe and repeated activation stay monotonic')
