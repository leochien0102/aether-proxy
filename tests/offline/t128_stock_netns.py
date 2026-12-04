#!/usr/bin/env python3
"""Debian 13 isolated stock-Xray experiment, NOT a product socket executor.

TCP_OBSERVE_HARNESS=/path/to/tcp-observe-harness XRAY=/path/to/stock/xray \
    python3 tests/offline/t128_stock_netns.py
Compile the native session harness per tcp_observe_harness.c before running.
Needs Python 3, unshare, nsenter, ip, nft, ss and enabled user/net namespaces.
No downloads, SSH, host-network fallback, ss -K, conntrack or Xray patches.
The native session sends SOCK_DESTROY ONLY after the controller proves exact
oracle equality and selects captured indices, in the new user+network namespace.
Python diag is read-only. Kernel refusal is a failed experiment, not success.
Run manually: intentionally not discovered by unittest or ordinary test runners.
"""

import errno
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import stat
import struct
import subprocess as sp
import sys
import tempfile
import threading
import time
import uuid

A, B, R, E = '10.77.0.2', '10.77.0.3', '10.77.0.1', '198.51.100.22'
DESTS = ['203.0.113.19', '203.0.113.20', '203.0.113.21']
PORT, TPROXY, SOCKS, ECHO = 443, 15000, 1080, 24443
TARGETS = ['A-target-1', 'A-target-2', 'A-target-3']
CONTROLS = ['B-transparent', 'A-direct', 'A-explicit']
CASES = [(name, A, address, PORT) for name, address in zip(TARGETS, DESTS)] + [
    ('B-transparent', B, DESTS[0], PORT), ('A-direct', A, E, ECHO),
    ('A-explicit', A, R, SOCKS),
]
SCRIPT = str(Path(__file__).resolve())


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def emit(event, **fields):
    print(json.dumps(dict(event=event, **fields), sort_keys=True), flush=True)


def identity(kind, pid='self'):
    return os.readlink(f'/proc/{pid}/ns/{kind}')


def recv_exact(sock, size):
    data = b''
    while len(data) < size:
        part = sock.recv(size - len(data))
        require(part, 'unexpected EOF')
        data += part
    return data


def recv_line(sock):
    data = b''
    while not data.endswith(b'\n'):
        data += recv_exact(sock, 1)
        require(len(data) <= 1024, 'oversized echo frame')
    return data


def roundtrip(sock):
    # Exercise both application directions, including a server-originated frame.
    payload = b'C:' + uuid.uuid4().hex.encode() + b'\n'
    sock.sendall(payload)
    require(recv_line(sock) == payload, 'client->server->client echo mismatch')
    challenge = recv_line(sock)
    require(challenge.startswith(b'S:') and len(challenge) == 35, 'bad server challenge')
    sock.sendall(challenge)
    require(recv_line(sock) == b'OK\n', 'server->client->server echo mismatch')


def pipe_message(fd):
    require(fd > 2 and stat.S_ISFIFO(os.fstat(fd).st_mode), 'missing inherited isolation pipe')
    with os.fdopen(fd) as channel:
        return json.load(channel)


