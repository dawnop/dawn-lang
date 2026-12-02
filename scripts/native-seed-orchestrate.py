#!/usr/bin/env python3
"""Prepare hosted inputs, register independent arms and retain complete evidence.

Dispatch orchestration invokes the existing run/verify entry points explicitly;
this tool owns preparation and bookkeeping, never promotion or a real lock.
"""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from native_seed import builder, contract as c, lockchain, orchestration as o, provenance

ROOT = Path(__file__).resolve().parents[1]


def gh(*argv):
    return subprocess.check_output(['gh', *map(str, argv)], cwd=ROOT)


def prepare(args):
    work = args.work.absolute()
    work.mkdir(parents=True, exist_ok=True)
    commit = c.git(ROOT, 'rev-parse', 'HEAD').decode().strip()
    execution = provenance.hosted(commit)
    c.atomic_json(work / 'preparation.json', {'execution': execution, 'image': o.runner(),
                  'mode': args.mode, 'group': args.group, 'root': args.root, 'started': time.time(),
                  'disk_before': shutil.disk_usage(work)._asdict()})
    active = ROOT / 'scripts/native-seed-lock.json'
    lock = active
    # Partial control state must also pass the strict active-lock reader.
    if args.mode in ('initial', 'mechanism') and not lockchain.present(lock.parent):
        lock = ROOT / 'scripts/native-seed-candidate-v0.104.0.json'
    if args.mode == 'promotion':
        c.require(args.origin_run and args.origin_run.isdigit(), 'qualification-origin', 'explicit origin run required')
        info = json.loads(gh('api', f'repos/{execution["repository"]}/actions/runs/{args.origin_run}'))
        c.require(info['head_sha'] == commit and info['path'] == '.github/workflows/release.yml' and
                  info['status'] == 'completed' and info['conclusion'] == 'success',
                  'qualification-origin', 'origin run must be a successful release workflow at this commit')
        origin = work / 'origin'
        gh('run', 'download', args.origin_run, '--name', 'native-origin', '--dir', origin)
        record = c.read_json(origin / 'chain-receipt.json')
        c.require(record['execution']['run_id'] == args.origin_run, 'qualification-origin', 'origin run differs')
        for name in ('dawnc-stage-a', c.ASSET):
            (origin / name).chmod(0o755)
        subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/native-seed-chain.py'), 'describe-seed',
                        '--seed-elf', str(origin / c.ASSET), '--seed-commit', commit,
                        '--chain-receipt', str(origin / 'chain-receipt.json'),
                        '--origin-lock', str(origin / 'native-seed-lock.json'),
                        '--origin-builder', str(origin / 'dawnc-stage-a'), '--out', str(work / 'subject.json')], check=True)
        lock = work / 'subject.json'
        seed = origin / c.ASSET
    else:
        subject = builder.load_lock(lock, release=lock == active)
        seed = work / c.ASSET
        gh('release', 'download', subject['seed']['tag'], '--pattern', c.ASSET, '--dir', work)
        seed.chmod(0o755)
    subject = builder.load_lock(lock, release=lock == active)
    seed_commit = subject['seed']['commit']
    subprocess.run(['git', 'fetch', '--no-tags', '--depth', '1', 'origin', seed_commit], cwd=ROOT, check=True)
    builder.prepare_pair(ROOT, subject, work / 'seed-tree')
    from native_seed import toolchain
    toolchain.prepare('/usr/lib/llvm-18/bin/clang', work / 'toolchain')
    c.atomic_json(work / 'subject-paths.json', {'lock': str(lock), 'seed': str(seed)})


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', choices=('plan', 'prepare', 'certificate', 'collect', 'archive', 'verify-archive'))
    p.add_argument('--mode', choices=o.MODES, default='mechanism')
    p.add_argument('--group', type=int, default=1)
    p.add_argument('--root', type=int, default=1)
    p.add_argument('--origin-run')
    p.add_argument('--work', type=Path)
    p.add_argument('--out', type=Path)
    p.add_argument('--receipt')
    args = p.parse_args()
    try:
        if args.command == 'plan':
            print(json.dumps(o.matrix(args.mode), separators=(',', ':')))
        elif args.command == 'prepare':
            prepare(args)
        elif args.command == 'certificate':
            value = o.certificate(args.work, args.mode, args.group, args.root)
            preparation = args.work / 'hosted-preparation'
            preparation.mkdir()
            names = ['preparation.json', 'runner.log', 'apt.log', 'isolation-prepare.log']
            names += [p.name for p in sorted(args.work.parent.glob('jvm-prepare*.log'))]
            for name in names:
                source = args.work.parent / name
                if source.is_file():
                    shutil.copyfile(source, preparation / name)
            c.atomic_json(args.work / 'hosted-runner.json', value)
            c.atomic_json(args.out, value)
        elif args.command == 'collect':
            execution = provenance.hosted(c.git(ROOT, 'rev-parse', 'HEAD').decode().strip())
            rows = [c.read_json(p) for p in sorted(args.work.rglob('arm.json'))]
            registry = json.loads(gh('api', f'repos/{execution["repository"]}/actions/runs/{execution["run_id"]}/jobs?filter=latest&per_page=100'))
            c.atomic_json(args.out, o.pairs(rows, args.mode, execution, registry['jobs']))
        elif args.command == 'archive':
            o.archive(args.work, args.out)
        else:
            o.verify_archive(args.work, args.receipt)
    except (c.Rejected, OSError, ValueError, subprocess.SubprocessError) as exc:
        print('REJECT ' + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
