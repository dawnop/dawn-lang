#!/usr/bin/env python3
"""Compare independent C and retained JVM HTTP views against the paired runner.

The baseline is the dispatched source revision, built with the same compiler
and limits. Preserve all payload fields, map local ids through source identity,
and report interleaved measurements rather than asserting a speed multiplier.
Matrix mode is a regression gate; timing modes are manual acceptance tools.
"""
import base64
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import contextmanager
import gzip
import hashlib
import io
import itertools
import json
import os

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path
import re
import resource
import statistics
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

# Correctness charges CPU work; the enclosing job owns the wall watchdog.
# Children inherit this per-process allowance throughout the complete warm.
FULL_WARM_CPU_SECONDS = 180

BASE = 'fdebffc0aca84ef8346a550381488912cb247a89'
ROOT = Path(__file__).resolve().parents[2]
runner, dawnc = map(str, map(Path, sys.argv[1:3]))
mode = sys.argv[3] if len(sys.argv) > 3 else 'matrix'
assert mode in ('matrix', 'all', '0', '1', '2', '3', '4'), mode


def matrix_workers():
    raw = os.environ.get('DAWN_PLAY_TEST_JOBS')
    if raw is not None and raw.strip() != '':
        jobs = int(raw)
        if jobs < 1:
            raise ValueError('DAWN_PLAY_TEST_JOBS must be >= 1')
        return jobs
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    return max(1, min(cpus, 4))


_cmd_seq = itertools.count()
_cmd_lock = threading.Lock()


def run(argv, *, timeout=180, cpu_seconds=None, **kw):
    argv = list(map(str, argv))
    if cpu_seconds is not None:
        argv = [sys.executable, str(ROOT / 'scripts/cpu-limit.py'),
                str(cpu_seconds), '--', *argv]
        timeout = None
    with _cmd_lock:
        seq = next(_cmd_seq)
    record = w / 'commands' / str(seq)
    record.mkdir()
    metadata = {'argv': argv, 'returncode': None, 'timeout': False,
                'wall_timeout_seconds': timeout, 'cpu_limit_seconds': cpu_seconds}
    started = time.monotonic()
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    try:
        p = subprocess.run(argv, capture_output=True, timeout=timeout, **kw)
    except subprocess.TimeoutExpired as error:
        metadata['timeout'] = True
        (record / 'stdout').write_bytes(error.stdout or b'')
        (record / 'stderr').write_bytes(error.stderr or b'')
        raise
    else:
        metadata['returncode'] = p.returncode
        (record / 'stdout').write_bytes(p.stdout)
        (record / 'stderr').write_bytes(p.stderr)
    finally:
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        metadata['wall_seconds'] = time.monotonic() - started
        metadata['cpu_seconds'] = (after.ru_utime + after.ru_stime -
                                   before.ru_utime - before.ru_stime)
        (record / 'result.json').write_text(json.dumps(metadata) + '\n')
    assert p.returncode == 0, (argv[0:2], p.stderr.decode(errors='replace')[-3000:])
    return p.stdout


def norm(b):
    return re.sub(rb'"ms":\d+', b'"ms":0', b).replace(b'"cached":true', b'"cached":false')


def identity(c):
    return (c['name'], *(tuple(c[k]) for k in ('from', 'to', 'nfrom', 'nto')))


@contextmanager
def workspace():
    with tempfile.TemporaryDirectory(prefix='play-c-matrix.') as work:
        try:
            yield work
        except BaseException:
            saved = Path(tempfile.mkdtemp(prefix='play-c-matrix-failure.',
                                         dir=os.environ.get('RUNNER_TEMP')))
            shutil.copytree(work, saved, dirs_exist_ok=True)
            print(f'C matrix failure artifacts: {saved}', file=sys.stderr, flush=True)
            raise