def client_actor(proof):
    # Even accidental direct --client invocation must not open host-network sockets.
    require(identity('net') == proof['client_net'] and identity('user') == proof['user'],
            'client actor namespace identity mismatch')
    require(proof['client_net'] != proof['lab_net'] and proof['client_net'] != proof['original_net'],
            'client actor is not in the newly created client namespace')
    require(starttime(proof['controller']) == proof['controller_start'], 'controller PID changed')
    require(identity('net', proof['controller']) == proof['lab_net'] and
            identity('user', proof['controller']) == proof['user'], 'controller isolation lost')
    sockets, oracle = {}, {}
    try:
        for name, source, address, port in CASES:
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            sockets[name] = sock
            sock.settimeout(5)
            sock.bind((source, 0))
            sock.connect((address, port))
            if name == 'A-explicit':
                sock.sendall(b'\x05\x01\x00')
                require(recv_exact(sock, 2) == b'\x05\x00', 'SOCKS auth negotiation failed')
                sock.sendall(b'\x05\x01\x00\x01' + socket.inet_aton(E) + struct.pack('!H', ECHO))
                head = recv_exact(sock, 4)
                require(head[:3] == b'\x05\x00\x00', 'SOCKS CONNECT failed')
                size = {1: 4, 4: 16}.get(head[3])
                if head[3] == 3:
                    size = recv_exact(sock, 1)[0]
                require(size is not None, 'invalid SOCKS address type')
                recv_exact(sock, size + 2)
            roundtrip(sock)
            oracle[name] = {'peer': [source, sock.getsockname()[1]], 'local': [address, port]}
        emit('ready', oracle=oracle)
        for line in sys.stdin:
            command = json.loads(line)
            if command['op'] == 'echo':
                for name in command['names']:
                    roundtrip(sockets[name])
                emit('echo', names=command['names'], bidirectional=True)
            elif command['op'] == 'new_flows_blocked':
                for address in DESTS:
                    with socket.socket() as sock:
                        sock.settimeout(3)
                        sock.bind((A, 0))
                        try:
                            sock.connect((address, PORT))
                        except OSError as error:
                            require(error.errno in (errno.ECONNREFUSED, errno.ECONNRESET),
                                    f'new A flow failed without explicit rejection: {error}')
                        else:
                            raise RuntimeError('new A transparent flow still connects')
                emit('new_flows_blocked', destinations=DESTS)
            elif command['op'] == 'rst':
                names = command.get('names', TARGETS)
                require(isinstance(names, list) and names and len(set(names)) == len(names) and
                        set(names) <= set(sockets), 'invalid fixture RST selection')
                results = {}
                for name in names:
                    try:
                        data = sockets[name].recv(1)
                    except OSError as error:
                        require(error.errno == errno.ECONNRESET, f'{name}: not RST: {error}')
                        results[name] = 'ECONNRESET'
                    else:
                        raise RuntimeError(f'{name}: expected RST, got {data!r}')
                emit('rst', results=results)
            else:
                raise RuntimeError('unknown client command')
    finally:
        for sock in sockets.values():
            sock.close()


def read_event(process, timeout=30):
    # All child protocol output is one flushed JSON line per request.
    require(select.select([process.stdout], [], [], timeout)[0], 'child response deadline exceeded')
    line = process.stdout.readline()
    require(line, f'child exited unexpectedly (status {process.poll()})')
    return json.loads(line)


class Lab:
    def __init__(self, original):
        self.net = identity('net')
        self.user = identity('user')
        require(self.net != original['net'] and self.user != original['user'],
                'refusing: both user and network namespaces must be newly created')
        require(os.geteuid() == 0, 'expected mapped namespace root')
        mapping = Path('/proc/self/uid_map').read_text().split()
        require(mapping == ['0', str(original['uid']), '1'], 'unexpected user namespace mapping')
        self.netfd = os.open('/proc/self/ns/net', os.O_RDONLY)
        self.userfd = os.open('/proc/self/ns/user', os.O_RDONLY)
        owner = fcntl.ioctl(self.netfd, 0xb701)  # nsfs NS_GET_USERNS
        try:
            require(os.fstat(owner).st_ino == os.fstat(self.userfd).st_ino,
                    'network namespace is not owned by the newly created user namespace')
        finally:
            os.close(owner)
        self.client = None
        self.client_net = None
        self.xray = None
        self.xray_start = None
        self.lock = None
        self.children = []
        # No mutating command runs until fresh namespace contents are verified.
        links = json.loads(self.run('ip', '-j', 'link', 'show'))
        require([link['ifname'] for link in links] == ['lo'], 'network namespace is not empty')
        require(not json.loads(self.run('ip', '-j', 'route', 'show', 'table', 'all')),
                'unexpected routes in fresh network namespace')
        require(not self.run('nft', 'list', 'ruleset').strip(), 'unexpected preexisting nft rules')
        emit('isolation', parent=original, lab_net=self.net, lab_user=self.user)

    def guard(self):
        require(identity('net') == self.net and identity('user') == self.user,
                'namespace identity changed; refusing operation')
        require(os.fstat(self.netfd).st_ino == os.stat('/proc/self/ns/net').st_ino,
                'pinned network namespace identity mismatch')
        require(os.fstat(self.userfd).st_ino == os.stat('/proc/self/ns/user').st_ino,
                'pinned user namespace identity mismatch')
        if self.client is not None:
            require(self.client.poll() is None, 'client namespace keeper died')
            require(identity('net', self.client.pid) == self.client_net, 'client namespace changed')
            require(self.client_net != self.net, 'client must have a separate network namespace')
            require(identity('user', self.client.pid) == self.user, 'client user namespace mismatch')

    def run(self, *args, input=None):
        self.guard()
        try:
            return sp.check_output(args, input=input, text=True, timeout=15, stderr=sp.PIPE)
        except sp.CalledProcessError as error:
            raise RuntimeError(f'lab command {args!r} exited {error.returncode}: {error.stderr}') from error

    def client_run(self, *args):
        self.guard()
        return self.run('nsenter', '-t', str(self.client.pid), '-n', *args)

    def check_xray(self):
        self.guard()
        require(self.xray is not None and self.xray.poll() is None, 'Xray is not alive')
        require(identity('net', self.xray.pid) == self.net, 'Xray network namespace mismatch')
        require(identity('user', self.xray.pid) == self.user, 'Xray user namespace mismatch')
        require(starttime(self.xray.pid) == self.xray_start, 'Xray PID reused')

    def cleanup(self):
        # Terminate only Popen objects created by this controller; never kill by name.
        for process in reversed(self.children):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except sp.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
        if self.lock is not None:
            os.close(self.lock)
        os.close(self.netfd)
        os.close(self.userfd)


