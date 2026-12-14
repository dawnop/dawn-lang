#!/usr/bin/env python3
"""Refusal and sensitivity controls for dispatch, pairs and isolated rehearsal.

Tiny protocol fixtures exercise real readers without claiming qualification.
Removing a checked refusal must turn its control red, including saved logs.
"""

import copy
import importlib.util
import os
from pathlib import Path
import subprocess
import shutil
import sys
import tempfile
from unittest.mock import patch

from native_seed import builder, contract as c, environment as e, inputs, lockchain, orchestration as o, provenance, registry, test_support, toolchain, qualification, package as evidence_package
import native_release as nr

ROOT = Path(__file__).resolve().parents[1]
passed = 0


def ok(value, name):
    global passed
    assert value, name
    passed += 1
    print('PASS ' + name)


def refuses(name, thunk):
    try:
        thunk()
    except (ValueError, OSError, KeyError, TypeError):
        ok(True, name)
        return
    raise AssertionError(name + ' was accepted')


def terminal_registry_controls(tmp):
    import json
    import yaml
    job = {'id': 1, 'name': 'qualify group 1 root 1', 'status': 'completed', 'conclusion': 'success',
           'steps': [{'number': 1, 'name': 'qualification', 'status': 'completed', 'conclusion': 'success'},
                     {'number': 2, 'name': 'Complete job', 'status': 'completed', 'conclusion': 'success'}]}
    registry.require_terminal(job)
    ok(True, 'terminal job with Complete job is accepted')
    variants = []
    for field, value in [('status', 'in_progress'), ('conclusion', None)]:
        changed = copy.deepcopy(job); changed[field] = value
        variants.append((field, changed))
    for field, value in [('status', 'pending'), ('status', 'in_progress'), ('conclusion', None), ('conclusion', '')]:
        changed = copy.deepcopy(job); changed['steps'][0][field] = value
        variants.append(('step ' + field + ' ' + str(value), changed))
    changed = copy.deepcopy(job); changed['steps'].pop()
    variants.append(('missing Complete job', changed))
    for label, changed in variants:
        refuses('nonterminal registry ' + label, lambda: registry.require_terminal(changed))

    class Clock:
        value = 0
        waits = []
        def now(self): return self.value
        def sleep(self, seconds):
            self.waits.append(seconds)
            self.value += seconds

    pending = copy.deepcopy(job); pending['steps'][0]['status'] = 'in_progress'
    clock = Clock(); clock.waits = []
    log = tmp / 'registry-polls.jsonl'
    snapshots = iter([[pending], [job]])
    with patch.object(registry.time, 'monotonic', clock.now), patch.object(registry.time, 'sleep', clock.sleep):
        selected = registry.wait_for_jobs([job['name']], lambda: next(snapshots), log)
    records = [json.loads(line) for line in log.read_text().splitlines()]
    ok(selected == [job] and clock.waits == [5] and
       [r['state'] for r in records] == ['started', 'pending', 'terminal'] and
       records[1]['jobs'] == [pending] and records[2]['jobs'] == [job],
       'collector waits for actual terminal response and retains both unmodified snapshots')
    clock = Clock(); clock.waits = []
    with patch.object(registry.time, 'monotonic', clock.now), patch.object(registry.time, 'sleep', clock.sleep), \
         patch.object(registry, 'TIMEOUT_SECONDS', 12):
        refuses('permanently pending registry times out',
                lambda: registry.wait_for_jobs([job['name']], lambda: [pending], tmp / 'timeout.jsonl'))
    timeout = [json.loads(line) for line in (tmp / 'timeout.jsonl').read_text().splitlines()]
    ok(clock.value == 12 and clock.waits == [5, 5, 2] and timeout[-1]['state'] == 'timeout',
       'registry polling has a recorded total wall time bound')
    # A network request or transport Retry-After sleep also consumes the bound.
    def blocked_fetch():
        with registry.deadline(0.01):
            registry.time.sleep(10)
    refuses('registry deadline interrupts a blocked acquisition', blocked_fetch)

    workflows = {p.name: yaml.safe_load(p.read_text()) for p in (ROOT / '.github/workflows').glob('*.yml')}
    registry.check_workflows(workflows)
    ok(True, 'initial pairs promotion and release calls use a separate successor collector')
    dispatch = workflows['native-seed-qualify.yml'].get('on', workflows['native-seed-qualify.yml'].get(True))
    for mode in o.MODES:
        ok(mode in dispatch['workflow_dispatch']['inputs']['mode']['options'], 'collector covers ' + mode)
    bad = copy.deepcopy(workflows)
    jobs = bad['native-seed-qualify.yml']['jobs']
    step = next(s for s in jobs['collect']['steps'] if 'native-seed-orchestrate.py collect' in s.get('run', ''))
    jobs['collect']['steps'].remove(step)
    jobs['qualify']['steps'].append(step)
    refuses('collector inside its described job is structurally rejected', lambda: registry.check_workflows(bad))
    bad = copy.deepcopy(workflows); bad['native-seed-qualify.yml']['jobs']['collect'].pop('needs')
    refuses('collector without predecessor dependency is structurally rejected', lambda: registry.check_workflows(bad))
    bad = copy.deepcopy(workflows); bad['release.yml']['jobs']['qualification']['uses'] = './other.yml'
    refuses('release bypass of the checked collector is structurally rejected', lambda: registry.check_workflows(bad))


def qualified(directory):
    directory.mkdir()
    commit = 'c' * 40
    subject = c.read_lock(ROOT / 'scripts/native-seed-candidate-v0.104.0.json')
    comp = {'seed': inputs.seed_identity(subject)}
    execution = test_support.hosted_record(commit)
    receipt = {'kind': 'native-qualification-package', 'source_commit': commit, 'execution': execution,
               'coverage': ['Q' + str(i) for i in range(1, 11)], 'compilation': comp,
               'compilation_sha256': c.digest(c.canonical(comp)), 'qualified_seed_sha256': subject['seed']['sha256'],
               'seed_lock_sha256': c.digest(c.canonical(subject))}
    files = {'receipt.json': receipt, 'cold/seed-lock.json': subject,
             'request.json': {'schema': 1, 'kind': 'native-qualification-request', 'commit': commit,
                              'reason': 'seed-promotion', 'entry_sha256': 'e' * 64,
                              'seed_lock_sha256': receipt['seed_lock_sha256'], 'execution': execution}}
    for file, names in (('completed.json', o.advance().RUN_STEPS), ('verified.json', o.advance().VERIFY_STEPS)):
        rows = []
        for name in names:
            suffix = '.independent.log' if file == 'verified.json' else '.log'
            data = ('controlled ' + name).encode()
            (directory / (name + suffix)).write_bytes(data)
            rows.append({'name': name, 'exit_code': 0, 'argv': ['controlled'], 'log_sha256': c.digest(data)})
        files[file] = {'source_commit': commit, 'receipt_sha256': c.digest(c.canonical(receipt)),
                       'checks': rows, 'production_authorized': False}
    files['invocations.json'] = files['completed.json']['checks']
    files['hosted-runner.json'] = {'receipt_sha256': c.digest(c.canonical(receipt)), 'execution': execution,
                                 'image': {'ImageOS': 'fixture', 'ImageVersion': 'fixture', 'RUNNER_NAME': 'fixture',
                                           'RUNNER_OS': 'Linux', 'RUNNER_ARCH': 'X64'}}
    for name, value in files.items():
        p = directory / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(c.canonical(value))
    return c.digest(c.canonical(receipt))


