#!/usr/bin/env python3
"""Inject transport failures and dependency leaks without external requests."""
import ast
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import urllib.error
from unittest.mock import patch
from native_seed import builder, contract as c, inputs, import_graph, lockchain, test_support

ROOT=Path(__file__).resolve().parents[1]
# Exact files avoid claiming directory-wide coverage for unrelated scripts.
CONSUMERS=(ROOT/'scripts/install-native.py', ROOT/'scripts/advance-native-seed.py',
           ROOT/'scripts/native-seed-chain.py', ROOT/'scripts/native-seed-rehearse.py',
           ROOT/'scripts/native-seed-archive.py', ROOT/'scripts/native_release.py',
           ROOT/'scripts/native_consumer.py', ROOT/'scripts/native_installer_bundle.py')


def direct_network(source):
    tree=ast.parse(source)
    found=[]
    for node in ast.walk(tree):
        if isinstance(node,ast.Import):
            found += [a.name for a in node.names if a.name.startswith(('urllib.request','requests'))]
        elif isinstance(node,ast.ImportFrom) and node.module:
            if node.module.startswith(('urllib.request','requests')) or (node.module=='urllib' and any(a.name=='request' for a in node.names)):
                found.append(node.module)
        elif isinstance(node,ast.Call):
            name=ast.unparse(node.func)
            if name.endswith(('.urlopen','.urlretrieve')) or name.startswith('requests.'):
                found.append(name)
    return found


