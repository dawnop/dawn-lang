#!/usr/bin/env python3
"""Compute the native build-closure identity and build the native site tool.

native_seed.inputs installs a process-wide sys.addaudithook and patches
os.open the instant it is imported, to enforce the builder's own read-boundary
contract (every open outside the declared build closure is a hard error).
site/inputs.py walks and hashes the whole repository tree for unrelated
reasons (SourcePlan, Java metadata); running that under a hook written for a
different contract would mean reasoning about every file site touches against
rules that do not apply to it. This script is the only place that imports
native_seed, and it is always run as a throwaway subprocess (see
site/inputs.py), so the hook and the patched os.open die with it.

Three subcommands, matching docs/site-prepare-native-design.md section 6:

  capture            cheap: a live source rescan and the raw control-record
                      bytes, no toolchain probe, no lock-chain verification.
                      Used by every consumer (check/bundle/check-bundle,
                      cache-keys.sh, record.py) to answer "did the build
                      closure or the control records move" without paying for
                      a compiler probe or a full chain walk.
  capture --full      what prepare() needs: the same rescan, plus a real
                      toolchain probe (so compilation_sha256 is complete),
                      seed-override refusal, and a full lock-chain
                      verification (so a revoked or broken seed fails here,
                      not quietly later).
  probe-binary        hot-path prepare check: verify the copied ELF's bytes,
                      version line, and full build ID through builder.identity.
  build-tool          the cold path: refuse seed overrides, invoke the
                      native-seed launcher, copy B and its generation receipts
                      into a staging directory the caller supplies, and
                      independently re-verify the chain receipt against that
                      copy at the current HEAD.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
# The package directory's parent, named through a file so the map sees one
# file of scripts/ rather than the whole directory.
sys.path.insert(0, str((ROOT / 'scripts/native_seed/contract.py').parents[1]))

from native_seed import builder, contract as c, inputs as native_inputs, lockchain  # noqa: E402

SCRIPTS = lockchain.SCRIPTS


def refuse_seed_overrides():
    present = sorted(name for name, value in os.environ.items()
                     if (name == 'DAWN_SEED' or name.startswith('DAWN_NATIVE_SEED')) and value != '')
    c.require(not present, 'seed-override',
              'site prepare refuses seed overrides: unset ' + ', '.join(present))


def development_cc():
    cc = os.environ.get('CC', '/usr/lib/llvm-18/bin/clang')
    cc = shutil.which(cc) or cc
    return cc, str(Path(cc).resolve()) != '/usr/lib/llvm-18/bin/clang'


def raw_seed_identity(lock):
    # Mirrors native_seed.inputs.seed_identity's projection without its
    # c.validate_lock call, so the cheap tier never pays for a chain walk.
    c.require(type(lock) is dict, 'schema', 'lock must be a JSON object')
    seed, std, runtime = lock.get('seed'), lock.get('std'), lock.get('runtime')
    c.require(type(seed) is dict and type(std) is dict and type(runtime) is dict,
              'schema', 'lock is missing seed, std or runtime')
    seed_keys = ('kind', 'asset', 'sha256', 'size', 'target', 'version', 'build_id')
    pair_keys = ('algorithm', 'sha256')
    c.require(all(key in seed for key in seed_keys), 'schema', 'lock seed is missing required fields')
    c.require(all(key in std for key in pair_keys), 'schema', 'lock std is missing required fields')
    c.require(all(key in runtime for key in pair_keys), 'schema', 'lock runtime is missing required fields')
    return {'seed': {key: seed[key] for key in seed_keys},
            'std': {key: std[key] for key in pair_keys},
            'runtime': {key: runtime[key] for key in pair_keys}}


def compilation_without_toolchain(files, lock):
    # Mirrors native_seed.inputs.compilation minus the toolchain probe and its
    # toolchain_sha256 field (docs/site-prepare-native-design.md section 4 point 3).
    selected = native_inputs.compilation_files(files)
    c.require('selfhost/src/nmain.dawn' in selected, 'source-missing', 'native entry missing')
    recipe_sha = c.digest(selected['scripts/cc-units.sh'][1])
    return {'schema': 2, 'kind': 'native-compilation-inputs',
            'source_sha256': c.inventory_sha(c.inventory(selected)),
            'transform_sha256': c.digest(selected['scripts/native_seed/contract.py'][1]),
            'seed': raw_seed_identity(lock), 'recipe_sha256': recipe_sha}


def control_records_raw(seed_sha256):
    lock_path, history_dir, revoked_path = lockchain.paths(SCRIPTS)
    lock_raw = c.regular_bytes(lock_path)
    revoked_raw = c.regular_bytes(revoked_path) if (revoked_path.exists() or revoked_path.is_symlink()) else b''
    revoked = lockchain.parse_revoked(revoked_raw)
    c.require(seed_sha256 not in revoked, 'revoked',
              'the active seed has been revoked: ' + revoked.get(seed_sha256, ''))
    history_files = c.scan(history_dir) if (history_dir.exists() or history_dir.is_symlink()) else {}
    return {'lock_sha256': c.digest(lock_raw), 'revoked_sha256': c.digest(revoked_raw),
            'history_sha256': c.inventory_sha(c.inventory(history_files)), 'seed_sha256': seed_sha256}


def live_files():
    commit = c.git(ROOT, 'rev-parse', 'HEAD').decode().strip()
    _, files = builder.source_files(ROOT, commit, live=True)
    return files


def cmd_capture(args):
    lock_path = SCRIPTS / lockchain.LOCK_NAME
    if args.full:
        refuse_seed_overrides()
        files = live_files()
        lock = builder.load_lock(lock_path)
        from native_seed import toolchain
        cc, dev_cc = development_cc()
        tc = toolchain.prepare(cc, pinned=not dev_cc)
        toolchain.verify_record(tc, pinned=not dev_cc)
        compilation = native_inputs.compilation(files, lock, tc)
        without = {k: v for k, v in compilation.items() if k != 'toolchain_sha256'}
        result = {'compilation': compilation, 'compilation_sha256': c.digest(c.canonical(compilation)),
                  'compilation_without_toolchain_sha256': c.digest(c.canonical(without)),
                  'controls': control_records_raw(compilation['seed']['seed']['sha256']),
                  'development_cc': dev_cc}
    else:
        files = live_files()
        lock_raw = c.regular_bytes(lock_path)
        lock = c.read_json(lock_path, raw=lock_raw)
        without = compilation_without_toolchain(files, lock)
        result = {'compilation_without_toolchain_sha256': c.digest(c.canonical(without)),
                  'controls': control_records_raw(without['seed']['seed']['sha256'])}
    print(c.canonical(result).decode('utf-8'), end='')
    return 0


def cmd_probe_binary(args):
    binary = args.binary
    data = c.regular_bytes(binary)
    version, build_id = builder.identity(binary)
    source_ver = builder.source_version(binary)
    result = {'elf_sha256': c.digest(data), 'version': version,
              'source_version': source_ver, 'build_id': build_id}
    print(c.canonical(result).decode('utf-8'), end='')
    return 0


def cmd_build_tool(args):
    refuse_seed_overrides()
    staging = c.safe_destination(args.staging)
    c.require(staging.is_dir() and not any(staging.iterdir()), 'destination', 'staging must be an empty directory')
    env = dict(os.environ, DAWN_SEED_CHAIN='native', DAWN_NATIVE_PRINT_GENERATION='1')
    run = subprocess.run([str(ROOT / 'bin' / 'dawn')], cwd=ROOT, env=env, capture_output=True, timeout=1800)
    c.require(run.returncode == 0, 'native-launcher', run.stderr.decode('utf-8', errors='replace').strip())
    selected = json.loads(run.stdout.decode('utf-8'))
    c.fields(selected, 'stamp executable receipt', 'launcher selection')
    directory = Path(selected['executable']).parent.parent
    c.require(Path(selected['receipt']) == directory / 'generation.json', 'native-launcher',
              'launcher selection paths are not a single generation')
    generation_receipt = c.read_json(directory / 'generation.json')
    development_cc_flag = generation_receipt['inputs']['development_cc']

    native_copy = staging / 'dawnc'
    shutil.copy2(directory / 'B' / 'dawnc', native_copy, follow_symlinks=False)
    shutil.copy2(directory / 'chain-receipt.json', staging / 'chain-receipt.json', follow_symlinks=False)
    shutil.copy2(directory / 'generation.json', staging / 'generation.json', follow_symlinks=False)
    shutil.copy2(directory / 'committed.json', staging / 'committed.json', follow_symlinks=False)

    lock = builder.load_lock(SCRIPTS / lockchain.LOCK_NAME)
    chain = builder.verify_receipt(staging / 'chain-receipt.json', ROOT, lock, native=native_copy,
                                   builder=directory / 'A' / 'dawnc', require_c=False, live=True,
                                   development_cc=development_cc_flag)
    without = {k: v for k, v in chain['compilation'].items() if k != 'toolchain_sha256'}
    for name in ('dawnc', 'chain-receipt.json', 'generation.json', 'committed.json'):
        fd = os.open(staging / name, os.O_RDONLY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    result = {
        'source_commit': chain['source_commit'],
        'compilation': chain['compilation'], 'compilation_sha256': chain['compilation_sha256'],
        'compilation_without_toolchain_sha256': c.digest(c.canonical(without)),
        'development_cc': development_cc_flag,
        'generation': {'key': directory.name,
                       'generation_json_sha256': c.digest(c.regular_bytes(staging / 'generation.json')),
                       'committed_sha256': c.digest(c.regular_bytes(staging / 'committed.json')),
                       'chain_receipt_sha256': c.digest(c.regular_bytes(staging / 'chain-receipt.json'))},
        'binary': {'elf_sha256': chain['stages']['B']['output']['elf_sha256'], 'build_id': chain['stages']['B']['build_id']},
        'controls': control_records_raw(chain['compilation']['seed']['seed']['sha256']),
    }
    print(c.canonical(result).decode('utf-8'), end='')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    capture = sub.add_parser('capture')
    capture.add_argument('--full', action='store_true')
    capture.set_defaults(func=cmd_capture)
    probe = sub.add_parser('probe-binary')
    probe.add_argument('--binary', required=True, type=Path)
    probe.set_defaults(func=cmd_probe_binary)
    build_tool = sub.add_parser('build-tool')
    build_tool.add_argument('--staging', required=True, type=Path)
    build_tool.set_defaults(func=cmd_build_tool)
    args = parser.parse_args()
    try:
        return args.func(args)
    except c.Rejected as error:
        print('error: ' + str(error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