def permanent_archive_controls(tmp, archive, sha):
    """Exercise the real attachment state machine against an in-memory service."""
    import io
    import json
    import zipfile
    from types import SimpleNamespace
    spec = importlib.util.spec_from_file_location('qualification_asset', ROOT / 'scripts/native-seed-archive.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    records = tmp / 'archive-lock'
    lockchain.initial(records, ROOT / 'scripts/native-seed-candidate-v0.104.0.json', sha)
    name = 'native-seed-qualification-' + sha
    asset = name + '.tar.gz'
    packed = io.BytesIO()
    with zipfile.ZipFile(packed, 'w') as bundle:
        bundle.writestr(asset, archive.read_bytes())
    class Service:
        def __init__(self):
            self.exists = False
            self.assets = {}
            self.uploads = 0
            self.expired = False
            self.permanent = {}
            self.run = {'id': 123, 'head_sha': 'c'*40, 'status':'completed', 'conclusion':'success',
                        'path':'.github/workflows/release.yml'}
        def gh(self, *args):
            if args[:2] == ('release', 'view'):
                return json.dumps({'assets':[{'name':n} for n in self.assets]}).encode()
            if args[:2] == ('release', 'create'):
                self.exists = True
                return b''
            if args[:2] == ('release', 'upload'):
                path = Path(args[3])
                assert path.name not in self.assets
                self.assets[path.name] = path.read_bytes()
                self.uploads += 1
                return b''
            if args[:2] == ('release', 'download'):
                directory = Path(args[args.index('--dir')+1])
                (directory / asset).write_bytes(self.permanent[args[2]] if args[2] in self.permanent else self.assets[asset])
                return b''
            if args[0] == 'api' and str(args[-1]).endswith('/releases?per_page=100'):
                return json.dumps([[{'tag_name': tag, 'draft': False, 'prerelease': False,
                                     'assets': [{'name': asset}]} for tag in self.permanent]]).encode()
            if args[0] == 'api' and '--slurp' in args:
                return json.dumps([{'artifacts':[{'id':1,'name':name,'expired':self.expired,
                                                 'workflow_run':{'id':123}}]}]).encode()
            if args[0] == 'api' and str(args[1]).endswith('/actions/runs/123'):
                return json.dumps(self.run).encode()
            raise AssertionError(args)
        def info(self, tag, **kwargs):
            if not self.exists:
                import native_fetch
                raise native_fetch.NotFound('fixture missing release')
            return {'tag_name':tag, 'assets':[{'name':n} for n in self.assets]}
        def artifact(self, run, selected, directory, commit, **kwargs):
            assert str(run) == '123' and selected == name and commit == self.run['head_sha']
            (Path(directory)/asset).write_bytes(archive.read_bytes())
        def release_asset(self, tag, selected, **kwargs):
            return self.permanent[tag] if tag in self.permanent else self.assets[selected]
        def command(self, argv, **kwargs):
            if argv[1:3] == ['release', 'view']:
                return SimpleNamespace(returncode=0 if self.exists else 1)
            assert argv[1] == 'api' and argv[2].endswith('/artifacts/1/zip'), argv
            kwargs['stdout'].write(packed.getvalue())
            return SimpleNamespace(returncode=0)
    def retain(service):
        with patch.object(module, 'gh', service.gh), patch.object(module.subprocess, 'run', service.command), \
             patch.object(module.native_fetch, 'release_info', side_effect=service.info), \
             patch.object(module.native_fetch, 'artifact', side_effect=service.artifact), \
             patch.object(module.native_fetch, 'release_asset', side_effect=service.release_asset):
            module.retain('v0.107.0', records / lockchain.LOCK_NAME)
    service = Service()
    retain(service)
    ok(service.uploads == 1 and asset in service.assets, 'complete qualification is permanently attached')
    retain(service)
    ok(service.uploads == 1, 'existing permanent qualification is verified without replacement')
    service = Service()
    service.expired = True
    refuses('expired qualification artifact', lambda: retain(service))
    for key, value in (('path','.github/workflows/nightly.yml'),('conclusion','failure'),('head_sha','f'*40)):
        service = Service()
        service.run[key] = value
        refuses('wrong permanent archive origin '+key, lambda: retain(service))
    service = Service()
    service.exists = True
    service.assets['dawn-toolchain.json'] = b'sealed'
    refuses('sealed release without qualification', lambda: retain(service))
    ok(service.uploads == 0, 'sealed missing qualification is not minted afterwards')
    service = Service()
    service.expired = True
    service.run['conclusion'] = 'failure'
    service.permanent['v0.106.0'] = archive.read_bytes()
    retain(service)
    ok(service.uploads == 1, 'permanent releases supply qualification after Actions expiry')
    subject = c.read_lock(ROOT / 'scripts/native-seed-candidate-v0.104.0.json')
    def retain_b(service, seed_sha):
        with patch.object(module, 'gh', service.gh), patch.object(module.subprocess, 'run', service.command), \
             patch.object(module.native_fetch, 'release_info', side_effect=service.info), \
             patch.object(module.native_fetch, 'artifact', side_effect=service.artifact), \
             patch.object(module.native_fetch, 'release_asset', side_effect=service.release_asset), \
             patch.object(module.nr.installer, 'download', return_value=b'{}'), \
             patch.object(module.nr.installer, 'metadata_for', return_value={
                 'release': {'commit': 'c'*40}, 'native': {'sha256': seed_sha}}), \
             patch.object(module.nr.installer, 'release_origin', return_value='c'*40):
            module.retain('v0.107.0', qualification=sha)
    service = Service()
    service.exists = True
    service.assets.update({name: b'sealed asset' for name in nr.UPLOAD_ORDER})
    retain_b(service, subject['seed']['sha256'])
    ok(service.uploads == 1, 'published B qualification is retained before its lock promotion')
    retain_b(service, subject['seed']['sha256'])
    ok(service.uploads == 1, 'B qualification attachment is immutable')
    refuses('wrong published B qualification subject', lambda: retain_b(service, '0'*64))


def preparation_route_controls(tmp):
    """Exercise real dispatch preparation with isolated control bytes and tool stubs."""
    from types import SimpleNamespace
    import yaml
    spec = importlib.util.spec_from_file_location('qualification_dispatch', ROOT / 'scripts/native-seed-orchestrate.py')
    dispatch = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(dispatch)
    candidate = ROOT / 'scripts/native-seed-candidate-v0.104.0.json'
    before, after = tmp / 'dispatch-before', tmp / 'dispatch-after'
    for repo in (before, after):
        (repo / candidate.parent.name).mkdir(parents=True)
        shutil.copyfile(candidate, repo / candidate.parent.name / candidate.name)
    records = after / candidate.parent.name
    if lockchain.present(candidate.parent):
        for source in lockchain.paths(candidate.parent):
            target = records / source.name
            if source.is_dir():
                shutil.copytree(source, target)
            elif source.exists():
                shutil.copyfile(source, target)
    else:
        lockchain.initial(records, candidate, 'f'*64)
    active = lockchain.load(records)
    external = tmp / 'external-lock.json'
    shutil.copyfile(candidate, external)

    def prepare(repo, mode, label):
        work = tmp / label
        args = SimpleNamespace(work=work, mode=mode, group=1, root=1, origin_run=str(external), lock=external)
        def download(subject, destination):
            Path(destination).write_bytes(b'fixture seed transport')
        with patch.object(dispatch, 'ROOT', repo), patch.object(dispatch.native_fetch, 'seed', download), patch.object(dispatch.native_fetch, 'git_commit'), \
             patch.object(provenance, 'hosted', return_value=test_support.hosted_record('c'*40)), \
             patch.object(o, 'runner', return_value={'ImageOS':'fixture'}), \
             patch.object(c, 'git', return_value=b'c'*40), patch.object(dispatch.subprocess, 'run'), \
             patch.object(toolchain, 'prepare'), patch.object(builder, 'prepare_pair') as pair, \
             patch.dict(os.environ, {'DAWN_NATIVE_SEED_LOCK':str(external)}):
            dispatch.prepare(args)
        paths = c.read_json(work / 'subject-paths.json')
        selected = Path(paths['lock'])
        subject = builder.load_lock(selected)
        ok(pair.call_args.args[1] == subject, 'prepared pair uses the selected subject: ' + label)
        return selected, c.digest(c.canonical(subject))

    for mode in ('initial', 'mechanism'):
        selected, digest = prepare(before, mode, mode + '-before')
        ok(selected == before / candidate.parent.name / candidate.name and digest == c.digest(c.canonical(c.read_lock(candidate))),
           mode + ' without control records binds the historical candidate')
        selected, digest = prepare(after, mode, mode + '-after')
        ok(selected == records / lockchain.LOCK_NAME and digest == c.digest(active.raw),
           mode + ' with control records binds the active qualified lock ' + digest)
        ok(selected != external, mode + ' ignores external paths and seed override environment')
        for name in (lockchain.LOCK_NAME, lockchain.HISTORY_NAME, lockchain.REVOKED_NAME):
            partial = tmp / (mode + '-partial-' + name)
            private = partial / candidate.parent.name
            private.mkdir(parents=True)
            shutil.copyfile(candidate, private / candidate.name)
            if name == lockchain.HISTORY_NAME:
                (private / name).mkdir()
            else:
                (private / name).write_bytes(active.raw if name == lockchain.LOCK_NAME else b'')
            refuses(mode + ' refuses partial controls: ' + name,
                    lambda: prepare(partial, mode, partial.name + '-work'))
        for damage in ('corrupt', 'candidate-in-active-slot', 'external-symlink'):
            damaged = tmp / (mode + '-' + damage)
            shutil.copytree(records, damaged / candidate.parent.name)
            lock_path = damaged / candidate.parent.name / lockchain.LOCK_NAME
            if damage == 'corrupt':
                lock_path.write_bytes(b'{}')
            elif damage == 'candidate-in-active-slot':
                lock_path.write_bytes(c.canonical(c.read_lock(candidate)))
            else:
                outside = tmp / (mode + '-external-active.json')
                outside.write_bytes(active.raw)
                lock_path.unlink()
                lock_path.symlink_to(outside)
            refuses(mode + ' refuses ' + damage + ' active lock',
                    lambda: prepare(damaged, mode, damaged.name + '-work'))
    saved = {p.relative_to(records).as_posix():p.read_bytes() for p in records.rglob('*') if p.is_file()}
    try:
        lockchain.initial(records, candidate, 'a'*64)
    except c.Rejected as exc:
        ok(str(exc).startswith('lock-transition:'), 'production initial writer still refuses an existing qualified chain')
    else:
        raise AssertionError('production initial writer accepted an existing chain')
    ok(saved == {p.relative_to(records).as_posix():p.read_bytes() for p in records.rglob('*') if p.is_file()},
       'qualification preparation and refused initial leave control bytes unchanged')
    result = subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/native-seed-orchestrate.py'),
                             'plan', '--mode', 'initial', '--lock', str(external)], capture_output=True)
    ok(result.returncode == 2 and b'unrecognized arguments: --lock' in result.stderr,
       'dispatch CLI refuses an arbitrary external lock argument')
    definition = yaml.safe_load((ROOT / '.github/workflows/native-seed-qualify.yml').read_text())
    triggers = definition.get('on', definition.get(True))
    ok(all(set(triggers[event]['inputs']) == {'mode', 'origin_run'} for event in ('workflow_dispatch', 'workflow_call')),
       'dispatch and reusable workflow expose no external lock input')


