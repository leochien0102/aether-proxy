#!/usr/bin/env python3
"""Local full gate; all artifacts live outside the worktree. See README.md."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True
from isolation import Process, signal_cleanup, tree_lock
from daemon_plan import busybox_selected, duration, expand

ROOT = Path(__file__).resolve().parents[2]
PYTHON = [sys.executable, '-B']


def tasks():
    result = [('bootstrap', ['bash', 'tests/host/bootstrap.sh']),
              ('review', ['bash', 'tests/review.sh', '--lint-only', 'origin/main'])]
    result += [(name, PYTHON + [f'tests/ci/test_{name}.py'])
               for name in ('build_scope', 'component_assets', 'release_paths')]
    result += [('unit', ['tests/host/ucode', 'tests/run.uc']),
               ('offline', ['bash', 'tests/offline/gate_t128_offline.sh'])]
    result += [(name.split('/')[-1], ['bash', f'tests/{name}/run.sh']) for name in
               ('update', 'cli', 'stats', 'status', 'node', 'daemon', 'monitor',
                'reload', 'stubs/procd', 'sub-status', 'sub', 'job', 'rpcd',
                'probe', 'luci', 'schedule', 'rules', 'compat')]
    result += [('data', PYTHON + ['-m', 'unittest', 'tools/data/test_build.py']),
               ('channel', PYTHON + ['-m', 'unittest', 'discover', 'tools/channel']),
               ('xray', ['bash', 'tests/ci/xray.sh'])]
    result += [(name, PYTHON + [f'tests/ci/test_{name}.py'])
               for name in ('review', 'isolation', 'full', 'daemon_plan')]
    # The review precondition and its regression test need distinct log keys.
    result[-4] = ('review_quick', result[-4][1])
    return result


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args], text=True).strip()


def channel_pin(root):
    text = (root / '.github/workflows/test.yml').read_text()
    match = re.search(r'repository: leochien0102/aether-proxy-channel\s+ref: ([0-9a-f]{40})\b', text)
    if not match:
        raise RuntimeError('cannot parse paired channel SHA from test.yml')
    return match[1]


def xray_versions(root):
    minimum = re.search(r"export const XRAY_MIN_VERSION = '([^']+)';",
                        (root / 'aether-proxy/src/lib/const.uc').read_text())
    latest = re.search(r'^XRAY_LATEST_TESTED=([^\s]+)',
                       (root / 'tests/ci/xray.sh').read_text(), re.M)
    if not minimum or not latest:
        raise RuntimeError('cannot parse Xray versions')
    return list(dict.fromkeys((minimum[1], latest[1])))


def evidence(text):
    """Keep independent counters, never add overlapping shell/summary totals."""
    lines = text.splitlines()
    return {
        'lines': {word: sum(bool(re.match(r'^\s*' + word + r'(?:\s|:|$)', line))
                            for line in lines) for word in ('PASS', 'FAIL', 'WARN', 'SKIP', 'ok')},
        'unittest': [int(n) for n in re.findall(r'^Ran (\d+) tests? in ', text, re.M)],
        'reported_counts': [{'count': int(n), 'kind': kind} for n, kind in
                            re.findall(r'\b(\d+) (passed|failed|skipped|checked)\b', text)],
        'summaries': [line.strip() for line in lines if re.search(
            r'\b\d+ (?:passed|failed|skipped|checked)\b|\b\d+/\d+ (?:passed|tests)\b', line)],
        'skip_reasons': [line.strip() for line in lines if re.search(r'\bskip(?:ped)?\b', line, re.I)],
        'xray': [{'version': v, 'checked': int(n), 'failed': int(f)}
                 for v, n, f in re.findall(r'^xray (\S+): (\d+) checked, (\d+) failed$', text, re.M)],
        'xray_version_output': [line for line in lines if line.startswith('Xray ')],
    }


def compare(left, right):
    """Compare semantics, not durations, paths, or scheduler completion order."""
    errors = []
    for field in ('sha', 'channel_sha', 'variants'):
        if left.get(field) != right.get(field):
            errors.append(f'{field} differs')
    if sorted((left.get('jobs', 0), right.get('jobs', 0)))[0] != 1 or max(left.get('jobs', 0), right.get('jobs', 0)) <= 1:
        errors.append('comparison requires one serial and one parallel run')
    for label, report in (('left', left), ('right', right)):
        if report.get('exit_code') != 0 or not report.get('clean_tree'):
            errors.append(f'{label} is not a successful clean gate')
        conditions = report.get('variants', {})
        expected = expand(tasks(), {'RAW_LOG_BUSYBOX': '1' if conditions.get('busybox_available') or
                                   conditions.get('RAW_LOG_BUSYBOX') == '1' else '0', 'PATH': ''})
        if (len(report['items']) != len(expected) or
                {item['name'] for item in report['items']} != {name for name, _ in expected} or
                any(item['status'] != 'passed' or item['exit_code'] != 0 for item in report['items'])):
            errors.append(f'{label} is incomplete')
    a = {item['name']: item for item in left['items']}
    b = {item['name']: item for item in right['items']}
    if a.keys() != b.keys():
        errors.append('task set differs')
    for name in a.keys() & b.keys():
        for field in ('argv', 'exit_code', 'status', 'skip_reason', 'counts', 'variants'):
            if a[name].get(field) != b[name].get(field):
                errors.append(f'{name}: {field} differs')
    return errors


def run(root, out, jobs, plan=None, env=None, validate=True, timeout=3600):
    root, out = Path(root).resolve(), Path(out).resolve()
    if out == root or root in out.parents:
        raise ValueError('--out must be outside the repository')
    # Never overwrite a previous run or silently compare stale logs.
    out.mkdir(parents=True, exist_ok=False)
    start = time.monotonic()
    env = dict(os.environ if env is None else env, PYTHONDONTWRITEBYTECODE='1',
               GIT_ALLOW_PROTOCOL='file', GIT_TERMINAL_PROMPT='0', KEEP_TMP='0')
    for key in ('CHANNEL_WORKTREE', 'CI_TOOLS_DIR'):
        if env.get(key):
            env[key] = str(Path(env[key]).resolve())
    report = {'sha': None, 'channel_sha': None, 'jobs': jobs, 'items': [],
              'variants': {'RAW_LOG_BUSYBOX': env.get('RAW_LOG_BUSYBOX', '0'),
                           'busybox_available': shutil.which('busybox', path=env.get('PATH')) is not None,
                           'T128_CI_NETNS': env.get('T128_CI_NETNS', '0')},
              'exit_code': 1, 'clean_tree': False}
    for name, argv in (expand(tasks(), env) if plan is None else plan):
        (out / f'{name}.log').touch()
        report['items'].append({'name': name, 'argv': list(map(str, argv)),
                                'status': 'skipped', 'skip_reason': 'not reached',
                                'seconds': 0, 'exit_code': None, 'counts': evidence(''),
                                'log': f'{name}.log'})
        if name.startswith('daemon-'):
            report['items'][-1]['variants'] = {
                'RAW_LOG_BUSYBOX': argv[1].split('=', 1)[1] if argv[0] == 'env' else env.get('RAW_LOG_BUSYBOX', '0'),
                'busybox_available': report['variants']['busybox_available'],
            }
        if name == 'daemon':
            selected = busybox_selected(env)
            report['items'][-1]['variants'] = {
                'raw_log_host': True, 'raw_log_busybox': selected,
                'busybox_skip_reason': None if selected else 'RAW_LOG_BUSYBOX != 1 and busybox not on PATH',
                'internal_parallelism': False, 'flat_python_tasks': plan is None,
                'scope': 'bash' if plan is None else 'custom',
            }
    active = {}

    def finish(item, rc, began):
        item.update(exit_code=rc, seconds=round(time.monotonic() - began, 6),
                    status='passed' if rc == 0 else 'failed', skip_reason=None)
        item['counts'] = evidence((out / item['log']).read_text(errors='replace'))
        if item['name'] == 'xray' and rc == 0:
            counts = item['counts']['xray']
            expected = env['XRAY_CHECK_VERSIONS'].split()
            if ([c['version'] for c in counts] != expected or
                    any(c['checked'] <= 0 or c['failed'] for c in counts) or
                    item['counts']['lines']['ok'] != sum(c['checked'] for c in counts) or
                    [line.split(' ', 2)[1] for line in item['counts']['xray_version_output']] != expected):
                item.update(exit_code=1, status='failed')
                item['error'] = 'missing/inconsistent Xray version or PASS counts'

    def launch(item, stack):
        log = stack.enter_context((out / item['log']).open('wb'))
        began = time.monotonic()
        if validate and item['name'] == 'xray':
            cache = env.get('CI_TOOLS_DIR', '')
            missing = [v for v in env['XRAY_CHECK_VERSIONS'].split()
                       if not cache or not os.access(Path(cache) / f'xray-{v}/xray', os.X_OK)]
            if missing:
                log.write(f'missing cached Xray tools (downloads forbidden): {missing}\n'.encode())
                log.flush()
                finish(item, 2, began)
                return False
        task_env = env
        if plan is None and item['name'] != 'bootstrap':
            task_env = dict(env, AETHER_PROXY_TEST_UCI_ISOLATE=str(root / 'tests/host/prefix/lib/uci-isolate.so'))
        if item['name'].startswith('daemon-'):
            task_env = dict(task_env,
                            AETHER_PROXY_TEST_LOGFILTER=str(root / 'aether-proxy/files/aether-proxy-logfilter.awk'),
                            AETHER_PROXY_TEST_RAW_LOG_COLLECTOR=str(root / 'aether-proxy/files/aether-proxy-rawlog.sh'))
        owned = stack.enter_context(Process(item['argv'], timeout=timeout, cwd=root,
                                            env=task_env, stdout=log, stderr=log))
        item.update(status='running', skip_reason=None)
        active[item['name']] = (item, owned, began)
        return True

    try:
        report['sha'] = git(root, 'rev-parse', 'HEAD')
        with signal_cleanup(), tree_lock(root):
            report['sha'] = git(root, 'rev-parse', 'HEAD')
            if git(root, 'status', '--porcelain'):
                raise RuntimeError('gate requires a clean working tree')
            if validate:
                channel = env.get('CHANNEL_WORKTREE')
                if not channel:
                    raise RuntimeError('CHANNEL_WORKTREE must be supplied')
                report['channel_sha'] = git(channel, 'rev-parse', 'HEAD')
                if report['channel_sha'] != channel_pin(root):
                    raise RuntimeError('CHANNEL_WORKTREE does not match test.yml pinned SHA')
                if not (Path(channel) / '.github/workflows/publish-channel.yml').is_file():
                    raise RuntimeError('CHANNEL_WORKTREE missing publish-channel.yml')
                env['XRAY_CHECK_VERSIONS'] = ' '.join(xray_versions(root))
                report['variants']['xray_versions'] = env['XRAY_CHECK_VERSIONS'].split()
            pending = list(report['items'])
            # Exclusive prerequisites, then measured longest work first. Each
            # daemon work unit consumes exactly one of the same global slots.
            barriers = pending[:2]
            pending = barriers + sorted(pending[2:], key=lambda x: -duration(x['name']))
            with ExitStack() as stack:
                try:
                    failed = False
                    while pending or active:
                        while pending and len(active) < jobs and not failed:
                            item = pending[0]
                            if (item in barriers and active) or (active and any(x in barriers for x, _, _ in active.values())):
                                break
                            pending.pop(0)
                            if not launch(item, stack):
                                failed = True
                                break
                            if item in barriers:
                                break
                        for name, (item, owned, began) in list(active.items()):
                            rc = owned.process.poll()
                            if rc is None:
                                continue
                            owned.wait()
                            finish(item, rc, began)
                            del active[name]
                            failed |= item['exit_code'] != 0
                        if failed:
                            break
                        if active:
                            time.sleep(.02)
                    report['exit_code'] = int(failed)
                finally:
                    for item, owned, began in active.values():
                        owned.close()
                        finish(item, owned.wait(), began)
                        item.update(status='cancelled', skip_reason='gate failed or interrupted')
                    for item in pending:
                        item['skip_reason'] = 'prerequisite failed or gate interrupted'
                    report['clean_tree'] = not git(root, 'status', '--porcelain')
                    if not report['clean_tree'] or git(root, 'rev-parse', 'HEAD') != report['sha']:
                        raise RuntimeError('gate changed working tree or HEAD; refusing automatic reset')
    except SystemExit as exc:
        report.update(exit_code=int(exc.code), error='interrupted')
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as exc:
        report.update(exit_code=1, error=str(exc))
    finally:
        report['seconds'] = round(time.monotonic() - start, 6)
        (out / 'summary.json').write_text(json.dumps(report, indent=2, ensure_ascii=False) + '\n')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('-j', type=int, choices=range(1, 6), default=4)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--compare', nargs=2, type=Path, metavar=('SERIAL_JSON', 'PARALLEL_JSON'))
    args = parser.parse_args()
    if args.compare:
        errors = compare(*(json.loads(path.read_text()) for path in args.compare))
        print('\n'.join(errors) if errors else 'PASS serial/parallel equivalent')
        return int(bool(errors))
    if args.out is None:
        parser.error('--out is required')
    try:
        report = run(ROOT, args.out, args.j)
    except (ValueError, OSError) as exc:
        parser.error(str(exc))
    print(f"gate exit={report['exit_code']} seconds={report['seconds']} summary={args.out / 'summary.json'}")
    return report['exit_code']


if __name__ == '__main__':
    sys.exit(main())
