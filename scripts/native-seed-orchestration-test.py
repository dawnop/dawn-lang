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

from native_seed import builder, contract as c, environment as e, inputs, lockchain, orchestration as o, provenance, test_support, toolchain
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


def main():
    with tempfile.TemporaryDirectory(prefix='native-orchestration-test-') as tmp:
        tmp = Path(tmp)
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
        candidate = ROOT / 'scripts/native-seed-candidate-v0.104.0.json'
        ok(builder.load_lock(candidate, release=True, qualification_only=True, repo=ROOT)['state'] == 'candidate',
           'nonpublishing release origin accepts the actual candidate at both reads')
        refuses('production still refuses a candidate', lambda: builder.load_lock(candidate, release=True))
        refuses('development cannot request release origin policy',
                lambda: builder.load_lock(candidate, qualification_only=True, repo=ROOT))
        other = tmp / 'wrong-candidate.json'
        value = c.read_lock(candidate)
        value['seed']['sha256'] = 'f'*64
        other.write_bytes(c.canonical(value))
        refuses('nonpublishing origin refuses a substituted candidate',
                lambda: builder.load_lock(other, release=True, qualification_only=True, repo=ROOT))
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
        ok(o.pairs(rows,'pairs',execution)['formal_pairs'] == 3, 'three groups require six full qualifications')
        refuses('missing pair group', lambda:o.pairs(rows[:-2],'pairs',execution))
        refuses('duplicate pair root', lambda:o.pairs(rows[:-1]+[rows[0]],'pairs',execution))
        for field in ('receipt_sha256','cold_sha256','directory'):
            changed=copy.deepcopy(rows);changed[-1][field]=changed[0][field]
            refuses('reused '+field,lambda:o.pairs(changed,'pairs',execution))
        changed=copy.deepcopy(rows);changed[-1]['image']['RUNNER_NAME']=changed[0]['image']['RUNNER_NAME']
        refuses('reused runner',lambda:o.pairs(changed,'pairs',execution))
        for field in ('lock_sha256','seed_sha256','recipe','compilation_sha256','toolchain_sha256','B','execution'):
            changed=copy.deepcopy(rows);changed[-1][field]={} if isinstance(changed[-1][field],dict) else 'f'*64
            refuses('paired wrong '+field,lambda:o.pairs(changed,'pairs',execution))
        trial=copy.deepcopy(rows[:2])
        for row in trial:row['mode']='mechanism'
        ok(o.pairs(trial,'mechanism',execution)['formal_pairs']==0,'one-group trial is not formal qualification')
        refuses('trial cannot supply formal pairs',lambda:o.pairs(trial,'pairs',execution))
        installer=nr.installer
        refuses('production rejects rehearsal name',lambda:installer.release_tag('rehearsal-p3-1-1'))
        ok(installer.release_tag('rehearsal-p3-1-1','rehearsal'),'explicit rehearsal tag')
        for path in (None, ROOT/'scripts', tmp/'checkout/scripts'):
            (tmp/'checkout/.git').mkdir(parents=True,exist_ok=True)
            refuses('rehearsal rejects missing or repository destination',lambda:installer.rehearsal_destination(path))
        link=tmp/'link';link.symlink_to(ROOT)
        refuses('rehearsal rejects symlink destination',lambda:installer.rehearsal_destination(link/'scripts'))
        ok(installer.rehearsal_destination(tmp/'isolated') == tmp/'isolated','isolated temporary destination')
        records=tmp/'production-records'
        lockchain.initial(records, ROOT/'scripts/native-seed-candidate-v0.104.0.json', 'f'*64)
        result=subprocess.run([sys.executable,str(ROOT/'scripts/advance-native-seed.py'),'promote','rehearsal-p3-1-1',
                               '--scripts-dir',str(records)],capture_output=True)
        ok(result.returncode != 0 and b'expected a release tag' in result.stderr,
           'production promote refuses rehearsal before transport')
        # Real CLI rejection occurs before any network request or record mutation.
        for command,target in (('promote','rehearsal-p3-1-1'),('rollback','1'),('revoke','a'*64)):
            result=subprocess.run([sys.executable,str(ROOT/'scripts/advance-native-seed.py'),command,target,
                                   '--env','rehearsal','--scripts-dir',str(ROOT/'scripts')],capture_output=True)
            ok(result.returncode != 0 and b'rehearsal' in result.stderr,'CLI rejects repository write: '+command)
        import json
        origin_commit = 'd'*40
        release = {'tag_name':'rehearsal-p3-1-1','draft':False,'prerelease':True}
        def origin_download(url):
            return json.dumps({'object': {'type':'commit','sha':origin_commit}}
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
    print('OK: '+str(passed)+' orchestration controls')


if __name__ == '__main__':
    main()