def fetch_controls(tmp):
    import urllib.error
    import native_fetch as fetch
    payload = b'pinned external input'
    sha = c.digest(payload)
    log = tmp / 'fetch-attempts.jsonl'
    calls = []
    def once(url, timeout):
        calls.append(url)
        if len(calls) == 1:
            raise urllib.error.URLError('injected connection failure')
        import io
        return io.BytesIO(payload)
    with patch.object(fetch.urllib.request, 'urlopen', side_effect=once), patch.object(fetch.time, 'sleep') as sleep:
        ok(fetch.bytes_url('https://example.invalid/pinned', sha, log=log) == payload,
           'one connection failure then verified success')
        ok(len(calls) == 2 and len(sleep.call_args_list) == 1 and 0 <= sleep.call_args.args[0] <= 2, 'two attempts and exponential backoff recorded')
    import json
    rows = [json.loads(s) for s in log.read_text().splitlines() if json.loads(s)['state'] != 'started']
    ok([r['state'] for r in rows] == ['transport-error', 'success'] and
       [r['attempt'] for r in rows] == [1, 2], 'attempt evidence includes the failed transfer')
    log.unlink()
    with patch.object(fetch.urllib.request, 'urlopen', side_effect=urllib.error.URLError('offline')) as get, patch.object(fetch.time, 'sleep') as sleep:
        refuses('persistent connection failure is bounded', lambda: fetch.bytes_url('https://example.invalid/pinned', sha, log=log))
        ok(get.call_count == 4 and len(sleep.call_args_list)==3 and all(0<=a.args[0]<=limit for a,limit in zip(sleep.call_args_list,[2,4,8])), 'four attempts and bounded exponential backoff')
    log.unlink()
    import io
    with patch.object(fetch.urllib.request, 'urlopen', side_effect=lambda *a, **k: io.BytesIO(b'wrong')) as get, patch.object(fetch.time, 'sleep') as sleep:
        refuses('digest mismatch fails immediately', lambda: fetch.bytes_url('https://example.invalid/pinned', sha, log=log))
        ok(get.call_count == 1 and not sleep.called, 'digest mismatch never retries')
    rows = [json.loads(s) for s in log.read_text().splitlines() if json.loads(s)['state'] != 'started']
    ok(len(rows) == 1 and rows[0]['state'] == 'integrity-error', 'integrity failure retained in evidence')