def starttime(pid):
    return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[19]


def owned_inodes(pid):
    result = set()
    for fd in Path(f'/proc/{pid}/fd').iterdir():
        try:
            target = os.readlink(fd)
        except FileNotFoundError:
            continue
        match = re.fullmatch(r'socket:\[(\d+)\]', target)
        if match:
            result.add(int(match[1]))
    return result


def endpoint(text):
    address, port = text.rsplit(':', 1)
    ip = ipaddress.ip_address(address.strip('[]'))
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return str(ip), int(port)


def ss_evidence(lab):
    lab.check_xray()
    owners = owned_inodes(lab.xray.pid)
    text = lab.run('ss', '-HnteO', '--inet-sockopt', 'state', 'established')
    rows = []
    for line in text.splitlines():
        inode = re.search(r'\bino:(\d+)\b', line)
        if not inode or int(inode[1]) not in owners:
            continue
        fields = line.split()
        local, peer = endpoint(fields[2]), endpoint(fields[3])
        # Match the exact sockopt token, not a substring such as not-transparent.
        transparent = bool(re.search(r'\btransparent\b', line))
        if transparent and peer[0] == A:
            rows.append({'inode': int(inode[1]), 'local': local, 'peer': peer})
    rows.sort(key=lambda row: row['inode'])
    emit('ss_evidence', xray_pid=lab.xray.pid, owned_inodes=sorted(owners),
         selected=rows, raw=text)
    return rows