def main():
    spec=importlib.util.spec_from_file_location('consumer_installer',ROOT/'scripts/install-native.py')
    installer=importlib.util.module_from_spec(spec);spec.loader.exec_module(installer)
    _,files=builder.source_files(ROOT,c.git(ROOT,'rev-parse','HEAD').decode().strip(),live=True)
    failures=[]
    def check(name,fn):
        try:fn()
        except Exception as exc:
            failures.append(name);print('RED '+name+': '+str(exc),flush=True)
        else:print('OK '+name,flush=True)
    def closure():
        errors=import_graph.audit(files,inputs.BUILDER_FILES)
        assert not errors,errors
        for code in ('import urllib.request\n','from native_seed import network_fixture\n',
                     "import subprocess\nsubprocess.run(['curl', 'https://example.invalid'])\n",
                     "__import__('urllib.request')\n", "input('unexpected prompt')\n",
                     "import importlib.util\nimportlib.util.spec_from_file_location('bad', 'scripts/install-native.py')\n"):
            changed=dict(files);key='scripts/native_seed/policy.py'
            mode,raw=changed[key];changed[key]=(mode,raw+b'\n'+code.encode())
            changed['scripts/native_seed/network_fixture.py']=('100644',b'import requests\n')
            assert import_graph.audit(changed,inputs.BUILDER_FILES),'network dependency escaped'
        tc=test_support.compiler_record();lock=lockchain.load((ROOT/'scripts/native-seed-lock.json').parent).lock
        before=inputs.compilation_sha(files,lock,tc);changed=dict(files)
        mode,raw=changed['scripts/install-native.py'];changed['scripts/install-native.py']=(mode,raw+b'\n')
        assert inputs.compilation_sha(changed,lock,tc)==before,'installer still changes compilation'
    check('pure builder graph and installer exclusion',closure)
    def structure():
        for path in CONSUMERS:assert not direct_network(path.read_text()),str(path)
        assert direct_network('import urllib.request\nurllib.request.urlopen("https://example.invalid")')
        assert direct_network('import requests\nrequests.get("https://example.invalid")')
        assert direct_network('from urllib.request import urlopen as fetch\nfetch("https://example.invalid")')
        assert direct_network('import requests as client\nclient.get("https://example.invalid")')
    check('consumer direct network structural guard',structure)
    def transport():
        fetch=installer.transport
        with tempfile.TemporaryDirectory(prefix='consumer-fetch-controls-') as tmp:
            log=Path(tmp)/'attempts.jsonl';payload=b'consumer pinned bytes';sha=c.digest(payload)
            with patch.dict(os.environ,{'NATIVE_FETCH_LOG':str(log)}):
                with patch.object(fetch.urllib.request,'urlopen',side_effect=[urllib.error.URLError('reset'),io.BytesIO(payload)]) as get,patch.object(fetch.time,'sleep') as sleep:
                    assert installer.download('https://example.invalid/input',expected=sha)==payload
                    assert get.call_count==2 and len(sleep.call_args_list)==1 and 0<=sleep.call_args.args[0]<=2
                events=[json.loads(x) for x in log.read_text().splitlines()]
                assert [x['attempt'] for x in events if x['state']=='started']==[1,2]
                log.unlink()
                with patch.object(fetch.urllib.request,'urlopen',side_effect=urllib.error.URLError('offline')) as get,patch.object(fetch.time,'sleep') as sleep:
                    try:installer.download('https://example.invalid/input',expected=sha)
                    except OSError:pass
                    else:raise AssertionError('persistent failure accepted')
                    assert get.call_count==4 and len(sleep.call_args_list)==3 and all(0<=x.args[0]<=limit for x,limit in zip(sleep.call_args_list,[2,4,8]))
                for raw in (b'wrong',):
                    with patch.object(fetch.urllib.request,'urlopen',return_value=io.BytesIO(raw)) as get,patch.object(fetch.time,'sleep') as sleep:
                        try:installer.download('https://example.invalid/input',expected=sha)
                        except ValueError:pass
                        else:raise AssertionError('digest mismatch accepted')
                        assert get.call_count==1 and not sleep.called
                rate=urllib.error.HTTPError('https://example.invalid/input',429,'limited',{'Retry-After':'37'},None)
                with patch.object(fetch.urllib.request,'urlopen',side_effect=[rate,io.BytesIO(payload)]),patch.object(fetch.time,'sleep') as sleep:
                    assert installer.download('https://example.invalid/input',expected=sha)==payload
                    sleep.assert_called_once_with(37)
                bad=json.dumps(dict(tag_name='v9.9.9',draft=False,prerelease=False)).encode()
                with patch.object(fetch.urllib.request,'urlopen',return_value=io.BytesIO(bad)) as get,patch.object(fetch.time,'sleep') as sleep:
                    try:installer.release_origin('v0.107.0','prod','a'*40)
                    except ValueError:pass
                    else:raise AssertionError('wrong protocol accepted')
                    assert get.call_count==1 and not sleep.called
                release=json.dumps(dict(tag_name='v0.107.0',draft=False,prerelease=False)).encode()
                for ref in ({'ref':'refs/tags/v0.0.0','object':{'type':'commit','sha':'a'*40}},
                            {'ref':'refs/tags/v0.107.0','object':{'type':'commit','sha':'b'*40}},
                            {'ref':'refs/tags/v0.107.0','object':{'type':'tree','sha':'a'*40}}):
                    with patch.object(fetch.urllib.request,'urlopen',side_effect=[io.BytesIO(release),io.BytesIO(json.dumps(ref).encode())]) as get,patch.object(fetch.time,'sleep') as sleep:
                        try:installer.release_origin('v0.107.0','prod','a'*40)
                        except ValueError:pass
                        else:raise AssertionError('wrong origin reference accepted')
                        assert get.call_count==2 and not sleep.called
                import native_fetch
                with native_fetch.origin_downloads(installer,'v0.107.0','prod','a'*40):
                    with patch.object(fetch.urllib.request,'urlopen',side_effect=urllib.error.URLError('offline')) as get,patch.object(fetch.time,'sleep'):
                        try:installer.release_origin('v0.107.0','prod','a'*40)
                        except OSError:pass
                        else:raise AssertionError('offline origin accepted')
                        assert get.call_count==4,'nested wrappers multiplied retry bound'
                import native_consumer
                listing=json.dumps(dict(tag_name='v0.107.0',draft=False,prerelease=True,assets=[])).encode()
                with patch.object(fetch.urllib.request,'urlopen',return_value=io.BytesIO(listing)) as get,patch.object(fetch.time,'sleep') as sleep:
                    try:native_consumer.assets('v0.107.0',Path(tmp)/'bad-listing',installer.REPOSITORY,installer,[])
                    except ValueError:pass
                    else:raise AssertionError('asset pin listing changed release mode')
                    assert get.call_count==1 and not sleep.called
    check('consumer retry bound integrity and Retry-After',transport)
    def git_acquisition():
        import native_consumer as consumer
        fetch=consumer.transport
        for persistent,wrong in ((False,False),(True,False),(False,True)):
            calls=[]
            def command(argv,**kwargs):
                if argv[1:]==['remote']:return b'origin\n'
                if argv[1:3]==['remote','get-url']:return b'https://example.invalid/repository\n'
                if argv[1]=='ls-remote':
                    calls.append(argv)
                    if persistent or (len(calls)==1 and not wrong):raise fetch.FetchError('injected connection',True)
                    return (('a'*40)+'\trefs/tags/'+('v0.0.0' if wrong else 'v0.107.0')+'\n').encode()
                raise AssertionError(argv)
            with patch.object(fetch,'command',side_effect=command),patch.object(fetch.time,'sleep') as sleep:
                try:value=consumer.tag_commit(ROOT,'origin','v0.107.0')
                except (OSError,ValueError):assert persistent or wrong
                else:assert not persistent and not wrong and value=='a'*40
                assert len(calls)==(4 if persistent else 1 if wrong else 2)
                if wrong:assert not sleep.called
    check('Git consumer retry and protocol controls',git_acquisition)
    def standalone():
        import native_installer_bundle
        with tempfile.TemporaryDirectory(prefix='consumer-bundle-controls-') as tmp:
            path=Path(tmp)/'installer.py'
            path.write_text(native_installer_bundle.source(ROOT,installer.REPOSITORY))
            # A new interpreter has no repository imports or site configuration.
            driver='''import importlib.util,io,json,os,sys,urllib.error
from unittest.mock import patch
spec=importlib.util.spec_from_file_location('distributed',sys.argv[1]);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
payload=b'pinned';sha=m.hashlib.sha256(payload).hexdigest()
with patch.object(m.transport.urllib.request,'urlopen',side_effect=[urllib.error.URLError('reset'),io.BytesIO(payload)]) as get,patch.object(m.transport.time,'sleep'):
 assert m.download('https://example.invalid/pinned',expected=sha)==payload and get.call_count==2
with patch.object(m.transport.urllib.request,'urlopen',return_value=io.BytesIO(b'wrong')) as get,patch.object(m.transport.time,'sleep') as sleep:
 try:m.download('https://example.invalid/pinned',expected=sha)
 except ValueError:pass
 else:raise AssertionError('bad pin accepted')
 assert get.call_count==1 and not sleep.called
'''
            import subprocess
            result=subprocess.run([sys.executable,'-I','-c',driver,str(path)],cwd=tmp,capture_output=True)
            assert result.returncode==0,result.stderr.decode()
    check('distributed installer shares policy and transport without checkout',standalone)
    if failures:raise SystemExit('Failed consumer controls: '+', '.join(failures))
    print('OK all consumer fetch and closure controls')


if __name__=='__main__':main()
