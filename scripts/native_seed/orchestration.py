"""Hosted scheduling and archival contracts, separate from seed authorization.

Every matrix arm owns a fresh full qualification and independent verification.
Certificates carry actual image, toolchain and cold output identities; no pair
can borrow a completed arm. Archives preserve all files, including failed logs,
while the nine install/report assets retain their existing protocol.
"""

import gzip
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import tarfile

from native_seed import contract as c, provenance, registry, toolchain

ROOT = Path(__file__).resolve().parents[2]
MODES = ('initial', 'pairs', 'promotion', 'mechanism')


def advance():
    spec = importlib.util.spec_from_file_location('native_seed_advance_reader', ROOT / 'scripts/advance-native-seed.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def matrix(mode):
    c.require(mode in MODES, 'qualification-plan', 'unknown qualification mode')
    groups = 3 if mode == 'pairs' else 1
    roots = 2 if mode in ('pairs', 'mechanism') else 1
    return {'include': [{'group': g, 'root': r} for g in range(1, groups + 1) for r in range(1, roots + 1)]}


def runner():
    value = {k: os.environ.get(k) for k in ('ImageOS', 'ImageVersion', 'RUNNER_NAME', 'RUNNER_OS', 'RUNNER_ARCH')}
    c.require(all(type(x) is str and x.strip() for x in value.values()),
              'qualification-image', 'actual runner image/version/name are required')
    c.require(value['RUNNER_OS'] == 'Linux' and value['RUNNER_ARCH'] == 'X64',
              'qualification-image', 'Linux X64 runner required')
    return value


def certificate(directory, mode, group, root):
    directory = Path(directory)
    receipt = c.read_json(directory / 'receipt.json')
    reason = {'initial': 'initial-seed', 'mechanism': 'initial-seed',
              'pairs': 'final-inputs', 'promotion': 'seed-promotion'}[mode]
    digest, commit = advance().qualification_receipt(directory, reason)
    c.require({'group': group, 'root': root} in matrix(mode)['include'], 'qualification-plan', 'unregistered arm')
    cold = c.read_json(directory / 'cold/receipt.json')
    tc = toolchain.verify_record(c.read_json(directory / 'cold/toolchain/toolchain.json'))
    one, two = cold['roots']['root-1']['stages']['B'], cold['roots']['root-2']['stages']['B']
    c.require(one == two, 'qualification-pair', 'cold outputs differ')
    return {'schema': 1, 'kind': 'hosted-qualification-arm', 'mode': mode, 'group': group, 'root': root,
            'execution': provenance.hosted(commit), 'image': runner(), 'directory': str(directory.absolute()),
            'receipt_sha256': digest, 'lock_sha256': receipt['seed_lock_sha256'],
            'compilation_sha256': receipt['compilation_sha256'],
            'seed_sha256': receipt['qualified_seed_sha256'],
            'recipe': toolchain.recipe_identity(tc, receipt['compilation']['recipe_sha256']),
            'toolchain_sha256': c.digest(c.canonical(tc)), 'cold_sha256': c.digest(c.canonical(cold)),
            'B': one, 'production_authorized': False}


def pairs(rows, mode, execution, jobs):
    expected = matrix(mode)['include']
    c.require(len(rows) == len(expected) and
              sorted((r['group'], r['root']) for r in rows) == [(r['group'], r['root']) for r in expected],
              'qualification-pair', 'missing, duplicate or extra group/root')
    c.require(len({r['receipt_sha256'] for r in rows}) == len(rows) and
              len({r['cold_sha256'] for r in rows}) == len(rows) and
              len({r['directory'] for r in rows}) == len(rows),
              'qualification-reuse', 'each arm requires a fresh runner and complete qualification')
    first = rows[0]
    attested = []
    actual_steps = None
    for row in rows:
        provenance.verify(row['execution'], execution['commit'], hosted=True)
        c.require(row['execution'] == execution and row['schema'] == 1 and
                  row['kind'] == 'hosted-qualification-arm' and row['mode'] == mode and
                  row['production_authorized'] is False, 'qualification-origin', 'another execution or mode')
        suffix = f'qualify group {row["group"]} root {row["root"]}'
        matched = [j for j in jobs if j['name'] == suffix or j['name'].endswith(' / ' + suffix)]
        c.require(len(matched) == 1, 'qualification-origin', 'one actual hosted job is required for each slot')
        job = matched[0]
        registry.require_terminal(job)
        c.require(str(job['run_id']) == execution['run_id'] and str(job['run_attempt']) == execution['run_attempt'] and
                  job['head_sha'] == execution['commit'] and job['status'] == 'completed' and
                  job['conclusion'] == 'success' and type(job['id']) is int and job['id'] > 0 and
                  type(job['runner_id']) is int and job['runner_id'] > 0 and
                  job['runner_name'] == row['image']['RUNNER_NAME'],
                  'qualification-origin', 'the actual job, source, attempt or runner differs or failed')
        steps = job.get('steps')
        c.require(type(steps) is list and steps and all(
                  type(s) is dict and type(s.get('number')) is int and s['number'] > 0 and
                  type(s.get('name')) is str and s['name'] for s in steps) and
                  len({s['number'] for s in steps}) == len(steps),
                  'qualification-pair', 'missing or duplicate actual hosted steps')
        layout = sorted((s['number'], s['name']) for s in steps)
        if actual_steps is None:
            actual_steps = layout
        c.require(layout == actual_steps, 'qualification-pair', 'paired actual steps differ')
        attested.append(dict(row, job={k: job[k] for k in ('id', 'runner_id', 'name', 'runner_name', 'steps')}))
        for key in ('ImageOS', 'ImageVersion', 'RUNNER_NAME', 'RUNNER_OS', 'RUNNER_ARCH'):
            c.require(type(row['image'].get(key)) is str and row['image'][key], 'qualification-image', 'missing image identity')
        c.require(row['image']['RUNNER_OS'] == 'Linux' and row['image']['RUNNER_ARCH'] == 'X64',
                  'qualification-image', 'Linux X64 runner required')
        for key in ('receipt_sha256', 'cold_sha256', 'lock_sha256', 'seed_sha256', 'compilation_sha256', 'toolchain_sha256'):
            c.sha(row[key], key)
        for key in ('lock_sha256', 'seed_sha256', 'recipe', 'compilation_sha256', 'B'):
            c.require(row[key] == first[key], 'qualification-pair', 'paired inputs or B differ: ' + key)
    c.require(len({r['job']['id'] for r in attested}) == len(rows),
              'qualification-reuse', 'each arm needs a distinct successful hosted job')
    return {'schema': 1, 'kind': 'hosted-qualification-set', 'mode': mode, 'execution': execution,
            'formal_pairs': 3 if mode == 'pairs' else 0, 'production_authorized': False,
            'identity': {'compilation': first['compilation_sha256'],
                         'recipe': c.digest(c.canonical(first['recipe'])), 'lock': first['lock_sha256'],
                         'job_steps': {r['job']['name']: actual_steps for r in attested}},
            'arms': sorted(attested, key=lambda r: (r['group'], r['root']))}


def archive(directory, target):
    """Keep the complete package, with no external shared-clone object dependency."""
    directory, target = Path(directory), Path(target)
    for clone in sorted((directory / 'jvm').glob('source-*')):
        if (clone / '.git/objects/info/alternates').exists():
            subprocess.run(['git', '-C', str(clone), 'repack', '-a', '-d'], check=True, capture_output=True)
            (clone / '.git/objects/info/alternates').unlink()
    inventory = []
    paths = sorted(directory.rglob('*'))
    for path in paths:
        c.require(not path.is_symlink() and (path.is_file() or path.is_dir()),
                  'qualification-archive', 'archive must be self contained: ' + str(path))
        if path.is_file():
            with path.open('rb') as stream:
                sha = hashlib.file_digest(stream, 'sha256').hexdigest()
            inventory.append({'path': path.relative_to(directory).as_posix(), 'size': path.stat().st_size,
                              'mode': path.stat().st_mode & 0o777, 'sha256': sha})
    manifest = {'schema': 1, 'kind': 'complete-native-qualification', 'original_directory': str(directory.absolute()),
                'inventory': inventory}
    c.atomic_json(directory / 'archive-manifest.json', manifest)
    with target.open('xb') as raw, gzip.GzipFile(fileobj=raw, mode='wb', filename='', mtime=0) as zipped:
        with tarfile.open(fileobj=zipped, mode='w|', dereference=True) as output:
            for path in [*paths, directory / 'archive-manifest.json']:
                info = output.gettarinfo(str(path), arcname='qualification/' + path.relative_to(directory).as_posix())
                info.uid = info.gid = info.mtime = 0
                info.uname = info.gname = ''
                if path.is_file():
                    with path.open('rb') as stream:
                        output.addfile(info, stream)
                else:
                    output.addfile(info)
    return manifest


def verify_archive(path, expected):
    """Stream the entire saved inventory; never extract executable archive paths."""
    c.sha(expected, 'qualification receipt')
    inventory, documents = [], {}
    with tarfile.open(path, 'r|gz') as package:
        seen = set()
        for member in package:
            c.require(member.name.startswith('qualification/'), 'qualification-archive', 'foreign archive root')
            name = c.logical(member.name.removeprefix('qualification/'))
            c.require(name not in seen and (member.isfile() or member.isdir()),
                      'qualification-archive', 'duplicate, link or special archive member')
            seen.add(name)
            if not member.isfile():
                continue
            stream = package.extractfile(member)
            digest = hashlib.sha256()
            saved = bytearray() if name in ('archive-manifest.json', 'receipt.json', 'request.json',
                                           'cold/seed-lock.json', 'completed.json', 'verified.json', 'invocations.json', 'hosted-runner.json') else None
            while block := stream.read(1024 * 1024):
                digest.update(block)
                if saved is not None:
                    saved.extend(block)
            if saved is not None:
                documents[name] = bytes(saved)
            if name != 'archive-manifest.json':
                inventory.append({'path': name, 'size': member.size, 'mode': member.mode, 'sha256': digest.hexdigest()})
    import json
    manifest = json.loads(documents['archive-manifest.json'], object_pairs_hook=c.no_duplicates)
    c.require(manifest['schema'] == 1 and manifest['kind'] == 'complete-native-qualification' and
              inventory == manifest['inventory'], 'qualification-archive', 'archive inventory differs')
    c.require(c.digest(documents['receipt.json']) == expected, 'qualification-archive', 'wrong qualification receipt')
    # Run the identical promotion reader over the small identity and log subset.
    import tempfile
    rows = {r['path']: r for r in inventory}
    with tempfile.TemporaryDirectory(prefix='qualification-check-') as tmp:
        directory = Path(tmp)
        for name, data in documents.items():
            if name != 'archive-manifest.json':
                p = directory / name
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(data)
        request = c.read_json(directory / 'request.json')
        identity = c.read_json(directory / 'hosted-runner.json')
        c.require(identity['receipt_sha256'] == expected and identity['execution'] == request['execution'],
                  'qualification-archive', 'archived runner belongs to another qualification')
        for key in ('ImageOS', 'ImageVersion', 'RUNNER_NAME', 'RUNNER_OS', 'RUNNER_ARCH'):
            c.require(type(identity['image'].get(key)) is str and identity['image'][key],
                      'qualification-image', 'archive lacks actual runner identity')
        for file, steps in (('completed.json', advance().RUN_STEPS), ('verified.json', advance().VERIFY_STEPS)):
            done = c.read_json(directory / file)
            c.require([r['name'] for r in done['checks']] == steps, 'qualification-archive', 'missing qualification step')
            for row in done['checks']:
                name = row['name'] + ('.independent.log' if file == 'verified.json' else '.log')
                c.require(name in rows and rows[name]['sha256'] == row['log_sha256'],
                          'qualification-archive', 'saved qualification log differs')
        # Extract only the small top-level transcripts into the private verifier
        # directory. Full sources, toolchains and traces were streamed above.
        with tarfile.open(path, 'r|gz') as package:
            for member in package:
                name = member.name.removeprefix('qualification/')
                if member.isfile() and '/' not in name and name.endswith('.log'):
                    with package.extractfile(member) as source, (directory / name).open('xb') as target:
                        import shutil
                        shutil.copyfileobj(source, target)
        advance().qualification_receipt(directory, request['reason'])
    return manifest