class Diag:
    """Independent read-only lab oracle; no Python destroy path."""
    def __init__(self, lab):
        lab.guard()
        self.lab = lab
        self.sock = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 4)
        self.sock.settimeout(5)
        self.sock.bind((0, 0))
        self.seq = 0

    def messages(self, kind, flags, body):
        require(kind == 20 and flags == 0x301, 'Python diag is dump-only')
        self.lab.check_xray()
        self.seq += 1
        packet = struct.pack('=IHHII', 16 + len(body), kind, flags, self.seq, 0) + body
        require(self.sock.sendto(packet, (0, 0)) == len(packet), 'short netlink send')
        while True:
            data, ancillary, msgflags, sender = self.sock.recvmsg(1 << 20)
            require(sender[0] == 0 and not ancillary and not msgflags & socket.MSG_TRUNC,
                    'invalid/truncated netlink sender or packet')
            at = 0
            while at < len(data):
                require(len(data) - at >= 16, 'short netlink header')
                size, message, replyflags, seq, pid = struct.unpack_from('=IHHII', data, at)
                require(size >= 16 and at + size <= len(data) and seq == self.seq,
                        'invalid netlink length/sequence')
                require(not replyflags & 0x10, 'interrupted diagnostic dump')
                payload = data[at + 16:at + size]
                at += (size + 3) & ~3
                if message == 2:  # NLMSG_ERROR, including success ACK
                    require(len(payload) >= 4, 'short netlink error')
                    error = struct.unpack_from('=i', payload)[0]
                    if error:
                        raise OSError(-error, os.strerror(-error))
                    raise RuntimeError('unexpected dump ACK')
                if message == 3:
                    require(kind == 20 and len(payload) >= 4 and struct.unpack_from('=i', payload)[0] == 0,
                            'invalid dump completion')
                    return
                require(message == 20 and kind == 20, 'unexpected netlink response')
                yield payload

    def dump(self):
        result = []
        for family in (socket.AF_INET, socket.AF_INET6):
            sockid = b'\x00' * 40 + b'\xff' * 8
            body = struct.pack('=BBBBI', family, socket.IPPROTO_TCP, 0, 0, 1 << 1) + sockid
            for data in self.messages(20, 0x301, body):
                require(len(data) >= 72 and data[0] == family and data[1] == 1, 'invalid TCP diag record')
                sport, dport = struct.unpack_from('!HH', data, 4)
                width = 4 if family == socket.AF_INET else 16
                local = socket.inet_ntop(family, data[8:8 + width])
                peer = socket.inet_ntop(family, data[24:24 + width])
                result.append({'family': family, 'sockid': data[4:52],
                               'cookie': data[44:52].hex(),
                               'local': endpoint(f'[{local}]:{sport}'),
                               'peer': endpoint(f'[{peer}]:{dport}'),
                               'inode': struct.unpack_from('=I', data, 68)[0]})
        return result

def policy(lab, tightened=False, replace=False):
    sources = B if tightened else f'{A}, {B}'
    destinations = ', '.join(DESTS)
    # Existing transparent sockets retain their fast path after successful tightening.
    rule = f'''table ip t128 {{
 chain pre {{
  type filter hook prerouting priority mangle; policy accept;
  iifname "r" ip daddr {{ {destinations} }} tcp dport {PORT} socket transparent 1 meta mark set 1 accept
  iifname "r" ip saddr {{ {sources} }} ip daddr {{ {destinations} }} tcp dport {PORT} tproxy to :{TPROXY} meta mark set 1 accept
  iifname "r" ip saddr {A} ip daddr {{ {destinations} }} tcp dport {PORT} reject with tcp reset
 }}
}}
'''
    if tightened or replace:
        rule = 'delete table ip t128\n' + rule
    lab.run('nft', '-f', '-', input=rule)