def fetch_origin_controls(tmp):
    import json
    import urllib.error
    import native_fetch as fetch
    tag, commit = 'rehearsal-p3-123-1', 'a'*40
    release = json.dumps({'tag_name':tag, 'draft':False, 'prerelease':True}).encode()
    reference = json.dumps({'ref':'refs/tags/'+tag,'object':{'type':'commit','sha':commit}}).encode()
    original = nr.installer.download
    calls = []
    def transfer(url, **kwargs):
        calls.append(url)
        if len(calls) == 1:
            raise urllib.error.HTTPError(url, 503, 'injected anonymous origin refusal', {}, None)
        return release if '/releases/' in url else reference
    log = tmp/'origin-fetch.jsonl'
    with patch.object(nr.installer, 'download', side_effect=transfer) as download, \
         patch.object(fetch.time, 'sleep') as sleep, patch.dict(os.environ, {'NATIVE_FETCH_LOG':str(log)}):
        with fetch.origin_downloads(nr.installer, tag, 'rehearsal', commit):
            ok(nr.installer.release_origin(tag, 'rehearsal', commit) == commit, 'real origin protocol survives one anonymous 503')
        ok(nr.installer.download is download and len(calls) == 3 and sleep.call_count == 1,
           'origin transfer adapter restores the original reader and records two attempts')
    rows = [json.loads(line) for line in log.read_text().splitlines() if json.loads(line)['state'] != 'started']
    ok(rows[0]['http_status'] == 503 and rows[0]['attempt'] == 1 and rows[1]['attempt'] == 2,
       'origin 503 attempt evidence is explicit')
    calls.clear()
    wrong = json.dumps({'ref':'refs/tags/'+tag,'object':{'type':'commit','sha':'b'*40}}).encode()
    def mismatch(url, **kwargs):
        calls.append(url)
        return release if '/releases/' in url else wrong
    with patch.object(nr.installer, 'download', side_effect=mismatch), patch.object(fetch.time, 'sleep') as sleep:
        with fetch.origin_downloads(nr.installer, tag, 'rehearsal', commit):
            refuses('a successful response with another origin commit is never retried',
                    lambda:nr.installer.release_origin(tag,'rehearsal',commit))
        ok(len(calls) == 2 and not sleep.called, 'origin mismatch stops at its first ref response')
    ok(nr.installer.download is original, 'origin scope leaves the standalone installer unchanged')
    log.unlink()
    annotation = 'c'*40
    def annotated(url, **kwargs):
        if '/releases/' in url:return release
        if '/git/ref/' in url:return json.dumps({'ref':'refs/tags/'+tag,'object':{'type':'tag','sha':annotation}}).encode()
        return json.dumps({'sha':annotation,'object':{'type':'commit','sha':commit}}).encode()
    with patch.object(nr.installer, 'download', side_effect=annotated):
        with fetch.origin_downloads(nr.installer, tag, 'rehearsal', commit):
            ok(nr.installer.release_origin(tag,'rehearsal',commit) == commit, 'annotated origin follows the pinned tag object')
    def wrong_annotation(url, **kwargs):
        value = json.loads(annotated(url))
        if '/git/tags/' in url:value['sha'] = 'd'*40
        return json.dumps(value).encode()
    with patch.object(nr.installer,'download',side_effect=wrong_annotation) as get, patch.object(fetch.time,'sleep') as sleep:
        with fetch.origin_downloads(nr.installer,tag,'rehearsal',commit):
            refuses('wrong annotated tag object digest is not retried',lambda:nr.installer.release_origin(tag,'rehearsal',commit))
        ok(get.call_count == 3 and not sleep.called,'annotated tag mismatch stops on its first response')
    result = type('Result', (), {'returncode':100, 'stdout':b'Hash Sum mismatch'})()
    with patch.dict(os.environ, {'GITHUB_ACTIONS':'true','RUNNER_ENVIRONMENT':'github-hosted','NATIVE_FETCH_LOG':str(log)}), \
         patch.object(fetch.subprocess, 'run', return_value=result) as apt, patch.object(fetch.time, 'sleep') as sleep:
        refuses('APT checksum mismatch fails without retry', lambda:fetch.isolation_tools(tmp/'apt-fetch.log'))
        ok(apt.call_count == 1 and not sleep.called, 'APT integrity failure has one attempt')
    with patch.object(fetch.urllib.request, 'urlopen') as network:
        broken = tmp/'bad-cache';broken.write_bytes(b'wrong')
        refuses('a corrupt cached input is not silently downloaded again',
                lambda:fetch.cached('https://example.invalid/pinned',c.digest(b'right'),broken))
        ok(not network.called and broken.read_bytes() == b'wrong', 'bad cache retained, never replaced')


