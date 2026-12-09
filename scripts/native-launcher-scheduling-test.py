#!/usr/bin/env python3
"""Delay fixture wakeups and lock contenders under the original mutant deadline.

Use --harness with an older native-launcher-test.py to reproduce the fixed
build sleep exhausting that deadline. This is a scheduling mechanism control,
not attribution of the historical full-suite timeout.
"""

import argparse
import importlib.util
import multiprocessing
import multiprocessing.synchronize
from pathlib import Path
import subprocess
import sys
import time
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def worker(harness, case):
    with patch.object(sys, 'argv', [str(harness), '--mutant', case]):
        spec = importlib.util.spec_from_file_location('launcher_fixture', harness)
        fixture = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixture)
    fixture.ROOT = ROOT
    context = multiprocessing.get_context('fork')
    arrivals = context.Value('i', 0)
    sleeps = []
    sleep = time.sleep
    barrier_wait = multiprocessing.synchronize.Barrier.wait

    def late_wakeup(seconds):
        sleeps.append(seconds)
        # A requested 50 ms is only a minimum. Model delayed scheduling each
        # time the old fixture relinquishes the CPU while holding its lock.
        sleep(2 if seconds == 0.05 else seconds)

    def late_arrival(barrier, timeout=None):
        with arrivals.get_lock():
            arrivals.value += 1
        sleep(2)
        return barrier_wait(barrier, timeout)

    with patch.object(time, 'sleep', side_effect=late_wakeup), \
         patch.object(multiprocessing.synchronize.Barrier, 'wait', late_arrival):
        try:
            fixture.main()
        except AssertionError as exc:
            if case == 'fallback':
                assert str(exc) == 'control missed: fixture-build', str(exc)
            elif case == 'locking':
                assert str(exc) in ('', 'concurrent callers built more than once'), str(exc)
            else:
                raise
        else:
            assert case == 'control', case + ' survived'
    assert not sleeps, 'fixture still uses fixed build sleeps'
    assert arrivals.value == (0 if case == 'fallback' else 3), arrivals.value
    print('OK delayed scheduling ' + case + ': expected verdict, original timeout', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--harness', type=Path, default=ROOT / 'scripts/native-launcher-test.py')
    parser.add_argument('--only', choices=('fallback', 'locking', 'control'))
    parser.add_argument('--worker', choices=('fallback', 'locking', 'control'))
    args = parser.parse_args()
    if args.worker:
        worker(args.harness, args.worker)
        return
    for case in ((args.only,) if args.only else ('fallback', 'locking', 'control')):
        start = time.monotonic()
        subprocess.run([sys.executable, '-B', __file__, '--harness', str(args.harness),
                        '--worker', case], check=True, timeout=60)
        print(f'OK scheduling reproduction {case} in {time.monotonic() - start:.3f}s', flush=True)


if __name__ == '__main__':
    main()
