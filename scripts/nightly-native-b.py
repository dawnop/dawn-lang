#!/usr/bin/env python3
"""Content-addressed cache verification and zero-Java runner for nightly native B.

Nightly's native-asan job runs only native binaries (native-asan-tests.sh and
frame-contract/run.sh) and has no JVM oracle leg. Caching the stage-B compiler
across nights removes the GraalVM/JDK action entirely without trusting Actions
cache bytes: every restored 4-file directory (dawnc, chain-receipt.json,
generation.json, committed.json) is checked for canonical JSON, internal hash
consistency, ELF bytes and full build_id before being compared against the
live tree's compilation closure, active lockchain, and pinned C compiler.

Stale self-consistent bundles rebuild cold via the locked native launcher.
Any missing file, extra file, symlink, non-canonical JSON, or byte/identity
tampering fails closed and never falls back to the JVM chain.
"""

import argparse
import copy
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from native_seed import (
    builder,
    contract as c,
    dependencies,
    inputs as native_inputs,
    launcher,
    lockchain,
    toolchain,
)

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = lockchain.SCRIPTS
BUNDLE_FILES = frozenset(('dawnc', 'chain-receipt.json', 'generation.json', 'committed.json'))
BUILD_ID_RE = re.compile(r'^b1:[0-9a-f]{64}$')
COMMIT_FIELDS = 'schema kind inputs_sha256 receipt_sha256 chain_sha256'
GEN_FIELDS = 'schema kind inputs chain_sha256 binary stage build_id elf_sha256'
INPUT_FIELDS = (
    'schema kind chain stage execution frame commit tree '
    'source_sha256 compilation_sha256 environment_sha256 development_cc'
)
STAGE_FIELDS = 'emitter_sha256 std runtime output build_id'


class StaleCache(Exception):
    """Cached bundle is absent, empty, or self-consistent for an older tree."""


class CorruptCache(Exception):
    """Cached bundle violates layout, JSON, hash, ELF, or build_id integrity."""


def _corrupt(cond, message):
    if not cond:
        raise CorruptCache(message)


def _stale(cond, message):
    if not cond:
        raise StaleCache(message)


def refuse_seed_overrides(env=None):
    mapping = os.environ if env is None else env
    present = sorted(
        name for name, value in mapping.items()
        if (name == 'DAWN_SEED' or name.startswith('DAWN_NATIVE_SEED')) and value != ''
    )
    c.require(
        not present,
        'seed-override',
        'nightly native B refuses seed overrides: unset ' + ', '.join(present),
    )


def development_cc(env=None):
    mapping = os.environ if env is None else env
    cc = mapping.get('CC', '/usr/lib/llvm-18/bin/clang')
    cc = shutil.which(cc) or cc
    return cc, str(Path(cc).resolve()) != '/usr/lib/llvm-18/bin/clang'


def control_records_raw(seed_sha256, scripts_dir=SCRIPTS):
    lock_path, history_dir, revoked_path = lockchain.paths(scripts_dir)
    lock_raw = c.regular_bytes(lock_path)
    revoked_raw = (
        c.regular_bytes(revoked_path)
        if (revoked_path.exists() or revoked_path.is_symlink())
        else b''
    )
    revoked = lockchain.parse_revoked(revoked_raw)
    c.require(
        seed_sha256 not in revoked,
        'revoked',
        'the active seed has been revoked: ' + revoked.get(seed_sha256, ''),
    )
    history_files = (
        c.scan(history_dir)
        if (history_dir.exists() or history_dir.is_symlink())
        else {}
    )
    return {
        'lock_sha256': c.digest(lock_raw),
        'revoked_sha256': c.digest(revoked_raw),
        'history_sha256': c.inventory_sha(c.inventory(history_files)),
        'seed_sha256': seed_sha256,
    }


def live_state(repo=ROOT, scripts_dir=SCRIPTS):
    refuse_seed_overrides()
    commit = c.git(repo, 'rev-parse', 'HEAD').decode().strip()
    _, files = builder.source_files(repo, commit, live=True)
    lock, launcher_controls = launcher.controls(repo)
    c.require(lock is not None, 'lock-missing', 'native seed lock is required')
    cc, dev_cc = development_cc()
    tc = toolchain.prepare(cc, pinned=not dev_cc)
    toolchain.verify_record(tc, pinned=not dev_cc)
    compilation = native_inputs.compilation(files, lock, tc)
    without = {k: v for k, v in compilation.items() if k != 'toolchain_sha256'}
    without_sha = c.digest(c.canonical(without))
    comp_sha = c.digest(c.canonical(compilation))
    tc_sha = compilation['toolchain_sha256']
    controls_raw = control_records_raw(compilation['seed']['seed']['sha256'], scripts_dir=scripts_dir)
    controls_sha = c.digest(c.canonical(controls_raw))
    cache_key = f'{without_sha[:16]}-{tc_sha[:12]}-{controls_sha[:12]}'
    return {
        'commit': commit,
        'lock': lock,
        'lock_sha256': c.digest(c.canonical(lock)),
        'launcher_controls': launcher_controls,
        'controls_raw': controls_raw,
        'controls_sha256': controls_sha,
        'cc': cc,
        'dev_cc': dev_cc,
        'tc': tc,
        'compilation': compilation,
        'compilation_sha256': comp_sha,
        'compilation_without_toolchain_sha256': without_sha,
        'toolchain_sha256': tc_sha,
        'std_sha256': c.subtree(files, 'std'),
        'runtime_sha256': c.subtree(files, 'runtime/c'),
        'cache_key': cache_key,
    }


