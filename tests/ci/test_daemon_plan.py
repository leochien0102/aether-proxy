#!/usr/bin/env python3
"""Fast flat-daemon manifest, slot-budget and equivalence regressions."""
import ast
import copy
import os
import subprocess
import tempfile
import time
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
import daemon_plan
import full
from test_full import FullTests


class DaemonPlanTests(unittest.TestCase):
    def test_host_wrapper_minimal_path_and_preload(self):
        host = full.ROOT / 'tests/host'
        subprocess.run([str(host / 'ucode'), '-e', "import * as uci from 'uci';"], check=True)
        with tempfile.TemporaryDirectory(prefix='host-minimal-') as tmp:
            base = Path(tmp)
            worker = '''import json, os, subprocess, sys
from pathlib import Path
host = Path(sys.argv[1])
tmp = Path(os.environ['TMPDIR'])
bin = tmp / 'bin'
bin.mkdir()
# No dirname, mkdir, compiler or flock on the child's PATH.
(bin / 'bash').symlink_to(sys.argv[2])
shim = str(host / 'prefix/lib/uci-isolate.so')
other = str(host / 'prefix/lib/libuci.so')
script = "print(sprintf('%J', { path: getenv('PATH'), preload: getenv('LD_PRELOAD') }));"
for inherited in ('', shim, shim + ':' + shim, other + ' ' + shim + ':' + shim):
    for prebuilt in (True, False):
        target = tmp if prebuilt else tmp / 'new-parent'
        if not prebuilt:
            target.mkdir(exist_ok=True)
        env = dict(os.environ, PATH=str(bin), TMPDIR=str(target), LD_PRELOAD=inherited)
        p = subprocess.run([str(host / 'ucode'), '-e', script], env=env,
                           text=True, capture_output=True, check=True)
        assert p.stderr == '', p.stderr
        result = json.loads(p.stdout)
        assert result['path'] == str(bin), result
        libraries = result['preload'].replace(':', ' ').split()
        assert libraries.count(shim) == 1, result
        assert libraries == ([shim, other] if other in inherited else [shim]), result
        assert (target / 'uci-delta').is_dir()
        if not prebuilt:
            (target / 'uci-delta').rmdir()
'''
            import shutil
            env = dict(os.environ, AETHER_PROXY_TEST_UCI_ISOLATE=str(host / 'prefix/lib/uci-isolate.so'))
            with (base / 'worker.log').open('wb') as log:
                with full.Process([sys.executable, '-B', '-c', worker, str(host), shutil.which('bash')],
                                  timeout=15, env=env, stdout=log, stderr=log) as owned:
                    self.assertEqual(owned.wait(), 0, (base / 'worker.log').read_text())

    def test_bootstrap_rebuilds_isolation_library_without_mtime_cache(self):
        import shutil
        host = full.ROOT / 'tests/host'
        with tempfile.TemporaryDirectory(prefix='host-bootstrap-') as tmp:
            base = Path(tmp)
            clone = base / 'tests/host'
            (clone / 'prefix/lib').mkdir(parents=True)
            (base / 'aether-proxy').symlink_to(full.ROOT / 'aether-proxy')
            for name in ('bin', 'include'):
                (clone / 'prefix' / name).symlink_to(host / 'prefix' / name)
            shutil.copytree(host / 'prefix/.stamp', clone / 'prefix/.stamp')
            (clone / 'modules').symlink_to(host / 'modules')
            for source in (host / 'prefix/lib').iterdir():
                if source.name != 'uci-isolate.so':
                    (clone / 'prefix/lib' / source.name).symlink_to(source)
            for name in ('bootstrap.sh', 'ucode', 'uci-isolate.c'):
                shutil.copy2(host / name, clone / name)
            env = dict(os.environ, TMPDIR=str(base), LD_PRELOAD='')
            env.pop('AETHER_PROXY_TEST_UCI_ISOLATE', None)
            shim = clone / 'prefix/lib/uci-isolate.so'
            command = [str(clone / 'ucode'), '-e', "import * as uci from 'uci';"]
            missing = subprocess.run(command, env=env, text=True, capture_output=True)
            self.assertEqual(missing.returncode, 127, missing.stderr)
            self.assertIn('run tests/host/bootstrap.sh', missing.stderr)
            self.assertFalse(shim.exists())
            def bootstrap():
                result = subprocess.run(['bash', str(clone / 'bootstrap.sh')], env=env,
                                        text=True, capture_output=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            bootstrap()
            self.assertTrue(shim.is_file())
            subprocess.run(command, env=env, check=True)
            # A stale library with a future timestamp must never suppress rebuilding.
            shim.write_bytes(b'old incompatible library')
            future = time.time() + 86400
            os.utime(shim, (future, future))
            with shim.open('rb') as old:
                bootstrap()
                self.assertNotEqual(shim.stat().st_ino, os.fstat(old.fileno()).st_ino)
                self.assertEqual(old.read(), b'old incompatible library')
            subprocess.run(command, env=env, check=True)
            self.assertEqual(list(shim.parent.glob('.uci-isolate.*')), [])

    def test_uci_defaults_are_task_private(self):
        with tempfile.TemporaryDirectory(prefix='uci-check-') as tmp:
            base = Path(tmp)
            conf = base / 'config'
            conf.mkdir()
            (conf / 'aetherproxy').write_text("config main 'main'\n option mode 'gfw'\n")
            host = full.ROOT / 'tests/host'
            wrapper = host / 'ucode'
            script = "import * as uci from 'uci'; let c=uci.cursor(ARGV[0]); print(c.get('aetherproxy','main','mode'));"
            def call(directory, code):
                directory.mkdir(exist_ok=True)
                return subprocess.run([str(wrapper), '-e', code, '--', str(conf)],
                                      env=dict(os.environ, TMPDIR=str(directory)),
                                      text=True, capture_output=True, check=True).stdout
            writer, reader = base / 'writer', base / 'reader'
            self.assertEqual(call(writer, script), 'gfw')
            # Assert the native default paths before any save, without touching /tmp/.uci.
            source = base / 'paths.c'
            source.write_text('''#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <uci.h>
int main(void) {
 struct uci_context *c=uci_alloc_context();
 assert(c && !strcmp(c->savedir, getenv("AETHER_PROXY_TEST_UCI_DIR")));
 assert(c->conf2dir == NULL);
 struct uci_element *e;
 int count=0;
 uci_foreach_element(&c->delta_path, e) {
  assert(!strcmp(e->name, c->savedir)); count++;
 }
 assert(count==1); uci_free_context(c); return 0;
}
''')
            binary = base / 'paths'
            subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-I' + str(host / 'prefix/include'),
                            '-L' + str(host / 'prefix/lib'), str(source), '-luci', '-lubox', '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True, env=dict(os.environ,
                LD_LIBRARY_PATH=str(host / 'prefix/lib'), LD_PRELOAD=str(host / 'prefix/lib/uci-isolate.so'),
                AETHER_PROXY_TEST_UCI_DIR=str(writer / 'uci-delta')))
            save = "import * as uci from 'uci'; let c=uci.cursor(ARGV[0]); if (!c.set('aetherproxy','main','mode','global') || !c.save('aetherproxy')) exit(1);"
            call(writer, save)
            delta = writer / 'uci-delta/aetherproxy'
            self.assertIn('global', delta.read_text())
            self.assertEqual(call(writer, script), 'global')
            self.assertEqual(call(reader, script), 'gfw')
            explicit = conf / 'session'
            explicit.mkdir()
            explicit_save = save.replace('uci.cursor(ARGV[0])', "uci.cursor(ARGV[0], ARGV[0] + '/session')")
            call(writer, explicit_save.replace("'global'", "'bypass_cn'"))
            self.assertIn('bypass_cn', (explicit / 'aetherproxy').read_text())
            self.assertIn('global', delta.read_text())
            self.assertEqual(call(reader, script), 'gfw')

    def test_uci_owned_siblings_and_interrupted_cleanup(self):
        host = full.ROOT / 'tests/host'
        # Use the bootstrap-built interposer used by the real full-gate tasks.
        with tempfile.TemporaryDirectory(prefix='uci-owned-') as tmp:
            base = Path(tmp)
            conf = base / 'config'
            conf.mkdir()
            original = "config main 'main'\n option mode 'gfw'\n"
            (conf / 'aetherproxy').write_text(original)
            subprocess.run([str(host / 'ucode'), '-e', "import * as uci from 'uci';"], check=True)
            worker = '''import os, subprocess, sys, tempfile, time
from pathlib import Path
root, conf, base = map(Path, sys.argv[1:4])
role = sys.argv[4]
base.joinpath(role + '.tmp').write_text(os.environ['TMPDIR'])
if role == 'writer':
    script = "import * as uci from 'uci'; let c=uci.cursor(ARGV[0]); if (!c.set('aetherproxy','main','mode','global') || !c.save('aetherproxy')) exit(1);"
else:
    script = "import * as uci from 'uci'; let c=uci.cursor(ARGV[0]); print(c.get('aetherproxy','main','mode'));"
command = [str(root / 'tests/host/prefix/bin/ucode'), '-L', str(root / 'tests/host/prefix/lib/ucode/*.so'), '-e', script, '--', str(conf)]
r = subprocess.run(command, capture_output=True, text=True, check=True)
if role == 'writer':
    assert 'global' in Path(os.environ['AETHER_PROXY_TEST_UCI_DIR'], 'aetherproxy').read_text()
    fixture = tempfile.TemporaryDirectory(prefix='.engine-upstream-')
    sub = subprocess.check_output(['mktemp', '-d', os.environ['TMPDIR'] + '/sub.XXXXXX'], text=True).strip()
    for name, path in [('engine', fixture.name), ('sub', sub)]:
        assert Path(path).is_relative_to(os.environ['TMPDIR'])
        base.joinpath(name + '.fixture').write_text(path)
    base.joinpath('ready').touch()
    deadline = time.monotonic() + 10
    while not base.joinpath('release').exists():
        assert time.monotonic() < deadline
        time.sleep(.01)
else:
    assert r.stdout == 'gfw', (r.stdout, r.stderr)
    with tempfile.TemporaryDirectory(prefix='.engine-upstream-') as fixture:
        assert Path(fixture).is_relative_to(os.environ['TMPDIR'])
    fixture = subprocess.check_output(['mktemp', '-d', os.environ['TMPDIR'] + '/sub.XXXXXX'], text=True).strip()
    assert Path(fixture).is_relative_to(os.environ['TMPDIR'])
'''
            env = dict(os.environ, AETHER_PROXY_TEST_UCI_ISOLATE=str(host / 'prefix/lib/uci-isolate.so'))
            with (base / 'parallel.log').open('wb') as log:
                with full.Process([sys.executable, '-B', '-c', worker, str(full.ROOT), str(conf), str(base), 'writer'],
                                  timeout=15, env=env, stdout=log, stderr=log) as owned:
                    deadline = time.monotonic() + 10
                    while not (base / 'ready').exists():
                        self.assertIsNone(owned.process.poll(), (base / 'parallel.log').read_text())
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(.01)
                    with full.Process([sys.executable, '-B', '-c', worker, str(full.ROOT), str(conf), str(base), 'reader'],
                                      timeout=10, env=env, stdout=log, stderr=log) as sibling:
                        self.assertEqual(sibling.wait(), 0, (base / 'parallel.log').read_text())
                    # Interrupt the live writer, never remove shared/global paths.
                for role in ('reader', 'writer'):
                    self.assertFalse(Path((base / (role + '.tmp')).read_text()).exists())
                for name in ('engine', 'sub'):
                    self.assertFalse(Path((base / (name + '.fixture')).read_text()).exists())
            self.assertEqual((conf / 'aetherproxy').read_text(), original)

    def test_scratch_paths_stay_outside_tree(self):
        for path in (full.ROOT / 'tests').rglob('*.py'):
            if 'host' in path.relative_to(full.ROOT / 'tests').parts:
                continue
            tree = ast.parse(path.read_text(), filename=str(path))
            for call in ast.walk(tree):
                if not isinstance(call, ast.Call) or not isinstance(call.func, ast.Attribute):
                    continue
                if call.func.attr not in ('TemporaryDirectory', 'mkdtemp'):
                    continue
                for keyword in call.keywords:
                    if keyword.arg == 'dir':
                        names = {node.id for node in ast.walk(keyword.value) if isinstance(node, ast.Name)}
                        self.assertFalse(names & {'ROOT', 'HERE', 'REPO', '__file__'}, str(path))
        for path in (full.ROOT / 'tests').rglob('*.sh'):
            if 'host' in path.relative_to(full.ROOT / 'tests').parts:
                continue
            for line in path.read_text().splitlines():
                if 'mktemp' in line:
                    self.assertNotIn('$ROOT/tests/', line, str(path))
        for name in ('tests/sub/run.sh', 'tests/host/ucode', 'tests/node/run.sh'):
            subprocess.run(['bash', '-n', str(full.ROOT / name)], check=True)

    def test_full_enables_native_isolation_after_bootstrap(self):
        fixture = FullTests('test_barriers_priority_slots_counts_and_private_cleanup')
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        captured = {}
        plan = fixture.plan(names=('bootstrap', 'review', 'node', 'daemon-version-gate'))
        class Immediate:
            def __init__(self, argv, **kwargs):
                self.process = self
                captured[argv[-3]] = kwargs['env']
            def __enter__(self): return self
            def poll(self): return 0
            def wait(self): return 0
            def close(self): pass
            def __exit__(self, *exc): pass
        fixture.env.pop('AETHER_PROXY_TEST_UCI_ISOLATE', None)
        with patch.object(full, 'tasks', return_value=plan), patch.object(full, 'Process', Immediate):
            report = full.run(fixture.root, fixture.base / 'native-env', 4,
                              env=fixture.env, validate=False)
        self.assertEqual(report['exit_code'], 0, report)
        self.assertNotIn('AETHER_PROXY_TEST_UCI_ISOLATE', captured['bootstrap'])
        for name in ('review', 'node', 'daemon-version-gate'):
            self.assertEqual(captured[name]['AETHER_PROXY_TEST_UCI_ISOLATE'],
                             str(fixture.root / 'tests/host/prefix/lib/uci-isolate.so'))
        self.assertIn('AETHER_PROXY_TEST_LOGFILTER', captured['daemon-version-gate'])

    def test_real_conditions_and_all_scripts_once(self):
        for available in (False, True):
            for forced in ('0', '1'):
                env = {'RAW_LOG_BUSYBOX': forced, 'PATH': '/fixture'}
                with patch.object(daemon_plan.shutil, 'which', return_value='/fixture/busybox' if available else None):
                    plan = daemon_plan.python_tasks(env)
                selected = available or forced == '1'
                self.assertEqual(len(plan), 23 if selected else 21)
                self.assertEqual(len(dict(plan)), len(plan))
                scripts = [Path(argv[-1]).stem for _, argv in plan]
                self.assertEqual(list(dict.fromkeys(scripts)), list(daemon_plan.SCRIPTS))
                for script in daemon_plan.SCRIPTS:
                    self.assertEqual(scripts.count(script), 2 if selected and script in daemon_plan.SCRIPTS[:2] else 1)
                for script in daemon_plan.SCRIPTS[:2]:
                    self.assertIn((f'daemon-{script}-0', ['env', 'RAW_LOG_BUSYBOX=0', sys.executable,
                                                       '-B', f'tests/daemon/{script}.py']), plan)
                    self.assertEqual(any(name == f'daemon-{script}-1' for name, _ in plan), selected)

    def test_expansion_preserves_other_commands_and_bash_assertions(self):
        env = {'RAW_LOG_BUSYBOX': '0', 'PATH': ''}
        original = full.tasks()
        expanded = dict(daemon_plan.expand(original, env))
        self.assertEqual(len(expanded), len(original) + 21)
        for name, argv in original:
            self.assertEqual(expanded[name], argv + ['--bash-only'] if name == 'daemon' else argv)
        shell = (full.ROOT / 'tests/daemon/run.sh').read_text()
        self.assertIn('python3 -B "$ROOT/tests/ci/daemon_plan.py" || exit 1', shell)
        self.assertIn('trap cleanup EXIT INT TERM', shell)
        self.assertIn('sleep 29', shell)
        self.assertEqual(len(daemon_plan.SECONDS), 21)
        self.assertGreater(daemon_plan.duration('daemon'), daemon_plan.duration('daemon-version-gate'))

    def test_flat_tasks_share_slots_serial_parallel_and_compare(self):
        fixture = FullTests('test_barriers_priority_slots_counts_and_private_cleanup')
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        names = [name for name, _ in daemon_plan.expand(full.tasks(), {'RAW_LOG_BUSYBOX': '0', 'PATH': ''})]
        # All real names, tiny independent substitutes: no daemon subprocess scheduler.
        plan = fixture.plan(names=names, seconds=.06)
        fixture.env['XRAY_CHECK_VERSIONS'] = 'fixture'
        xray = dict(plan)['xray']
        xray[3] = "print('Xray fixture\\nok one\\nxray fixture: 1 checked, 0 failed')\n" + xray[3]
        reports = []
        for jobs in (1, 4, 5):
            fixture.trace.unlink(missing_ok=True)
            fixture.env['RAW_LOG_BUSYBOX'] = '0'
            dispatched = []
            process = full.Process
            def launch(argv, **kwargs):
                name = argv[-3]
                dispatched.append(name)
                if name.startswith('daemon-'):
                    self.assertEqual(kwargs['env']['AETHER_PROXY_TEST_LOGFILTER'],
                                     str(fixture.root / 'aether-proxy/files/aether-proxy-logfilter.awk'))
                    self.assertEqual(kwargs['env']['AETHER_PROXY_TEST_RAW_LOG_COLLECTOR'],
                                     str(fixture.root / 'aether-proxy/files/aether-proxy-rawlog.sh'))
                return process(argv, **kwargs)
            with patch.object(full.shutil, 'which', return_value=None), patch.object(full, 'Process', side_effect=launch):
                report = fixture.run_gate(plan, jobs=jobs)
            self.assertEqual(dispatched[:16], [
                'bootstrap', 'review', 'update', 'monitor', 'cli', 'reload',
                'daemon', 'daemon-version-gate', 'unit', 'node',
                'daemon-usage-lifecycle', 'daemon-engine-selection', 'luci',
                'rpcd', 'probe', 'daemon-start-stop',
            ])
            estimates = [daemon_plan.duration(name) for name in dispatched[2:]]
            self.assertEqual(estimates, sorted(estimates, reverse=True))
            self.assertEqual(len(dispatched), len(set(dispatched)))
            self.assertEqual(report['exit_code'], 0, report)
            live = peak = 0
            for _, kind, _, tmp in fixture.events():
                live += 1 if kind == 'start' else -1
                peak = max(peak, live)
                self.assertFalse(Path(tmp).exists())
            self.assertEqual(live, 0)
            self.assertLessEqual(peak, jobs)
            self.assertEqual(peak, 1 if jobs == 1 else jobs)
            reports.append(report)
        self.assertEqual(full.compare(reports[0], reports[1]), [])
        self.assertEqual(full.compare(reports[0], reports[2]), [])
        changed = copy.deepcopy(reports[1])
        changed['items'][-1]['counts']['lines']['PASS'] += 1
        self.assertTrue(full.compare(reports[0], changed))
        changed = copy.deepcopy(reports[1])
        changed['items'].pop()
        self.assertTrue(full.compare(reports[0], changed))


if __name__ == '__main__':
    unittest.main()
