#!/usr/bin/env python3
"""Exercise the event guard with real Git trees, including evidence-tier bypasses.

The temporary locks are protocol fixtures, never promotion evidence. Running the
actual plan step as shell catches wiring errors that a direct library test misses.
"""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from native_seed import contract as c, lockchain as L

ROOT = Path(__file__).resolve().parents[1]
failures = []
count = 0


def command(repo, *args):
    return subprocess.run(args, cwd=repo, capture_output=True, text=True)


def git(repo, *args):
    result = command(repo, 'git', *args)
    if result.returncode:
        raise AssertionError(result.stderr)
    return result.stdout.strip()


def commit(repo):
    git(repo, 'add', '.')
    git(repo, 'commit', '--allow-empty', '-qm', 'Fixture state')
    return git(repo, 'rev-parse', 'HEAD')


def fixture(tmp, name, records=True, revoked=True, duplicate=False):
    repo = tmp / name
    scripts = repo / 'scripts'
    scripts.mkdir(parents=True)
    shutil.copytree(ROOT / 'scripts/native_seed', scripts / 'native_seed')
    sources = (ROOT / 'scripts/native-seed-chain.py', ROOT / 'scripts/fetch_transport_core.py', ROOT / 'scripts/repo_env.py',
               ROOT / 'scripts/repo.env', ROOT / 'scripts/native-seed-base.py')
    for source in sources:
        if source.exists():
            shutil.copyfile(source, scripts / source.name)
    git(repo, 'init', '-q')
    git(repo, 'config', 'user.name', 'Fixture')
    git(repo, 'config', 'user.email', 'fixture@example.invalid')
    if records:
        L.initial(scripts, ROOT / 'scripts/native-seed-candidate-v0.104.0.json', c.digest(b'fixture'))
        if revoked:
            L.revoke(scripts, c.digest(b'old unused seed'), 'withdrawn')
        if duplicate:
            shutil.copyfile(scripts / L.LOCK_NAME, scripts / L.HISTORY_NAME / '1.json')
    return repo, scripts, commit(repo)


def expect(name, result, accepted, marker=None):
    global count
    count += 1
    output = result.stdout + result.stderr
    good = (result.returncode == 0) == accepted and (marker is None or marker in output)
    print(f'{"PASS" if good else "FAIL"} {name}: exit={result.returncode}')
    if not good:
        failures.append(f'{name}: {output}')


def check(repo, base):
    return command(repo, sys.executable, '-B', 'scripts/native-seed-chain.py', 'check', '--base', base)