def echo_server():
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind((E, ECHO))
    listener.listen(32)

    def serve(conn):
        with conn:
            conn.settimeout(60)
            try:
                while True:
                    data = recv_line(conn)
                    require(data.startswith(b'C:'), 'bad client echo frame')
                    challenge = b'S:' + uuid.uuid4().hex.encode() + b'\n'
                    conn.sendall(data + challenge)
                    require(recv_line(conn) == challenge, 'server challenge echo mismatch')
                    conn.sendall(b'OK\n')
            except (OSError, RuntimeError):
                # EOF/reset at teardown is expected; client checks every live transaction.
                return

    def accept():
        while True:
            try:
                conn, _ = listener.accept()
            except OSError:
                return
            threading.Thread(target=serve, args=(conn,), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()
    return listener


def transact(actor, op, **fields):
    actor.stdin.write(json.dumps(dict(op=op, **fields)) + '\n')
    actor.stdin.flush()
    event = read_event(actor)
    require(event['event'] == op, f'unexpected client reply: {event}')
    emit('client_evidence', **{k: v for k, v in event.items() if k != 'event'}, operation=op)
    return event


def native_evidence(lab, expected_identity, oracle, records, selected):
    """Native returns ALL managed transparent sockets; A is a lab-only filter."""
    lab.check_xray()
    proof_read, proof_write = os.pipe()
    try:
        os.write(proof_write, ' '.join(str(value) for value in expected_identity).encode())
    finally:
        os.close(proof_write)
    try:
        process = sp.Popen([os.environ['TCP_OBSERVE_HARNESS'], '--lab', str(proof_read)],
                           stdin=sp.PIPE, stdout=sp.PIPE, text=True, pass_fds=(proof_read,))
    finally:
        os.close(proof_read)
    lab.children.append(process)
    reply = read_event(process)
    require('rows' in reply, f'native capture failed: {reply}')
    rows = reply['rows']
    managed_names = TARGETS + ['B-transparent']
    expected = {(tuple(oracle[name]['local']), tuple(oracle[name]['peer']))
                for name in managed_names}
    diag_keys = {(row['family'], row['inode'], row['sockid']) for row in records}
    for row in rows:
        require(row['family'] in (socket.AF_INET, socket.AF_INET6), 'native family invalid')
        raw_id = bytes.fromhex(row['sockid'])
        require(len(raw_id) == 48 and row['cookie'] == raw_id[40:48].hex(),
                'native original sockid/cookie invalid')
        require((row['family'], row['inode'], raw_id) in diag_keys,
                'native full sockid/inode differs from independent diag')
        row['local'] = endpoint(f"[{row['local'][0]}]:{row['local'][1]}")
        row['peer'] = endpoint(f"[{row['peer'][0]}]:{row['peer'][1]}")
    require(len(rows) == 4 and {(r['local'], r['peer']) for r in rows} == expected,
            f'native managed transparent set differs from A+B oracle: {rows}')
    targets = [row for row in rows if row['peer'][0] == A]
    controls = [row for row in rows if row['peer'][0] == B]
    require(len(targets) == 3 and len(controls) == 1,
            'native must identify both A targets and managed B control')
    require({(r['family'], r['inode'], bytes.fromhex(r['sockid'])) for r in targets} ==
            {(r['family'], r['inode'], r['sockid']) for r in selected},
            'native A-filtered original sockids differ from three destroy targets')
    lab.check_xray()
    emit('native_readonly_exact', managed=rows, a_targets=len(targets),
         b_managed_controls=len(controls), borrows_xray_fds=False)
    require(sorted(row['index'] for row in rows) == list(range(len(rows))),
            'native capture indices are not unique/complete')
    return process, [row['index'] for row in targets]


def native_commit(lab, process, indices):
    lab.check_xray()
    require(lab.lock is not None, 'independent oracle gate not locked')
    process.stdin.write('COMMIT ' + str(len(indices)) + ' ' + ' '.join(map(str, indices)) + '\n')
    process.stdin.flush()
    reply = read_event(process, timeout=90)
    emit('native_commit_result', result=reply)
    require(reply['state'] == 'complete' and reply['destroyed'] == 3 and
            reply['gone'] == 0 and reply['uncertain'] == 0 and reply['error'] == 0,
            f'native destroy not fully ACKed: {reply}')
    require(len(reply['items']) == 3 and [item['index'] for item in reply['items']] == indices and
            all(item['state'] == 'destroyed' and item['sent'] and item['acked'] and item['error'] == 0
                for item in reply['items']), 'invalid native per-socket ACK results')
    require(process.wait(timeout=5) == 0, 'native commit harness failed')


def experiment(original):
    lab = Lab(original)
    server = diag = None
    try:
        # Keeper's stdin lifetime owns the client network namespace.
        keeper_code = 'import sys; print("ready", flush=True); sys.stdin.read()'
        keeper = sp.Popen(['unshare', '-n', sys.executable, '-c', keeper_code],
                          stdin=sp.PIPE, stdout=sp.PIPE, text=True)
        lab.children.append(keeper)
        require(select.select([keeper.stdout], [], [], 10)[0] and keeper.stdout.readline() == 'ready\n',
                'client namespace creation failed')
        lab.client_net = identity('net', keeper.pid)
        lab.client = keeper
        lab.guard()
        links = json.loads(lab.client_run('ip', '-j', 'link', 'show'))
        require([row['ifname'] for row in links] == ['lo'], 'client namespace is not empty')
        lab.run('ip', 'link', 'add', 'r', 'type', 'veth', 'peer', 'name', 'c')
        lab.run('ip', 'link', 'set', 'c', 'netns', str(keeper.pid))
        lab.run('ip', 'addr', 'add', R + '/24', 'dev', 'r')
        for interface in ('r', 'lo'):
            lab.run('ip', 'link', 'set', interface, 'up')
        for address in (A, B):
            lab.client_run('ip', 'addr', 'add', address + '/24', 'dev', 'c')
        for interface in ('c', 'lo'):
            lab.client_run('ip', 'link', 'set', interface, 'up')
        lab.client_run('ip', 'route', 'add', 'default', 'via', R)
        lab.run('ip', 'addr', 'add', E + '/32', 'dev', 'lo')
        lab.run('ip', 'rule', 'add', 'fwmark', '1', 'table', '100')
        lab.run('ip', 'route', 'add', 'local', 'default', 'dev', 'lo', 'table', '100')
        policy(lab)
        lab.guard()
        server = echo_server()
        with tempfile.TemporaryDirectory(prefix='t128-stock-') as directory:
            config = Path(directory) / 'xray.json'
            config.write_text(json.dumps({
                'log': {'loglevel': 'warning'},
                'inbounds': [
                    {'tag': 'transparent', 'listen': '0.0.0.0', 'port': TPROXY,
                     'protocol': 'dokodemo-door', 'settings': {'network': 'tcp', 'followRedirect': True},
                     'streamSettings': {'sockopt': {'tproxy': 'tproxy'}}},
                    {'tag': 'explicit', 'listen': R, 'port': SOCKS, 'protocol': 'socks',
                     'settings': {'auth': 'noauth', 'udp': False}},
                ],
                'outbounds': [{'protocol': 'freedom', 'settings': {'redirect': f'{E}:{ECHO}'}}],
            }), encoding='utf-8')
            with (Path(directory) / 'xray.log').open('w+') as log:
                xray = sp.Popen([os.environ['XRAY'], 'run', '-c', str(config)], stdout=log, stderr=log)
                lab.xray = xray
                lab.children.append(xray)
                lab.xray_start = starttime(xray.pid)
                # Save expected identity at launch, never rediscover it at observation time.
                xray_exe = os.stat(f'/proc/{xray.pid}/exe')
                xray_net = os.stat(f'/proc/{xray.pid}/ns/net')
                xray_expected = (xray.pid, lab.xray_start, xray_exe.st_dev, xray_exe.st_ino,
                                 xray_net.st_dev, xray_net.st_ino)
                try:
                    for _ in range(100):
                        lab.check_xray()
                        listeners = lab.run('ss', '-Hltn')
                        if f':{TPROXY} ' in listeners and f':{SOCKS} ' in listeners:
                            break
                        time.sleep(.05)
                    else:
                        raise RuntimeError('Xray listener readiness timeout')
                    actor_read, actor_write = os.pipe()
                    try:
                        os.write(actor_write, json.dumps({
                            'client_net': lab.client_net, 'lab_net': lab.net, 'user': lab.user,
                            'original_net': original['net'], 'controller': os.getpid(),
                            'controller_start': starttime(os.getpid()),
                        }).encode())
                    finally:
                        os.close(actor_write)
                    try:
                        actor = sp.Popen(['nsenter', '-t', str(keeper.pid), '-n', sys.executable,
                                          SCRIPT, '--client', str(actor_read)], stdin=sp.PIPE,
                                         stdout=sp.PIPE, text=True, pass_fds=(actor_read,))
                    finally:
                        os.close(actor_read)
                    lab.children.append(actor)
                    ready = read_event(actor)
                    require(ready['event'] == 'ready', 'client failed to prepare oracle')
                    require(identity('net', actor.pid) == lab.client_net, 'actor namespace mismatch')
                    oracle = ready['oracle']
                    require(set(oracle) == set(TARGETS + CONTROLS), 'incomplete oracle')
                    for name, source, address, port in CASES:
                        require(oracle[name]['local'] == [address, port] and
                                oracle[name]['peer'][0] == source and
                                0 < oracle[name]['peer'][1] <= 65535, 'oracle case identity mismatch')
                    emit('oracle', connections=oracle, xray_pid=xray.pid, xray_start=lab.xray_start)
                    transact(actor, 'echo', names=TARGETS + CONTROLS)
                    policy(lab, tightened=True)
                    transact(actor, 'new_flows_blocked')
                    transact(actor, 'echo', names=TARGETS + CONTROLS)
                    expected = {(tuple(oracle[n]['local']), tuple(oracle[n]['peer'])) for n in TARGETS}
                    evidence = ss_evidence(lab)
                    detected = {(row['local'], row['peer']) for row in evidence}
                    require(detected == expected and len(evidence) == 3,
                            f'ss ownership/transparent/A selection differs from oracle: {evidence}')
                    diag = Diag(lab)
                    records = diag.dump()
                    selected = [row for row in records if row['inode'] in {r['inode'] for r in evidence}]
                    require(len(selected) == 3 and {(r['local'], r['peer']) for r in selected} == expected,
                            'netlink/PID/inode/tuple intersection differs from oracle')
                    require(len({r['cookie'] for r in selected}) == 3,
                            'target cookies are not unique')
                    native_process, native_indices = native_evidence(lab, xray_expected, oracle, records, selected)
                    # Re-read all evidence immediately before granting the lab-local gate.
                    require(ss_evidence(lab) == evidence, 'socket evidence changed before destroy')
                    lab.lock = os.open('/proc/self/ns/net', os.O_RDONLY)
                    emit('selection_exact', sockets=[{k: v for k, v in row.items() if k != 'sockid'}
                                                     for row in selected], false_positive=0, false_negative=0)
                    native_commit(lab, native_process, native_indices)
                    transact(actor, 'rst')
                    transact(actor, 'echo', names=CONTROLS)
                    remaining = diag.dump()
                    require(not any(row['cookie'] == old['cookie'] and row['family'] == old['family']
                                    for row in remaining for old in selected), 'destroyed socket still established')
                    emit('PASS', rst_targets=TARGETS, surviving_bidirectional_controls=CONTROLS,
                         scope='temporary netns experiment only; not target-router capability evidence')
                finally:
                    if xray.poll() is None:
                        xray.terminate()
                        try:
                            xray.wait(timeout=5)
                        except sp.TimeoutExpired:
                            xray.kill()
                            xray.wait(timeout=5)
                    log.flush()
                    log.seek(0)
                    emit('xray_log', text=log.read()[-16000:])
    finally:
        if diag:
            diag.sock.close()
        if server:
            server.close()
        lab.cleanup()


def launch():
    require('XRAY' in os.environ, 'XRAY must name a local stock Xray binary; no substitute server')
    binary = Path(os.environ['XRAY']).expanduser().resolve(strict=True)
    require(binary.is_file() and os.access(binary, os.X_OK), 'XRAY is not executable')
    os.environ['XRAY'] = str(binary)
    require('TCP_OBSERVE_HARNESS' in os.environ, 'compile and supply TCP_OBSERVE_HARNESS first')
    harness = Path(os.environ['TCP_OBSERVE_HARNESS']).expanduser().resolve(strict=True)
    require(harness.is_file() and os.access(harness, os.X_OK), 'native session harness is not executable')
    os.environ['TCP_OBSERVE_HARNESS'] = str(harness)
    emit('native_harness', path=str(harness), sha256=hashlib.sha256(harness.read_bytes()).hexdigest())
    for tool in ('unshare', 'nsenter', 'ip', 'nft', 'ss'):
        require(shutil.which(tool), f'missing tool: {tool}')
    emit('binary', path=str(binary), sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
         provenance='caller-supplied XRAY; stock provenance must be reviewed externally')
    original = {'net': identity('net'), 'user': identity('user'), 'uid': os.geteuid()}
    # Private inherited pipe, not user-provided namespace identity arguments.
    readfd, writefd = os.pipe()
    os.set_inheritable(readfd, True)
    os.write(writefd, json.dumps(original).encode())
    os.close(writefd)
    os.execvp('unshare', ['unshare', '-Urn', sys.executable, SCRIPT, '--lab', str(readfd)])


if __name__ == '__main__':
    try:
        if len(sys.argv) == 1:
            launch()
        elif len(sys.argv) == 3 and sys.argv[1] == '--client':
            # Actor opens only lab-client sockets; never configures or destroys anything.
            client_actor(pipe_message(int(sys.argv[2])))
        elif len(sys.argv) == 3 and sys.argv[1] == '--lab':
            experiment(pipe_message(int(sys.argv[2])))
        else:
            raise RuntimeError('invoke without internal arguments')
    except Exception as error:
        emit('FAIL', error=f'{type(error).__name__}: {error}')
        sys.exit(1)
