#!/usr/bin/env python3
"""Keep rate-limit recovery and optional API credentials independently bounded."""
from pathlib import Path
import contextlib, importlib.util, io, json, os, subprocess, sys, tempfile
import urllib.error, urllib.request
from unittest.mock import patch
import fetch_transport_core as f

ROOT=Path(__file__).resolve().parents[1]


def main():
    failures=[]
    def check(name,action):
        try:action()
        except Exception as exc:failures.append(name);print('RED '+name+': '+type(exc).__name__)
        else:print('OK '+name)
    payload=b'pinned';pin=f.digest(payload)
    def classification():
        signals=[({'x-ratelimit-remaining':'0'},b'{}'),({'retry-after':'2'},b'{}'),
                 ({},b'{"message":"API rate limit exceeded"}')]
        for headers,body in signals:
            limited=urllib.error.HTTPError('https://api.github.com/test',403,'Forbidden',headers,io.BytesIO(body))
            with patch.object(f.urllib.request,'urlopen',side_effect=[limited,io.BytesIO(payload)]) as get,patch.object(f.time,'sleep') as sleep:
                assert f.bytes_url('https://api.github.com/test',pin)==payload
                assert get.call_count==2 and sleep.call_count==1
        ordinary=urllib.error.HTTPError('https://api.github.com/test',403,'Forbidden',{},io.BytesIO(b'{"message":"denied"}'))
        with patch.object(f.urllib.request,'urlopen',side_effect=ordinary) as get,patch.object(f.time,'sleep') as sleep:
            try:f.bytes_url('https://api.github.com/test',pin)
            except OSError:pass
            else:raise AssertionError('ordinary403 accepted')
            assert get.call_count==1 and not sleep.called
    check('rate-limited403 retries and ordinary403 refuses',classification)
    def reset():
        for hint,delay in [('1120',120),('10000',None)]:
            limited=urllib.error.HTTPError('https://api.github.com/test',403,'Forbidden',
                {'X-RateLimit-Remaining':'0','X-RateLimit-Reset':hint},io.BytesIO(b'{}'))
            with patch.object(f.urllib.request,'urlopen',side_effect=[limited,io.BytesIO(payload)]) as get,patch.object(f.time,'time',return_value=1000),patch.object(f.time,'sleep') as sleep:
                if delay is None:
                    try:f.bytes_url('https://api.github.com/test',pin)
                    except OSError as exc:assert 'budget' in str(exc) and 'rate limit' in str(exc)
                    else:raise AssertionError('distant reset accepted')
                    assert get.call_count==1 and not sleep.called
                else:
                    assert f.bytes_url('https://api.github.com/test',pin)==payload
                    sleep.assert_called_once_with(delay)
    check('reset honored and distant reset bounded',reset)
    def credentials():
        secret='fixture-secret-for-api-scope-only'
        with tempfile.TemporaryDirectory(prefix='fetch-auth-') as tmp:
            log=Path(tmp)/'attempts.jsonl';err=io.StringIO()
            with patch.dict(os.environ,{'GITHUB_TOKEN':secret,'NATIVE_FETCH_LOG':str(log)}),contextlib.redirect_stderr(err):
                for url,authenticated in [('https://api.github.com/repos/test',True),('https://github.com/test',False),
                      ('https://api.github.com.evil.invalid/test',False),('http://api.github.com/test',False),
                      ('https://api.github.com:444/test',False),('https://api.github.com@evil.invalid/test',False)]:
                    with patch.object(f.urllib.request,'urlopen',return_value=io.BytesIO(payload)) as get:
                        assert f.url_bytes(url)==payload
                        request=get.call_args.args[0]
                        auth=request.get_header('Authorization') if isinstance(request,urllib.request.Request) else None
                        assert auth==('Bearer '+secret if authenticated else None)
                        if authenticated:
                            redirected=urllib.request.HTTPRedirectHandler().redirect_request(request,None,302,'Found',{},'https://example.invalid/download')
                            assert redirected.get_header('Authorization') is None
                limited=urllib.error.HTTPError('https://api.github.com/test',403,'Forbidden',{},io.BytesIO(json.dumps(dict(message='rate limit '+secret)).encode()))
                with patch.object(f.urllib.request,'urlopen',side_effect=[limited,io.BytesIO(payload)]),patch.object(f.time,'sleep'):
                    assert f.bytes_url('https://api.github.com/test',pin)==payload
                denied=urllib.error.HTTPError('https://api.github.com/test',403,secret,{},io.BytesIO(secret.encode()))
                with patch.object(f.urllib.request,'urlopen',side_effect=denied) as get,patch.object(f.time,'sleep') as sleep:
                    try:f.bytes_url('https://api.github.com/test',pin)
                    except OSError as exc:assert secret not in str(exc)
                    else:raise AssertionError('authenticated denial accepted')
                    assert get.call_count==1 and not sleep.called
                f.record(dict(name='defensive-redaction',pin=secret))
            assert secret not in err.getvalue() and secret not in log.read_text()
            with patch.dict(os.environ,{'GITHUB_TOKEN':''}),patch.object(f.urllib.request,'urlopen',return_value=io.BytesIO(payload)) as get:
                assert f.url_bytes('https://api.github.com/test')==payload
                assert get.call_args.args[0]=='https://api.github.com/test'
    check('API-only credentials redirect refusal logs and anonymous compatibility',credentials)
    def command_headers():
        response=type('Result',(),dict(returncode=1,stdout=b'HTTP/2.0 403 Forbidden\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: 1001\r\n\r\n{"message":"rate limit"}',stderr=b'HTTP 403'))()
        with patch.object(f.subprocess,'run',return_value=response):
            try:f.command(['gh','api','test'])
            except f.FetchError as exc:
                assert f.transient(exc) and exc.headers['x-ratelimit-reset']=='1001'
            else:raise AssertionError('failed API command accepted')
    check('command adapter retains rate-limit signals',command_headers)
    def standalone():
        import native_installer_bundle
        with tempfile.TemporaryDirectory(prefix='standalone-auth-') as tmp:
            path=Path(tmp)/'installer.py';path.write_text(native_installer_bundle.source(ROOT,'https://github.com/example/project'))
            driver='''import importlib.util,io,os,sys
from unittest.mock import patch
s=importlib.util.spec_from_file_location('installer',sys.argv[1]);m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
secret=os.environ['GITHUB_TOKEN'];payload=b'pinned'
with patch.object(m.transport.urllib.request,'urlopen',return_value=io.BytesIO(payload)) as get:
 assert m.download('https://api.github.com/test',expected=m.hashlib.sha256(payload).hexdigest())==payload
 assert get.call_args.args[0].get_header('Authorization')=='Bearer '+secret
'''
            secret='isolated-installer-secret'
            result=subprocess.run([sys.executable,'-I','-c',driver,str(path)],env=dict(os.environ,GITHUB_TOKEN=secret),capture_output=True)
            assert result.returncode==0 and secret.encode() not in result.stdout+result.stderr
    check('distributed installer optional credentials without checkout',standalone)
    def sandbox():
        import native_rehearsal_root as roots
        import native_rehearsal_consumer as consumer
        with tempfile.TemporaryDirectory(prefix='root-api-token-') as tmp:
            root=Path(tmp)/'root';work=Path(tmp)/'work';root.mkdir();work.mkdir()
            secret='sandbox-secret-never-in-argv'
            with patch.dict(os.environ,{'GITHUB_TOKEN':secret}),patch.object(roots,'assert_no_java'):
                argv=roots.sandbox(root,work,['/usr/bin/true'],network=True)
                assert secret not in json.dumps(argv) and roots.api_token_input()==(secret+'\n').encode()
                probe=argv[argv.index('-c')+1]
                result=subprocess.run([sys.executable,'-c',probe,sys.executable,'-c',
                    'import os;assert os.environ["GITHUB_TOKEN"].startswith("sandbox-")'],
                    input=roots.api_token_input(),env=dict(PATH=tmp,DAWN_REHEARSAL_TOKEN_STDIN='1'),capture_output=True)
                assert result.returncode==0 and secret.encode() not in result.stdout+result.stderr
                (work/'evidence.log').write_text(secret)
                try:consumer.audit_credentials(work)
                except ValueError as exc:assert secret not in str(exc)
                else:raise AssertionError('credential leak accepted')
                (work/'evidence.log').write_text('no credentials')
                consumer.audit_credentials(work)
    check('sandbox stdin bridge and evidence credential leak refusal',sandbox)
    if failures:raise SystemExit(1)
    print('OK rate-limit and API credential controls')

if __name__=='__main__':main()