def _read_canonical_json(path, label):
    try:
        raw = c.regular_bytes(path)
        parsed = c.read_json(path, raw=raw)
    except c.Rejected as exc:
        raise CorruptCache(f'{label}: {exc}') from exc
    _corrupt(raw == c.canonical(parsed), f'{label} is not canonical JSON')
    return raw, parsed


def _check_fields(obj, names, label):
    try:
        c.fields(obj, names, label)
    except c.Rejected as exc:
        raise CorruptCache(str(exc)) from exc


def _check_sha(value, label):
    try:
        c.sha(value, label)
    except c.Rejected as exc:
        raise CorruptCache(str(exc)) from exc


def validate_cached_bundle(cache_dir, live, *, probe_fn=None):
    target = Path(cache_dir).absolute()
    for part in (target, *target.parents):
        _corrupt(not part.is_symlink(), f'symlink forbidden in cache path: {part.name}')
    if not target.exists():
        raise StaleCache('cache directory missing')
    _corrupt(target.is_dir(), 'cache path is not a directory')

    entries = sorted(target.iterdir(), key=lambda p: p.name)
    if not entries:
        raise StaleCache('cache directory is empty')

    actual_names = set()
    for entry in entries:
        _corrupt(not entry.is_symlink(), f'symlink forbidden in cache dir: {entry.name}')
        _corrupt(entry.is_file(), f'non-file entry in cache dir: {entry.name}')
        actual_names.add(entry.name)
    missing = sorted(BUNDLE_FILES - actual_names)
    extra = sorted(actual_names - BUNDLE_FILES)
    _corrupt(not missing, 'missing cached artifact(s): ' + ', '.join(missing))
    _corrupt(not extra, 'unexpected file(s) in cache dir: ' + ', '.join(extra))

    committed_raw, committed = _read_canonical_json(target / 'committed.json', 'committed.json')
    _check_fields(committed, COMMIT_FIELDS, 'committed.json')
    _corrupt(
        committed['schema'] == 1 and committed['kind'] == 'native-launcher-commit',
        'unsupported committed.json schema or kind',
    )
    for key in ('inputs_sha256', 'receipt_sha256', 'chain_sha256'):
        _check_sha(committed[key], f'committed.{key}')

    gen_raw, gen = _read_canonical_json(target / 'generation.json', 'generation.json')
    _check_fields(gen, GEN_FIELDS, 'generation.json')
    _corrupt(
        gen['schema'] == 1
        and gen['kind'] == 'native-launcher-generation'
        and gen['binary'] == 'B/dawnc'
        and gen['stage'] == 'B',
        'unsupported generation.json schema or fields',
    )
    _corrupt(committed['receipt_sha256'] == c.digest(gen_raw), 'committed receipt_sha256 mismatch')
    gen_inputs = gen['inputs']
    _check_fields(gen_inputs, INPUT_FIELDS, 'generation.inputs')
    _corrupt(
        gen_inputs['schema'] == 1
        and gen_inputs['kind'] == 'native-launcher-inputs'
        and gen_inputs['chain'] == 'native'
        and gen_inputs['stage'] == 'B'
        and gen_inputs['execution'] == 'development'
        and type(gen_inputs['development_cc']) is bool,
        'unsupported generation.inputs metadata',
    )
    _corrupt(
        committed['inputs_sha256'] == c.digest(c.canonical(gen_inputs)),
        'committed inputs_sha256 mismatch',
    )
    frame = gen_inputs['frame']
    _corrupt(
        type(frame) is dict
        and frame.get('selection') == 'default'
        and type(frame.get('controls')) is dict,
        'generation.inputs.frame must be default locked selection',
    )
    _check_sha(frame.get('lock_sha256'), 'frame.lock_sha256')

    chain_raw, chain = _read_canonical_json(target / 'chain-receipt.json', 'chain-receipt.json')
    _corrupt(
        committed['chain_sha256'] == gen['chain_sha256'] == c.digest(chain_raw),
        'chain-receipt.json digest disagrees with generation/committed markers',
    )
    _check_fields(chain, builder.RECEIPT_FIELDS, 'chain-receipt.json')
    _corrupt(
        type(chain['schema']) is int
        and chain['schema'] == 1
        and chain['kind'] == 'native-builder-chain',
        'unsupported chain-receipt.json schema or kind',
    )
    try:
        dependencies.validate(chain['dependencies'])
        toolchain.verify_record(chain['toolchain'], pinned=not gen_inputs['development_cc'])
    except c.Rejected as exc:
        raise CorruptCache(f'chain-receipt validation failed: {exc}') from exc
    _corrupt(
        type(chain['execution']) is dict and chain['execution'].get('kind') == 'development',
        'chain-receipt execution must be development',
    )
    _corrupt(
        chain['source_commit'] == gen_inputs['commit']
        and chain['source_tree'] == gen_inputs['tree']
        and chain['source_sha256'] == gen_inputs['source_sha256'],
        'chain-receipt source provenance disagrees with generation.json',
    )
    _corrupt(type(chain['compilation']) is dict, 'chain-receipt compilation must be object')
    _corrupt(
        chain['compilation_sha256'] == c.digest(c.canonical(chain['compilation']))
        and chain['compilation_sha256'] == gen_inputs['compilation_sha256'],
        'chain-receipt compilation_sha256 mismatch',
    )
    _corrupt(
        chain['recipe_identity']
        == toolchain.recipe_identity(chain['toolchain'], chain['compilation']['recipe_sha256']),
        'chain-receipt recipe_identity mismatch',
    )
    _corrupt(
        native_inputs.toolchain_identity(chain['toolchain']) == gen_inputs['environment_sha256'],
        'chain-receipt toolchain disagrees with generation environment_sha256',
    )
    _check_sha(chain['plan_sha256'], 'chain.plan_sha256')
    _check_fields(chain['stages'], 'A B', 'chain stages')
    seed_info = chain['compilation'].get('seed', {})
    _corrupt(type(seed_info) is dict and type(seed_info.get('seed')) is dict, 'missing seed in compilation')
    expected_emitter = seed_info['seed'].get('sha256')
    for stage_name in ('A', 'B'):
        row = chain['stages'][stage_name]
        _check_fields(row, STAGE_FIELDS, f'stage {stage_name}')
        _corrupt(row['emitter_sha256'] == expected_emitter, f'stage {stage_name} emitter mismatch')
        _check_fields(row['output'], builder.OUTPUT_FIELDS, f'stage {stage_name} output')
        for out_key, out_val in row['output'].items():
            _check_sha(out_val, f'stage {stage_name} output.{out_key}')
        _corrupt(
            type(row['build_id']) is str and BUILD_ID_RE.fullmatch(row['build_id']) is not None,
            f'stage {stage_name} build_id malformed',
        )
        if stage_name == 'A':
            for tree_key in ('std', 'runtime'):
                try:
                    c.validate_identity(row[tree_key], f'stage A {tree_key}')
                except c.Rejected as exc:
                    raise CorruptCache(str(exc)) from exc
                projected = {k: row[tree_key][k] for k in ('algorithm', 'sha256')}
                _corrupt(
                    projected == seed_info.get(tree_key),
                    f'stage A {tree_key} pairing mismatch',
                )
        else:
            for tree_key in ('std', 'runtime'):
                try:
                    c.validate_identity(row[tree_key], f'stage B {tree_key}')
                except c.Rejected as exc:
                    raise CorruptCache(str(exc)) from exc
                _corrupt(
                    row[tree_key]['commit'] == chain['source_commit'],
                    f'stage B {tree_key} commit disagrees with source_commit',
                )
        expected_emitter = row['output']['elf_sha256']

    stage_b = chain['stages']['B']
    _corrupt(
        gen['elf_sha256'] == stage_b['output']['elf_sha256']
        and gen['build_id'] == stage_b['build_id'],
        'generation.json B output disagrees with chain-receipt.json',
    )

    dawnc_path = target / 'dawnc'
    try:
        dawnc_bytes = c.regular_bytes(dawnc_path)
        c.verify_elf(dawnc_bytes)
    except c.Rejected as exc:
        raise CorruptCache(f'dawnc binary invalid: {exc}') from exc
    _corrupt(os.access(dawnc_path, os.X_OK), 'cached dawnc is not executable')
    _corrupt(c.digest(dawnc_bytes) == stage_b['output']['elf_sha256'], 'dawnc elf_sha256 mismatch')
    try:
        version, full_build_id = (probe_fn or builder.identity)(dawnc_path)
    except Exception as exc:
        raise CorruptCache(f'dawnc identity probe failed: {exc}') from exc
    _corrupt(full_build_id == stage_b['build_id'], 'dawnc build_id disagrees with chain-receipt.json')

    # Self-consistency proved. Now compare against the current live tree.
    cached_without = {k: v for k, v in chain['compilation'].items() if k != 'toolchain_sha256'}
    cached_without_sha = c.digest(c.canonical(cached_without))
    _stale(
        cached_without_sha == live['compilation_without_toolchain_sha256'],
        'stale cache: compilation_without_toolchain_sha256 moved',
    )
    _stale(
        chain['compilation'] == live['compilation']
        and chain['compilation_sha256'] == live['compilation_sha256'],
        'stale cache: compilation closure or toolchain moved',
    )
    _stale(
        chain['toolchain'] == live['tc']
        and gen_inputs['development_cc'] == live['dev_cc'],
        'stale cache: pinned C compiler identity moved',
    )
    _stale(chain['lock_sha256'] == live['lock_sha256'], 'stale cache: lock changed')
    _stale(
        frame['lock_sha256'] == live['controls_raw']['lock_sha256']
        and frame['controls'] == live['launcher_controls'],
        'stale cache: control records changed',
    )
    _stale(
        chain['stages']['A']['std'] == live['lock']['std']
        and chain['stages']['A']['runtime'] == live['lock']['runtime'],
        'stale cache: locked seed std or runtime identity moved',
    )
    _stale(
        stage_b['std']['sha256'] == live['std_sha256']
        and stage_b['runtime']['sha256'] == live['runtime_sha256'],
        'stale cache: std or runtime tree moved',
    )
    return {
        'status': 'hit',
        'dawnc': str(dawnc_path),
        'version': version,
        'elf_sha256': stage_b['output']['elf_sha256'],
        'build_id': stage_b['build_id'],
        'compilation_without_toolchain_sha256': cached_without_sha,
        'cache_key': live['cache_key'],
    }


