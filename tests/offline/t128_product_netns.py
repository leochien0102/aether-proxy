#!/usr/bin/env python3
"""Real tcp_revoke.uc + native binding in a NEW user/net namespace, not daemon E2E.

UCODE=/absolute/path/to/ucode TCP_REVOKE_GUARD=/absolute/path/to/aetherproxy_guard.so \
XRAY=/absolute/path/to/stock/xray python3 tests/offline/t128_product_netns.py

No harness or downloads. Needs local ucode with fs/uloop, Python pidfd support,
unshare/nsenter/ip/nft/ss, TPROXY and SOCK_DESTROY permissions in user namespaces.
Optional read-only-source staging (does not run a network test):
TCP_REVOKE_GUARD=/absolute/path/to/aetherproxy_guard.so \
  python3 tests/offline/t128_product_netns.py --stage /tmp/t128-product-stage

The ucode worker owns/launches Xray, as required by the real direct-child pin.
Python owns independent client/oracle/nft coordination. After normal-stop revoke,
Xray is deliberately kept alive until explicit/direct controls are checked, then
cleaned up. Failed reload is an injected post-nft failure with verified rollback,
not execution of the complete daemon/reload transaction implementation.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import stat
import subprocess as sp
import sys
import tempfile
import time

import t128_stock_netns as base

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = str(Path(__file__).resolve())
# Production policy correctly skips 203.0.113/24. Use non-reserved destinations
# ONLY inside the empty isolated netns, with no default route or external link.
DESTS = ['203.0.114.19', '203.0.114.20', '203.0.114.21']
require, emit = base.require, base.emit


def install_fixture():
    # Only a running isolated fixture changes this process-local module state;
    # importing/staging this script must not change the legacy test defaults.
    base.DESTS = DESTS
    base.CASES = [(name, base.A, address, base.PORT) for name, address in zip(base.TARGETS, DESTS)] + [
        ('B-transparent', base.B, DESTS[0], base.PORT),
        ('A-direct', base.A, base.E, base.ECHO), ('A-explicit', base.A, base.R, base.SOCKS),
    ]


def executable(name):
    value = os.environ.get(name)
    require(value, f'{name} must name a local absolute executable')
    path = Path(value).expanduser().resolve(strict=True)
    require(path.is_file() and os.access(path, os.X_OK), f'{name} is not executable')
    os.environ[name] = str(path)
    return path


def guard_path():
    value = os.environ.get('TCP_REVOKE_GUARD')
    require(value, 'TCP_REVOKE_GUARD must name the locally compiled real guard.so')
    path = Path(value).expanduser().resolve(strict=True)
    require(path.is_file() and os.access(path, os.R_OK), 'guard.so is not readable')
    os.environ['TCP_REVOKE_GUARD'] = str(path)
    return path


def stage(directory, guard):
    """Copy actual sources, rewriting import locations only; no policy/constants mock."""
    directory = Path(directory).resolve()
    directory.mkdir(mode=0o700, parents=True, exist_ok=False)
    modules = directory / 'aetherproxy'
    modules.mkdir(mode=0o700)

    def imports(source):
        return re.sub(r"'aetherproxy\.([a-z0-9_.]+)'",
                      lambda m: json.dumps(str(modules / (m[1].replace('.', '/') + '.uc'))), source)

    names = ('const', 'net', 'node_failover', 'schema', 'config', 'tcp_policy', 'tcp_revoke')
    source_hashes = {}
    for name in names:
        source = ROOT / f'aether-proxy/src/lib/{name}.uc'
        source_hashes[name] = hashlib.sha256(source.read_bytes()).hexdigest()
        (modules / f'{name}.uc').write_text(imports(source.read_text()))
    # create(real_native, report) must use its reporter, not logd. No backend,
    # policy, reserved-address or port values are replaced.
    (modules / 'log.uc').write_text("export function event() { die('unexpected default logger'); };\n")
    worker = directory / 'worker.uc'
    source = Path(__file__).with_name('t128_product_controller.uc.in').read_text()
    worker.write_text(imports(source).replace("'@T128_GUARD@'", json.dumps(guard.stem)))
    manifest = {'worker': str(worker), 'guard': str(guard), 'modules': list(names),
                'source_rewrites': 'absolute imports only', 'source_sha256': source_hashes,
                'guard_sha256': hashlib.sha256(guard.read_bytes()).hexdigest(),
                'default_logger': 'must not be called'}
    (directory / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    return worker


def proc_fields(pid):
    return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()


def file_id(path):
    st = os.stat(path)
    return st.st_dev, st.st_ino


class FixtureChild:
    """A pinned worker-created child; signals are cleanup only, never the RST oracle."""
    def __init__(self, lab, pid, start):
        require(isinstance(pid, int) and pid > 1, 'bad fixture child PID')
        lab.guard()
        require(base.starttime(pid) == str(start), 'child generation changed before pidfd pin')
        require(base.identity('net', pid) == lab.net and base.identity('user', pid) == lab.user,
                'child not in this isolated lab')
        self.lab, self.pid, self.start = lab, pid, str(start)
        self.fd = os.pidfd_open(pid)
        try:
            require(base.starttime(pid) == self.start, 'child generation changed during pin')
        except Exception:
            self.close()
            raise

    def poll(self):
        return 0 if self.fd is None or select.select([self.fd], [], [], 0)[0] else None

    def send(self, sig):
        if self.poll() is not None:
            return
        self.lab.guard()
        require(base.starttime(self.pid) == self.start and
                base.identity('net', self.pid) == self.lab.net and
                base.identity('user', self.pid) == self.lab.user, 'refusing changed child cleanup')
        signal.pidfd_send_signal(self.fd, sig)

    def terminate(self):
        self.send(signal.SIGTERM)

    def kill(self):
        self.send(signal.SIGKILL)

    def wait(self, timeout=5):
        require(select.select([self.fd], [], [], timeout)[0], 'fixture child exit deadline exceeded')

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


class ProductLab(base.Lab):
    def __init__(self, original):
        self.worker = None
        self.enforce_exe = False
        super().__init__(original)

    def check_xray(self):
        super().check_xray()
        require(self.worker is not None, 'no real controller owner')
        self.worker.guard()
        require(int(proc_fields(self.xray.pid)[1]) == self.worker.process.pid,
                'Xray is not the tracked ucode direct child')
        if self.enforce_exe:
            require(file_id(f'/proc/{self.xray.pid}/exe') == self.worker.xray_exe,
                    'Xray executable identity changed')

    def cleanup(self):
        # Fallback if worker failed: still signal only our pinned recorded child,
        # while its keeper and worker are retained; never discover by name/PID file.
        try:
            if self.xray is not None:
                if self.xray.poll() is None:
                    self.xray.terminate()
                    if not select.select([self.xray.fd], [], [], 5)[0]:
                        self.xray.kill()
                    self.xray.wait()
                self.xray.close()
        finally:
            super().cleanup()


def contexts():
    old = {'snapshot': {'main': {'enabled': True, 'tcp_revoke': True, 'mode': 'global',
                                'port_scope': 'all', 'lan_ifaces': ['r'], 'unlisted_policy': 'direct'},
                        'hosts': [{'enabled': True, 'ip': [base.A, base.B], 'mac': [], 'policy': 'proxy'}],
                        'nodes': {}},
           'data': {'direct_ip4': []},
           'runtime': {'node_ip': base.E, 'restored': {'gfw4': [], 'udirect4': [], 'uproxy4': []}}}
    fresh = json.loads(json.dumps(old))
    fresh['snapshot']['hosts'] = [
        {'enabled': True, 'ip': [base.A], 'mac': [], 'policy': 'direct'},
        {'enabled': True, 'ip': [base.B], 'mac': [], 'policy': 'proxy'},
    ]
    return old, fresh


class Worker:
    def __init__(self, lab, original, directory, config, log):
        self.lab = lab
        self.xray_exe = file_id(os.environ['XRAY'])
        self.ucode_exe = file_id(os.environ['UCODE'])
        self.record = directory / 'child-identity.json'
        worker = stage(directory / 'staged', Path(os.environ['TCP_REVOKE_GUARD']))
        old, fresh = contexts()
        proof = {'lab_net': lab.net, 'lab_user': lab.user, 'original_net': original['net'],
                 'original_user': original['user'], 'uid': original['uid'],
                 'controller': os.getpid(), 'controller_start': base.starttime(os.getpid()),
                 'controller_exe': os.readlink('/proc/self/exe'),
                 'xray': os.environ['XRAY'], 'config': str(config), 'log': str(log),
                 'child_record': str(self.record), 'old': old, 'fresh': fresh}
        readfd, writefd = os.pipe()
        payload = json.dumps(proof).encode()
        require(len(payload) < 4096, 'proof exceeds atomic FIFO budget')
        try:
            require(os.write(writefd, payload) == len(payload), 'short proof write')
        finally:
            os.close(writefd)
        lab.guard()
        self.errors = (directory / 'worker.stderr').open('w+')
        try:
            module_args = ['-L', str(Path(os.environ['UCODE']).parent.parent / 'lib/ucode/*.so'),
                           '-L', str(guard_path().parent / '*.so')]
            self.process = sp.Popen([os.environ['UCODE'], *module_args, '-S', str(worker), '--', str(readfd)],
                                    stdin=sp.PIPE, stdout=sp.PIPE, stderr=self.errors,
                                    text=True, pass_fds=(readfd,))
        finally:
            os.close(readfd)
        lab.children.append(self.process)
        lab.worker = self
        self.start = base.starttime(self.process.pid)
        try:
            reply = base.read_event(self.process)
            require(reply['event'] == 'product_started' and reply['tracked'] is True,
                    f'controller did not pin its own Xray: {reply}')
            self.guard()
            lab.xray = FixtureChild(lab, reply['pid'], reply['start'])
            lab.xray_start = lab.xray.start
            require(int(proc_fields(lab.xray.pid)[1]) == self.process.pid, 'wrong child parent')
            emit('product_owner', worker=self.process.pid, xray=lab.xray.pid, start=lab.xray_start)
        except Exception:
            # The private record is written before native track/output; it only
            # permits cleanup of a worker-created generation, never capture/commit.
            if lab.xray is None and self.record.exists():
                recorded = json.loads(self.record.read_text())
                require(recorded['parent'] == self.process.pid and recorded['parent_start'] == self.start and
                        recorded['net'] == lab.net and recorded['user'] == lab.user,
                        'untrusted cleanup identity record')
                try:
                    lab.xray = FixtureChild(lab, recorded['pid'], recorded['start'])
                except FileNotFoundError:
                    pass
            self.errors.flush()
            emit('worker_diagnostics', text=Path(self.errors.name).read_text()[-8000:])
            raise

    def guard(self):
        self.lab.guard()
        require(self.process.poll() is None and base.starttime(self.process.pid) == self.start,
                'ucode worker exited or generation changed')
        require(int(proc_fields(self.process.pid)[1]) == os.getpid() and
                base.identity('net', self.process.pid) == self.lab.net and
                base.identity('user', self.process.pid) == self.lab.user and
                file_id(f'/proc/{self.process.pid}/exe') == self.ucode_exe,
                'ucode parent/namespace/executable mismatch')

    def request(self, op, **values):
        self.lab.check_xray()
        self.process.stdin.write(json.dumps({'op': op, **values}) + '\n')
        self.process.stdin.flush()
        reply = base.read_event(self.process, timeout=90)
        require(reply.get('event') == 'product_reply' and reply['op'] == op and reply['xray_alive'],
                f'controller operation failed: {reply}')
        self.lab.check_xray()
        emit('product_operation', op=op, reports=reply['reports'])
        return reply['reports']

    def close(self):
        self.guard()
        self.process.stdin.write('{"op":"quit"}\n')
        self.process.stdin.flush()
        reply = base.read_event(self.process, timeout=15)
        require(reply.get('event') == 'product_closed' and reply['child_exited'],
                f'controller child cleanup failed: {reply}')
        require(self.process.wait(timeout=5) == 0, 'worker cleanup returned failure')
        require(self.lab.xray.poll() is not None, 'worker reported exit but pinned child is alive')
        self.errors.close()


def policy(lab, tightened=False):
    # One atomic nft transaction, including rollback; never merge/append rules.
    base.policy(lab, tightened=tightened, replace=True)


def socket_rows(diag, lab, oracle, names):
    lab.check_xray()
    owned = base.owned_inodes(lab.xray.pid)
    expected = {(tuple(oracle[n]['local']), tuple(oracle[n]['peer'])) for n in names}
    rows = [r for r in diag.dump() if r['inode'] in owned and (r['local'], r['peer']) in expected]
    require(len(rows) == len(names) and {(r['local'], r['peer']) for r in rows} == expected,
            f'independent managed socket oracle differs: {rows}')
    return rows


def transparent_oracle(lab, oracle):
    lab.check_xray()
    owned = base.owned_inodes(lab.xray.pid)
    text = lab.run('ss', '-HnteO', '--inet-sockopt', 'state', 'established')
    found = []
    for line in text.splitlines():
        inode = re.search(r'\bino:(\d+)\b', line)
        if not inode or int(inode[1]) not in owned or not re.search(r'\btransparent\b', line):
            continue
        fields = line.split()
        found.append((base.endpoint(fields[2]), base.endpoint(fields[3])))
    expected = {(tuple(oracle[n]['local']), tuple(oracle[n]['peer']))
                for n in base.TARGETS + ['B-transparent']}
    require(len(found) == 4 and set(found) == expected,
            f'independent transparent A+B set differs: {found}')
    emit('product_transparent_exact', managed_count=4, sources=[base.A, base.B], raw=text)


def keys(rows):
    return {(r['family'], r['inode'], r['sockid']) for r in rows}


def ack(reports, phase, count):
    require(len(reports) == 1 and reports[0]['phase'] == phase, f'unexpected reports: {reports}')
    result = reports[0]['result']
    require(result['ok'] is True and result['state'] == 'complete' and result['error'] == 0 and
            result['destroyed'] == count and result['gone'] == 0 and result['uncertain'] == 0,
            f'not exact native success ACKs: {result}')
    require(len(result['items']) == count and all(i['state'] == 'destroyed' and i['error'] == 0 and
            i['sent'] is True and i['acked'] is True for i in result['items']), 'missing per-socket kernel ACK')


def scenarios(lab, worker, actor, oracle):
    diag = base.Diag(lab)
    try:
        initial = socket_rows(diag, lab, oracle, base.TARGETS + ['B-transparent'])
        transparent_oracle(lab, oracle)
        require(len({r['cookie'] for r in initial}) == 4, 'nonunique managed cookies')
        base.transact(actor, 'echo', names=base.TARGETS + base.CONTROLS)
        require(worker.request('prepare') == [], 'prepare unexpectedly touched native execution')
        old_rules = lab.run('nft', '-nn', 'list', 'table', 'ip', 't128')
        policy(lab, True)
        # Inject a later transaction failure, then restore the OLD rules before
        # finish(false), exactly the controller's rollback contract.
        policy(lab, False)
        require(lab.run('nft', '-nn', 'list', 'table', 'ip', 't128') == old_rules,
                'rollback did not restore the exact old rules')
        require(worker.request('failed_reload') == [], 'failed reload emitted a native result')
        base.transact(actor, 'echo', names=base.TARGETS + base.CONTROLS)
        require(keys(socket_rows(diag, lab, oracle, base.TARGETS + ['B-transparent'])) == keys(initial),
                'failed reload removed or replaced a managed socket')
        emit('product_failed_reload_PASS', unchanged_cookies=4, live_bidirectional=6,
             failure='injected after nft replacement; old table restored')

        require(worker.request('prepare') == [], 'prepare unexpectedly executed')
        policy(lab, True)
        base.transact(actor, 'new_flows_blocked')
        base.transact(actor, 'echo', names=base.TARGETS + base.CONTROLS)
        evidence = base.ss_evidence(lab)
        require(len(evidence) == 3 and {(r['local'], r['peer']) for r in evidence} ==
                {(tuple(oracle[n]['local']), tuple(oracle[n]['peer'])) for n in base.TARGETS},
                'independent transparent/A oracle differs')
        a_rows = socket_rows(diag, lab, oracle, base.TARGETS)
        b_rows = socket_rows(diag, lab, oracle, ['B-transparent'])
        ack(worker.request('successful_reload'), 'commit', 3)
        base.transact(actor, 'rst')
        base.transact(actor, 'echo', names=base.CONTROLS)
        remaining = keys(diag.dump())
        require(not keys(a_rows) & remaining and keys(b_rows) <= remaining,
                'success did not remove exactly old A while preserving B')
        lab.check_xray()
        emit('product_successful_reload_PASS', kernel_acks=3, rst_targets=base.TARGETS,
             surviving_bidirectional_controls=base.CONTROLS)

        # This is the production controller stop stage, deliberately BEFORE the
        # child exit, so an Xray termination cannot impersonate native success.
        lab.run('nft', 'delete', 'table', 'ip', 't128')
        lab.run('ip', 'rule', 'del', 'fwmark', '1', 'table', '100')
        lab.run('ip', 'route', 'flush', 'table', '100')
        require(not lab.run('nft', 'list', 'ruleset').strip(), 'test rules remain before stop')
        rules = json.loads(lab.run('ip', '-j', 'rule', 'show'))
        require(not any(str(r.get('table')) == '100' for r in rules), 'test policy rule remains')
        routes = json.loads(lab.run('ip', '-j', '-4', 'route', 'show', 'table', 'all'))
        require(not any(str(r.get('table')) == '100' for r in routes), 'test policy route remains')
        ack(worker.request('normal_stop', rules_removed=True), 'stop', 1)
        base.transact(actor, 'rst', names=['B-transparent'])
        base.transact(actor, 'echo', names=['A-direct', 'A-explicit'])
        require(not keys(initial) & keys(diag.dump()), 'an old managed transparent socket remains')
        lab.check_xray()
        emit('product_normal_stop_PASS', kernel_acks=1, rst_targets=['B-transparent'],
             surviving_bidirectional_controls=['A-direct', 'A-explicit'], xray_still_alive=True)
    finally:
        diag.sock.close()


def experiment(original):
    install_fixture()
    lab = ProductLab(original)
    server = None
    worker = None
    try:
        keeper = sp.Popen(['unshare', '-n', sys.executable, '-c',
                           'import sys; print("ready", flush=True); sys.stdin.read()'],
                          stdin=sp.PIPE, stdout=sp.PIPE, text=True)
        lab.children.append(keeper)
        require(select.select([keeper.stdout], [], [], 10)[0] and keeper.stdout.readline() == 'ready\n',
                'client namespace creation failed')
        lab.client_net, lab.client = base.identity('net', keeper.pid), keeper
        lab.guard()
        links = json.loads(lab.client_run('ip', '-j', 'link', 'show'))
        require([r['ifname'] for r in links] == ['lo'], 'client namespace not empty')
        lab.run('ip', 'link', 'add', 'r', 'type', 'veth', 'peer', 'name', 'c')
        lab.run('ip', 'link', 'set', 'c', 'netns', str(keeper.pid))
        lab.run('ip', 'addr', 'add', base.R + '/24', 'dev', 'r')
        for interface in ('r', 'lo'):
            lab.run('ip', 'link', 'set', interface, 'up')
        for address in (base.A, base.B):
            lab.client_run('ip', 'addr', 'add', address + '/24', 'dev', 'c')
        for interface in ('c', 'lo'):
            lab.client_run('ip', 'link', 'set', interface, 'up')
        lab.client_run('ip', 'route', 'add', 'default', 'via', base.R)
        lab.run('ip', 'addr', 'add', base.E + '/32', 'dev', 'lo')
        lab.run('ip', 'rule', 'add', 'fwmark', '1', 'table', '100')
        lab.run('ip', 'route', 'add', 'local', 'default', 'dev', 'lo', 'table', '100')
        base.policy(lab)
        lab.guard()
        server = base.echo_server()
        with tempfile.TemporaryDirectory(prefix='t128-product-') as temporary:
            directory = Path(temporary)
            config, log = directory / 'xray.json', directory / 'xray.log'
            config.write_text(json.dumps({
                'log': {'loglevel': 'warning'},
                'inbounds': [
                    {'tag': 'transparent', 'listen': '0.0.0.0', 'port': base.TPROXY,
                     'protocol': 'dokodemo-door', 'settings': {'network': 'tcp', 'followRedirect': True},
                     'streamSettings': {'sockopt': {'tproxy': 'tproxy'}}},
                    {'tag': 'explicit', 'listen': base.R, 'port': base.SOCKS, 'protocol': 'socks',
                     'settings': {'auth': 'noauth', 'udp': False}},
                ], 'outbounds': [{'protocol': 'freedom', 'settings': {'redirect': f'{base.E}:{base.ECHO}'}}],
            }))
            try:
                worker = Worker(lab, original, directory, config, log)
                for _ in range(100):
                    lab.check_xray()
                    listeners = lab.run('ss', '-Hltn')
                    if f':{base.TPROXY} ' in listeners and f':{base.SOCKS} ' in listeners:
                        break
                    time.sleep(.05)
                else:
                    raise RuntimeError('Xray listener readiness timeout')
                lab.enforce_exe = True
                lab.check_xray()
                readfd, writefd = os.pipe()
                try:
                    os.write(writefd, json.dumps({'client_net': lab.client_net, 'lab_net': lab.net,
                             'user': lab.user, 'original_net': original['net'], 'controller': os.getpid(),
                             'controller_start': base.starttime(os.getpid()),
                             'controller_exe': os.readlink('/proc/self/exe'), 'uid': original['uid']}).encode())
                finally:
                    os.close(writefd)
                try:
                    actor = sp.Popen(['nsenter', '-t', str(keeper.pid), '-n', sys.executable,
                                      SCRIPT, '--client', str(readfd)], stdin=sp.PIPE,
                                     stdout=sp.PIPE, text=True, pass_fds=(readfd,))
                finally:
                    os.close(readfd)
                lab.children.append(actor)
                ready = base.read_event(actor)
                require(ready['event'] == 'ready' and base.identity('net', actor.pid) == lab.client_net,
                        'wrong client actor namespace/readiness')
                oracle = ready['oracle']
                require(set(oracle) == set(base.TARGETS + base.CONTROLS), 'incomplete independent oracle')
                for name, source, address, port in base.CASES:
                    require(oracle[name]['local'] == [address, port] and oracle[name]['peer'][0] == source and
                            0 < oracle[name]['peer'][1] <= 65535, 'client oracle does not match fixture')
                emit('product_fixture', sources=[base.A, base.B], destinations=DESTS, port=base.PORT,
                     oracle=oracle, controller='real tcp_revoke.uc + real native binding')
                scenarios(lab, worker, actor, oracle)
            finally:
                if worker is not None:
                    require(worker.process.poll() is None, 'worker exited before explicit fixture cleanup')
                    worker.close()
                if log.exists():
                    emit('xray_log', text=log.read_text()[-16000:])
        return {'scenarios': ['failed_reload', 'successful_reload', 'normal_stop'],
                'scope': 'isolated real controller/native integration; NOT full daemon E2E or router evidence'}
    finally:
        if server is not None:
            server.close()
        lab.cleanup()


def launch():
    for name in ('XRAY', 'UCODE'):
        path = executable(name)
        emit('local_binary', kind=name, path=str(path), sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    guard = guard_path()
    emit('local_guard', path=str(guard), sha256=hashlib.sha256(guard.read_bytes()).hexdigest())
    for name in ('unshare', 'nsenter', 'ip', 'nft', 'ss'):
        require(shutil.which(name), f'missing local dependency {name}')
    require(hasattr(os, 'pidfd_open') and hasattr(signal, 'pidfd_send_signal'), 'Python pidfd APIs required')
    original = {'net': base.identity('net'), 'user': base.identity('user'), 'uid': os.geteuid()}
    readfd, writefd = os.pipe()
    try:
        os.write(writefd, json.dumps(original).encode())
    finally:
        os.close(writefd)
    os.set_inheritable(readfd, True)
    os.execvp('unshare', ['unshare', '-Urn', sys.executable, SCRIPT, '--lab', str(readfd)])


if __name__ == '__main__':
    try:
        if len(sys.argv) == 1:
            launch()
        elif len(sys.argv) == 3 and sys.argv[1] == '--stage':
            emit('staged_only', worker=str(stage(sys.argv[2], guard_path())), network_test_executed=False)
        elif len(sys.argv) == 3 and sys.argv[1] == '--lab':
            result = experiment(base.pipe_message(int(sys.argv[2])))
            emit('PASS', **result)
        elif len(sys.argv) == 3 and sys.argv[1] == '--client':
            proof = base.pipe_message(int(sys.argv[2]))
            require(int(proc_fields('self')[1]) == proof['controller'] and
                    os.readlink(f"/proc/{proof['controller']}/exe") == proof['controller_exe'],
                    'client launcher parent/executable mismatch')
            require(Path('/proc/self/uid_map').read_text().split() == ['0', str(proof['uid']), '1'],
                    'client not in the newly mapped user namespace')
            install_fixture()
            base.client_actor(proof)
        else:
            raise RuntimeError('invoke without internal arguments; --stage DIR only stages files')
    except Exception as error:
        emit('FAIL', error=f'{type(error).__name__}: {error}')
        sys.exit(1)
