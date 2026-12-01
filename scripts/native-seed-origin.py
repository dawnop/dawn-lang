#!/usr/bin/env python3
"""Build a real release-workflow B before any formal tag exists.

The historical candidate is an actual pinned seed, not a qualified fixture.
Only this nonpublishing dispatch path may build a hosted origin from it; the
production producer still requires the complete qualified lock chain.
"""

import argparse
from pathlib import Path
import shutil
import subprocess
import sys
from native_seed import builder, contract as c, lockchain, provenance

ROOT = Path(__file__).resolve().parents[1]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--out', type=Path, required=True)
    args = p.parse_args()
    try:
        provenance.hosted(c.git(ROOT, 'rev-parse', 'HEAD').decode().strip(), release=True)
        out = args.out.absolute()
        lock = ROOT / 'scripts/native-seed-lock.json'
        if not lockchain.present(ROOT / 'scripts'):
            lock = ROOT / 'scripts/native-seed-candidate-v0.104.0.json'
        value = builder.load_lock(lock)
        seed = out / 'seed'
        seed.mkdir(parents=True)
        subprocess.run(['gh', 'release', 'download', value['seed']['tag'], '--pattern', c.ASSET,
                        '--dir', str(seed)], cwd=ROOT, check=True)
        subprocess.run(['git', 'fetch', '--no-tags', '--depth', '1', 'origin', value['seed']['commit']], cwd=ROOT, check=True)
        binary = seed / c.ASSET
        binary.chmod(0o755)
        receipt = builder.build(ROOT, lock, binary, None, out / 'chain', '/usr/lib/llvm-18/bin/clang',
                                final_stage='C', release=True, qualification_only=True)
        export = out / 'export'
        export.mkdir()
        for source, name in ((out / 'chain/A/dawnc', 'dawnc-stage-a'), (out / 'chain/B/dawnc', c.ASSET),
                             (out / 'chain/chain-receipt.json', 'chain-receipt.json')):
            shutil.copyfile(source, export / name)
        shutil.copyfile(lock, export / 'native-seed-lock.json')
        if value['state'] == 'qualified':
            shutil.copytree(lock.parent / 'native-seed-history', export / 'native-seed-history')
            revoked = lock.parent / 'native-seed-revoked.txt'
            if revoked.exists(): shutil.copyfile(revoked, export / revoked.name)
        print(c.digest(c.canonical(receipt)))
    except (c.Rejected, OSError, ValueError, subprocess.SubprocessError) as exc:
        print('REJECT ' + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
