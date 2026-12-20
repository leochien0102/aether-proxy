#!/usr/bin/env python3
"""Quick scheduler checks with disposable trees and substitute suites, never a full gate."""
from collections import defaultdict
import copy
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

import yaml

sys.dont_write_bytecode = True
import full
from isolation import tree_lock

WORKER = r'''
import json, os, sys, time
from pathlib import Path
trace, name, seconds, rc = sys.argv[1:]
def event(kind):
    with open(trace, 'a') as f:
        f.write(json.dumps([name, kind, time.monotonic(), os.environ['TMPDIR']]) + '\n')
event('start')
Path(os.environ['TMPDIR'], 'residue').touch()
time.sleep(float(seconds))
print('PASS substitute')
print('3 passed, 0 failed, 1 skipped')
print('SKIP optional: substitute reason')
print('Ran 2 tests in 0.1s', file=sys.stderr)
event('end')
sys.exit(int(rc))
'''


class WorkflowCoverageTests(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).resolve().parents[2] / '.github/workflows/test.yml'
        self.workflow = yaml.safe_load(path.read_text())

    @staticmethod
    def normalize(argv):
        argv = list(argv)
        if argv[0] in ('python3', sys.executable):
            argv[0] = 'python3'
            if argv[1:2] == ['-B']:
                del argv[1]
        return tuple(argv)

    def assert_coverage(self, workflow, plan):
        # Preparation is not suite execution; --revs only computes a cache key.
        pin = next(step['with']['ref'] for step in workflow['jobs']['host-tests']['steps']
                   if step.get('with', {}).get('path') == '.ci-channel')
        preparation = {
            'python3 -m pip install PyYAML',
            'sudo apt-get update && sudo apt-get install -y cmake pkg-config libjson-c-dev',
            'set -euo pipefail',
            'test -d "$CHANNEL_WORKTREE"',
            f'test "$(git -C "$CHANNEL_WORKTREE" rev-parse HEAD)" = {pin}',
            'test -f "$CHANNEL_WORKTREE/.github/workflows/publish-channel.yml"',
            'echo "revs=$(bash tests/host/bootstrap.sh --revs)" >> "$GITHUB_OUTPUT"',
        }
        expected = defaultdict(list)
        for job in ('host-tests', 'validate-xray'):
            for index, step in enumerate(workflow['jobs'][job]['steps'], 1):
                for line_number, line in enumerate(step.get('run', '').splitlines(), 1):
                    line = line.strip()
                    if line in preparation:
                        continue
                    argv = shlex.split(line, comments=True)
                    if argv:
                        location = f'{job} step {index} ({step.get("name", "unnamed")}) line {line_number}'
                        expected[self.normalize(argv)].append(location)

        # Local-only prerequisites/regressions are not a second CI suite manifest.
        local_only = {
            ('bash', 'tests/review.sh', '--lint-only', 'origin/main'),
            *(('python3', f'tests/ci/test_{name}.py')
              for name in ('review', 'isolation', 'full', 'daemon_plan')),
        }
        actual = defaultdict(list)
        # Compare entry points before daemon expansion, not individual scenarios.
        for name, argv in plan:
            actual[self.normalize(argv)].append(name)
        errors = []
        for command in sorted(expected.keys() | actual.keys() | local_only):
            wanted = 1 if command in expected or command in local_only else 0
            if len(expected.get(command, [])) > 1 or len(actual.get(command, [])) != wanted:
                errors.append(f'{shlex.join(command)}: expected {wanted}, '
                              f'workflow={expected.get(command, [])}, tasks={actual.get(command, [])}')
        self.assertFalse(errors, '\n'.join(errors))

    def test_real_workflow_commands_are_covered_exactly_once(self):
        self.assert_coverage(self.workflow, full.tasks())

    def test_missing_added_and_duplicate_commands_fail_with_locations(self):
        plan = full.tasks()
        for name in ('build_scope', 'component_assets', 'release_paths', 'data', 'channel',
                     'bootstrap', 'daemon', 'xray'):
            with self.subTest(missing=name):
                argv = next(argv for task, argv in plan if task == name)
                with self.assertRaisesRegex(AssertionError, 'expected 1.*tasks=\\[\\]') as caught:
                    self.assert_coverage(self.workflow, [(n, a) for n, a in plan if n != name])
                self.assertIn(shlex.join(self.normalize(argv)), str(caught.exception))
                self.assertIn('step ', str(caught.exception))

        for job in ('host-tests', 'validate-xray'):
            with self.subTest(added=job):
                workflow = copy.deepcopy(self.workflow)
                workflow['jobs'][job]['steps'].append(
                    {'name': 'New unknown suite', 'run': 'python3 tests/new_suite.py'})
                with self.assertRaisesRegex(AssertionError, 'tests/new_suite.py.*New unknown suite'):
                    self.assert_coverage(workflow, plan)

        with self.assertRaisesRegex(AssertionError, 'tests/new_suite.py: expected 0.*unexpected'):
            self.assert_coverage(self.workflow, plan + [('unexpected', ['python3', 'tests/new_suite.py'])])

        for side in ('workflow', 'tasks'):
            with self.subTest(duplicate=side):
                workflow = copy.deepcopy(self.workflow)
                duplicate_plan = list(plan)
                if side == 'workflow':
                    workflow['jobs']['host-tests']['steps'].append(
                        {'name': 'Duplicate daemon', 'run': 'bash tests/daemon/run.sh'})
                else:
                    duplicate_plan.append(('duplicate_daemon', ['bash', 'tests/daemon/run.sh']))
                with self.assertRaisesRegex(AssertionError, 'tests/daemon/run.sh.*daemon'):
                    self.assert_coverage(workflow, duplicate_plan)


class FullTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='full-check-')
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.root = self.base / 'repo'
        self.root.mkdir()
        self.env = dict(os.environ, GIT_CONFIG_NOSYSTEM='1',
                        GIT_CONFIG_GLOBAL='/dev/null', PYTHONDONTWRITEBYTECODE='1')
        for key in list(self.env):
            if key.startswith('GIT_') and key not in ('GIT_CONFIG_NOSYSTEM', 'GIT_CONFIG_GLOBAL'):
                del self.env[key]
        self.git('init', '-q')
        self.git('config', 'user.name', 'Gate Test')
        self.git('config', 'user.email', 'gate@example.invalid')
        self.put('tracked', 'original')
        self.git('add', '.')
        self.git('commit', '-qm', '🧪 替身')
        self.trace = self.base / 'trace'
        self.counter = 0

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.root), *args], env=self.env, text=True).strip()

    def put(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def plan(self, names=('bootstrap', 'review', 'one', 'daemon', 'two', 'three'), fail=None, seconds=.08):
        return [(name, [sys.executable, '-B', '-c', WORKER, str(self.trace), name,
                        str(seconds), '7' if name == fail else '0']) for name in names]

    def run_gate(self, plan=None, jobs=4, **kwargs):
        self.counter += 1
        out = self.base / f'out-{self.counter}'
        result = full.run(self.root, out, jobs, plan=self.plan() if plan is None else plan,
                          env=self.env, validate=kwargs.pop('validate', False), **kwargs)
        self.assertEqual(json.loads((out / 'summary.json').read_text()), result)
        self.assertEqual(self.git('status', '--porcelain'), '')
        return result

    def events(self):
        return [json.loads(line) for line in self.trace.read_text().splitlines()] if self.trace.exists() else []

    def test_manifest_keeps_original_27_and_three_quick_checks(self):
        plan = dict(full.tasks())
        self.assertEqual(len(plan), 32)
        self.assertEqual(plan['review'], ['bash', 'tests/review.sh', '--lint-only', 'origin/main'])
        self.assertEqual(sum(argv == ['bash', 'tests/ci/xray.sh'] for argv in plan.values()), 1)
        for name in ('review_quick', 'isolation', 'full', 'daemon_plan'):
            self.assertIn('test_', plan[name][-1])
        self.assertEqual(plan['daemon'], ['bash', 'tests/daemon/run.sh'])

    def test_barriers_priority_slots_counts_and_private_cleanup(self):
        for jobs in (1, 4):
            self.trace.unlink(missing_ok=True)
            dispatched = []
            process = full.Process
            def launch(argv, **kwargs):
                dispatched.append(argv[-3])
                return process(argv, **kwargs)
            with patch.object(full, 'Process', side_effect=launch):
                report = self.run_gate(jobs=jobs)
            self.assertEqual(report['exit_code'], 0, report)
            events = self.events()
            spans = {name: {} for name, _ in self.plan()}
            active = peak = 0
            starts = []
            for name, kind, timestamp, tmp in events:
                spans[name][kind] = timestamp
                active += 1 if kind == 'start' else -1
                peak = max(peak, active)
                if kind == 'start':
                    starts.append(name)
                self.assertFalse(Path(tmp).exists())
            # Priority concerns dispatch, not which child the OS schedules first.
            self.assertEqual(dispatched[:3], ['bootstrap', 'review', 'daemon'])
            self.assertLessEqual(peak, jobs)
            self.assertEqual(active, 0)
            self.assertLess(spans['bootstrap']['end'], spans['review']['start'])
            self.assertTrue(all(spans['review']['end'] < span['start'] for name, span in spans.items()
                                if name not in ('bootstrap', 'review')))
            for item in report['items']:
                self.assertGreater(item['seconds'], 0)
                self.assertEqual(item['counts']['lines']['PASS'], 1)
                self.assertEqual(item['counts']['unittest'], [2])
                self.assertIn('SKIP optional: substitute reason', item['counts']['skip_reasons'])

    def test_scheduler_fills_exact_slot_budget_with_immediate_substitutes(self):
        for jobs in (1, 4):
            live = set()
            peaks = []
            class Immediate:
                def __init__(self, argv, **kwargs):
                    self.process = self
                    live.add(self)
                    peaks.append(len(live))
                def __enter__(self):
                    return self
                def poll(self):
                    live.discard(self)
                    return 0
                def wait(self):
                    return self.poll()
                def close(self):
                    self.poll()
                def __exit__(self, *exc):
                    self.close()
            with patch.object(full, 'Process', Immediate):
                report = self.run_gate(jobs=jobs)
            self.assertEqual(report['exit_code'], 0)
            self.assertEqual(max(peaks), jobs)
            self.assertEqual(peaks[:2], [1, 1])
            self.assertFalse(live)

    def test_barrier_failures_do_not_launch_dependents_or_retry(self):
        for failed, expected in (('bootstrap', ['bootstrap']), ('review', ['bootstrap', 'review'])):
            self.trace.unlink(missing_ok=True)
            report = self.run_gate(self.plan(fail=failed))
            self.assertNotEqual(report['exit_code'], 0)
            self.assertEqual([e[0] for e in self.events() if e[1] == 'start'], expected)
            self.assertEqual(next(i for i in report['items'] if i['name'] == failed)['exit_code'], 7)
            self.assertTrue(all(i['skip_reason'] for i in report['items'] if i['status'] == 'skipped'))

    def test_parallel_failure_cancels_owned_work(self):
        plan = self.plan(names=('bootstrap', 'review', 'daemon', 'bad', 'later'), seconds=.05)
        plan[2] = self.plan(names=('daemon',), seconds=5)[0]
        plan[3] = self.plan(names=('bad',), fail='bad', seconds=.05)[0]
        report = self.run_gate(plan, jobs=2)
        self.assertEqual(report['exit_code'], 1)
        self.assertEqual([i['status'] for i in report['items']][-3:], ['cancelled', 'failed', 'skipped'])
        self.assertFalse(any(e[0] == 'later' for e in self.events()))
        for _, _, _, tmp in self.events():
            self.assertFalse(Path(tmp).exists())

    def test_timeout_and_tree_lock_refusal(self):
        report = self.run_gate(self.plan(seconds=1), timeout=.08)
        self.assertEqual(report['items'][0]['exit_code'], 124)
        with tree_lock(self.root):
            report = self.run_gate()
        self.assertIn('already locked', report['error'])
        self.assertTrue(all(i['status'] == 'skipped' for i in report['items']))
        self.assertEqual(self.run_gate()['exit_code'], 0)

    def test_output_and_dirty_tree_guards(self):
        with self.assertRaises(ValueError):
            full.run(self.root, self.root / 'out', 1, plan=self.plan(), validate=False)
        with self.assertRaises(FileExistsError):
            full.run(self.root, self.base, 1, plan=self.plan(), validate=False)
        self.put('tracked', 'changed')
        report = full.run(self.root, self.base / 'dirty', 1, plan=self.plan(), validate=False)
        self.assertIn('clean working tree', report['error'])
        self.assertEqual((self.root / 'tracked').read_text(), 'changed')
        self.assertEqual(self.events(), [])

    def test_suite_tree_mutation_is_reported_not_reset(self):
        plan = self.plan(names=('bootstrap', 'review'))
        plan.append(('mutate', [sys.executable, '-c',
                                "from pathlib import Path; Path('tracked').write_text('changed')"]))
        report = full.run(self.root, self.base / 'mutated', 1, plan=plan,
                          env=self.env, validate=False)
        self.assertEqual(report['exit_code'], 1)
        self.assertFalse(report['clean_tree'])
        self.assertIn('changed working tree', report['error'])
        self.assertEqual((self.root / 'tracked').read_text(), 'changed')

    def test_channel_and_xray_missing_tools_fail_without_download(self):
        self.put('.github/workflows/publish-channel.yml', 'fixture')
        self.put('.github/workflows/test.yml', 'repository: leochien0102/aether-proxy-channel\nref: ' + 'a' * 40)
        self.put('aether-proxy/src/lib/const.uc', "export const XRAY_MIN_VERSION = '1.0';\n")
        self.put('tests/ci/xray.sh', 'XRAY_LATEST_TESTED=2.0\n')
        self.git('add', '.')
        self.git('commit', '-qm', '🧪 固定依赖')
        self.env['CHANNEL_WORKTREE'] = str(self.root)
        self.env.pop('CI_TOOLS_DIR', None)
        report = self.run_gate(validate=True)
        self.assertIn('pinned SHA', report['error'])
        self.assertEqual(self.events(), [])
        with patch.object(full, 'channel_pin', return_value=self.git('rev-parse', 'HEAD')):
            report = self.run_gate(self.plan(names=('bootstrap', 'review', 'xray')), validate=True)
        self.assertEqual(report['exit_code'], 1)
        self.assertEqual(report['items'][-1]['exit_code'], 2)
        self.assertEqual([e[0] for e in self.events() if e[1] == 'start'], ['bootstrap', 'review'])

    def test_xray_success_requires_versions_and_real_counts(self):
        self.env['XRAY_CHECK_VERSIONS'] = '1.0 2.0'
        good = 'Xray 1.0\nok   a\nxray 1.0: 1 checked, 0 failed\nXray 2.0\nok   a\nxray 2.0: 1 checked, 0 failed\n'
        for text, rc in ((good, 0), (good.replace('ok   a\n', '', 1), 1),
                         (good.replace('Xray 2.0\n', ''), 1), ('', 1)):
            plan = self.plan(names=('bootstrap', 'review'))
            plan.append(('xray', [sys.executable, '-c', f'print({text!r})']))
            report = self.run_gate(plan)
            self.assertEqual(report['items'][-1]['exit_code'], rc, report)

    def test_signal_unwinds_tasks_releases_lock_and_writes_summary(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            self.trace.unlink(missing_ok=True)
            out = self.base / sig.name
            driver = subprocess.Popen([sys.executable, '-B', __file__, '_signal_gate',
                                       str(self.root), str(out), str(self.trace)], env=self.env)
            try:
                deadline = time.monotonic() + 8
                while not self.events():
                    self.assertIsNone(driver.poll())
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.01)
                driver.send_signal(sig)
                self.assertEqual(driver.wait(timeout=8), 128 + sig)
            finally:
                if driver.poll() is None:
                    driver.kill()
                    driver.wait()
            report = json.loads((out / 'summary.json').read_text())
            self.assertEqual(report['exit_code'], 128 + sig)
            self.assertTrue(report['clean_tree'])
            for _, _, _, tmp in self.events():
                self.assertFalse(Path(tmp).exists())
            with tree_lock(self.root):
                pass

    def test_comparison_detects_changed_counts_conditions_and_incomplete_runs(self):
        left = {'sha': 'a' * 40, 'channel_sha': 'b' * 40, 'variants': {}, 'jobs': 1,
                'exit_code': 0, 'clean_tree': True,
                'items': [{'name': n, 'argv': a, 'status': 'passed', 'exit_code': 0,
                           'skip_reason': None, 'counts': full.evidence('PASS one\n')}
                          for n, a in full.expand(full.tasks(), {'RAW_LOG_BUSYBOX': '0', 'PATH': ''})]}
        right = copy.deepcopy(left)
        right['jobs'] = 4
        self.assertEqual(full.compare(left, right), [])
        for field, value in (('sha', 'c' * 40), ('variants', {'RAW_LOG_BUSYBOX': '1'}),
                             ('exit_code', 1), ('clean_tree', False), ('jobs', 1),
                             ('items', right['items'][:-1])):
            changed = copy.deepcopy(right)
            changed[field] = value
            self.assertTrue(full.compare(left, changed), field)
        right['items'][0]['counts']['lines']['PASS'] = 2
        self.assertIn('bootstrap: counts differs', full.compare(left, right))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '_signal_gate':
        root, out, trace = sys.argv[2:]
        plan = [(name, [sys.executable, '-B', '-c', WORKER, trace, name, '5', '0'])
                for name in ('bootstrap', 'review', 'daemon')]
        sys.exit(full.run(root, out, 4, plan=plan, validate=False)['exit_code'])
    unittest.main()
