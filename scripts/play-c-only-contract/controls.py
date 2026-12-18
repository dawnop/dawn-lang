#!/usr/bin/env python3
"""Compile isolated runner mutants, then demand the C contract catches each.

The C HTTP sentinel test is the positive control as well as the oracle. The
cross-target write mutant uses the route's recording-host test to distinguish
writes even when a normal sample happens to have equal C and paired tables.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def worker_count():
    raw = os.environ.get('DAWN_PLAY_C_CONTROLS_JOBS')
    if raw is not None and raw.strip() != '':
        try:
            jobs = int(raw)
        except ValueError as exc:
            raise SystemExit(f'FAIL: invalid DAWN_PLAY_C_CONTROLS_JOBS: {raw!r} (must be a positive integer)') from exc
        if jobs < 1:
            raise SystemExit(f'FAIL: invalid DAWN_PLAY_C_CONTROLS_JOBS: {raw!r} (must be a positive integer)')
        return jobs
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    return max(1, min(cpus, 4))


root = Path(__file__).resolve().parents[2]
dawnc = str(Path(sys.argv[1]).resolve())
jobs = worker_count()
names = ('javap-before-c', 'paired-c-job', 'native-fallback', 'old-key', 'jvm-writes-c')
# Schedule jvm-writes-c first (LPT: it runs both dawnc build and dawnc test).
schedule = ('jvm-writes-c', 'javap-before-c', 'paired-c-job', 'native-fallback', 'old-key')

with tempfile.TemporaryDirectory(prefix='play-c-controls.') as work:
    def run_control(name):
        dest = Path(work) / name
        dest.mkdir(parents=True, exist_ok=True)
        shutil.copytree(root / 'playground', dest / 'playground', ignore=shutil.ignore_patterns('build', '__pycache__'))
        (dest / 'packages').symlink_to(root / 'packages', target_is_directory=True)
        subprocess.run([sys.executable, root / 'scripts/play-c-only-contract/mutate.py', name, dest], check=True)
        binary = dest / 'play'
        built = subprocess.run([dawnc, 'build', dest / 'playground', '-o', binary], capture_output=True, timeout=180)
        assert built.returncode == 0, (name, 'mutant must compile', built.stderr[-3000:])
        run_env = dict(os.environ)
        work_root = dest / 'work'
        work_root.mkdir()
        run_env['PLAY_WORK_ROOT'] = str(work_root)
        if name == 'jvm-writes-c':
            command = [dawnc, 'test', dest / 'playground']
            expected = b'paired success and cacheable failure only write the requested schema key'
        else:
            command = [sys.executable, '-I', '-B', root / 'playground/test/c-only-contract.py', binary, dawnc]
            expected = b'AssertionError'
        tested = subprocess.run(list(map(str, command)), capture_output=True, env=run_env, timeout=180)
        assert tested.returncode != 0 and expected in tested.stdout + tested.stderr, (name, 'mutant was not caught', tested.stdout[-1000:], tested.stderr[-1000:])
        return f'OK negative control: {name} compiled, then the corresponding contract went red'

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {name: pool.submit(run_control, name) for name in schedule}
        results = {name: futures[name].result() for name in names}
    for name in names:
        print(results[name], flush=True)
