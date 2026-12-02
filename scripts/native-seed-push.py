#!/usr/bin/env python3
"""Observe one real locked native launch without preparing a hidden JAR oracle.

Before initial, the real launch must refuse and the record stays pending. An
explicit hosted dispatch may measure the historical candidate as an override;
that calibration is labelled and can never become a production push sample.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from native_seed import builder, contract as c, inputs, lockchain as L

ROOT = Path(__file__).resolve().parents[1]
MARKER = 'NATIVE_PUSH_OBSERVATION '
BUDGET = 680


def expected_steps(root):
    reader = root / 'scripts/gates-external/steps_lock.py'
    sys.path.insert(0, str(reader.parent))
    import steps_lock
    gates = (root / '.github/workflows/gates.yml').read_text()
    action = (root / '.github/actions/dawn-toolchain/action.yml').read_text()
    ci = steps_lock.plain_job_digests((root / '.github/workflows/ci.yml').read_text())
    return dict(steps_lock.job_digests(gates, action),
                plan=steps_lock.plain_job_digests(gates)['plan'], secrets=ci['secrets'])


def clean_environment():
    c.require(not any(name.startswith('DAWN_NATIVE_') or name in ('DAWN_SEED', 'DAWN_SEED_CHAIN',
                  'DAWN_PRINT_STAMP', 'DAWN_RELEASE_BASE_URL') for name in os.environ),
              'push-environment', 'seed and chain overrides are forbidden at the observation boundary')
    return dict(os.environ, DAWN_SEED_CHAIN='native')


def invoke(root, env, *args):
    result = subprocess.run([str(root / 'bin/dawn'), *args], env=env, cwd=root,
                            capture_output=True, text=True, timeout=1800)
    if result.stderr:
        print(result.stderr, file=sys.stderr, end='', flush=True)
    return result


def controls(root, env):
    for changed, message in ((dict(DAWN_SEED_CHAIN='invalid'), 'DAWN_SEED_CHAIN must be jar or native'),
                             (dict(DAWN_SEED_CHAIN='native', DAWN_SEED='/nonexistent'),
                              'seed chain is native')):
        result = invoke(root, dict(env, **changed), '--version')
        c.require(result.returncode != 0 and message in result.stderr, 'push-selector',
                  'real launcher accepted an invalid chain or crossed seed types')
    return ['invalid-selector-refused', 'native-jar-seed-conflict-refused']


def calibration_requested():
    if os.environ.get('GITHUB_EVENT_NAME') != 'workflow_dispatch':
        return False
    path = os.environ.get('GITHUB_EVENT_PATH')
    event = json.loads(Path(path).read_text()) if path else {}
    return event.get('inputs', {}).get('native_calibration') == 'true'


def observe(root, record, work):
    env = clean_environment()
    record['controls'] = controls(root, env)
    begin = time.monotonic()
    calibration = calibration_requested()
    record['calibration'] = calibration
    present = L.present((root / 'scripts/native-seed-lock.json').parent)
    if not present:
        result = invoke(root, env, '--version')
        c.require(result.returncode != 0 and result.stderr.strip() == 'error: the native chain was requested but scripts/native-seed-lock.json does not exist',
                  'push-pending', 'missing real lock must fail closed in the real launcher')
        record.update(state='pending_initial', eligible=False, pending_error='lock-missing')
        record['preparation']['cold_builds'] = 0
        if not calibration:
            return
        c.require(os.environ.get('GITHUB_ACTIONS') == 'true' and os.environ.get('GITHUB_WORKFLOW') == 'ci',
                  'push-calibration', 'candidate calibration requires explicit hosted ci dispatch')
        empty = root / 'build/native-toolchain'
        if empty.exists():
            c.require(sorted(p.name for p in empty.iterdir()) == ['build.lock'],
                      'push-preparation', 'pending probe must not create a generation')
            (empty / 'build.lock').unlink()
            empty.rmdir()
        # Real historical bytes, never a qualified fixture or a final-window sample.
        lock_path = root / 'scripts/native-seed-candidate-v0.104.0.json'
        lock = c.read_lock(lock_path)
        from importlib.util import spec_from_file_location, module_from_spec
        spec = spec_from_file_location('chain_cli', root / 'scripts/native-seed-chain.py')
        cli = module_from_spec(spec)
        spec.loader.exec_module(cli)
        seed = L.cached_seed(lock, work / 'seed-cache', cli.fetch)
        pair = work / 'pair'
        builder.prepare_pair(root, lock, pair)
        env.update(DAWN_NATIVE_SEED=str(seed), DAWN_NATIVE_SEED_LOCK=str(lock_path),
                   DAWN_NATIVE_SEED_TREE=str(pair))
    else:
        c.require(not calibration, 'push-calibration', 'candidate calibration is forbidden after initial')
        loaded = L.load((root / 'scripts/native-seed-lock.json').parent)
        lock_path, lock = (root / 'scripts/native-seed-lock.json').parent / L.LOCK_NAME, loaded.lock
        selected = subprocess.run([sys.executable, '-B', str(root / 'scripts/native-seed-chain.py'), 'default'],
                                  cwd=root, capture_output=True, text=True, check=True)
        c.require(selected.stdout.strip() == lock['chain'], 'push-selector', 'default differs from current lock')
        record['lock_sha256'] = c.digest(c.regular_bytes(lock_path))
        record['lock_chain'] = lock['chain']
    c.require(not (root / 'build/native-toolchain').exists(), 'push-preparation',
              'the observation requires an empty native generation cache')
    # A fresh runner has exactly one cold launcher preparation. Follow-up
    # queries exercise the same verified generation rather than a second build.
    result = invoke(root, dict(env, DAWN_NATIVE_PRINT_GENERATION='1'), '--version')
    c.require(result.returncode == 0, 'push-native-launch', 'locked native S -> A -> B launch failed: ' + result.stderr[-2000:])
    selected = json.loads(result.stdout)
    generation = c.read_json(selected['receipt'])
    chain = c.read_json(Path(selected['receipt']).with_name('chain-receipt.json'))
    c.require(set(chain['stages']) == {'A', 'B'} and generation['stage'] == 'B' and
              chain['lock_sha256'] == c.digest(c.canonical(lock)),
              'push-native-chain', 'wrong lock or stage count in native preparation')
    record['preparation']['cold_builds'] = 1
    generation_path = Path(selected['receipt'])
    generation_stat = generation_path.stat()
    generation_identity = tuple(getattr(generation_stat, k) for k in ('st_ino', 'st_mtime_ns', 'st_ctime_ns', 'st_size'))
    executable = Path(selected['executable'])
    c.require(c.digest(c.regular_bytes(executable)) == generation['elf_sha256'],
              'push-native-chain', 'current B bytes differ')
    banner = invoke(root, env, '--version')
    c.require(banner.returncode == 0 and banner.stdout.startswith('dawnc ') and
              generation['build_id'][:15] in banner.stdout, 'push-native-exec', 'launcher did not execute current B')
    again = invoke(root, dict(env, DAWN_NATIVE_PRINT_GENERATION='1'), '--version')
    c.require(again.returncode == 0 and json.loads(again.stdout) == selected,
              'push-preparation', 'hot launch rebuilt or selected another native generation')
    c.require(tuple(getattr(generation_path.stat(), k) for k in ('st_ino', 'st_mtime_ns', 'st_ctime_ns', 'st_size')) == generation_identity and
              len(list((root / 'build/native-toolchain/generations').iterdir())) == 1,
              'push-preparation', 'follow-up calls must not create or rebuild a generation')
    seconds = time.monotonic() - begin
    c.require(seconds <= BUDGET, 'push-preparation', 'native preparation exceeds registered budget')
    record.update(state='calibration' if calibration else 'success', eligible=not calibration,
                  lock_state=lock['state'], selection=generation['inputs']['frame']['selection'],
                  compilation_sha256=chain['compilation_sha256'],
                  compilation_source_sha256=chain['compilation']['source_sha256'],
                  seed_elf_sha256=lock['seed']['sha256'],
                  input_lock_sha256=c.digest(c.regular_bytes(lock_path)),
                  seed_sha256=c.digest(c.canonical(inputs.seed_identity(lock))),
                  recipe_sha256=c.digest(c.canonical(chain['recipe_identity'])),
                  B_sha256=generation['elf_sha256'], preparation_seconds=seconds,
                  generation_sha256=c.digest(c.canonical(generation)),
                  toolchain_sha256=inputs.toolchain_identity(chain['toolchain']),
                  toolchain_record_sha256=c.digest(c.canonical(chain['toolchain'])),
                  toolchain=chain['toolchain'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    record = dict(schema=1, kind='native-push-observation', state='unknown_failure', eligible=False,
                  calibration=False, source_commit=c.git(ROOT, 'rev-parse', 'HEAD').decode().strip(),
                  run_id=os.environ.get('GITHUB_RUN_ID', ''), run_attempt=os.environ.get('GITHUB_RUN_ATTEMPT', ''),
                  image={key: os.environ.get(key, 'unknown') for key in ('ImageOS', 'ImageVersion')},
                  job_steps=expected_steps(ROOT), preparation=dict(cold_builds=1, stages=['A', 'B'],
                       seed_fetch='locked-release', pair='git', cache='empty', budget_seconds=BUDGET))
    selectors = ('bin/dawn', 'scripts/native-seed-chain.py', 'scripts/native_seed/lockchain.py',
                 'scripts/native_seed/launcher.py')
    record['selector_sha256'] = c.digest(c.canonical({p: c.digest((ROOT / p).read_bytes()) for p in selectors}))
    begin, status = time.monotonic(), 0
    try:
        with tempfile.TemporaryDirectory(prefix='native-push-', dir=os.environ.get('RUNNER_TEMP')) as temporary:
            observe(ROOT, record, Path(temporary))
    except (c.Rejected, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        # Fetch/runner incidents need step-level review, not an automatic zero
        # or an invented compiler attribution. Other real native refusals stop P4.
        owned = ('seed-identity:', 'seed-digest:', 'seed-lock:', 'generation-inputs:',
                 'generation-receipt:', 'push-native-chain:', 'push-native-exec:', 'push-selector:')
        native = any(code in str(exc) for code in owned) and 'seed-fetch:' not in str(exc)
        record.update(state='native_failure' if native else 'unknown_failure', eligible=False, error=str(exc))
        print('REJECT ' + str(exc), file=sys.stderr)
        status = 1
    record['wall_seconds'] = time.monotonic() - begin
    c.atomic_json(args.out, record)
    # The existing per-job artifact keeps the full snapshot. A multi-megabyte
    # inventory cannot fit safely on one Actions log line; retain its exact
    # digest in the compact marker used by the observation reader instead.
    marker = {key: value for key, value in record.items() if key != 'toolchain'}
    print(MARKER + json.dumps(marker, sort_keys=True, separators=(',', ':')), flush=True)
    return status


if __name__ == '__main__':
    sys.exit(main())