def main():
    with tempfile.TemporaryDirectory(prefix='native-seed-base-test-') as directory:
        tmp = Path(directory)
        repo, scripts, base = fixture(tmp, 'before-initial', records=False)
        expect('both ends absent are audited', check(repo, base), True, 'no control records at either end')
        expect('release still refuses absent lock', command(repo, sys.executable, '-B',
               'scripts/native-seed-chain.py', 'check'), False, 'lock-missing')
        expect('unknown base while both ends absent', check(repo, 'f' * 40), False, 'lock-base')
        expect('empty base argument', check(repo, ''), False, 'lock-base')
        L.initial(scripts, ROOT / 'scripts/native-seed-candidate-v0.104.0.json', c.digest(b'fixture'))
        expect('first initial against absent base', check(repo, base), True)
        base = commit(repo)
        L.set_chain(scripts, 'native', 'fixture')
        expect('normal append', check(repo, base), True)

        repo, scripts, base = fixture(tmp, 'partial-before-initial', records=False)
        (scripts / L.HISTORY_NAME).mkdir()
        expect('empty current history is not an absent chain', check(repo, base), False)
        (scripts / L.REVOKED_NAME).write_bytes(b'')
        base = commit(repo)
        expect('partial base is rejected', check(repo, base), False)

        repo, scripts, base = fixture(tmp, 'unreadable-base-blob')
        oid = git(repo, 'rev-parse', base + ':scripts/' + L.REVOKED_NAME)
        (repo / '.git/objects' / oid[:2] / oid[2:]).unlink()
        expect('unreadable base blob is not an absent path', check(repo, base), False, 'cannot read')

        for name, target in [('delete-lock', L.LOCK_NAME), ('delete-history', L.HISTORY_NAME),
                             ('delete-history-row', L.HISTORY_NAME + '/0.json'),
                             ('delete-revoked', L.REVOKED_NAME), ('delete-all', None)]:
            repo, scripts, base = fixture(tmp, name)
            for path in ([scripts / target] if target else list(L.paths(scripts))):
                shutil.rmtree(path) if path.is_dir() else path.unlink()
            expect(name, check(repo, base), False)

        repo, scripts, base = fixture(tmp, 'delete-empty-revoked', revoked=False)
        (scripts / L.REVOKED_NAME).write_bytes(b'')
        base = commit(repo)
        (scripts / L.REVOKED_NAME).unlink()
        expect('delete empty revoked file', check(repo, base), False)

        repo, scripts, base = fixture(tmp, 'delete-archived-current', duplicate=True)
        (scripts / L.HISTORY_NAME / '1.json').unlink()
        expect('delete crash-safe history copy', check(repo, base), False)

        repo, scripts, base = fixture(tmp, 'rewrite-lock')
        lock = json.loads((scripts / L.LOCK_NAME).read_bytes())
        lock['lineage']['qualification_sha256'] = c.digest(b'edited receipt')
        (scripts / L.LOCK_NAME).write_bytes(c.canonical(lock))
        expect('edit original sequence bytes', check(repo, base), False, 'lock-base')

        repo, scripts, base = fixture(tmp, 'rewrite-history')
        history = scripts / L.HISTORY_NAME / '0.json'
        history.write_bytes(history.read_bytes() + b'\n')
        lock = json.loads((scripts / L.LOCK_NAME).read_bytes())
        lock['lineage']['parent_lock_sha256'] = c.digest(history.read_bytes())
        (scripts / L.LOCK_NAME).write_bytes(c.canonical(lock))
        expect('rewrite history and repair current hash', check(repo, base), False)

        for name, raw in [('delete-revocation-row', b''),
                          ('edit-revocation-reason', (c.digest(b'old unused seed') + ' reworded\n').encode())]:
            repo, scripts, base = fixture(tmp, name)
            (scripts / L.REVOKED_NAME).write_bytes(raw)
            commit(repo)
            commit(repo)
            expect(name + ' across multi-commit push', check(repo, base), False, 'revoked-base')

        # A force push may have no ancestry relationship to its event.before.
        repo, scripts, base = fixture(tmp, 'force-push')
        tree = git(repo, 'rev-parse', 'HEAD^{tree}')
        unrelated = git(repo, 'commit-tree', tree, '-m', 'Unrelated fixture root')
        git(repo, 'update-ref', 'HEAD', unrelated)
        expect('readable force-push predecessor', check(repo, base), True)

        gates_text = (ROOT / '.github/workflows/gates.yml').read_text()
        plan_block = re.search(r'^  plan:\n(.*?)(?=^  [a-z][a-z0-9-]*:|\Z)', gates_text, re.M | re.S)[1]
        guard = re.search(r'^      - name: native seed records only grow from the event base\n'
                          r'(.*?)(?=^      - |\Z)', plan_block, re.M | re.S)
        ci_text = (ROOT / '.github/workflows/ci.yml').read_text()
        expect('push and PR event base wiring', subprocess.CompletedProcess([], 0 if
               "github.event.pull_request.base.sha || github.event.before" in ci_text else 1, '', ''), True)
        if guard is None:
            expect('event guard exists before evidence tier', subprocess.CompletedProcess([], 1, '', 'missing guard'), True)
        else:
            body = guard[1]
            wiring = (guard.start() < plan_block.index('        id: evidence') and
                      'if:' not in body and 'continue-on-error:' not in body and
                      'EVENT: ${{ inputs.event }}' in body and 'BASE: ${{ inputs.base }}' in body)
            expect('event guard precedes evidence unconditionally', subprocess.CompletedProcess([], 0 if wiring else 1, '', ''), True)
            script = re.search(r'^        run: (.+)$', body, re.M)[1]
            for event, predecessor, accepted in [('pull_request', base, True), ('push', base, True),
                    ('push', '', False), ('pull_request', '', False), ('push', '0' * 40, False),
                    ('push', 'f' * 40, False), ('workflow_dispatch', base, False)]:
                env = dict(os.environ, EVENT=event, BASE=predecessor, ACCEPTED='true')
                result = subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', script],
                                        cwd=repo, env=env, capture_output=True, text=True)
                expect(f'evidence tier guard: {event} base={predecessor[:8]!r}', result, accepted, 'lock-base' if not accepted else None)
            (scripts / L.LOCK_NAME).unlink()
            result = subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', script], cwd=repo,
                                    env=dict(os.environ, EVENT='pull_request', BASE=base, ACCEPTED='true'),
                                    capture_output=True, text=True)
            expect('evidence tier cannot hide record deletion', result, False)

        # Fetch the exact old tip into a depth-one checkout, rather than HEAD^.
        source, _, old = fixture(tmp, 'fetch-source', records=False)
        commit(source)
        shallow = tmp / 'shallow'
        git(tmp, 'clone', '-q', '--depth=1', source.as_uri(), str(shallow))
        result = command(shallow, sys.executable, '-B', 'scripts/native-seed-base.py', '--event', 'push', '--base', old)
        expect('shallow checkout fetches exact predecessor', result, True, old)

    if failures:
        print('\n'.join(failures), file=sys.stderr)
        return 1
    print(f'OK: {count} native seed base controls')
    return 0


if __name__ == '__main__':
    sys.exit(main())
