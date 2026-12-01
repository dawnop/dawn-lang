#!/usr/bin/env python3
"""Attach the lock's complete qualification beside the unchanged nine assets.

Actions artifacts are a 90-day transport. A release independently checks the
receipt and full archive inventory before retaining the exact archive as a
supplementary, content-addressed asset. Existing assets are compared only.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile
from native_seed import contract as c, lockchain, orchestration as o
import repo_env


def gh(*argv):
    return subprocess.check_output(['gh', *map(str, argv)])


def retain(tag, lock_path):
    lock = lockchain.release_lock(lock_path)
    o.advance().nr.installer.release_tag(tag)
    sha = lock['lineage']['qualification_sha256']
    name = 'native-seed-qualification-' + sha
    asset = name + '.tar.gz'
    repo = repo_env.github_repo()
    exists = subprocess.run(['gh', 'release', 'view', tag, '--repo', repo], capture_output=True)
    if exists.returncode != 0:
        gh('release', 'create', tag, '--repo', repo, '--verify-tag', '--title', tag, '--generate-notes')
    release = json.loads(gh('release', 'view', tag, '--repo', repo, '--json', 'assets'))
    names = [a['name'] for a in release['assets']]
    c.require('dawn-toolchain.json' not in names or asset in names, 'qualification-archive',
              'sealed release lacks its permanent qualification; publish a new tag')
    c.require(names.count(asset) <= 1, 'qualification-archive', 'duplicate permanent qualification')
    with tempfile.TemporaryDirectory(prefix='native-qualification-release-') as tmp:
        directory = Path(tmp)
        archive = directory / asset
        if asset in names:
            gh('release', 'download', tag, '--repo', repo, '--pattern', asset, '--dir', directory)
        else:
            pages = gh('api', '--paginate', '--slurp', f'repos/{repo}/actions/artifacts?name={name}&per_page=100')
            artifacts = [a for page in json.loads(pages) for a in page['artifacts'] if not a['expired'] and a['name'] == name]
            c.require(artifacts, 'qualification-archive', 'complete qualification artifact unavailable; publication refused')
            selected = max(artifacts, key=lambda a: a['id'])
            run = json.loads(gh('api', f'repos/{repo}/actions/runs/{selected["workflow_run"]["id"]}'))
            c.require(run['status'] == 'completed' and run['conclusion'] == 'success' and
                      run['path'] in ('.github/workflows/native-seed-qualify.yml', '.github/workflows/release.yml'),
                      'qualification-origin', 'qualification artifact came from another or failed workflow')
            transport = directory / 'transport.zip'
            with transport.open('xb') as stream:
                subprocess.run(['gh', 'api', f'repos/{repo}/actions/artifacts/{selected["id"]}/zip'],
                               stdout=stream, check=True)
            with zipfile.ZipFile(transport) as bundle:
                c.require(bundle.namelist() == [asset], 'qualification-archive', 'unexpected artifact members')
                with bundle.open(asset) as source, archive.open('xb') as destination:
                    import shutil
                    shutil.copyfileobj(source, destination)
        manifest = o.verify_archive(archive, sha)
        # The immutable receipt is the content address. Its subject must be the
        # actual S named by the release lock, not merely a valid other package.
        import tarfile
        with tarfile.open(archive, 'r:gz') as package:
            receipt = json.load(package.extractfile('qualification/receipt.json'))
            c.require(receipt['qualified_seed_sha256'] == lock['seed']['sha256'],
                      'qualification-archive', 'permanent qualification is for another seed')
            if asset not in names:
                c.require(receipt['execution']['run_id'] == str(run['id']) and
                          receipt['source_commit'] == run['head_sha'], 'qualification-origin',
                          'artifact execution differs from the qualification receipt')
        if asset not in names:
            gh('release', 'upload', tag, archive, '--repo', repo)
        published = directory / 'published'
        published.mkdir()
        gh('release', 'download', tag, '--repo', repo, '--pattern', asset, '--dir', published)
        with (published / asset).open('rb') as remote, archive.open('rb') as local:
            same = hashlib.file_digest(remote, 'sha256').digest() == hashlib.file_digest(local, 'sha256').digest()
        c.require(same,
                  'qualification-archive', 'published qualification bytes differ')
        print('retained ' + asset)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--tag', required=True)
    p.add_argument('--lock', type=Path, required=True)
    args = p.parse_args()
    try:
        retain(args.tag, args.lock)
    except (c.Rejected, OSError, ValueError, subprocess.SubprocessError) as exc:
        print('REJECT ' + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
