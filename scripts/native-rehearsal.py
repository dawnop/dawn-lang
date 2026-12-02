#!/usr/bin/env python3
"""Give nonpublishing dispatch its own tag namespace and immutable origin.

Both planning and tag creation recheck the real hosted release invocation.
No caller supplies a tag or a source SHA; production tag pushes cannot enter
this route, and the regular publisher still verifies an existing exact tag.
"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

import native_fetch

from native_seed import contract as c, environment, provenance


def identity():
    commit = c.git(Path(__file__).resolve().parents[1], 'rev-parse', 'HEAD').decode().strip()
    execution = provenance.hosted(commit, release=True)
    c.require(os.environ.get('GITHUB_EVENT_NAME') == 'workflow_dispatch' and
              os.environ.get('GITHUB_REF_TYPE') == 'branch',
              'rehearsal-route', 'rehearsal requires a branch dispatch, never a release tag push')
    event = c.read_json(os.environ['GITHUB_EVENT_PATH'])
    c.require(event.get('inputs', {}).get('operation') == 'rehearsal',
              'rehearsal-route', 'explicit rehearsal operation required')
    tag = 'rehearsal-p3-' + execution['run_id'] + '-' + execution['run_attempt']
    environment.installer().release_tag(tag, 'rehearsal')
    return tag, execution


def create_origin(tag, execution):
    endpoint = 'repos/' + execution['repository'] + '/git/refs'
    try:
        native_fetch.api('repos/' + execution['repository'] + '/git/ref/tags/' + tag,
            lambda value: c.require(value.get('object', {}).get('type') == 'commit' and
                  value['object']['sha'] == execution['commit'],
                  'rehearsal-origin', 'existing rehearsal tag points elsewhere'), pin=execution['commit'])
    except native_fetch.NotFound:
        subprocess.run(['gh', 'api', '--method', 'POST', endpoint,
                        '-f', 'ref=refs/tags/' + tag, '-f', 'sha=' + execution['commit']],
                       check=True, stdout=subprocess.DEVNULL)
    try:
        value = native_fetch.release_info(tag)
        c.require(value.get('draft') is False and value.get('prerelease') is True,
                  'rehearsal-origin', 'existing release is not a rehearsal prerelease')
    except native_fetch.NotFound:
        subprocess.run(['gh', 'release', 'create', tag, '--verify-tag', '--prerelease',
                        '--title', tag, '--notes', 'Temporary native seed rehearsal assets.'], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('plan', 'create-origin'))
    args = parser.parse_args()
    try:
        tag, execution = identity()
        if args.command == 'create-origin':
            create_origin(tag, execution)
        print(tag)
    except (c.Rejected, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        print('REJECT ' + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