with workspace() as work:
    w = Path(work)
    (w / 'commands').mkdir()
    (w / 'wire').mkdir()
    baseline = w / 'baseline'
    baseline.mkdir()
    # GitHub's default checkout is shallow; external bundles already contain
    # this ancestor. Fetch exactly the pinned commit only when it is absent.
    present = subprocess.run(['git', '-C', ROOT, 'cat-file', '-e', BASE + '^{commit}'], capture_output=True)
    if present.returncode != 0:
        run(['git', '-C', ROOT, 'fetch', '--no-tags', '--depth=1', 'origin', BASE])
    data = run(['git', '-C', ROOT, 'archive', BASE, 'playground', 'packages'])
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        archive.extractall(baseline, filter='data')
    old = w / 'old-play'
    native_build_env = {k: v for k, v in os.environ.items() if k not in ('DAWN_SEED_CHAIN', 'DAWN_SEED')}
    native_build_env['JAVA_HOME'] = '/nonexistent'
    run([dawnc, 'build', baseline / 'playground', '-o', old], env=native_build_env)
    empty = w / 'empty'
    empty.mkdir()
    env = dict(os.environ, DAWNC_BIN=dawnc, PLAY_ANSWERS=str(empty), PLAY_TIMEOUT='10')

    def request(binary, code, target, answers=None, *, base_env=None):
        body = json.dumps({'code': code, 'target': target}).encode()
        http = b'POST /compile HTTP/1.1\r\nHost: x\r\nContent-Length: ' + str(len(body)).encode() + b'\r\n\r\n' + body
        started = time.monotonic_ns()
        req_env = (base_env if base_env is not None else env) | ({'PLAY_ANSWERS': str(answers)} if answers else {})
        response = run([binary, 'serve'], input=http, env=req_env)
        ms = (time.monotonic_ns() - started) / 1e6
        head, payload = response.split(b'\r\n\r\n', 1)
        assert int(head.split()[1]) == 200, response[:500]
        return json.loads(payload), payload, ms

    def isolated_env(tag):
        s_work = w / 'worker-work' / tag
        s_slots = w / 'worker-slots' / tag
        s_work.mkdir(parents=True, exist_ok=True)
        s_slots.mkdir(parents=True, exist_ok=True)
        return env | {'PLAY_WORK_ROOT': str(s_work), 'PLAY_SLOT_DIR': str(s_slots)}

    if mode == 'matrix':
        cold_views = {}
        samples = sorted((ROOT / 'site/play-ui/samples').glob('*.dawn'))
        supplements = [ROOT / 'playground/test' / f'{n}.dawn' for n in ('tile_vadd', 'tile_hostif', 'tile_broken')]
        all_sources = samples + supplements
        warmed = w / 'warmed'

        def run_warm():
            warm_env = isolated_env('warm')
            run([runner, 'warm', ROOT / 'site/play-ui/samples', warmed], env=warm_env,
                cpu_seconds=FULL_WARM_CPU_SECONDS)

        def run_sample(source):
            code = source.read_text()
            s_env = isolated_env('sample-' + source.stem)
            lines = []
            # Compare compiler artifacts before the view changes their table.
            raw = w / 'raw' / source.stem
            raw.mkdir(parents=True)
            project = 'use tileir/' in code
            target = raw / 'prog.dawn'
            if project:
                (raw / 'src').mkdir()
                target = raw / 'src/main.dawn'
                (raw / 'dawn.toml').write_text('schema = 1\nname = "tile"\nversion = "0.0.0"\n[deps]\n' +
                    ''.join(f'{dep} = "{ROOT / "packages" / dep}"\n' for dep in ('tileir', 'tileref', 'tileinterp')))
            target.write_text(code)
            target = raw if project else target
            if source.stem != 'tile_broken':
                output, cmap = raw / 'out.c', raw / 'c.dawnmap'
                run([dawnc, 'emitc', target, '-o', output, '--map', cmap], env=s_env)
                native = (output.read_bytes(), cmap.read_bytes())
                run([ROOT / 'bin/dawn', '__emitc', target, '-o', output, '--map', cmap], env=s_env)
                assert native == (output.read_bytes(), cmap.read_bytes()), (source.stem, 'compiler C/map bytes differ')
                classes, jmap = raw / 'classes', raw / 'jvm.dawnmap'
                run([ROOT / 'bin/dawn', '__emit', target, '-o', classes, '--map', jmap], env=s_env)
                listing = run([os.environ.get('PLAY_JAVAP', 'javap'), '-J-XX:-UsePerfData', '-J-Dstdout.encoding=UTF-8', '-c', '-p', '-s', classes / ('main.class' if project else 'prog.class')], env=s_env)
                lines.append('C artifacts ' + json.dumps({'sample': source.stem, 'form': 'project' if project else 'file',
                    'jvm_map_sha256': hashlib.sha256(jmap.read_bytes()).hexdigest(), 'javap_sha256': hashlib.sha256(listing).hexdigest(),
                    'c_sha256': hashlib.sha256(native[0]).hexdigest(), 'map_sha256': hashlib.sha256(native[1]).hexdigest()}))
            ac, abc, _ = request(old, code, 'c', base_env=s_env)
            aj, abj, _ = request(old, code, 'jvm', base_env=s_env)
            bc, bbc, _ = request(runner, code, 'c', base_env=s_env)
            bj, bbj, _ = request(runner, code, 'jvm', base_env=s_env)
            # Keep all four wire bodies losslessly in the step log, independently
            # of the human-readable identity diff. No timing field is discarded.
            evidence = {'sample': source.stem, 'source': code, 'baseline_c': abc.decode(),
                        'baseline_jvm': abj.decode(), 'c': bbc.decode(), 'jvm': bbj.decode()}
            (w / 'wire' / (source.stem + '.json')).write_text(
                json.dumps(evidence, ensure_ascii=False) + '\n')
            packed = gzip.compress(json.dumps(evidence, ensure_ascii=False, separators=(',', ':')).encode(), mtime=0)
            lines.append('C evidence ' + base64.b64encode(packed).decode())
            assert norm(abj) == norm(bbj), (source.stem, 'JVM paired contract changed')

            if not ac['ok']:
                assert source.stem == 'tile_broken' and norm(abc) == norm(bbc), (source.stem, ac, bc)
                lines.append('C matrix ' + json.dumps({'sample': source.stem, 'diagnostic_equal': True}))
                return source, (bc, bbc), (bj, bbj), lines
            assert bc['ok'] and bc['gaps']['count'] == 0, (source.stem, 'C local gap', bc.get('gaps'))
            for field in ('src',):
                assert ac[field] == bc[field], (source.stem, field)
            for field in ('text', 'total', 'shown', 'truncated'):
                assert ac['pane'][field] == bc['pane'][field], (source.stem, 'C text', field)
            a = {identity(c): c for c in ac['calls']}
            b = {identity(c): c for c in bc['calls']}
            assert a.keys() <= b.keys(), (source.stem, 'lost paired identity')
            rows = []
            for ident, c in b.items():
                prev = a.get(ident)
                parent = lambda cs, c: None if c['parent'] == -1 else identity(cs[c['parent']])
                before = None if prev is None else [prev['id'], parent(ac['calls'], prev)]
                after = [c['id'], parent(bc['calls'], c)]
                ownership = False
                if prev is not None:
                    ao = dict(ac['pane']['outs'][prev['id']]); ao.pop('call')
                    bo = dict(bc['pane']['outs'][c['id']]); bo.pop('call')
                    ownership = ao != bo
                    old_children = {identity(k) for k in ac['calls'] if k['parent'] == prev['id']}
                    new_children = {identity(k) for k in bc['calls'] if k['parent'] == c['id']}
                    if old_children == new_children:
                        assert not ownership, (source.stem, ident, 'unexplained ownership difference')
                rows.append({'identity': ident, 'paired': before, 'c': after, 'ownership_changed': ownership})
            lines.append('C matrix ' + json.dumps({'sample': source.stem, 'source_sha256': hashlib.sha256(code.encode()).hexdigest(),
                  'paired': len(a), 'c': len(b), 'paired_gaps': ac['gaps'], 'c_gaps': bc['gaps'], 'rows': rows}, separators=(',', ':')))
            return source, (bc, bbc), (bj, bbj), lines

        # Schedule heaviest items first (full warm and project samples) to avoid
        # tail stragglers on bounded worker pools, while printing all output in
        # deterministic samples + supplements order.
        ordered_schedule = sorted(
            all_sources,
            key=lambda p: (0 if 'use tileir/' in p.read_text() else 1, -p.stat().st_size, p.name),
        )
        workers = matrix_workers()
        sample_results = {}
        with ThreadPoolExecutor(max_workers=workers) as pool:
            warm_future = pool.submit(run_warm)
            sample_futures = {source: pool.submit(run_sample, source) for source in ordered_schedule}
            all_futures = [warm_future, *sample_futures.values()]
            try:
                for fut in as_completed(all_futures):
                    fut.result()
            except BaseException:
                for fut in all_futures:
                    fut.cancel()
                raise
            for source in all_sources:
                _, c_view, j_view, lines = sample_futures[source].result()
                cold_views[source, 'c'] = c_view
                cold_views[source, 'jvm'] = j_view
                for line in lines:
                    print(line, flush=True)

        wanted = sum(3 + ('use tileir/' in p.read_text()) for p in samples)
        assert len(list(warmed.iterdir())) == wanted
        # Warm must leave the cold serving store empty. Reuse the cold bodies
        # already checked above for the identical hit/live assertions below;
        # each request is a fresh process with the same input and environment.
        assert not any(empty.iterdir()), 'warm populated the cold answer store'

        def check_hit(pair):
            source, target = pair
            code = source.read_text()
            live, lb = cold_views[source, target]
            hit, hb, _ = request(runner, code, target, warmed, base_env=isolated_env(f'hit-{source.stem}-{target}'))
            assert not live['cached'] and hit['cached'] and norm(lb) == norm(hb), (source.stem, target, 'hit/live bytes')

        hit_pairs = [(source, target) for source in samples for target in ('c', 'jvm')]
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for _ in pool.map(check_hit, hit_pairs):
                pass
        print(f'OK: {len(samples)} sidebar samples, {len(supplements)} project supplements, JVM byte oracle, full warm {wanted} answers, C/JVM byte-identical hits', flush=True)

    measurements = []
    groups = range(5) if mode == 'all' else [] if mode == 'matrix' else [int(mode)]
    for group in groups:
        for name in ('hello', 'flash_attn', 'host_launch', 'refused'):
            code = (ROOT / 'site/play-ui/samples' / f'{name}.dawn').read_text()
            _, _, oc = request(old, code, 'c')
            _, _, nc = request(runner, code, 'c')
            _, _, oj = request(old, code, 'jvm')
            _, _, nj = request(runner, code, 'jvm')
            one = w / 'one-sample'
            one.mkdir(exist_ok=True)
            for p in one.iterdir(): p.unlink()
            (one / f'{name}.dawn').write_text(code)
            warm = []
            for binary in (old, runner):
                start = time.monotonic_ns()
                run([binary, 'warm', one, w / 'bench-answers'], env=env)
                warm.append((time.monotonic_ns() - start) / 1e6)
            row = {'group': group, 'sample': name, 'old_c_ms': oc, 'c_ms': nc,
                   'old_two_ms': oc + oj, 'two_ms': nc + nj, 'old_warm_ms': warm[0], 'warm_ms': warm[1]}
            measurements.append(row)
            print('C perf raw ' + json.dumps(row, separators=(',', ':')), flush=True)
    for name in ('hello', 'flash_attn', 'host_launch', 'refused'):
        rows = [r for r in measurements if r['sample'] == name]
        if len(rows) < 5:
            continue
        median = {k: statistics.median(r[k] for r in rows) for k in rows[0] if k.endswith('_ms')}
        print('C perf median ' + json.dumps({'sample': name, **median}, separators=(',', ':')), flush=True)
