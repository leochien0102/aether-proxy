#!/usr/bin/env python3
"""Fast flat-daemon manifest, slot-budget and equivalence regressions."""
import copy
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
import daemon_plan
import full
from test_full import FullTests


class DaemonPlanTests(unittest.TestCase):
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
