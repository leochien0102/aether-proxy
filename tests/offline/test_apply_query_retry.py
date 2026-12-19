#!/usr/bin/env python3
"""Execute real sets_export with offline command/event boundaries."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

# Keep wrapper regressions in the dispatch-fixed offline gate's discovery set.
from test_sys_wrapper import SysWrapper

ROOT = Path(__file__).resolve().parents[2]
LIB = ROOT / 'aether-proxy/src/lib'


class ApplyQueryRetry(unittest.TestCase):
    def test_sets_export_retry(self):
        binary = os.environ.get('UCODE') or shutil.which('ucode')
        if not binary:
            self.skipTest('ucode unavailable: apply query retries NOT executed')
        with tempfile.TemporaryDirectory(prefix='apply-query-retry-') as temporary:
            modules = Path(temporary)

            def imports(source):
                return re.sub(r"'aetherproxy\.([a-z0-9_.]+)'",
                              lambda m: "'" + str(modules / (m[1] + '.uc')) + "'", source)

            for name in ('apply', 'const', 'net'):
                (modules / f'{name}.uc').write_text(imports((LIB / f'{name}.uc').read_text()))
            for name in ('conflicts', 'bootstrap_dns'):
                (modules / f'{name}.uc').write_text("'use strict';\n")
            (modules / 'log.uc').write_text('''
export let events = [];
export function set_run_dir(dir) {};
export function event(level, code, args) { push(events, { level, code, args }); };
''')
            (modules / 'sys_real.uc').write_text(imports((LIB / 'sys.uc').read_text()))
            (modules / 'sys.uc').write_text(
                f"import {{ system_path as real_system_path }} from '{modules / 'sys_real.uc'}';\n" + '''
export let system_path = real_system_path;
export let calls = [];
let codes = [];
export function reset(sequence) { codes = sequence; calls = []; };
export function run(argv, opts) {
    push(calls, { argv, opts });
    let injected = length(codes) ? shift(codes) : 0;
    let code = type(injected) == 'object' ? injected.code : injected;
    let timed_out = type(injected) == 'object' ? injected.timed_out : code == 124;
    let wrapper_failed = type(injected) == 'object' ? injected.wrapper_failed : false;
    let name = argv[length(argv) - 1];
    return { code, timed_out, wrapper_failed, stderr: code ? 'injected failure' : '',
        stdout: sprintf('%J', { nftables: [{ set: { name,
            elem: [ '8.8.8.8', '1.1.1.1', '8.8.8.8' ] } }] }) };
};
''')
            script = modules / 'test.uc'
            script.write_text(imports('''
import * as apply from 'aetherproxy.apply';
import * as sys from 'aetherproxy.sys';
import * as log from 'aetherproxy.log';
function check(ok, message) { if (!ok) die(message); };
let ctx = { bin_dir: '/mock/bin', run_dir: '/mock/run' };
function reset(codes) { sys.reset(codes); splice(log.events, 0, length(log.events)); };
function retries(count) {
    let events = filter(log.events, e => e.code == 'CMD_RETRY');
    check(length(events) == count, 'retry event count');
    for (let i = 0; i < count; i++) {
        check(events[i].level == 'warn', 'retry severity');
        check(events[i].args.cmd == '/mock/bin/nft -j list set inet aetherproxy gfw4', 'retry command');
        check(events[i].args.attempt == i + 2, 'retry attempt');
        check(events[i].args.timeout == 10, 'retry timeout');
    }
    for (let call in sys.calls) {
        check(call.opts.timeout == 10 && call.opts.quiet == false, 'execution defaults');
        check(join(' ', call.argv) == '/mock/bin/nft -j list set inet aetherproxy ' + call.argv[6], 'read-only command');
    }
};
reset([]);
let baseline = apply.sets_export(ctx);
check(baseline.ok && baseline.detail == 'dynamic sets exported', 'baseline result');
for (let name in [ 'gfw4', 'udirect4', 'uproxy4' ])
    check(sprintf('%J', baseline.sets[name]) == '[ "1.1.1.1", "8.8.8.8" ]', 'sorted unique contents');
check(length(sys.calls) == 3 && length(log.events) == 0, 'baseline calls');
// Each dynamic set uses the retry wrapper; output is identical to the baseline.
for (let codes in [[124, 0], [0, 124, 0], [0, 0, 124, 0]]) {
    reset(codes);
    let recovered = apply.sets_export(ctx);
    check(sprintf('%J', recovered) == sprintf('%J', baseline), 'recovery preserves complete result');
    check(length(sys.calls) == 4, 'one retry only');
    check(length(filter(log.events, e => e.code == 'CMD_RETRY')) == 1, 'recovery event');
    check(length(filter(log.events, e => e.code == 'START_FAILED')) == 0, 'no startup failure on recovery');
}
reset([124, 0]);
apply.sets_export(ctx);
retries(1);
for (let on_stop in [ false, true ]) {
    reset([124, 124, 124, 0]);
    let failed = apply.sets_export(ctx, { on_stop });
    check(!failed.ok && failed.detail == 'nft list set gfw4 failed (124): injected failure', 'final failure detail');
    check(length(sys.calls) == 3, 'three attempts maximum, no next set');
    retries(2);
    let failures = filter(log.events, e => e.code == 'START_FAILED');
    check(length(failures) == (on_stop ? 0 : 1), 'on_stop failure semantics');
    if (!on_stop)
        check(failures[0].args.step == 'sets_export' && failures[0].args.detail == failed.detail, 'failure event');
}
for (let code in [ 1, 2, 125 ]) {
    reset([code, 0]);
    check(!apply.sets_export(ctx).ok && length(sys.calls) == 1, 'non-timeout fails immediately');
    retries(0);
}
for (let injected in [ { code: 124, timed_out: false },
                      { code: 125, timed_out: false, wrapper_failed: true },
                      { code: 124, timed_out: true, wrapper_failed: true } ]) {
    reset([injected, 0]);
    check(!apply.sets_export(ctx).ok && length(sys.calls) == 1, 'only proven timeout permits query retry');
    retries(0);
}
reset([124, 2, 0]);
check(!apply.sets_export(ctx).ok && length(sys.calls) == 2, 'non-timeout after retry fails immediately');
retries(1);
print('apply query retry: PASS\\n');
'''))
            result = subprocess.run([binary, '-S', str(script)], text=True,
                                    capture_output=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('apply query retry: PASS', result.stdout)


if __name__ == '__main__':
    unittest.main()
