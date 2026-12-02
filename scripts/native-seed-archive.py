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
import native_fetch
import native_release as nr


def gh(*argv):
    args = list(map(str, argv))
    if args[:2] == ['release', 'download']:
        tag = args[2];name = args[args.index('--pattern')+1];dest = Path(args[args.index('--dir')+1])
        dest.mkdir(parents=True, exist_ok=True)
        (dest / name).write_bytes(native_fetch.release_asset(tag, name))
        return b''
    if args[:2] in (['release', 'upload'], ['release', 'create']):
        return subprocess.check_output(['gh', *args])
    def validate(raw):
        value = native_fetch.json_value(raw)
        if args[:2] == ['release', 'view']:
            c.require(type(value) is dict and type(value.get('assets')) is list,
                      'qualification-archive', 'invalid release asset response')
            names = [a['name'] for a in value['assets']]
            c.require(len(names) == len(set(names)), 'qualification-archive', 'duplicate release assets')
        elif args[0] == 'api':
            endpoint = args[-1]
            if '/actions/runs/' in endpoint:
                c.require(type(value) is dict and value.get('status') == 'completed' and
                          value.get('conclusion') == 'success' and value.get('path') in
                          ('.github/workflows/native-seed-qualify.yml', '.github/workflows/release.yml'),
                          'qualification-origin', 'qualification came from another or failed workflow')
                c.oid(value['head_sha'], 'qualification source')
                c.require(str(value.get('id')) == endpoint.rsplit('/', 1)[-1],
                          'qualification-origin', 'qualification run identity differs')
            else:
                c.require(type(value) is list, 'qualification-archive', 'invalid paged response')
                if '/actions/artifacts?' in endpoint:
                    c.require(all(type(page) is dict and type(page.get('artifacts')) is list for page in value),
                              'qualification-archive', 'invalid artifact listing')
                    for page in value:
                        for row in page['artifacts']:
                            c.require(type(row.get('id')) is int and type(row.get('name')) is str and
                                      type(row.get('expired')) is bool, 'qualification-archive', 'invalid artifact identity')
                else:
                    c.require('/releases?' in endpoint and all(type(page) is list for page in value),
                              'qualification-archive', 'unexpected archive endpoint')
                    for page in value:
                        for row in page:
                            c.require(type(row.get('tag_name')) is str and type(row.get('draft')) is bool and
                                      type(row.get('prerelease')) is bool and type(row.get('assets')) is list,
                                      'qualification-archive', 'invalid release identity')
        else:
            raise c.Rejected('qualification-archive: unexpected read command')
    return native_fetch.acquire('qualification-archive:' + ' '.join(args),
        lambda: native_fetch.command(['gh', *args]),
        validate, pin=dict(repository=repo_env.github_repo(), request=args))


def retain(tag, lock_path=None, qualification=None):
    nr.installer.release_tag(tag)
    if qualification is None:
        lock = lockchain.release_lock(lock_path)
        sha = lock['lineage']['qualification_sha256']
        seed_sha = lock['seed']['sha256']
    else:
        # A promoted B is qualified before publication and locked afterwards.
        # Its independent package is an extra asset, not a change to the seal.
        c.sha(qualification, 'promoted seed qualification')
        sha = qualification
        raw = native_fetch.release_asset(tag, 'dawn-toolchain.json')
        info = nr.installer.metadata_for(raw, tag)
        with native_fetch.origin_downloads(nr.installer, tag, 'prod', info['release']['commit']):
            nr.installer.release_origin(tag, 'prod', info['release']['commit'])
        seed_sha = info['native']['sha256']
    name = 'native-seed-qualification-' + sha
    asset = name + '.tar.gz'
    repo = repo_env.github_repo()
    try:
        native_fetch.release_info(tag, repo=repo)
        exists = True
    except native_fetch.NotFound:
        exists = False
    if not exists:
        c.require(qualification is None, 'qualification-archive', 'promotion requires a published release')
        gh('release', 'create', tag, '--repo', repo, '--verify-tag', '--title', tag, '--generate-notes')
    release = json.loads(gh('release', 'view', tag, '--repo', repo, '--json', 'assets'))
    names = [a['name'] for a in release['assets']]
    c.require(qualification is not None or 'dawn-toolchain.json' not in names or asset in names, 'qualification-archive',
              'sealed release lacks its permanent qualification; publish a new tag')
    c.require(names.count(asset) <= 1, 'qualification-archive', 'duplicate permanent qualification')
    if qualification is not None:
        c.require(all(names.count(n) == 1 for n in nr.UPLOAD_ORDER), 'qualification-archive',
                  'a promoted seed needs a complete sealed nine-asset release')
    with tempfile.TemporaryDirectory(prefix='native-qualification-release-') as tmp:
        directory = Path(tmp)
        archive = directory / asset
        run = None
        if asset in names:
            gh('release', 'download', tag, '--repo', repo, '--pattern', asset, '--dir', directory)
        else:
            # The seed can outlive Actions retention. Search permanent release
            # assets first, including the first schema 2 release for historical S.
            releases = json.loads(gh('api', '--paginate', '--slurp', f'repos/{repo}/releases?per_page=100'))
            prior = [r for page in releases for r in page if not r.get('draft') and not r.get('prerelease') and
                     sum(a['name'] == asset for a in r.get('assets', [])) == 1]
            if prior:
                gh('release', 'download', prior[0]['tag_name'], '--repo', repo,
                   '--pattern', asset, '--dir', directory)
            else:
                pages = gh('api', '--paginate', '--slurp', f'repos/{repo}/actions/artifacts?name={name}&per_page=100')
                artifacts = [a for page in json.loads(pages) for a in page['artifacts'] if not a['expired'] and a['name'] == name]
                c.require(artifacts, 'qualification-archive', 'complete qualification unavailable from releases or artifacts')
                selected = max(artifacts, key=lambda a: a['id'])
                run = json.loads(gh('api', f'repos/{repo}/actions/runs/{selected["workflow_run"]["id"]}'))
                c.require(run['status'] == 'completed' and run['conclusion'] == 'success' and
                          run['path'] in ('.github/workflows/native-seed-qualify.yml', '.github/workflows/release.yml'),
                          'qualification-origin', 'qualification artifact came from another or failed workflow')
                native_fetch.artifact(str(run['id']), name, directory, run['head_sha'], expected_names=(asset,))
        manifest = o.verify_archive(archive, sha)
        # The immutable receipt is the content address. Its subject must be the
        # actual S named by the release lock, not merely a valid other package.
        import tarfile
        with tarfile.open(archive, 'r:gz') as package:
            receipt = json.load(package.extractfile('qualification/receipt.json'))
            c.require(receipt['qualified_seed_sha256'] == seed_sha,
                      'qualification-archive', 'permanent qualification is for another seed')
            request = json.load(package.extractfile('qualification/request.json'))
            c.require(request['reason'] == 'seed-promotion' if qualification is not None else
                      request['reason'] in ('initial-seed', 'seed-promotion'),
                      'qualification-archive', 'wrong permanent qualification purpose')
            if run is not None:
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
    subject = p.add_mutually_exclusive_group(required=True)
    subject.add_argument('--lock', type=Path)
    subject.add_argument('--qualification', help='qualification of this release B, before promotion')
    args = p.parse_args()
    try:
        retain(args.tag, args.lock, args.qualification)
    except (c.Rejected, OSError, ValueError, subprocess.SubprocessError) as exc:
        print('REJECT ' + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
