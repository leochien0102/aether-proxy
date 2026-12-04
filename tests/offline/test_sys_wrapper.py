#!/usr/bin/env python3
"""Run the production ucode/shell wrapper with source-local fault injection only."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
LIB = ROOT / 'aether-proxy/src/lib'


class SysWrapper(unittest.TestCase):
    def run_case(self, inject='', assertions='', command='exit 0', timeout=10, expected_calls=1):
        binary = os.environ.get('UCODE') or shutil.which('ucode')
        self.assertTrue(binary, 'ucode required; no skipped proof')
        with tempfile.TemporaryDirectory(prefix='sys-wrapper-') as tmp:
            directory = Path(tmp)
            source = (LIB / 'sys.uc').read_text()
            # Injection is confined to a disposable module, never an environment
            # switch or test hook in the installed process launcher.
            if inject:
                old, new = inject
                self.assertEqual(source.count(old), 1, old)
                source = source.replace(old, new)
            source = source.replace(
                '\'          exec sleep "$2" >/dev/null;\'',
                f'\'          printf "%s\\\\n" "$$" >"{tmp}/timer.pid";\',\n'
                '    \'          exec sleep "$2" >/dev/null;\'')
            source = re.sub(r"'aetherproxy\.([a-z0-9_.]+)'",
                            lambda m: repr(str(directory / (m[1] + '.uc'))), source)
            (directory / 'sys.uc').write_text(source)
            (directory / 'const.uc').write_text(
                f"export const TMP_DIR = '{tmp}';\nexport const RANDOM_DEVICE = '/dev/urandom';\n")
            (directory / 'log.uc').write_text('''
export let events = [];
export function event(level, code, args) { push(events, { level, code, args }); };
''')
            script = directory / 'test.uc'
            command = f'echo $$ >"{tmp}/runner.pid"; echo run >>"{tmp}/calls"; ' + command
            script.write_text(f'''
import * as sys from '{directory}/sys.uc';
import * as log from '{directory}/log.uc';
function check(ok, message) {{ if (!ok) die(message); }};
let r = sys.run(['sh', '-c', {command!r}], {{ timeout: {timeout} }});
{assertions}
print('wrapper: PASS\\n');
''')
            result = subprocess.run([binary, '-S', str(script)], text=True,
                                    capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('wrapper: PASS', result.stdout)
            self.assertEqual(list(directory.glob('aether-proxy-run.*')), [])
            calls = directory / 'calls'
            self.assertEqual(len(calls.read_text().splitlines()) if calls.exists() else 0,
                             expected_calls, 'command executed at most once')
            for name in ('runner.pid', 'timer.pid'):
                path = directory / name
                if path.exists():
                    self.assertFalse(Path('/proc', path.read_text().strip()).exists(),
                                     f'{name} left behind')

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

    def test_real_command_failure_not_retried(self):
        self.run_case(command='echo real-error >&2; exit 7', assertions='''
check(r.code == 7 && !r.wrapper_failed && !r.timed_out, 'real command status');
check(length(log.events) == 2, 'no retry');
check(log.events[1].code == 'CMD_FAILED' && !log.events[1].args.wrapper_failed, 'command diagnostic');
''')

    def test_real_125_is_not_wrapper_failure(self):
        self.run_case(command='exit 125', assertions="check(r.code == 125 && !r.wrapper_failed, 'real 125');")

    def test_missing_result_not_retried(self):
        self.run_case(inject=('\'printf "\\\\n@@AP-RC@@ %s %s\\\\n" "$rc" "$timed"\'', "':'"),
                      assertions='''
check(r.code == 125 && r.wrapper_failed && !r.not_started, 'unknown result is wrapper failure');
check(length(log.events) == 2 && log.events[1].args.failure_kind == 'wrapper', 'unknown never replayed');
''')

    def test_publication_failure_once_then_success(self):
        self.run_case(inject=(
            '\'  if ! wr "$sleeper" "" || ! wr "$grace" ""; then\'',
            '\'  if mkdir "$d/../injected-once" 2>/dev/null; then\''), assertions='''
check(r.code == 0 && !r.wrapper_failed, 'safe recovery');
check(length(filter(log.events, e => e.code == 'CMD_RETRY')) == 1, 'one safe retry');
''')

    def test_publication_failure_twice(self):
        self.run_case(inject=(
            '\'  if ! wr "$sleeper" "" || ! wr "$grace" ""; then\'',
            "'  if true; then'"), command='exit 99', expected_calls=0, assertions='''
check(r.code == 125 && r.wrapper_failed && r.not_started, 'explicit never executed');
check(length(filter(log.events, e => e.code == 'CMD_RETRY')) == 1, 'bounded retry');
check(log.events[length(log.events)-1].args.failure_kind == 'wrapper', 'wrapper diagnostic');
''')

    def test_early_timer_is_not_timeout(self):
        self.run_case(inject=(
            '\'          exec sleep "$2" >/dev/null;\'',
            "'          while [ ! -f \"${1%/*}/../calls\" ]; do sleep 0.01; done; exit 0;'"), command='exec sleep 2', assertions='''
check(r.wrapper_failed && r.code == 125 && !r.timed_out, 'early timer rejected');
check(length(filter(log.events, e => e.code == 'CMD_RETRY')) == 0, 'started command never retried');
''')

    def test_completed_command_wins_over_delayed_timer(self):
        self.run_case(inject=(
            '\'    wait "$runner"; rrc=$?;\'',
            '\'    wait "$runner"; rrc=$?; wait "$timer_sup";\''),
            command='exit 7', timeout=1, assertions="check(r.code == 7 && !r.timed_out && !r.wrapper_failed, 'completed command wins');")

    def test_handshake_failure_after_start_never_replays(self):
        self.run_case(inject=(
            '\'          if ! { printf "%s\\\\n" "$$" >"$1" || printf "%s\\\\n" "$$" >"$1" || printf "%s\\\\n" "$$" >"$1"; }; then\',\n\t\'            printf "\\\\nF sleep;\\\\n"; exit 125;\'',
            '\'          while [ ! -f "${1%/*}/../calls" ]; do sleep 0.01; done; if true; then\',\n\t\'            printf "\\\\nF sleep;\\\\n"; exit 125;\''),
            command='exec sleep 20', assertions='''
check(r.wrapper_failed && !r.not_started && !r.timed_out, 'post-start handshake failure');
check(length(filter(log.events, e => e.code == 'CMD_RETRY')) == 0, 'no replay after start');
''')

    def test_timeout_escalates_ignored_term(self):
        self.run_case(command='trap "" TERM; exec sleep 20', timeout=1,
                      assertions="check(r.code == 124 && r.timed_out && !r.wrapper_failed, 'TERM to KILL');")

    def test_true_timeout(self):
        self.run_case(command='exec sleep 20', timeout=1, assertions="check(r.code == 124 && r.timed_out && !r.wrapper_failed, 'real deadline');")


if __name__ == '__main__':
    unittest.main()