def _fsync_path(path, is_dir=False):
    flags = os.O_RDONLY | os.O_NOFOLLOW | (os.O_DIRECTORY if is_dir else 0)
    fd = os.open(path, flags)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def cold_build_into(cache_dir, live_before, repo=ROOT, scripts_dir=SCRIPTS):
    refuse_seed_overrides()
    target = c.safe_destination(cache_dir)
    target.parent.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env.pop('DAWN_SEED', None)
    env['DAWN_SEED_CHAIN'] = 'native'
    env['DAWN_NATIVE_PRINT_GENERATION'] = '1'
    run = subprocess.run(
        [str(repo / 'bin' / 'dawn')],
        cwd=repo,
        env=env,
        capture_output=True,
        timeout=1800,
    )
    c.require(
        run.returncode == 0,
        'native-launcher',
        run.stderr.decode('utf-8', errors='replace').strip() or f'exit {run.returncode}',
    )
    selected = json.loads(run.stdout.decode('utf-8'))
    c.fields(selected, 'stamp executable receipt', 'launcher selection')
    gen_dir = Path(selected['executable']).parent.parent
    c.require(
        Path(selected['receipt']) == gen_dir / 'generation.json',
        'native-launcher',
        'launcher selection paths are not a single generation',
    )
    staging = Path(tempfile.mkdtemp(prefix='.nightly-b-staging-', dir=target.parent))
    try:
        native_copy = staging / 'dawnc'
        shutil.copy2(gen_dir / 'B' / 'dawnc', native_copy, follow_symlinks=False)
        native_copy.chmod(0o555)
        for name in ('chain-receipt.json', 'generation.json', 'committed.json'):
            dst = staging / name
            shutil.copy2(gen_dir / name, dst, follow_symlinks=False)
            dst.chmod(0o444)
        builder.verify_receipt(
            staging / 'chain-receipt.json',
            repo,
            live_before['lock'],
            native=native_copy,
            builder=gen_dir / 'A' / 'dawnc',
            require_c=False,
            live=True,
            development_cc=live_before['dev_cc'],
        )
        live_after = live_state(repo=repo, scripts_dir=scripts_dir)
        c.require(
            live_after['compilation_sha256'] == live_before['compilation_sha256']
            and live_after['controls_raw'] == live_before['controls_raw'],
            'build-closure',
            'compilation inputs or control records moved during cold native build',
        )
        for name in sorted(BUNDLE_FILES):
            _fsync_path(staging / name)
        _fsync_path(staging, is_dir=True)
        stale_aside = None
        if target.exists():
            stale_aside = target.parent / ('.nightly-b-stale-' + staging.name.split('-')[-1])
            os.rename(target, stale_aside)
        os.rename(staging, target)
        _fsync_path(target.parent, is_dir=True)
        if stale_aside is not None:
            shutil.rmtree(stale_aside, ignore_errors=True)
    except Exception:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
        raise
    result = validate_cached_bundle(target, live_after)
    result['status'] = 'cold-built'
    return result