def fixed_point_transactions(tmp):
    spec = importlib.util.spec_from_file_location('transaction_controls', ROOT / 'scripts/native-seed-k4-test.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    destination = tmp / 'transaction-controls'
    module.fixtures(destination)
    for name in ('transactions', 'fixed-point-transactions'):
        rows = c.read_json(destination / name / 'results.json')['controls']
        states = [row for row in rows if 'interruption_exit' in row]
        ok(len(states) == 9 and all(row['final_sequence'] == 3 and
           row['active_sha256'] == c.digest(b'fixture seed one\n') and
           row['revoked_sha256'] == c.digest(b'fixture seed two\n') for row in states),
           name + ' rolls back before revoking and refusing reentry in all nine interruption cases')
        ok(sum(row['name'] == 'active-revocation' and
               row['actual'].startswith('transaction-revocation:') for row in rows) == 9,
           name + ' refuses revocation of the active identity')
    controls = c.read_json(destination / 'results.json')['controls']
    ok(any(row['name'] == 'removed-rollback-is-detected' and
           row['actual'].startswith('transaction-active:') for row in controls),
       'removing rollback makes the fixed-point control fail')
    ok(any(row['name'] == 'fixed-point-without-distinct-predecessor' and
           row['actual'].startswith('transaction-predecessor:') for row in controls),
       'the fixed-point control requires a distinct retained identity')
    origin = tmp / 'replaced-transaction-origin'
    previous = c.read_lock(ROOT / 'scripts/native-seed-candidate-v0.104.0.json')
    receipt = {'lock_sha256': c.digest(c.canonical(previous)), 'source_commit': 'c' * 40}
    subject = dict(previous, state='proposed', registration={
        'kind': 'proposed-seed', 'metadata': 'absent', 'evidence_sha256': c.digest(c.canonical(receipt))})
    for name, value in (('cold/seed-lock.json', subject), ('origin/native-seed-lock.json', previous)):
        (origin / name).parent.mkdir(parents=True, exist_ok=True)
        c.atomic_json(origin / name, value)
    # Replacing a second saved subject must not hide a changed origin receipt.
    receipt['source_commit'] = '0' * 40
    subject = dict(subject, registration=dict(subject['registration'],
                   evidence_sha256=c.digest(c.canonical(receipt))))
    (origin / 'subject').mkdir()
    c.atomic_json(origin / 'subject/native-seed-lock.json', subject)
    c.atomic_json(origin / 'origin/chain-receipt.json', receipt)
    verdict = qualification.refused('retained-origin-substitution', 'package-lineage',
                                   lambda: evidence_package.retained_predecessor(origin))
    ok(verdict['actual'].startswith('package-lineage:'),
       'the rollback predecessor is bound to the subject actually verified by cold')


def main():
    import runpy
    runpy.run_path(str(ROOT / 'scripts/native-seed-acquire-test.py'), run_name='__main__')
    with tempfile.TemporaryDirectory(prefix='native-orchestration-test-') as tmp:
        tmp = Path(tmp)
        terminal_registry_controls(tmp)
        fixed_point_transactions(tmp)
        fetch_controls(tmp)
        fetch_origin_controls(tmp)
        preparation_route_controls(tmp)
        def recipe_path_control(omit=None):
            with tempfile.TemporaryDirectory(prefix='native-recipe-tools-') as private:
                private = Path(private)
                tools = private / 'bin'
                tools.mkdir()
                for name in toolchain.TOOLS:
                    if name != omit:
                        (tools / name).symlink_to(shutil.which(name))
                units = private / 'units'
                units.mkdir()
                (units / 'main.c').write_text('int main(void) { return 0; }\n')
                depfiles = private / 'deps'
                result = subprocess.run(['/bin/bash', str(ROOT / 'scripts/cc-units.sh'), '--qualification',
                        '--depfiles', str(depfiles), '--runtime', str(ROOT / 'runtime/c'),
                        '-o', str(private / 'output'), str(units)], capture_output=True,
                        env={'PATH': str(tools), 'CC': '/usr/bin/true', 'CC_JOBS': '1', 'TMPDIR': str(private)})
                if result.returncode != 0 or not depfiles.is_dir():
                    raise ValueError('captured tool path cannot execute the actual depfile recipe: ' + result.stderr.decode())
        recipe_path_control()
        ok(True, 'captured helper path executes the actual depfile recipe')
        refuses('missing mkdir helper is detected', lambda: recipe_path_control('mkdir'))
        wrong_target = test_support.compiler_record()
        wrong_target['compiler']['triple'] = 'aarch64-unknown-linux-gnu'
        try:
            toolchain.verify_record(wrong_target)
        except c.Rejected as exc:
            expected = qualification.REAL_EXPECTED['wrong-cc-triple'][1]
            ok(str(exc).startswith(expected + ':'), 'real wrong-target control owns the actual strict refusal')
        else:
            raise AssertionError('wrong compiler target was accepted')
        candidate = ROOT / 'scripts/native-seed-candidate-v0.104.0.json'
        # Exercise both builder reads against a private pre-initial repository.
        # The checkout running this test may already have qualified records.
        before = tmp / 'before-initial'
        before_records = before / candidate.parent.name
        before_records.mkdir(parents=True)
        private_candidate = before_records / candidate.name
        shutil.copyfile(candidate, private_candidate)
        for read in ('initial', 'final'):
            ok(builder.load_lock(private_candidate, release=True, qualification_only=True, repo=before) ==
               c.read_lock(candidate), 'pre-initial origin accepts the historical candidate: ' + read)
        refuses('production still refuses a candidate', lambda: builder.load_lock(candidate, release=True))
        refuses('development cannot request release origin policy',
                lambda: builder.load_lock(candidate, qualification_only=True, repo=ROOT))
        other = tmp / 'wrong-candidate.json'
        value = c.read_lock(candidate)
        value['seed']['sha256'] = 'f'*64
        other.write_bytes(c.canonical(value))
        refuses('nonpublishing origin refuses a substituted candidate',
                lambda: builder.load_lock(other, release=True, qualification_only=True, repo=before))
        partial = tmp / 'partial-controls'
        partial_records = partial / candidate.parent.name
        partial_records.mkdir(parents=True)
        shutil.copyfile(candidate, partial_records / candidate.name)
        (partial_records / lockchain.REVOKED_NAME).write_bytes(b'')
        refuses('partial controls cannot fall back to the historical candidate',
                lambda: builder.load_lock(candidate, release=True, qualification_only=True, repo=partial))
        def qualified_origin(repo):
            records = repo / candidate.parent.name
            current = lockchain.load(records).lock
            ok(builder.load_lock(records / lockchain.LOCK_NAME, release=True,
                                 qualification_only=True, repo=repo) == current,
               'nonpublishing origin accepts the active qualified lock')
            for historical in (candidate, records / lockchain.HISTORY_NAME / '0.json'):
                try:
                    builder.load_lock(historical, release=True, qualification_only=True, repo=repo)
                except c.Rejected as exc:
                    ok(str(exc) == 'seed-lock: historical candidate origin is only available before initial control records',
                       'qualified origin rejects historical candidate: ' + historical.name)
                else:
                    raise AssertionError('qualified origin accepted a historical candidate')
        after = tmp / 'after-initial'
        lockchain.initial(after / candidate.parent.name, candidate, 'f'*64)
        shutil.copyfile(candidate, after / candidate.parent.name / candidate.name)
        qualified_origin(after)
        if lockchain.present(candidate.parent):
            # Also cover the actual control bytes in a post-initial checkout.
            qualified_origin(ROOT)
            # The active lock attests S and its historical qualification. New
            # evidence must describe the current build, without rewriting S.
            from native_seed import launcher
            active = lockchain.load(candidate.parent).lock
            commit = c.git(ROOT, 'rev-parse', 'HEAD').decode().strip()
            tc = test_support.compiler_record()
            with patch.object(toolchain, 'prepare', return_value=tc):
                launch, files, _, comp = launcher.snapshot(ROOT, active, {'selection':'default'},
                                                         '/fixture/clang', False)
            ok(comp['schema'] == 2 and comp['seed'] == inputs.seed_identity(active) and
               launch['compilation_sha256'] == inputs.compilation_sha(files, active, tc),
               'historical qualified S launches with the current compilation definition')
            subject = tmp / 'current-subject'
            (subject / 'cold/toolchain').mkdir(parents=True)
            c.atomic_json(subject / 'cold/seed-lock.json', active)
            c.atomic_json(subject / 'cold/toolchain/toolchain.json', tc)
            # verify_subject uses committed sources, whereas launcher includes
            # local edits. Neither treats the old qualification hash as input.
            _, committed = builder.source_files(ROOT, commit)
            current_comp = inputs.compilation(committed, active, tc)
            fresh = {'compilation': current_comp, 'compilation_sha256': c.digest(c.canonical(current_comp)),
                     'qualified_seed_sha256': active['seed']['sha256']}
            c.atomic_json(subject / 'receipt.json', fresh)
            verify = lambda: o.advance().verify_subject(subject, ROOT, commit, active['seed'],
                                                        active['std'], active['runtime'])
            verify()
            ok(True, 'promotion subject reader compares new evidence with its subject, not old S qualification')
            wrong = copy.deepcopy(fresh)
            wrong['compilation']['schema'] = 1
            wrong['compilation_sha256'] = c.digest(c.canonical(wrong['compilation']))
            (subject / 'receipt.json').write_bytes(c.canonical(wrong))
            refuses('old compilation cannot qualify a current promotion subject', verify)
            (subject / 'receipt.json').write_bytes(c.canonical(dict(fresh, qualified_seed_sha256='0'*64)))
            refuses('new qualification cannot name another S', verify)
        controls = tmp / 'saved-control-source'
        lockchain.initial(controls, candidate, 'f'*64)
        saved = tmp / 'retained-inputs'
        saved.mkdir()
        evidence_package.retain_inputs(saved, controls / lockchain.LOCK_NAME)
        lockchain.set_chain(controls, 'native', 'mechanism-control')
        ok(lockchain.load(saved/'subject').lock['sequence'] == 1 and lockchain.load(controls).lock['sequence'] == 2,
           'complete qualification retains the original control snapshot after later transitions')
        directory = tmp / 'qualification'
        sha = qualified(directory)
        reader = lambda: o.advance().qualification_receipt(directory, 'seed-promotion')
        ok(reader()[0] == sha, 'complete run and independent verify')
        for name in ('cold.log', 'verify-cold.independent.log'):
            path = directory / name
            original = path.read_bytes()
            path.write_bytes(b'changed')
            refuses('tampered ' + name, reader)
            path.write_bytes(original)
        for name, mutate in (
            ('wrong lock', lambda v: v['cold/seed-lock.json']['seed'].update(sha256='a'*64)),
            ('wrong ELF', lambda v: v['receipt.json'].update(qualified_seed_sha256='a'*64)),
            ('wrong commit', lambda v: v['request.json'].update(commit='a'*40)),
            ('wrong origin', lambda v: v['request.json'].update(execution=provenance.development('c'*40))),
            ('missing step', lambda v: v['completed.json']['checks'].pop()),
            ('missing verify', lambda v: v['verified.json'].update(checks=[])),
            ('invocation reuse', lambda v: v['invocations.json'].reverse())):
            files = {n: c.read_json(directory / n) for n in ('cold/seed-lock.json', 'receipt.json', 'request.json',
                                                            'completed.json', 'verified.json', 'invocations.json')}
            saved = copy.deepcopy(files)
            mutate(files)
            for n,v in files.items(): (directory/n).write_bytes(c.canonical(v))
            refuses(name, reader)
            for n,v in saved.items(): (directory/n).write_bytes(c.canonical(v))
        # The log control is sensitive to its actual digest rule, not a second refusal.
        original_digest = c.digest
        digest = c.digest((directory / 'cold.log').read_bytes())
        (directory / 'cold.log').write_bytes(b'changed')
        def disabled(value):
            return digest if value == b'changed' else original_digest(value)
        with patch.object(c, 'digest', disabled):
            try:
                refuses('log canary', reader)
            except AssertionError:
                ok(True, 'removed log rule is detected')
            else:
                raise AssertionError('log sensitivity control did not fail')
        (directory / 'cold.log').write_bytes(b'controlled cold')
        # Archive every saved file, reject modified or wrong-receipt transports.
        archive = tmp / 'qualification.tar.gz'
        o.archive(directory, archive)
        ok(o.verify_archive(archive, sha)['kind'] == 'complete-native-qualification', 'complete archive verifies')
        refuses('wrong archive receipt', lambda: o.verify_archive(archive, 'a'*64))
        permanent_archive_controls(tmp, archive, sha)
        # Six independent executions, even though each full CLI itself has two cold roots.
        execution = test_support.hosted_record('c'*40)
        rows = []
        for i, arm in enumerate(o.matrix('pairs')['include']):
            rows.append(dict(arm, schema=1, kind='hosted-qualification-arm', mode='pairs', execution=execution,
                        image={'ImageOS':'ubuntu24','ImageVersion':'20261201.1','RUNNER_NAME':'runner-'+str(i),
                               'RUNNER_OS':'Linux','RUNNER_ARCH':'X64'}, directory='/temporary/arm-'+str(i),
                        receipt_sha256=c.digest(str(i).encode()), cold_sha256=c.digest(('cold'+str(i)).encode()),
                        lock_sha256='1'*64, seed_sha256='2'*64, recipe={'flags':'pinned'},
                        compilation_sha256='3'*64, toolchain_sha256='4'*64, B={'elf_sha256':'5'*64},
                        production_authorized=False))
        jobs = [{'id':i+1, 'runner_id':100+i, 'run_id':int(execution['run_id']),
                 'run_attempt':int(execution['run_attempt']), 'head_sha':execution['commit'],
                 'name':f'qualification / qualify group {row["group"]} root {row["root"]}',
                 'steps':[{'number':1, 'name':'Set up job', 'status':'completed', 'conclusion':'success'},
                          {'number':2, 'name':'full qualification', 'status':'completed', 'conclusion':'success'},
                          {'number':3, 'name':'Complete job', 'status':'completed', 'conclusion':'success'}],
                 'status':'completed','conclusion':'success','runner_name':row['image']['RUNNER_NAME']}
                for i,row in enumerate(rows)]
        def check_pairs(selected, mode, origin, registry=jobs):
            return o.pairs(selected, mode, origin, registry)
        ok(check_pairs(rows,'pairs',execution)['formal_pairs'] == 3, 'three groups require six full qualifications')
        for field, value in (('status', 'in_progress'), ('conclusion', None)):
            stale = copy.deepcopy(jobs); stale[-1]['steps'][1][field] = value
            refuses('pair reader rejects nonterminal step ' + field,
                    lambda: check_pairs(rows, 'pairs', execution, stale))
        for axis in ('image', 'environment', 'both'):
            changed = copy.deepcopy(rows)
            if axis != 'environment': changed[-1]['image']['ImageVersion'] = '20261208.1'
            if axis != 'image': changed[-1]['toolchain_sha256'] = 'f' * 64
            mixed = check_pairs(changed, 'pairs', execution)
            ok(mixed['formal_pairs'] == 3 and mixed['arms'][-1]['image'] == changed[-1]['image'] and
               mixed['arms'][-1]['toolchain_sha256'] == changed[-1]['toolchain_sha256'] and
               mixed['arms'][-1]['job']['steps'] == jobs[-1]['steps'] and
               mixed['identity'] == check_pairs(rows, 'pairs', execution)['identity'],
               'same recipe across ' + axis + ' changes compares with original job evidence')
        changed[-1]['recipe'] = {'flags':'different'}
        refuses('different recipes across images', lambda:check_pairs(changed,'pairs',execution))
        for mutate in ('changed', 'missing', 'duplicate'):
            different_steps = copy.deepcopy(jobs)
            steps = different_steps[-1]['steps']
            if mutate == 'changed': steps[1]['name'] = 'different qualification'
            elif mutate == 'missing': different_steps[-1].pop('steps')
            else: steps.append(copy.deepcopy(steps[-1]))
            refuses('paired actual steps ' + mutate,
                    lambda:check_pairs(rows,'pairs',execution,different_steps))
        refuses('missing pair group', lambda:check_pairs(rows[:-2],'pairs',execution))
        refuses('duplicate pair root', lambda:check_pairs(rows[:-1]+[rows[0]],'pairs',execution))
        for field in ('receipt_sha256','cold_sha256','directory'):
            changed=copy.deepcopy(rows);changed[-1][field]=changed[0][field]
            refuses('reused '+field,lambda:check_pairs(changed,'pairs',execution))
        changed=copy.deepcopy(rows);changed[-1]['image']['RUNNER_NAME']=changed[0]['image']['RUNNER_NAME']
        refuses('runner certificate differs from actual job',lambda:check_pairs(changed,'pairs',execution))
        same_names = copy.deepcopy(jobs)
        same_names[-1]['runner_name'] = same_names[0]['runner_name']
        ok(check_pairs(changed,'pairs',execution,same_names)['formal_pairs'] == 3,
           'duplicate display names do not replace distinct hosted job identities')
        duplicate_job = copy.deepcopy(jobs)
        duplicate_job[-1]['id'] = duplicate_job[0]['id']
        refuses('reused actual job', lambda:check_pairs(rows,'pairs',execution,duplicate_job))
        refuses('missing actual hosted job', lambda:check_pairs(rows,'pairs',execution,jobs[:-1]))
        failed_job = copy.deepcopy(jobs)
        failed_job[-1]['conclusion'] = 'failure'
        refuses('failed actual hosted job', lambda:check_pairs(rows,'pairs',execution,failed_job))
        for field in ('lock_sha256','seed_sha256','recipe','compilation_sha256','B','execution'):
            changed=copy.deepcopy(rows);changed[-1][field]={} if isinstance(changed[-1][field],dict) else 'f'*64
            refuses('paired wrong '+field,lambda:check_pairs(changed,'pairs',execution))
        trial=copy.deepcopy(rows[:2])
        for row in trial:row['mode']='mechanism'
        ok(check_pairs(trial,'mechanism',execution)['formal_pairs']==0,'one-group trial is not formal qualification')
        refuses('trial cannot supply formal pairs',lambda:check_pairs(trial,'pairs',execution))
        installer=nr.installer
        refuses('production rejects rehearsal name',lambda:installer.release_tag('rehearsal-p3-1-1'))
        ok(installer.release_tag('rehearsal-p3-1-1','rehearsal'),'explicit rehearsal tag')
        for path in (None, candidate.parent, tmp/'checkout/records'):
            (tmp/'checkout/.git').mkdir(parents=True,exist_ok=True)
            refuses('rehearsal rejects missing or repository destination',lambda:installer.rehearsal_destination(path))
        link=tmp/'link';link.symlink_to(ROOT)
        refuses('rehearsal rejects symlink destination',lambda:installer.rehearsal_destination(link/'records'))
        ok(installer.rehearsal_destination(tmp/'isolated') == tmp/'isolated','isolated temporary destination')
        with patch.object(installer.tempfile, 'gettempdir', return_value='/native-seed-test-temporary'):
            ok(installer.rehearsal_destination('/native-seed-test-temporary/isolated') ==
               Path('/native-seed-test-temporary/isolated'), 'configured private temporary roots are supported')
        with patch.object(installer.tempfile, 'gettempdir', return_value=str(Path.home())):
            refuses('home cannot be declared a rehearsal temporary root',
                    lambda: installer.rehearsal_destination(Path.home()/'.local'))
        records=tmp/'production-records'
        lockchain.initial(records, ROOT/'scripts/native-seed-candidate-v0.104.0.json', 'f'*64)
        result=subprocess.run([sys.executable,str(ROOT/'scripts/advance-native-seed.py'),'promote','rehearsal-p3-1-1',
                               '--scripts-dir',str(records)],capture_output=True)
        ok(result.returncode != 0 and b'expected a release tag' in result.stderr,
           'production promote refuses rehearsal before transport')
        revoked_records = tmp / 'rehearsal-revoked'
        lockchain.initial(revoked_records, ROOT/'scripts/native-seed-candidate-v0.104.0.json', 'f'*64)
        current = lockchain.load(revoked_records).lock
        lockchain.revoke(revoked_records, current['seed']['sha256'], 'mechanism-control')
        command = [sys.executable, str(ROOT/'scripts/native-seed.py'), 'cold-run', '--env', 'rehearsal',
                   '--repo', str(ROOT), '--lock', str(revoked_records/lockchain.LOCK_NAME),
                   '--receipt', str(tmp/'not-an-input'), '--source', str(ROOT), '--seed', str(tmp/'not-a-seed'),
                   '--seed-tree', str(ROOT), '--toolchain', str(ROOT), '--out', str(tmp/'revoked-cold')]
        result = subprocess.run(command, capture_output=True)
        ok(result.returncode != 0 and b'seed-revoked:' in result.stderr,
           'rehearsal cold entry verifies the complete active revocation chain first')
        # Real CLI rejection occurs before any network request or record mutation.
        for command,target in (('promote','rehearsal-p3-1-1'),('rollback','1'),('revoke','a'*64)):
            result=subprocess.run([sys.executable,str(ROOT/'scripts/advance-native-seed.py'),command,target,
                                   '--env','rehearsal','--scripts-dir',str(candidate.parent)],capture_output=True)
            ok(result.returncode != 0 and b'rehearsal' in result.stderr,'CLI rejects repository write: '+command)
        import json
        origin_commit = 'd'*40
        release = {'tag_name':'rehearsal-p3-1-1','draft':False,'prerelease':True}
        def origin_download(url, **kwargs):
            return json.dumps({'ref':'refs/tags/rehearsal-p3-1-1','object': {'type':'commit','sha':origin_commit}}
                              if '/git/' in url else release).encode()
        with patch.object(installer, 'download', side_effect=origin_download):
            ok(installer.release_origin('rehearsal-p3-1-1','rehearsal',origin_commit)==origin_commit,
               'rehearsal requires actual prerelease origin commit')
            refuses('wrong origin metadata commit', lambda:installer.release_origin('rehearsal-p3-1-1','rehearsal','e'*40))
        release['prerelease']=False
        with patch.object(installer, 'download', return_value=json.dumps(release).encode()):
            refuses('rehearsal refuses a production release',lambda:installer.release_origin('rehearsal-p3-1-1','rehearsal'))
        e.select('rehearsal',tmp/'isolated')
        seed=copy.deepcopy(c.read_lock(ROOT/'scripts/native-seed-candidate-v0.104.0.json')['seed'])
        seed.update(tag='rehearsal-p3-1-1',version='dawnc 0.106.0 (native)')
        lockchain.validate_seed(seed)
        ok(lockchain.version_key(seed['tag']) > lockchain.version_key('v0.104.0'),'rehearsal tag preserves compiler version')
        e.select('prod')
        refuses('rehearsal seed cannot enter production reader',lambda:lockchain.validate_seed(seed))
        workflow=(ROOT/'.github/workflows/native-seed-qualify.yml').read_text()
        ok('native-seed-qualify.py run --lock' in workflow and 'native-seed-qualify.py verify --lock' in workflow,
           'workflow explicitly runs and independently verifies')
        import yaml
        definition = yaml.safe_load(workflow)
        def check_pipefail(definition):
            shell = definition.get('defaults', {}).get('run', {}).get('shell')
            flags = ['--noprofile', '--norc', '-e', '-o', 'pipefail'] if shell == 'bash' else ['-e']
            result = subprocess.run(['bash', *flags, '-c', 'exit 47 | tee /dev/null'], capture_output=True)
            if result.returncode != 47:
                raise ValueError('tee hid a failed qualification')
        check_pipefail(definition)
        ok(True, 'qualification pipelines preserve command failure')
        mutated = copy.deepcopy(definition)
        mutated.pop('defaults', None)
        refuses('removed pipefail is detected', lambda: check_pipefail(mutated))
        ok('apparmor_parser -r "$PROFILE"' in workflow and '--unshare-all' in workflow and
           'tar --exclude=' in workflow, 'hosted sandbox setup and lossless failed evidence')
        ok('fail-fast: false' in workflow and workflow.count('if: always()')>=3 and 'retention-days: 90' in workflow,
           'workflow preserves failures and complete evidence')
    subprocess.run([sys.executable, '-B', str(ROOT/'scripts/native-consumer-fetch-test.py')], check=True)
    subprocess.run([sys.executable, '-B', str(ROOT/'scripts/native-rehearsal-root-test.py')], check=True)
    subprocess.run([sys.executable, '-B', str(ROOT/'scripts/native-fetch-jitter-test.py')], check=True)
    subprocess.run([sys.executable, '-B', str(ROOT/'scripts/native-fetch-ratelimit-test.py')], check=True)
    subprocess.run([sys.executable, '-B', str(ROOT/'scripts/native-fetch-include-test.py')], check=True)
    subprocess.run([sys.executable, '-B', str(ROOT/'scripts/native-rehearsal-consumer-test.py')], check=True)
    print('OK: '+str(passed)+' orchestration controls')


if __name__ == '__main__':
    main()
