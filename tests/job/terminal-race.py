#!/usr/bin/env python3
"""Pause a test-only copy immediately after a real job-file read; no production hooks."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
UC = ROOT / 'tests/host/ucode'
SOURCE = ROOT / 'aether-proxy/src/lib/job.uc'

with tempfile.TemporaryDirectory(prefix='terminal-', dir=ROOT / 'tests/job') as tmp:
    t = Path(tmp)
    modules = t / 'modules/aetherproxy'
    modules.mkdir(parents=True)
    text = SOURCE.read_text().replace("let text = fs.readfile(path);", """let text = fs.readfile(path);
    if (getenv('RACE_GATE') != null && !race_paused) {
        race_paused = true;
        let ready = fs.open(getenv('RACE_GATE') + '.ready', 'w');
        ready.write(path); ready.close();
        let gate = fs.open(getenv('RACE_GATE'), 'r'); gate.read(1); gate.close();
    }""")
    (modules / 'race.uc').write_text('let race_paused = false;\n' + text)
    driver = t / 'driver.uc'
    driver.write_text("""import * as job from 'aetherproxy.race';
import * as fs from 'fs';
let opts = { run_dir: ARGV[1], sys_root: ARGV[2], bin_dir: ARGV[3] };
let result = ARGV[0] == 'status' ? job.status(ARGV[4], opts) : job.start(['probe', 'nodes'], opts);
print(sprintf('%J', result));
exit(result.ok ? 0 : 1);
""")
    worker = t / 'worker.uc'
    worker.write_text("import * as job from 'aetherproxy.job'; exit(job.run_worker(ARGV[2]));\n")
    failures = []
    for mode in ('status', 'launch'):
        for outcome in ('ok', 'failed'):
            case = t / (mode + '-' + outcome)
            run = case / 'run'
            jobs = run / 'jobs'
            jobs.mkdir(parents=True)
            binary = case / 'bin'
            binary.mkdir()
            child_gate = case / 'child'
            read_gate = case / 'read'
            os.mkfifo(child_gate)
            os.mkfifo(read_gate)
            startup = case / 'startup'
            os.mkfifo(startup)
            # Real worker runs the unchanged production module; its child waits on a FIFO.
            stub = binary / 'aether-proxy'
            stub.write_text(f'''#!/bin/sh
if [ "$1" = job ]; then
    {('read token < "' + str(startup) + '"') if mode == 'launch' else ':'}
    exec "{UC}" "{worker}" -- "$@"
fi
printf ready > "{case}/child.ready"
read token < "{child_gate}"
printf '%s\\n' '{{"ok":{str(outcome == 'ok').lower()},"payload":"preserve me","code":"CHILD_FAILED"}}'
exit {0 if outcome == 'ok' else 7}
''')
            stub.chmod(0o755)
            env = dict(os.environ, AETHER_PROXY_JOB_RUN_DIR=str(run),
                       AETHER_PROXY_JOB_SYS_ROOT=str(case), AETHER_PROXY_JOB_BIN_DIR=str(binary))
            wid = 'j_100_200'
            worker_process = None
            if mode == 'status':
                job = dict(id=wid, kind='probe_nodes', argv=['probe', 'nodes'], state='running',
                           pid=None, started=100, finished=None, exit=None, error=None, result=None, detail=None)
                (jobs / (wid + '.json')).write_text(json.dumps(job))
                worker_process = subprocess.Popen([str(UC), str(worker), '--', 'job', 'run', wid], env=env)
            def wait_file(path):
                import time
                deadline = time.monotonic() + 8
                while not path.exists():
                    if time.monotonic() > deadline:
                        raise RuntimeError('timeout waiting for ' + str(path))
                    time.sleep(.005)  # readiness polling, never selects the interleaving
            if mode == 'status':
                wait_file(case / 'child.ready')
            proc = subprocess.Popen([str(UC), '-L', str(t / 'modules/*.uc'), str(driver), '--',
                                     mode if mode == 'status' else 'start', str(run), str(case), str(binary), wid],
                                    env=dict(env, RACE_GATE=str(read_gate)), stdout=subprocess.PIPE, text=True)
            wait_file(Path(str(read_gate) + '.ready'))
            path = Path(Path(str(read_gate) + '.ready').read_text())
            # Probe the actual lock to distinguish serialized and vulnerable execution.
            lock_path = jobs / 'state.lock'
            with lock_path.open('a') as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    serialized = False
                    fcntl.flock(lock, fcntl.LOCK_UN)
                except BlockingIOError:
                    serialized = True
            if serialized and mode == 'launch':
                with read_gate.open('w') as gate:
                    gate.write('x')
            if mode == 'launch':
                with startup.open('w') as gate:
                    gate.write('start\n')
            wait_file(case / 'child.ready')
            with child_gate.open('w') as gate:
                gate.write('finish\n')
            if serialized and mode == 'status':
                with read_gate.open('w') as gate:
                    gate.write('x')
            # Wait for production terminal publication, not a guessed delay.
            import time
            deadline = time.monotonic() + 8
            while json.loads(path.read_text())['state'] == 'running':
                if time.monotonic() > deadline:
                    raise RuntimeError('worker did not publish terminal state')
                time.sleep(.005)
            if not serialized:
                with read_gate.open('w') as gate:
                    gate.write('x')
            output, _ = proc.communicate(timeout=8)
            if worker_process:
                worker_process.wait(timeout=8)
            actual = json.loads(path.read_text())
            passed = proc.returncode == 0 and actual['state'] == outcome and (actual.get('result') or {}).get('payload') == 'preserve me'
            if mode == 'status':
                passed = passed and json.loads(output)['job']['state'] in ('running', outcome)
            print(('PASS' if passed else 'FAIL') + f' terminal {mode}/{outcome}: state={actual["state"]}, error={actual.get("error")}')
            if not passed:
                failures.append(mode + '/' + outcome)
            terminal = path.read_bytes()
            check = subprocess.run([str(UC), '-L', str(t / 'modules/*.uc'), str(driver), '--',
                                    'status', str(run), str(case), str(binary), actual['id']],
                                   env=env, capture_output=True, text=True, timeout=8)
            late = subprocess.run([str(UC), str(worker), '--', 'job', 'run', actual['id']],
                                  env=env, timeout=8)
            stable = check.returncode == 0 and late.returncode == 1 and path.read_bytes() == terminal
            print(('PASS' if stable else 'FAIL') + f' terminal {mode}/{outcome}: entire file immutable')
            if not stable:
                failures.append('immutable ' + mode + '/' + outcome)
    # An unpublished worker PID is an intentional launch window, not evidence of loss.
    pending = jobs / 'j_1_2.json'
    pending.write_text(json.dumps(dict(id='j_1_2', state='running', pid=None)))
    result = subprocess.run([str(UC), '-L', str(t / 'modules/*.uc'), str(driver), '--',
                             'status', str(run), str(case), str(binary), 'j_1_2'], capture_output=True, text=True)
    passed = json.loads(result.stdout)['job']['state'] == 'running'
    print(('PASS' if passed else 'FAIL') + ' terminal pid-null startup window')
    if not passed:
        failures.append('pid-null')
    command = [str(UC), '-L', str(t / 'modules/*.uc'), str(driver), '--',
               'status', str(run), str(case), str(binary), 'j_1_2']
    lock_path = jobs / 'state.lock'
    inode = lock_path.stat().st_ino
    import time
    with lock_path.open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        started = time.monotonic()
        blocked = subprocess.run(command, capture_output=True, text=True, timeout=4)
        elapsed = time.monotonic() - started
    passed = blocked.returncode == 1 and json.loads(blocked.stdout)['code'] == 'FS_FAILED' and elapsed < 3
    print(('PASS' if passed else 'FAIL') + ' terminal contended lock fails within bounded retry budget')
    if not passed:
        failures.append('bounded lock retry')
    for _ in range(12):
        recovered = subprocess.run(command, capture_output=True, text=True, timeout=4)
        assert recovered.returncode == 0, recovered.stdout
    passed = lock_path.stat().st_ino == inode and list(jobs.glob('*.lock')) == [lock_path]
    print(('PASS' if passed else 'FAIL') + ' terminal lock recovers, inode persists, no per-job lock accumulation')
    if not passed:
        failures.append('lock accumulation')
    # Replace the destination with a directory after the real read: rename must fail.
    pending.write_text(json.dumps(dict(id='j_1_2', kind='probe_nodes', state='running', pid=2147483647)))
    gate_path = case / 'write-failure'
    os.mkfifo(gate_path)
    proc = subprocess.Popen(command, env=dict(os.environ, RACE_GATE=str(gate_path)),
                            stdout=subprocess.PIPE, text=True)
    wait_file(Path(str(gate_path) + '.ready'))
    pending.unlink()
    pending.mkdir()
    with gate_path.open('w') as gate:
        gate.write('x')
    output, _ = proc.communicate(timeout=4)
    passed = proc.returncode == 1 and json.loads(output)['code'] == 'FS_FAILED'
    print(('PASS' if passed else 'FAIL') + ' terminal real write failure is not reported as success')
    if not passed:
        failures.append('write failure')
    raise SystemExit(bool(failures))