def run_zero_java(command, *, extra_env=None, quiet=False):
    if not command:
        raise ValueError('run-zero-java requires a command')
    with tempfile.TemporaryDirectory(prefix='nightly-zero-java-') as tmp:
        work = Path(tmp)
        sent_home = work / 'sentinel-jdk'
        sent_bin = sent_home / 'bin'
        sent_bin.mkdir(parents=True)
        sent_log = work / 'sentinel.log'
        for name in ('java', 'javac', 'javap', 'jar', 'jshell'):
            tool = sent_bin / name
            tool.write_text(
                '#!/bin/sh\n'
                f'printf "%s %s\\n" "$0" "$*" >> "{sent_log}"\n'
                'exit 97\n',
                encoding='utf-8',
            )
            tool.chmod(0o755)
        env = dict(os.environ)
        if extra_env:
            env.update(extra_env)
        env.pop('DAWN_SEED_CHAIN', None)
        env.pop('DAWN_SEED', None)
        env['JAVA_HOME'] = str(sent_home)
        env['PATH'] = str(sent_bin) + os.pathsep + env.get('PATH', '')
        proc = subprocess.run(command, env=env)
        hits = sent_log.read_text(encoding='utf-8').splitlines() if sent_log.exists() else []
        if hits:
            if not quiet:
                print('FAIL: zero-Java sentinel recorded Java invocation(s):', file=sys.stderr)
                for line in hits[:20]:
                    print('  ' + line, file=sys.stderr)
            return 97
        return proc.returncode


