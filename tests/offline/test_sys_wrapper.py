#!/usr/bin/env python3
"""External sys.run contract, real GNU timeout, and injectable supervisor failures."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
LIB = ROOT / 'aether-proxy/src/lib'
TERM = "timeout-coreutils: sending signal TERM to command '/bin/sh'\n"
KILL = "timeout-coreutils: sending signal KILL to command '/bin/sh'\n"


class SysWrapper(unittest.TestCase):
    def run_case(self, command='exit 0', timeout=10, expected_calls=1,
                 supervisor=None, missing=False, env=None, argv=None, quiet=False, ignore_term=False):
        binary = os.environ.get('UCODE') or shutil.which('ucode')
        self.assertTrue(binary, 'ucode required; no skipped proof')
        gnu = None
        versions = []
        for candidate in ('/usr/bin/gnutimeout', '/usr/bin/timeout', '/bin/timeout', shutil.which('timeout')):
            if not candidate or not Path(candidate).is_file():
                continue
            version = subprocess.run([candidate, '--version'], text=True, capture_output=True, timeout=5)
            versions.append(f'{candidate}: {version.stdout.strip()}')
            if version.returncode == 0 and 'GNU coreutils' in version.stdout:
                gnu = candidate
                break
        self.assertTrue(gnu, 'GNU timeout required; no skipped proof: ' + '; '.join(versions))
        with tempfile.TemporaryDirectory(prefix='sys-wrapper-') as tmp:
            directory = Path(tmp)
            launcher = directory / 'timeout-coreutils'
            if supervisor is not None:
                # Only the test const points to this fake. No installed fault hooks.
                launcher.write_text('#!/usr/bin/env python3\n'
                                    'import json, os, stat, subprocess, sys\n'
                                    'args = sys.argv[1:]\n'
                                    "assert args[:5] == ['--foreground', '--verbose', '-k', '1', '--']\n"
                                    "assert args[6:8] == ['/bin/sh', '-c']\n"
                                    "assert os.environ['LC_ALL'] == 'C'\n"
                                    "assert stat.S_IMODE(os.stat(args[10]).st_mode) == 0o700\n"
                                    + supervisor)
                launcher.chmod(0o755)
            elif not missing:
                # Match the real OpenWrt executable basename, hence its diagnostics.
                launcher.symlink_to(gnu)
            source = re.sub(r"'aetherproxy\.([a-z0-9_.]+)'",
                            lambda m: repr(str(directory / (m[1] + '.uc'))),
                            (LIB / 'sys.uc').read_text())
            (directory / 'sys.uc').write_text(source)
            (directory / 'const.uc').write_text(
                f"export const TMP_DIR = '{tmp}';\nexport const RANDOM_DEVICE = '/dev/urandom';\n"
                f"export const GNU_TIMEOUT = '{launcher}';\n")
            (directory / 'log.uc').write_text('''
export let events = [];
export function event(level, code, args) { push(events, { level, code, args }); };
''')
            if argv is None:
                command = f'echo $$ >"{tmp}/runner.pid"; echo run >>"{tmp}/calls"; ' + command
                argv = ['/bin/sh', '-c', command]
            script = directory / 'test.uc'
            script.write_text(f'''
import * as sys from '{directory}/sys.uc';
import * as log from '{directory}/log.uc';
let r = sys.run({json.dumps(argv)}, {json.dumps({'timeout': timeout, 'quiet': quiet})});
print(sprintf('%J', {{ result: r, events: log.events }}));
''')
            environ = dict(os.environ)
            for key, value in (env or {}).items():
                if value is None:
                    environ.pop(key, None)
                else:
                    environ[key] = value
            result = subprocess.run([binary, '-S', str(script)], text=True,
                                    capture_output=True, timeout=15, env=environ,
                                    preexec_fn=(lambda: signal.signal(signal.SIGTERM, signal.SIG_IGN))
                                    if ignore_term else None)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            reply = json.loads(result.stdout)
            self.assertEqual(list(directory.glob('aether-proxy-run.*')), [])
            calls = directory / 'calls'
            self.assertIn(len(calls.read_text().splitlines()) if calls.exists() else 0,
                          (expected_calls,) if isinstance(expected_calls, int) else expected_calls,
                          'command is never replayed')
            pidfile = directory / 'runner.pid'
            if pidfile.exists():
                self.assertFalse(Path('/proc', pidfile.read_text().strip()).exists(),
                                 'target left behind')
            self.assertFalse(any(e['code'] == 'CMD_RETRY' for e in reply['events']))
            return reply

    def test_command_exit_codes_are_not_timeout_or_wrapper_failure(self):
        for code in (0, 7, 124, 125, 137):
            with self.subTest(code=code):
                reply = self.run_case(command=f'echo output; echo real-error >&2; exit {code}')
                r = reply['result']
                self.assertEqual(r['code'], code)
                self.assertFalse(r['timed_out'])
                self.assertFalse(r['wrapper_failed'])
                self.assertEqual(r['stdout'], 'output\n')
                self.assertEqual(r['stderr'], 'real-error\n')
                self.assertEqual(r['supervisor_stderr'], '')
                self.assertEqual(r['wrapper_stderr'], '')
                self.assertEqual([e['code'] for e in reply['events']],
                                 ['CMD_RUN'] + (['CMD_FAILED'] if code else []))

    def test_zero_timeout_expires_promptly_with_real_supervisor_and_logs(self):
        for quiet in (False, True):
            with self.subTest(quiet=quiet):
                started = time.monotonic()
                # Immediate expiry may beat target startup; never require or claim execution.
                reply = self.run_case(command='exec sleep 2', timeout=0, quiet=quiet,
                                      expected_calls=(0, 1))
                self.assertLess(time.monotonic() - started, 1.5, 'zero must not disable the deadline')
                r = reply['result']
                self.assertEqual(r['code'], 124)
                self.assertEqual(r['supervisor_code'], 124)
                self.assertTrue(r['timed_out'])
                self.assertFalse(r['wrapper_failed'])
                self.assertFalse(r['not_started'], 'no inferred execution stage')
                self.assertEqual(r['supervisor_stderr'], TERM)
                self.assertEqual(r['stdout'], '')
                self.assertEqual(r['stderr'], '')
                self.assertEqual(r['wrapper_stderr'], '')
                self.assertEqual([e['code'] for e in reply['events']],
                                 ['CMD_RUN'] + ([] if quiet else ['CMD_FAILED']))
                diagnostic = reply['events'][0]['args']
                self.assertEqual(diagnostic['rc'], 124)
                self.assertGreaterEqual(diagnostic['ms'], 0)
                self.assertLess(diagnostic['ms'], 1500)
                if not quiet:
                    failure = reply['events'][1]['args']
                    self.assertEqual(failure['rc'], 124)
                    self.assertTrue(failure['timed_out'])
                    self.assertEqual(failure['supervisor_code'], 124)
                    self.assertEqual(failure['supervisor_stderr'], TERM.strip())

    def test_term_timeout(self):
        r = self.run_case(command='exec sleep 20', timeout=0.1)['result']
        self.assertEqual(r['code'], 124)
        self.assertEqual(r['supervisor_code'], 124)
        self.assertTrue(r['timed_out'])
        self.assertFalse(r['wrapper_failed'])
        self.assertEqual(r['stderr'], '')
        self.assertEqual(r['supervisor_stderr'], TERM)

    def test_kill_escalation(self):
        r = self.run_case(command='trap "" TERM; exec sleep 20', timeout=0.1)['result']
        self.assertEqual(r['code'], 124)
        self.assertEqual(r['supervisor_code'], 137)
        self.assertTrue(r['timed_out'])
        self.assertFalse(r['wrapper_failed'])
        self.assertEqual(r['supervisor_stderr'], TERM + KILL)
        self.assertEqual(r['stderr'], '')

    def test_inherited_ignored_term_does_not_disable_supervisor(self):
        r = self.run_case(command='exec sleep 20', timeout=0.1, ignore_term=True)['result']
        self.assertEqual(r['code'], 124)
        self.assertTrue(r['timed_out'])
        self.assertFalse(r['wrapper_failed'])
        self.assertIn(r['supervisor_stderr'], (TERM, TERM + KILL))

    def test_fast_small_hash_does_not_timeout(self):
        r = self.run_case(command="printf '%4095s' x | sha256sum")['result']
        self.assertEqual(r['code'], 0)
        self.assertFalse(r['timed_out'])
        self.assertFalse(r['wrapper_failed'])
        self.assertEqual(r['supervisor_stderr'], '')
        self.assertRegex(r['stdout'], r'^[0-9a-f]{64}  -\n$')

    def test_target_stderr_and_argv_cannot_forge_timeout(self):
        forged = TERM + KILL + '\n@@AP-RC@@ -1 false not_started\n'
        for code in (124, 125, 137):
            with self.subTest(code=code):
                reply = self.run_case(argv=['/bin/sh', '-c',
                    f'printf "%s" "$1" >&2; printf "%s" "$1"; exit {code}', 'sh', forged],
                    expected_calls=0)
                r = reply['result']
                self.assertEqual(r['code'], code)
                self.assertFalse(r['timed_out'])
                self.assertFalse(r['wrapper_failed'])
                self.assertEqual(r['stderr'], forged)
                self.assertEqual(r['stdout'], forged)
                self.assertEqual(r['supervisor_stderr'], '')

    def test_no_timeout_does_not_require_gnu(self):
        r = self.run_case(command='echo direct; exit 124', timeout=None, missing=True)['result']
        self.assertEqual(r['code'], 124)
        self.assertEqual(r['stdout'], 'direct\n')
        self.assertIsNone(r['supervisor_code'])
        self.assertFalse(r['timed_out'])
        self.assertFalse(r['wrapper_failed'])

    def test_argv_is_not_shell_interpolated(self):
        value = 'spaces; $(exit 99) "quote"\nsecond line'
        r = self.run_case(argv=['/bin/sh', '-c', 'printf "%s" "$1"', 'sh', value],
                          expected_calls=0)['result']
        self.assertEqual(r['code'], 0)
        self.assertEqual(r['stdout'], value)

    def test_target_locale_preserved_and_supervisor_locale_fixed(self):
        for locale in (None, '', 'C.UTF-8'):
            with self.subTest(locale=locale):
                r = self.run_case(command='printf "%s|%s|%s" "${LC_ALL+set}" "${LC_ALL-}" "$LANG"',
                                  env={'LC_ALL': locale, 'LANG': 'C.UTF-8'})['result']
                self.assertEqual(r['stdout'], ('||C.UTF-8' if locale is None
                                              else f'set|{locale}|C.UTF-8'))
                self.assertFalse(r['wrapper_failed'])
        r = self.run_case(command='exec sleep 20', timeout=0.1,
                          env={'LC_ALL': 'C.UTF-8'})['result']
        self.assertEqual(r['supervisor_stderr'], TERM)
        self.assertTrue(r['timed_out'])

    def test_supervisor_errors_are_explicit_and_not_retried(self):
        for code, diagnostic in ((125, 'timeout-coreutils: timer_create: injected failure\n'),
                                 (127, "timeout-coreutils: failed to run command '/bin/sh': injected\n")):
            with self.subTest(code=code):
                reply = self.run_case(expected_calls=0, supervisor=
                    f'sys.stderr.write({diagnostic!r})\nsys.exit({code})\n')
                r = reply['result']
                self.assertEqual(r['code'], 125)
                self.assertEqual(r['supervisor_code'], code)
                self.assertTrue(r['wrapper_failed'])
                self.assertFalse(r['timed_out'])
                self.assertFalse(r['not_started'], 'no inferred replay permission')
                self.assertEqual(r['stderr'], '')
                self.assertEqual(r['supervisor_stderr'], diagnostic)
                self.assertEqual(reply['events'][-1]['args']['failure_kind'], 'wrapper')

    def test_missing_gnu_is_wrapper_failure(self):
        r = self.run_case(missing=True, expected_calls=0)['result']
        self.assertEqual(r['code'], 125)
        self.assertTrue(r['wrapper_failed'])
        self.assertFalse(r['timed_out'])
        self.assertNotEqual(r['supervisor_stderr'], '')

    def test_unknown_result_after_execution_is_never_replayed(self):
        r = self.run_case(supervisor=
            "subprocess.run(args[6:], check=False)\n"
            "sys.stderr.write('timeout-coreutils: internal failure after launch\\n')\n"
            "sys.exit(125)\n")['result']
        self.assertTrue(r['wrapper_failed'])
        self.assertFalse(r['not_started'])
        self.assertFalse(r['timed_out'])

    def test_unreadable_result_after_execution_is_not_replayed(self):
        r = self.run_case(command='echo target-error >&2', supervisor=
            "subprocess.run(args[6:], check=False)\n"
            "os.unlink(os.path.join(args[10], 'stdout'))\n"
            "sys.exit(0)\n")['result']
        self.assertEqual(r['code'], 125)
        self.assertTrue(r['wrapper_failed'])
        self.assertFalse(r['not_started'])
        self.assertFalse(r['timed_out'])
        self.assertEqual(r['stderr'], 'target-error\n')

    def test_no_signal_evidence_never_sets_timed_out(self):
        # Inject early supervisor completion without waiting for any wall-clock race.
        for code in (124, 137):
            with self.subTest(code=code):
                r = self.run_case(supervisor=f'sys.exit({code})\n', expected_calls=0)['result']
                self.assertEqual(r['code'], code)
                self.assertFalse(r['timed_out'])

    def test_partial_or_unexpected_diagnostics_fail_closed(self):
        for diagnostic in (TERM.rstrip('\n'), TERM + 'unexpected internal error\n',
                           "timeout-coreutils: sending signal TERM to command 'caller'\n"):
            with self.subTest(diagnostic=diagnostic):
                r = self.run_case(expected_calls=0, supervisor=
                    f'sys.stderr.write({diagnostic!r})\nsys.exit(137)\n')['result']
                self.assertTrue(r['wrapper_failed'])
                self.assertEqual(r['code'], 125)
                self.assertFalse(r['timed_out'])

    def test_inconsistent_signal_evidence_is_wrapper_failure(self):
        r = self.run_case(expected_calls=0, supervisor=
            f'sys.stderr.write({TERM!r})\nsys.exit(0)\n')['result']
        self.assertEqual(r['code'], 125)
        self.assertTrue(r['wrapper_failed'])
        self.assertFalse(r['timed_out'])

    def test_quiet_preserves_result(self):
        reply = self.run_case(command='exit 125', quiet=True)
        self.assertEqual(reply['result']['code'], 125)
        self.assertFalse(reply['result']['wrapper_failed'])
        self.assertEqual([e['code'] for e in reply['events']], ['CMD_RUN'])

    def test_reload_failure_is_unapplied_and_visible(self):
        binary = os.environ.get('UCODE') or shutil.which('ucode')
        self.assertTrue(binary, 'ucode required')
        source = (LIB / 'reload.uc').read_text()
        record = source[source.index('function record_reload('):source.index('// One cleanup boundary')]
        source = (LIB / 'cmd/status.uc').read_text()
        warning = source[source.index('\t// Keep the overview warning'):source.index('\tcurrent.explicit_lan =')]
        with tempfile.TemporaryDirectory(prefix='reload-unapplied-') as tmp:
            script = Path(tmp) / 'test.uc'
            script.write_text('''
let current = { state: 'running', node_id: 'old', last_error: null };
let events = [];
let log = { event: function(level, code, args) { push(events, { level, code, args }); } };
let state_file = {
    read: function(dir) { return current; },
    write: function(dir, value) { current = value; return true; }
};
function run_dir(daemon) { return '/mock/run'; };
function check(ok, message) { if (!ok) die(message); };
''' + record + '''
let r = record_reload({}, { ok: false, detail: 'wrapper failed' }, null);
check(!r.ok && r.last_reload.applied == false, 'failure result');
check(current.state == 'running' && current.node_id == 'old', 'retain real runtime');
check(current.last_reload.applied == false && !current.last_reload.ok, 'persist unapplied');
check(events[0].args.applied == false && events[0].args.step == 'reload:not_applied', 'explicit event');
''' + warning + '''
check(index(current.last_error, 'RELOAD_NOT_APPLIED:') == 0, 'overview sees failure despite successful probes');
let success = record_reload({}, { ok: true, state: {} }, { node: 'new', mode: 'gfw' });
check(success.last_reload.applied && current.last_reload.applied, 'success replaces failed completion');
print('unapplied: PASS\\n');
''')
            result = subprocess.run([binary, '-S', str(script)], text=True,
                                    capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
