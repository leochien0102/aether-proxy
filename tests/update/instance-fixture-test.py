#!/usr/bin/env python3
"""Activation timestamps must stay newer than probes written by the Xray fixture."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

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
