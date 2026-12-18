#!/usr/bin/env python3
"""Delay fixture wakeups and lock contenders under the original mutant deadline.

Use --harness with an older native-launcher-test.py to reproduce the fixed
build sleep exhausting that deadline. This is a scheduling mechanism control,
not attribution of the historical full-suite timeout.
"""

import argparse
import ast
from collections import Counter
import importlib.util
import multiprocessing
import multiprocessing.synchronize
from pathlib import Path
import subprocess
import sys
import time
from types import CodeType
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def restore_build_sleep(fixture, harness):
    """Restore the removed sleep in the real fixture for a negative control."""
    tree = ast.parse(harness.read_text(), filename=str(harness))
    caches = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == 'caches']
    assert len(caches) == 1
    builds = [node for node in caches[0].body if isinstance(node, ast.FunctionDef) and node.name == 'build']
    assert len(builds) == 1
    positions = [index for index, node in enumerate(builds[0].body)
                 if isinstance(node, ast.Assign) and
                 any(isinstance(target, ast.Name) and target.id == 'current' for target in node.targets)]
    assert len(positions) == 1
    builds[0].body[positions[0]:positions[0]] = ast.parse('time.sleep(0.05)').body
    fixture.time = time
    exec(compile(ast.fix_missing_locations(tree), str(harness), 'exec'), fixture.__dict__)


def unrelated_sleep():
    # The same interval as the removed build sleep must remain unrelated.
    time.sleep(0.05)
    # EOF can precede process exit. On Python 3.12 the timed wait after EOF
    # uses Popen._wait's sleep-based polling, as do native identity probes.
    subprocess.run([sys.executable, '-c',
                    'import os,time; os.close(1); os.close(2); time.sleep(0.02)'],
                   capture_output=True, timeout=5, check=True)


def worker(harness, case):
    legacy = case == 'old-build-sleep'
    selected = 'fallback' if legacy else case
    with patch.object(sys, 'argv', [str(harness), '--mutant', selected]):
        spec = importlib.util.spec_from_file_location('launcher_fixture', harness)
        fixture = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixture)
        if legacy:
            restore_build_sleep(fixture, harness)
    fixture.ROOT = ROOT
    builds = [code for code in fixture.caches.__code__.co_consts
              if isinstance(code, CodeType) and code.co_name == 'build']
    assert len(builds) == 1
    build_code = builds[0]
    context = multiprocessing.get_context('fork')
    arrivals = context.Value('i', 0)
    sleeps = []
    ignored = Counter()
    sleep = time.sleep
    barrier_wait = multiprocessing.synchronize.Barrier.wait

    def late_wakeup(seconds):
        caller = sys._getframe(1).f_code
        if caller is build_code:
            sleeps.append(seconds)
            # The fast negative control detects the restored sleep. An old
            # --harness still receives the original two-second delay.
            sleep(2 if seconds == 0.05 and not legacy else seconds)
        else:
            ignored[(Path(caller.co_filename).name, caller.co_qualname)] += 1
            sleep(seconds)

    def late_arrival(barrier, timeout=None):
        with arrivals.get_lock():
            arrivals.value += 1
        sleep(2)
        return barrier_wait(barrier, timeout)

    with patch.object(time, 'sleep', late_wakeup), \
         patch.object(multiprocessing.synchronize.Barrier, 'wait', late_arrival):
        unrelated_sleep()
        assert not sleeps, 'unrelated sleep was attributed to the fixture build'
        assert ignored[('native-launcher-scheduling-test.py', 'unrelated_sleep')] == 1
        print('OK unrelated sleeps do not count as fixture build sleeps', flush=True)
        for (filename, caller), count in sorted(ignored.items()):
            print(f'OK unrelated sleep control: {filename}:{caller} ({count} calls)', flush=True)
        ignored.clear()
        try:
            fixture.main()
        except AssertionError as exc:
            if selected == 'fallback':
                assert str(exc) == 'control missed: fixture-build', str(exc)
            elif case == 'locking':
                assert str(exc) in ('', 'concurrent callers built more than once'), str(exc)
            else:
                raise
        else:
            assert case == 'control', case + ' survived'
    for (filename, caller), count in sorted(ignored.items()):
        print(f'OK ignored fixture dependency sleep: {filename}:{caller} ({count} calls)', flush=True)
    if legacy:
        assert sleeps and all(seconds == 0.05 for seconds in sleeps), sleeps
        print(f'OK restored old fixture build sleeps observed: {len(sleeps)}', flush=True)
    assert not sleeps, 'fixture still uses fixed build sleeps'
    assert arrivals.value == (0 if case == 'fallback' else 3), arrivals.value
    print('OK delayed scheduling ' + case + ': expected verdict, original timeout', flush=True)


# High-load burst guard for each worker subprocess; assertions and sleep
# controls inside the worker remain unchanged.
WORKER_TIMEOUT_SECONDS = 180


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--harness', type=Path, default=ROOT / 'scripts/native-launcher-test.py')
    parser.add_argument('--only', choices=('fallback', 'locking', 'control'))
    parser.add_argument('--worker', choices=('fallback', 'locking', 'control', 'old-build-sleep'))
    args = parser.parse_args()
    if args.worker:
        worker(args.harness, args.worker)
        return
    for case in ((args.only,) if args.only else ('fallback', 'locking', 'control')):
        start = time.monotonic()
        subprocess.run([sys.executable, '-B', __file__, '--harness', str(args.harness),
                        '--worker', case], check=True, timeout=WORKER_TIMEOUT_SECONDS)
        print(f'OK scheduling reproduction {case} in {time.monotonic() - start:.3f}s', flush=True)
    if not args.only:
        run = subprocess.run([sys.executable, '-B', __file__, '--harness', str(args.harness),
                              '--worker', 'old-build-sleep'], capture_output=True, text=True,
                             timeout=WORKER_TIMEOUT_SECONDS)
        assert run.returncode != 0 and 'AssertionError: fixture still uses fixed build sleeps' in run.stderr, \
            'restored build sleep escaped detection\n' + run.stdout + run.stderr
        assert 'OK restored old fixture build sleeps observed:' in run.stdout, run.stdout
        print('OK RED restored old fixture build sleeps', flush=True)


if __name__ == '__main__':
    main()
