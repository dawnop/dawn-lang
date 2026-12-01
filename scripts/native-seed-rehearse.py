#!/usr/bin/env python3
"""Exercise upgrade preservation from a real v0.106.0 JAR installation.

Old schema 1 assets are only the starting installation. All attempted upgrades
use the same schema 2 installer and actual rehearsal origin as promotion.
This helper never initializes or writes a seed lock.
"""

import argparse
import copy
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from native_seed import contract as c, environment
import native_release as nr

ROOT = Path(__file__).resolve().parents[1]


def upgrade_controls(tag, assets, prefix):
    installer = nr.installer
    environment.select('rehearsal', prefix)
    installer.release_tag(tag, 'rehearsal')
    info = nr.aggregate(assets, tag)
    installer.release_origin(tag, 'rehearsal', info['release']['commit'])
    old_commit = installer.release_origin('v0.106.0', 'prod')
    subprocess.run(['git', '-C', str(ROOT), 'fetch', '--no-tags', 'origin', old_commit], check=True)
    prefix = installer.rehearsal_destination(prefix)
    c.require(not prefix.exists(), 'rehearsal-install', 'upgrade starting directory must be new')
    (prefix / 'bin').mkdir(parents=True)
    (prefix / 'build').mkdir()
    jar_name = nr.JAR
    base = installer.REPOSITORY + '/releases/download/v0.106.0/'
    jar = installer.download(base + jar_name)
    checksum = installer.download(base + jar_name + '.sha256')
    pins = [line.split()[0] for line in (ROOT / 'scripts/seed-checksums.txt').read_text().splitlines()
            if len(line.split()) == 2 and line.split()[1] == 'v0.106.0']
    c.require(pins == [c.digest(jar)] and checksum == f'{c.digest(jar)}  {jar_name}\n'.encode(),
              'rehearsal-install', 'real v0.106.0 JAR differs from its trusted pin')
    launcher = c.git(ROOT, 'show', old_commit + ':bin/dawn')
    old_bin = prefix / 'bin/dawn'
    old_jar = prefix / 'build/dawn-selfhost.jar'
    old_bin.write_bytes(launcher)
    old_bin.chmod(0o755)
    old_jar.write_bytes(jar)
    probe = subprocess.run([str(old_bin), '--version'], env=dict(os.environ, DAWN_SEED_CHAIN='jar'),
                           capture_output=True, timeout=60)
    c.require(probe.returncode == 0 and probe.stdout.startswith(b'dawn 0.106.0 (selfhost) '),
              'rehearsal-install', 'real starting JAR installation cannot start')
    rows = []
    for name in ('digest', 'version', 'build-id', 'truncated'):
        with tempfile.TemporaryDirectory(prefix='native-upgrade-control-') as tmp:
            trial = Path(tmp) / 'assets'
            shutil.copytree(assets, trial)
            changed = copy.deepcopy(info)
            payload = trial / c.ASSET
            if name == 'digest':
                payload.write_bytes(payload.read_bytes() + b'changed')
            elif name == 'version':
                changed['release']['version'] = changed['builder']['version'] = '999.0.0'
            elif name == 'build-id':
                changed['native']['build_id'] = 'b1:' + '0' * 64
            else:
                payload.write_bytes(payload.read_bytes()[:128])
                changed['native'].update(size=128, sha256=c.digest(payload.read_bytes()))
                (trial / (c.ASSET + '.sha256')).write_text(f'{c.digest(payload.read_bytes())}  {c.ASSET}\n')
            (trial / installer.METADATA).write_bytes(c.canonical(changed))
            try:
                installer.install(tag, prefix, trial, 'rehearsal')
            except (ValueError, OSError, subprocess.SubprocessError) as exc:
                rejection = str(exc)
            else:
                raise c.Rejected('rehearsal-install: invalid upgrade was accepted: ' + name)
            c.require(old_bin.read_bytes() == launcher and old_jar.read_bytes() == jar,
                      'rehearsal-install', 'failed upgrade changed the old JAR installation')
            rows.append({'control': name, 'rejection': rejection, 'old_bin_sha256': c.digest(launcher),
                         'old_jar_sha256': c.digest(jar)})
    return {'schema': 1, 'kind': 'real-jar-upgrade-preservation', 'starting_tag': 'v0.106.0',
            'starting_commit': old_commit, 'target': tag, 'checks': rows}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--env', choices=('rehearsal',), required=True)
    p.add_argument('--tag', required=True)
    p.add_argument('--assets', type=Path, required=True)
    p.add_argument('--prefix', type=Path, required=True)
    p.add_argument('--out', type=Path, required=True)
    args = p.parse_args()
    try:
        nr.installer.rehearsal_destination(args.out)
        c.atomic_json(args.out, upgrade_controls(args.tag, args.assets, args.prefix))
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        print('REJECT ' + str(exc), file=sys.stderr)
        return 1
    print('OK real JAR installation preserved after four rejected upgrades')
    return 0


if __name__ == '__main__':
    sys.exit(main())
