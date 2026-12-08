"""Verify real published DNS waits; the child intentionally owns no listeners."""
import json
from pathlib import Path
import subprocess
import tempfile

from run import fixture, ROOT

with tempfile.TemporaryDirectory() as tmp:
    root, _ = fixture(Path(tmp), [])
    current = root / 'var/run/aether-proxy/current'
    current.mkdir(parents=True)
    (current / 'chinadns.conf').write_text('bind-addr 127.0.0.1\nbind-port 31053\n')
    for monitor in (True, False):
        args = '' if monitor else ', null, {timeout_ms: C.DNS_RELOAD_READY_MS}'
        script = '''import * as r from 'aetherproxy.xray_ready'; import * as C from 'aetherproxy.const'; import * as u from 'uloop'; u.init(); let t=clock(true); let result=r.published_dns({root: %s}, {pid:()=>123}%s); let e=clock(true); print(sprintf('%%J', {result, ms:(e[0]-t[0])*1000+(e[1]-t[1])/1000000}));''' % (json.dumps(str(root)), args)
        got = json.loads(subprocess.check_output([ROOT / 'tests/host/ucode', '-e', script], timeout=20))
        expected = 5000 if monitor else 10000
        assert got['result']['ok'] is False and expected-100 <= got['ms'] < expected+2000, got
        detail = got['result']['detail']
        assert ('within 5 seconds' if monitor else 'within 10000 ms') in detail, got
        print(expected, got)
