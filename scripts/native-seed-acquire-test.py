#!/usr/bin/env python3
"""Controls for shared, verified inputs and networkless qualification roots."""
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import urllib.error
import tarfile
from unittest.mock import patch

import native_fetch as fetch


def main():
    failures = []
    def check(name, operation):
        try:
            operation()
            print('PASS ' + name)
        except Exception as exc:
            failures.append(name)
            print('FAIL ' + name + ': ' + str(exc))
    with tempfile.TemporaryDirectory(prefix='native-acquire-test-') as temporary:
        tmp = Path(temporary)
        payload = b'pinned input'
        def retry_after():
            response = urllib.error.HTTPError('https://example.invalid', 429, 'limited', {'Retry-After':' 37 '}, None)
            with patch.object(fetch.urllib.request, 'urlopen', side_effect=[response, io.BytesIO(payload)]), patch.object(fetch.time, 'sleep') as sleep:
                assert fetch.bytes_url('https://example.invalid', fetch.digest(payload)) == payload
                assert sleep.call_args_list == [((37,), {})], sleep.call_args_list
        check('429 honors Retry-After', retry_after)
        def retry_date():
            import datetime
            import email.utils
            deadline = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=45)
            response = urllib.error.HTTPError('https://example.invalid',429,'limited',
                {'Retry-After':email.utils.format_datetime(deadline,usegmt=True)},None)
            with patch.object(fetch.urllib.request,'urlopen',side_effect=[response,io.BytesIO(payload)]), patch.object(fetch.time,'sleep') as sleep:
                fetch.bytes_url('https://example.invalid',fetch.digest(payload))
                assert 43 <= sleep.call_args.args[0] <= 45
        check('429 honors an HTTP-date Retry-After', retry_date)
        def bounded_429():
            response = urllib.error.HTTPError('https://example.invalid', 429, 'limited', {}, None)
            with patch.object(fetch.urllib.request, 'urlopen', side_effect=response) as get, patch.object(fetch.time, 'sleep') as sleep:
                try:
                    fetch.bytes_url('https://example.invalid', fetch.digest(payload))
                    raise AssertionError('persistent 429 accepted')
                except urllib.error.HTTPError:
                    pass
                assert get.call_count == 4
                assert len(sleep.call_args_list)==3 and all(0<=x.args[0]<=limit for x,limit in zip(sleep.call_args_list,[2,4,8]))
            response.headers = {'Retry-After':'901'}
            with patch.object(fetch.urllib.request, 'urlopen', side_effect=response) as get, patch.object(fetch.time, 'sleep') as sleep:
                try:
                    fetch.bytes_url('https://example.invalid', fetch.digest(payload))
                    raise AssertionError('unbounded delay accepted')
                except fetch.FetchError as exc:
                    assert 'rate limit' in str(exc) and 'budget' in str(exc)
                assert get.call_count == 1 and not sleep.called
        check('429 is minute-scale and bounded without retrying early', bounded_429)
        def api_header():
            result = type('Result', (), dict(returncode=1, stdout=b'HTTP/2.0 429 Too Many Requests\r\nRetry-After: 83\r\n\r\n{}', stderr=b'HTTP 429'))()
            with patch.object(fetch.subprocess, 'run', return_value=result):
                try:
                    fetch.command(['gh','api','example'])
                    raise AssertionError('429 accepted')
                except fetch.FetchError as exc:
                    assert exc.headers['Retry-After'] == '83' and exc.code == 429
        check('origin API preserves Retry-After', api_header)
        def module():
            import native_seed_acquire
            return native_seed_acquire
        def package_fallback(scenario):
            row = dict(name='tool', version='1', url='https://archive.ubuntu.com/ubuntu/pool/main/t/tool/tool.deb',
                       snapshot_id='20261201T000000Z', sha256=fetch.digest(payload))
            destination = tmp / (scenario + '.deb')
            log = tmp / (scenario + '.jsonl')
            calls = []
            def transfer(url, timeout):
                calls.append(url)
                if scenario == 'all-failed':
                    raise urllib.error.URLError('injected connection failure')
                if len(calls) == 1:
                    if scenario == 'wrong-bytes':return io.BytesIO(b'wrong')
                    raise urllib.error.HTTPError(url,404,'injected missing source',{},None)
                return io.BytesIO(payload)
            with patch.object(fetch.urllib.request,'urlopen',side_effect=transfer), patch.object(fetch.time,'sleep') as sleep, \
                 patch.dict(os.environ,{'NATIVE_FETCH_LOG':str(log)}):
                if scenario == 'all-failed':
                    try:
                        module().acquire_package(row,destination,mirrors=['https://first.invalid/ubuntu'])
                        raise AssertionError('all sources failed but accepted')
                    except fetch.FetchError:
                        pass
                    assert len(calls) == 12 and not destination.exists(), calls
                    assert len(sleep.call_args_list)==9 and all(0<=x.args[0]<=limit for x,limit in zip(sleep.call_args_list,[2,4,8]*3))
                else:
                    assert module().acquire_package(row,destination,mirrors=['https://first.invalid/ubuntu']) == payload
                    assert destination.read_bytes() == payload and len(calls) == 2
                    assert calls[1].startswith('https://snapshot.ubuntu.com/ubuntu/20261201T000000Z/pool/')
                    assert not sleep.called
            evidence = [json.loads(s) for s in log.read_text().splitlines()]
            selected = [r for r in evidence if r['state']=='source-selected']
            if scenario != 'all-failed':assert len(selected)==1 and selected[0]['source_url']==calls[-1]
            rejected = [r for r in evidence if r['state']=='source-failed']
            assert len(rejected)==(3 if scenario=='all-failed' else 1)
            if scenario=='wrong-bytes':assert rejected[0]['integrity_error'] is True
        check('package first source fails then snapshot succeeds',lambda:package_fallback('first-failed'))
        check('package wrong source bytes rejected before next source',lambda:package_fallback('wrong-bytes'))
        check('package all sources fail within per-source bounds',lambda:package_fallback('all-failed'))
        def mirror_configuration():
            apt = tmp / 'apt'
            (apt / 'sources.list.d').mkdir(parents=True)
            (apt / 'apt-mirrors.txt').write_text('# priorities\nhttp://azure.invalid/ubuntu priority:1\nhttps://second.invalid/ubuntu\n')
            (apt / 'sources.list.d/ubuntu.sources').write_text(
                'Types: deb\nURIs: mirror+file:' + str(apt / 'apt-mirrors.txt') +
                '\nSuites: noble noble-updates\n\nTypes: deb\nURIs: https://disabled.invalid/ubuntu\nSuites: noble\nEnabled: no\n')
            (apt / 'sources.list.d/other.list').write_text('deb https://other.invalid/ubuntu jammy main\ndeb https://third.invalid/ubuntu/24.04/prod noble main\n')
            assert module().runner_mirrors(apt) == ['http://azure.invalid/ubuntu','https://second.invalid/ubuntu']
        check('runner Ubuntu mirror configuration preserves order',mirror_configuration)
        def poisoned(kind):
            directory = tmp / kind
            directory.mkdir()
            (directory / 'item').write_bytes(b'wrong')
            expected = [{'path':'item', 'sha256':fetch.digest(payload), 'size':len(payload)}]
            try:
                module().verify_inventory(directory, expected)
            except fetch.IntegrityError:
                return
            raise AssertionError('tampered bytes accepted')
        check('artifact digest mismatch fails', lambda:poisoned('artifact'))
        check('cache digest mismatch fails', lambda:poisoned('cache'))
        def cache_pin():
            # Even rewriting a cache's own inventory cannot authorize another
            # archive: the expected SDK pin comes from the checkout.
            directory = tmp / 'pin-cache'
            (directory / 'jdk-downloads').mkdir(parents=True)
            spec = dict(subject={'seed':{'commit':'a'*40}}, bootstrap={'seed-release.txt':'v0.1.0'},
                downloads=dict(jdks=[{'url':'https://example.invalid/jdk','sha256':fetch.digest(payload)}], isolation_packages=[], artifacts=[]))
            (directory / 'pins.json').write_text(json.dumps(spec))
            (directory / 'source.bundle').write_bytes(b'placeholder')
            from native_seed import contract as c
            (directory / c.ASSET).write_bytes(b'placeholder')
            (directory / 'cache/seeds/v0.1.0').mkdir(parents=True)
            (directory / 'cache/seeds/v0.1.0/seed.jar').write_bytes(b'placeholder')
            (directory / 'cache/seeds/std-v0.1.0').mkdir()
            (directory / 'jdk-downloads' / (fetch.digest(payload)+'.tar.gz')).write_bytes(b'wrong')
            with patch.object(module(), 'specification', return_value=spec), patch.object(fetch.urllib.request, 'urlopen') as network:
                try:
                    module().verify_cache(directory, 'mechanism')
                    raise AssertionError('cache pin mismatch accepted')
                except fetch.IntegrityError:
                    pass
                assert not network.called
        check('cache metadata cannot replace repository pins', cache_pin)
        def artifact_pin():
            source = tmp / 'artifact-source'
            source.mkdir()
            (source / 'item').write_bytes(b'wrong')
            (source / 'manifest.json').write_text(json.dumps([{'path':'item','size':len(payload),'sha256':fetch.digest(payload)}]))
            archive = tmp / 'inputs.tar.gz'
            with tarfile.open(archive,'w:gz') as bundle:
                for path in source.iterdir():bundle.add(path,arcname=path.name)
            try:
                module().unpack(archive, fetch.digest(archive.read_bytes()), tmp / 'unpacked', 'mechanism')
                raise AssertionError('artifact member mismatch accepted')
            except fetch.IntegrityError:
                pass
        check('artifact verifies every member after outer digest', artifact_pin)
        def offline():
            # The hosted entry proves real namespace separation and denied
            # routing before every command. Push fixtures exercise that same
            # guard without requiring sandbox executables in a gate prefix.
            with patch.dict(os.environ,{'NATIVE_PARENT_NETNS':'parent'}), \
                 patch.object(module().os,'readlink',return_value='child') as namespace, \
                 patch.object(Path,'read_text',return_value='CapBnd:\t0000000000000000\n') as status, \
                 patch.object(module().socket,'socket') as socket:
                connection = socket.return_value.__enter__.return_value
                connection.connect_ex.return_value = 101
                module().network_check()
                def rejects(label):
                    try:module().network_check()
                    except fetch.IntegrityError:return
                    raise AssertionError(label + ' accepted')
                connection.connect_ex.return_value = 0
                rejects('successful external connection')
                connection.connect_ex.return_value = 101
                namespace.return_value = 'parent'
                rejects('unchanged namespace')
                namespace.return_value = 'child'
                status.return_value = 'CapBnd:\t0000000000000001\n'
                rejects('retained capabilities')
        check('root guard rejects allowed network, shared namespace and capabilities', offline)
        def hosted_namespace():
            with patch.dict(os.environ,{'GITHUB_ACTIONS':'true','RUNNER_ENVIRONMENT':'github-hosted'}):
                argv = module().offline_command(['/bin/true'],hosted=True)
                assert argv[:7] == ['sudo','-n','-E','unshare','--net','--','setpriv']
                assert '--bounding-set=-all' in argv and '--unshare-user' not in argv
                assert '--reuid='+str(os.getuid()) in argv and argv[-1]=='/bin/true'
        check('hosted outer isolation leaves the cold user namespace independent',hosted_namespace)
        def dispatch_contract():
            import yaml
            definition = yaml.safe_load((Path(__file__).resolve().parents[1] / '.github/workflows/native-seed-qualify.yml').read_text())
            jobs = definition['jobs']
            assert all('${{ runner.' not in str(job.get('env',{})) for job in jobs.values())
            assert 'acquire' in jobs and 'acquire' in jobs['qualify']['needs']
            steps = jobs['acquire']['steps']
            assert sum(s.get('uses') == 'actions/cache/restore@v4' for s in steps) == 1
            assert sum(s.get('uses') == 'actions/cache/save@v4' for s in steps) == 1
            assert not any('restore-keys' in s.get('with',{}) for s in steps)
            for step in jobs['qualify']['steps']:
                if step.get('name') in ('materialize pinned JVM and source inputs offline',
                        'prepare actual seed pair and toolchain', 'run full qualification',
                        'independently verify full qualification', 'register the independently verified arm'):
                    assert step['run'].lstrip().startswith('python3 -B scripts/native-seed-acquire.py offline --hosted --')
        check('every qualification root uses shared inputs and offline execution', dispatch_contract)
    if failures:
        raise AssertionError(', '.join(failures))
    print('OK: shared acquisition controls')


if __name__ == '__main__':
    main()