def cache_dir_for(live, explicit_dir=None):
    if explicit_dir is None:
        return 'build/nightly-native-b/' + live['cache_key']
    value = str(explicit_dir).strip()
    if not value:
        raise ValueError('--dir must be non-empty')
    return value


def verify_into_env(cache_dir, live, *, github_env=None, probe_fn=None):
    result = validate_cached_bundle(cache_dir, live, probe_fn=probe_fn)
    if github_env is not None:
        with Path(github_env).open('a', encoding='utf-8') as out:
            out.write(f"DAWNC_BIN={result['dawnc']}\n")
    return result


def cmd_cache_key(args):
    live = live_state()
    cache_dir = cache_dir_for(live, args.dir)
    payload = {
        'key': live['cache_key'],
        'cache_dir': cache_dir,
        'compilation_without_toolchain_sha256': live['compilation_without_toolchain_sha256'],
        'toolchain_sha256': live['toolchain_sha256'],
        'controls_sha256': live['controls_sha256'],
    }
    if args.github_output is not None:
        with Path(args.github_output).open('a', encoding='utf-8') as out:
            out.write(f"key={live['cache_key']}\n")
            out.write(f'cache_dir={cache_dir}\n')
    print(c.canonical(payload).decode('utf-8'), end='')
    return 0


def cmd_verify(args):
    live = live_state()
    result = verify_into_env(args.dir, live, github_env=args.github_env)
    print(c.canonical(result).decode('utf-8'), end='')
    return 0


def cmd_ensure(args):
    live = live_state()
    try:
        result = validate_cached_bundle(args.dir, live)
    except StaleCache as exc:
        if args.no_cold_build:
            print('stale: ' + str(exc), file=sys.stderr)
            return 2
        print('nightly-native-b: ' + str(exc) + '; building locked native B', file=sys.stderr)
        result = cold_build_into(args.dir, live)
    if args.github_env is not None:
        with Path(args.github_env).open('a', encoding='utf-8') as out:
            out.write(f"DAWNC_BIN={result['dawnc']}\n")
    print(c.canonical(result).decode('utf-8'), end='')
    return 0


def cmd_run_zero_java(args):
    command = list(args.command)
    if command and command[0] == '--':
        command = command[1:]
    if not command:
        print('error: run-zero-java requires a command after --', file=sys.stderr)
        return 2
    return run_zero_java(command)


