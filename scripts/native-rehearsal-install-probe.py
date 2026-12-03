#!/usr/bin/env python3
"""Observe the original installer and native hello inside a Java-free root."""
import hashlib,json,os,pathlib,runpy,shutil,subprocess,sys,time,urllib.parse

def main():
    work=pathlib.Path('/work'); tag=sys.argv[1]
    os.environ['NATIVE_FETCH_LOG']=str(work/'fetch-attempts.jsonl')
    info=json.loads((work/'dawn-toolchain.json').read_text())
    assert info['release']['tag']==tag
    assert not any(pathlib.Path('/usr').rglob('java'))
    assert not pathlib.Path('/usr/lib/jvm').exists()
    def audit(event,args):
     if event=='urllib.Request':
      url,data,headers,method=args; parts=urllib.parse.urlsplit(url)
      for key,value in headers.items():
       if key.lower() in ('authorization','proxy-authorization'):
        assert key.lower()=='authorization' and parts.scheme=='https' and parts.hostname=='api.github.com' and parts.port in (None,443)
        assert value=='Bearer '+os.environ['GITHUB_TOKEN']
      with (work/'download-requests.jsonl').open('a') as out:
       out.write(json.dumps(dict(time=time.time(),url=urllib.parse.urlunsplit(parts._replace(query='',fragment='')),url_sha256=hashlib.sha256(url.encode()).hexdigest(),method=method))+'\n')
    sys.addaudithook(audit)
    sys.argv=['/work/install-native.py','--env','rehearsal','--tag',tag,'--prefix','/work/install']
    try:runpy.run_path('/work/install-native.py',run_name='__main__')
    except SystemExit as exc:assert exc.code in (None,0)
    os.environ.pop('GITHUB_TOKEN',None)
    installed_at=time.time()
    assert shutil.which('cc') == '/usr/bin/cc'
    exe=pathlib.Path('/work/install/bin/dawn')
    assert hashlib.sha256(exe.read_bytes()).hexdigest()==info['native']['sha256']
    rows=[]
    def call(name,argv,cwd=None):
     r=subprocess.run(argv,cwd=cwd,capture_output=True,timeout=120)
     (work/(name+'.stdout')).write_bytes(r.stdout);(work/(name+'.stderr')).write_bytes(r.stderr)
     assert r.returncode==0 and not r.stderr, (name,r.returncode,r.stderr)
     rows.append(dict(name=name,argv=argv,exit_code=r.returncode,stdout_sha256=hashlib.sha256(r.stdout).hexdigest()))
     return r.stdout
    v=call('version',[str(exe),'--version'])
    assert v==f'dawnc {info["release"]["version"]} (native) {info["native"]["build_id"][:15]}\n'.encode()
    listing=call('build-id',[str(exe),'version','-m',str(exe)])
    assert ('\tbuild\t'+info['native']['build_id']+'\n').encode() in listing
    hello=pathlib.Path('/tmp/hello');hello.mkdir()
    (hello/'hello.dawn').write_text('pub fn main() -> Unit !io = {\n  println("P3 native install")\n}\n')
    assert call('hello',[str(exe),'run','hello.dawn'],str(hello))==b'P3 native install\n'
    shutil.copytree('/work/install',work/'preserved-installation')
    shutil.copytree(hello,work/'hello')
    (work/'install-result.json').write_text(json.dumps(dict(install_completed_at=installed_at,tag=tag,version=info['release']['version'],commit=info['release']['commit'],native_sha256=info['native']['sha256'],build_id=info['native']['build_id'],checks=rows),indent=2)+'\n')

if __name__=='__main__':
    if sys.argv[1:]==['--help']:print(__doc__)
    else:main()