def _make_synthetic_bundle(work):
    """Build a cryptographically self-consistent 4-file fixture without clang."""
    from native_seed.recipe import qualification_flags

    import struct
    ehdr = (
        b'\x7fELF\x02\x01\x01' + b'\x00' * 9
        + struct.pack('<HHIQQQIHHHHHH', 2, 62, 1, 0x400000, 64, 120, 0, 64, 56, 1, 64, 1, 0)
    )
    phdr = struct.pack('<IIQQQQQQ', 1, 5, 0, 0x400000, 0x400000, 184, 184, 0x1000)
    shdr = struct.pack('<IIQQQQIIQQ', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    elf_bytes = ehdr + phdr + shdr
    elf_sha = c.digest(elf_bytes)
    b_build_id = 'b1:' + 'b' * 64
    a_elf_sha = 'a' * 64
    seed_sha = '1' * 64
    commit = '2' * 40
    tree_oid = '3' * 40
    source_sha = '4' * 64
    recipe_sha = '5' * 64
    plan_sha = '6' * 64
    std_sha = '7' * 64
    rt_sha = '8' * 64
    lock_sha = '9' * 64
    lock_raw_sha = 'c' * 64

    cc_path = '/usr/lib/llvm-18/bin/clang'
    cc_sha = c.digest(b'fake-clang')
    ld_sha = c.digest(b'fake-ld')
    driver_files = {name: directory + '/' + name for name, directory in toolchain.DRIVER_INPUTS.items()}
    inv_map = {
        cc_path.lstrip('/'): ('100755', b'fake-clang'),
        'usr/bin/ld.bfd': ('100755', b'fake-ld'),
        'usr/bin/ld': ('100755', b'fake-ld'),
    }
    for path in driver_files.values():
        inv_map[path.lstrip('/')] = ('100644', b'fake-' + path.encode())
    rows = c.inventory(inv_map)
    tc = {
        'schema': 1,
        'kind': 'native-cold-toolchain',
        'recipe': toolchain.RECIPE,
        'compiler': {
            'executable': cc_path,
            'sha256': cc_sha,
            'version': 'Ubuntu clang version 18.1.3 (1ubuntu1)',
            'triple': 'x86_64-pc-linux-gnu',
            'resource_dir': '/usr/lib/llvm-18/lib/clang/18',
        },
        'driver': {'flags': qualification_flags(), 'files': driver_files},
        'linker': {'executable': '/usr/bin/ld.bfd', 'version': 'GNU ld (GNU Binutils for Ubuntu) 2.42'},
        'inventory': rows,
        'inventory_sha256': c.inventory_sha(rows),
        'executables': {'/' + r['path']: r['sha256'] for r in rows if r['executable']},
        'origins': {'/' + r['path']: '/' + r['path'] for r in rows},
        'scaffold': list(toolchain.SCAFFOLD),
    }
    toolchain.verify_record(tc, pinned=True)
    seed_id = {
        'seed': {
            'kind': 'native-compiler',
            'asset': 'dawnc-linux-x86_64',
            'sha256': seed_sha,
            'size': 1234,
            'target': 'x86_64-unknown-linux-gnu',
            'version': '0.107.0',
            'build_id': 'b1:' + '1' * 64,
        },
        'std': {'algorithm': c.ALGORITHM, 'sha256': 'd' * 64},
        'runtime': {'algorithm': c.ALGORITHM, 'sha256': 'e' * 64},
    }
    recipe_id = toolchain.recipe_identity(tc, recipe_sha)
    compilation = {
        'schema': 2,
        'kind': 'native-compilation-inputs',
        'source_sha256': source_sha,
        'transform_sha256': 'f' * 64,
        'seed': seed_id,
        'recipe_sha256': recipe_sha,
        'toolchain_sha256': c.digest(c.canonical(recipe_id)),
    }
    comp_sha = c.digest(c.canonical(compilation))
    without = {k: v for k, v in compilation.items() if k != 'toolchain_sha256'}
    without_sha = c.digest(c.canonical(without))
    stage_out_a = {k: a_elf_sha for k in builder.OUTPUT_FIELDS.split()}
    stage_out_b = {k: (elf_sha if k == 'elf_sha256' else 'b' * 64) for k in builder.OUTPUT_FIELDS.split()}
    seed_commit = '0' * 40
    seed_std_full = c.identity(seed_commit, seed_id['std']['sha256'])
    seed_rt_full = c.identity(seed_commit, seed_id['runtime']['sha256'])
    chain = {
        'schema': 1,
        'kind': 'native-builder-chain',
        'source_commit': commit,
        'source_tree': tree_oid,
        'source_sha256': source_sha,
        'lock_sha256': lock_sha,
        'compilation': compilation,
        'compilation_sha256': comp_sha,
        'toolchain': tc,
        'recipe_identity': recipe_id,
        'execution': {'kind': 'development'},
        'stages': {
            'A': {
                'emitter_sha256': seed_sha,
                'std': seed_std_full,
                'runtime': seed_rt_full,
                'output': stage_out_a,
                'build_id': 'b1:' + 'a' * 64,
            },
            'B': {
                'emitter_sha256': a_elf_sha,
                'std': c.identity(commit, std_sha),
                'runtime': c.identity(commit, rt_sha),
                'output': stage_out_b,
                'build_id': b_build_id,
            },
        },
        'plan_sha256': plan_sha,
        'dependencies': {
            'schema': 1,
            'files': {},
            'directories': {},
            'depfiles_sha256': c.digest(b''),
        },
    }
    chain_raw = c.canonical(chain)
    chain_sha = c.digest(chain_raw)
    launcher_controls = {'chain': [lock_raw_sha], 'revoked': {}}
    gen_inputs = {
        'schema': 1,
        'kind': 'native-launcher-inputs',
        'chain': 'native',
        'stage': 'B',
        'execution': 'development',
        'frame': {'selection': 'default', 'lock_sha256': lock_raw_sha, 'controls': launcher_controls},
        'commit': commit,
        'tree': tree_oid,
        'source_sha256': source_sha,
        'compilation_sha256': comp_sha,
        'environment_sha256': native_inputs.toolchain_identity(tc),
        'development_cc': False,
    }
    gen = {
        'schema': 1,
        'kind': 'native-launcher-generation',
        'inputs': gen_inputs,
        'chain_sha256': chain_sha,
        'binary': 'B/dawnc',
        'stage': 'B',
        'build_id': b_build_id,
        'elf_sha256': elf_sha,
    }
    gen_raw = c.canonical(gen)
    committed = {
        'schema': 1,
        'kind': 'native-launcher-commit',
        'inputs_sha256': c.digest(c.canonical(gen_inputs)),
        'receipt_sha256': c.digest(gen_raw),
        'chain_sha256': chain_sha,
    }
    committed_raw = c.canonical(committed)
    bundle = work / 'bundle'
    bundle.mkdir()
    dawnc = bundle / 'dawnc'
    dawnc.write_bytes(elf_bytes)
    dawnc.chmod(0o555)
    (bundle / 'chain-receipt.json').write_bytes(chain_raw)
    (bundle / 'generation.json').write_bytes(gen_raw)
    (bundle / 'committed.json').write_bytes(committed_raw)
    live = {
        'commit': '9' * 40,
        'lock': {'std': seed_std_full, 'runtime': seed_rt_full},
        'lock_sha256': lock_sha,
        'launcher_controls': launcher_controls,
        'controls_raw': {
            'lock_sha256': lock_raw_sha,
            'revoked_sha256': c.digest(b''),
            'history_sha256': c.digest(b''),
            'seed_sha256': seed_sha,
        },
        'dev_cc': False,
        'tc': tc,
        'compilation': compilation,
        'compilation_sha256': comp_sha,
        'compilation_without_toolchain_sha256': without_sha,
        'toolchain_sha256': compilation['toolchain_sha256'],
        'std_sha256': std_sha,
        'runtime_sha256': rt_sha,
        'cache_key': f'{without_sha[:16]}-{compilation["toolchain_sha256"][:12]}-000000000000',
    }
    return bundle, live, ('0.107.0', b_build_id)


def selftest():
    with tempfile.TemporaryDirectory(prefix='nightly-native-b-test-') as tmp:
        work = Path(tmp)
        bundle, live, probed = _make_synthetic_bundle(work)
        probe_ok = lambda _p: probed

        # 1. Valid bundle hits across commits (live commit differs from producer commit).
        hit = validate_cached_bundle(bundle, live, probe_fn=probe_ok)
        assert hit['status'] == 'hit' and hit['build_id'] == probed[1], hit

        # 2. Stale controls: missing dir, empty dir, moved compilation_without_toolchain, moved controls.
        for label, target_dir, mod_live in (
            ('missing dir', work / 'absent', live),
            ('empty dir', work / 'empty', live),
            ('moved compilation_without_toolchain', bundle, dict(live, compilation_without_toolchain_sha256='0' * 64)),
            ('moved controls', bundle, dict(live, launcher_controls={'chain': ['0' * 64], 'revoked': {}})),
            ('moved std tree', bundle, dict(live, std_sha256='0' * 64)),
        ):
            if label == 'empty dir':
                target_dir.mkdir()
            try:
                validate_cached_bundle(target_dir, mod_live, probe_fn=probe_ok)
            except StaleCache:
                pass
            else:
                raise AssertionError(f'{label}: expected StaleCache')

        # 3. Corruption controls: every tampering mode fails closed with CorruptCache (never StaleCache).
        def expect_corrupt(label, mutate_fn, probe=probe_ok):
            copy_dir = work / ('corrupt-' + label.replace(' ', '-'))
            shutil.copytree(bundle, copy_dir)
            for child in copy_dir.iterdir():
                child.chmod(0o755 if child.name == 'dawnc' else 0o644)
            mutate_fn(copy_dir)
            try:
                validate_cached_bundle(copy_dir, live, probe_fn=probe)
            except CorruptCache:
                return
            except StaleCache as exc:
                raise AssertionError(f'{label}: misclassified corruption as StaleCache: {exc}')
            raise AssertionError(f'{label}: accepted corrupt bundle')

        expect_corrupt('missing committed', lambda d: (d / 'committed.json').unlink())
        expect_corrupt('extra file', lambda d: (d / 'extra.txt').write_text('x'))
        expect_corrupt(
            'non-exec dawnc',
            lambda d: (d / 'dawnc').chmod(0o444),
        )
        expect_corrupt(
            'flipped dawnc byte',
            lambda d: (d / 'dawnc').write_bytes((d / 'dawnc').read_bytes()[:-1] + b'X'),
        )
        expect_corrupt(
            'non-canonical chain-receipt',
            lambda d: (d / 'chain-receipt.json').write_bytes((d / 'chain-receipt.json').read_bytes() + b' '),
        )
        expect_corrupt(
            'tampered committed receipt_sha256',
            lambda d: (d / 'committed.json').write_bytes(
                c.canonical(dict(c.read_json(d / 'committed.json'), receipt_sha256='0' * 64))
            ),
        )
        expect_corrupt(
            'wrong build_id from binary',
            lambda _d: None,
            probe=lambda _p: ('0.107.0', 'b1:' + '0' * 64),
        )
        def make_symlink(d):
            real = work / 'outside-dawnc'
            real.write_bytes((d / 'dawnc').read_bytes())
            real.chmod(0o555)
            (d / 'dawnc').unlink()
            (d / 'dawnc').symlink_to(real)
        expect_corrupt('symlink dawnc', make_symlink)

        # 4. Seed override refusal.
        for bad_env in ({'DAWN_SEED': '/tmp/x.jar'}, {'DAWN_NATIVE_SEED': '/tmp/dawnc'}):
            try:
                refuse_seed_overrides(bad_env)
            except c.Rejected:
                pass
            else:
                raise AssertionError(f'accepted seed override: {bad_env}')

        # 5. Zero-Java sentinel runner positive & negative controls (including swallowed exit 97).
        assert run_zero_java(['true'], quiet=True) == 0, 'zero-Java runner failed on true'
        assert run_zero_java(['sh', '-c', 'java -version >/dev/null 2>&1'], quiet=True) == 97, (
            'sentinel missed java -version'
        )
        assert run_zero_java(['sh', '-c', 'java -version >/dev/null 2>&1 || true'], quiet=True) == 97, (
            'sentinel missed swallowed java invocation'
        )

        # 6. native-fixpoint.sh CLI validation for --emit-stage2.
        fixpoint = Path(__file__).with_name('native-fixpoint.sh')
        bad_arg = subprocess.run(
            ['bash', str(fixpoint), '--emit-stage2'],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        assert bad_arg.returncode == 2 and '--emit-stage2' in bad_arg.stderr, bad_arg.stderr

        # 7. cache_dir_for default vs explicit --dir and verify_into_env zero-trust export.
        assert cache_dir_for(live, None) == 'build/nightly-native-b/' + live['cache_key']
        assert cache_dir_for(live, 'build/native-stage-b') == 'build/native-stage-b'
        try:
            cache_dir_for(live, '   ')
        except ValueError:
            pass
        else:
            raise AssertionError('accepted empty --dir in cache_dir_for')

        gh_env = work / 'github.env'
        verified = verify_into_env(bundle, live, github_env=gh_env, probe_fn=probe_ok)
        assert gh_env.read_text(encoding='utf-8') == f"DAWNC_BIN={verified['dawnc']}\n"

        bad_env = work / 'bad-github.env'
        corrupt_dir = work / 'corrupt-env-test'
        shutil.copytree(bundle, corrupt_dir)
        (corrupt_dir / 'committed.json').unlink()
        try:
            verify_into_env(corrupt_dir, live, github_env=bad_env, probe_fn=probe_ok)
        except CorruptCache:
            pass
        else:
            raise AssertionError('verify_into_env accepted corrupt bundle')
        assert not bad_env.exists(), 'verify_into_env wrote GITHUB_ENV on corrupt bundle'

        try:
            verify_into_env(work / 'absent-env-test', live, github_env=bad_env, probe_fn=probe_ok)
        except StaleCache:
            pass
        else:
            raise AssertionError('verify_into_env accepted absent bundle')
        assert not bad_env.exists(), 'verify_into_env wrote GITHUB_ENV on stale bundle'

    print('OK: nightly native B cache verification, corruption refusal, stale classification, zero-Java sentinel')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p_key = sub.add_parser('cache-key')
    p_key.add_argument('--dir', default=None)
    p_key.add_argument('--github-output', type=Path)
    p_key.set_defaults(func=cmd_cache_key)

    p_verify = sub.add_parser('verify')
    p_verify.add_argument('--dir', required=True, type=Path)
    p_verify.add_argument('--github-env', type=Path)
    p_verify.set_defaults(func=cmd_verify)

    p_ensure = sub.add_parser('ensure')
    p_ensure.add_argument('--dir', required=True, type=Path)
    p_ensure.add_argument('--github-env', type=Path)
    p_ensure.add_argument('--no-cold-build', action='store_true')
    p_ensure.set_defaults(func=cmd_ensure)

    p_zero = sub.add_parser('run-zero-java')
    p_zero.add_argument('command', nargs=argparse.REMAINDER)
    p_zero.set_defaults(func=cmd_run_zero_java)

    p_self = sub.add_parser('selftest')
    p_self.set_defaults(func=lambda _args: selftest())

    args = parser.parse_args()
    try:
        return args.func(args)
    except StaleCache as exc:
        print('stale: ' + str(exc), file=sys.stderr)
        return 2
    except (CorruptCache, c.Rejected, ValueError) as exc:
        print('error: ' + str(exc), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
