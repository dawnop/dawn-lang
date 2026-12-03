"""Run real consumers on fresh hosted runners without authorizing production.

Only temporary controls cross runner boundaries. Qualification archives are
fully verified before their small admission subset is distributed. The
successor records whole terminal jobs, and cleanup owns only this run's tag.
"""
from pathlib import Path
import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time

import native_fetch as fetch
import native_consumer
import native_installer_bundle
import native_release as nr
import native_rehearsal_root as roots
from native_seed.stat_cache import replace_json
from native_seed import builder, contract as c, environment, inputs, lockchain, orchestration as o, provenance, registry, toolchain

ROOT=Path(__file__).resolve().parents[1]
EXERCISES=('promotion','rollback','revocation','install','upgrade')
CONDITION="github.event_name == 'workflow_dispatch' && inputs.operation == 'rehearsal'"
CONTROL=('native-seed-lock.json','native-seed-history','native-seed-revoked.txt')


def route():
    spec=importlib.util.spec_from_file_location('rehearsal_dispatch_identity',ROOT/'scripts/native-rehearsal.py')
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module.identity()


def check_workflow(workflow):
    jobs=workflow['jobs'];previous='rehearsal-inputs'
    for phase in EXERCISES:
        job=jobs['rehearsal-'+phase]
        c.require('runner.' not in json.dumps(job.get('env',{})), 'rehearsal-layout','runner context is available only after a job starts')
        c.require(job['if']==CONDITION and job['runs-on']=='ubuntu-24.04' and previous in job['needs'],
                  'rehearsal-layout','consumers require independent sequential hosted jobs')
        c.require(job.get('permissions')=={'contents':'read','actions':'read'},
                  'rehearsal-layout','consumer token must have only read permissions')
        step=next(s for s in job['steps'] if s.get('name')=='exercise the real '+phase+' protocol once')
        c.require(step.get('env',{}).get('GITHUB_TOKEN')=='${{ secrets.GITHUB_TOKEN }}',
                  'rehearsal-layout','consumer API requests require the read-only job token')
        archive=next(s for s in job['steps'] if s.get('id')=='archive')
        c.require('consumer.py audit --work' in archive.get('run','') and archive.get('if')=='always()' and
                  archive.get('env',{}).get('GITHUB_TOKEN')=='${{ secrets.GITHUB_TOKEN }}',
                  'rehearsal-layout','evidence must be checked without storing credentials')
        upload=next(s for s in job['steps'] if s.get('name')=='retain complete consumer evidence including failures')
        c.require(upload.get('if')=="always() && steps.archive.outcome == 'success'",
                  'rehearsal-layout','unsafe evidence cannot be uploaded')
        c.require(not any('consumer.py collect' in s.get('run','') for s in job['steps']),
                  'rehearsal-layout','a consumer cannot collect its own terminal registry')
        previous='rehearsal-'+phase
    targets={'rehearsal-'+p for p in EXERCISES}
    collector=jobs['rehearsal-collect'];cleanup=jobs['rehearsal-cleanup']
    c.require(collector['if']=='always() && '+CONDITION and targets<=set(collector['needs']),
              'rehearsal-layout','collector must follow every described job')
    c.require(cleanup['if']=='always() && '+CONDITION and targets|{'rehearsal-collect','rehearsal'}<=set(cleanup['needs']),
              'rehearsal-layout','owned cleanup must always follow every consumer and collector')
    c.require(jobs['rehearsal-inputs']['if']==CONDITION,'rehearsal-layout','production cannot acquire rehearsal inputs')


def inventory(directory):
    return {p.relative_to(directory).as_posix():c.digest(c.regular_bytes(p))
            for p in sorted(directory.rglob('*')) if p.is_file()}


def copy_controls(source,destination):
    destination.mkdir()
    for name in CONTROL:
        p=Path(source)/name
        if p.is_dir():shutil.copytree(p,destination/name)
        elif p.exists():shutil.copyfile(p,destination/name)
    return destination


def initial_controls(destination):
    destination.mkdir()
    shutil.copyfile(ROOT/'scripts/native-seed-lock.json',destination/'native-seed-lock.json')
    shutil.copytree(ROOT/'scripts/native-seed-history',destination/'native-seed-history')
    revoked=ROOT/'scripts/native-seed-revoked.txt'
    if revoked.exists():shutil.copyfile(revoked,destination/'native-seed-revoked.txt')
    return destination


def command(work,name,argv,*,refusal=None,env=None,input_bytes=None):
    started=time.monotonic();rows=c.read_json(work/'calls.json') if (work/'calls.json').exists() else []
    c.require(name not in [r['name'] for r in rows],'rehearsal-repeat','a protocol step cannot be repeated')
    row=dict(name=name,argv=list(map(str,argv)),state='started');rows.append(row);replace_json(work/'calls.json',rows)
    result=subprocess.run(row['argv'],capture_output=True,env=env,input=input_bytes,timeout=2400)
    for stream in ('stdout','stderr'):(work/(name+'.'+stream)).write_bytes(getattr(result,stream))
    row.update(state='completed',exit_code=result.returncode,wall_seconds=time.monotonic()-started,
               stdout_sha256=c.digest(result.stdout),stderr_sha256=c.digest(result.stderr));replace_json(work/'calls.json',rows)
    c.require(result.returncode!=0 and refusal.encode() in result.stderr if refusal else result.returncode==0,
              'rehearsal-command',name+' failed; see retained stdout/stderr')
    return result


def advance(work,name,verb,target,state,*extra,refusal=None):
    return command(work,name,[sys.executable,'-B',ROOT/'scripts/advance-native-seed.py',verb,target,
                    '--env','rehearsal','--scripts-dir',state,*extra],refusal=refusal)


def qualification_execution(info,request,run):
    execution=request['execution']
    c.require(request['commit']==info['head_sha']==execution['commit'] and
              execution['run_id']==run and execution['run_attempt']==str(info['run_attempt']),
              'rehearsal-input','qualification execution differs from the selected original run')


def acquire_inputs(work,run):
    tag,execution=route();c.require(run.isdigit(),'rehearsal-input','qualification run required')
    prefix='repos/'+execution['repository']+'/actions/runs/'+run
    info=fetch.api(prefix,lambda v:c.require(v['status']=='completed' and v['conclusion']=='success' and
                   v['path'] in ('.github/workflows/native-seed-qualify.yml','.github/workflows/release.yml'),
                   'rehearsal-input','qualification run must have succeeded'),pin=dict(run=run))
    artifacts=fetch.api(prefix+'/artifacts?per_page=100',lambda v:c.require(v['total_count']==len(v['artifacts']),
                       'rehearsal-input','artifact enumeration incomplete'),pin=run)
    selected=[r for r in artifacts['artifacts'] if re.fullmatch('native-seed-qualification-[0-9a-f]{64}',r['name'])]
    c.require(len(selected)==1,'rehearsal-input','exactly one complete qualification required')
    row=selected[0];receipt=row['name'].removeprefix('native-seed-qualification-')
    download=work/'download';fetch.artifact(run,row['name'],download,info['head_sha'])
    archive=download/(row['name']+'.tar.gz');manifest=o.verify_archive(archive,receipt)
    target=work/'inputs';target.mkdir();q=target/'qualification';q.mkdir()
    wanted={'cold/seed-lock.json','cold/toolchain/toolchain.json','cold/receipt.json'}
    with tarfile.open(archive,'r|gz') as package:
        for member in package:
            name=member.name.removeprefix('qualification/')
            if member.isfile() and ('/' not in name or name in wanted):
                p=q/name;p.parent.mkdir(parents=True,exist_ok=True)
                with package.extractfile(member) as source,p.open('xb') as output:shutil.copyfileobj(source,output)
    actual,commit=o.advance().qualification_receipt(q,'seed-promotion');c.require(actual==receipt,'rehearsal-input','receipt differs')
    qualification_execution(info,c.read_json(q/'request.json'),run)
    active=lockchain.load((ROOT/'scripts/native-seed-lock.json').parent);fetch.seed(active.lock,target/'active-seed')
    metadata=dict(qualification_run=run,qualification_source=commit,qualification_run_attempt=info['run_attempt'],qualification_artifact_id=row['id'],receipt=receipt,
                  provider_zip_sha256=row['digest'],complete_manifest_sha256=c.digest(c.canonical(manifest)),
                  active_lock_sha256=c.digest(active.raw),execution=execution,inventory=inventory(target))
    c.atomic_json(target/'consumer-inputs.json',metadata);shutil.rmtree(download)


def verify_inputs(directory):
    meta=c.read_json(directory/'consumer-inputs.json');actual=inventory(directory);actual.pop('consumer-inputs.json')
    c.require(actual==meta['inventory'],'rehearsal-input','distributed input bytes differ')
    receipt,_=o.advance().qualification_receipt(directory/'qualification','seed-promotion')
    c.require(receipt==meta['receipt'] and c.digest(lockchain.load((ROOT/'scripts/native-seed-lock.json').parent).raw)==meta['active_lock_sha256'],
              'rehearsal-input','qualification or active lock differs')
    return meta


def assets(work,tag,commit):
    destination=work/'assets'
    native_consumer.assets(tag,destination,'https://github.com/'+fetch.coordinate()+'/releases/download',nr.installer,nr.UPLOAD_ORDER)
    info=nr.aggregate(destination,tag,ROOT/'scripts/native-seed-lock.json')
    c.require(info['release']['commit']==commit and (destination/'install-native.py').read_text()==native_installer_bundle.source(ROOT,nr.installer.REPOSITORY),
              'rehearsal-origin','source or original standalone installer differs')
    nr.installer.release_origin(tag,'rehearsal',commit)
    c.atomic_json(work/'downloaded-assets.json',dict(tag=tag,commit=commit,inventory=inventory(destination),metadata=info))
    return info


def cold(work,state,seed,expected):
    tc=work/'toolchain';toolchain.prepare('/usr/lib/llvm-18/bin/clang',tc)
    subject=builder.load_lock(state/'native-seed-lock.json');builder.prepare_pair(ROOT,subject,work/'seed-tree')
    entry=[sys.executable,'-B',ROOT/'scripts/native-seed.py'];commit=c.git(ROOT,'rev-parse','HEAD').decode().strip()
    command(work,'capture',[*entry,'capture','--env','rehearsal','--repo',ROOT,'--commit',commit,'--lock',state/'native-seed-lock.json','--out',work/'captured'])
    command(work,'cold-run',[*entry,'cold-run','--env','rehearsal','--repo',ROOT,'--lock',state/'native-seed-lock.json','--receipt',work/'captured/inputs.json','--source',work/'captured/source','--seed-tree',work/'seed-tree','--seed',seed,'--toolchain',tc,'--out',work/'cold'])
    command(work,'verify-cold',[*entry,'verify-cold','--env','rehearsal','--repo',ROOT,'--out',work/'cold'])
    receipt=c.read_json(work/'cold/receipt.json')
    for root in receipt['roots'].values():c.require(root['stages']['B']==root['stages']['C']==expected,
                                                  'rehearsal-cold','qualified fixed-point identity differs')
    return c.digest(c.canonical(receipt))


def launcher_refusal(work,state):
    argv=['/usr/bin/bwrap','--unshare-all','--die-with-parent','--new-session','--cap-drop','ALL','--clearenv',
          '--ro-bind','/','/','--ro-bind',str(ROOT),'/mnt','--tmpfs','/mnt/scripts',
          '--ro-bind',str(ROOT/'scripts/native_seed'),'/mnt/scripts/native_seed']
    for source in (ROOT/'scripts/native-seed-chain.py',ROOT/'scripts/fetch_transport_core.py',ROOT/'scripts/repo_env.py',ROOT/'scripts/repo.env',ROOT/'scripts/seedjar.sh'):
        argv+=['--ro-bind',str(source),'/mnt/scripts/'+source.name]
    for name in CONTROL:
        if (state/name).exists():argv+=['--ro-bind',str(state/name),'/mnt/scripts/'+name]
    argv+=['--proc','/proc','--dev','/dev','--setenv','PATH','/usr/bin:/bin','--setenv','HOME','/tmp','--setenv','LANG','C.UTF-8','--setenv','DAWN_SEED_CHAIN','jar','--chdir','/mnt','/mnt/bin/dawn','--version']
    command(work,'revoked-source-launcher',argv,refusal='seed-revoked')


def exercise(phase,work,source):
    tag,execution=route();started=time.monotonic();environment.select('rehearsal',work)
    meta=verify_inputs(source);before=inventory(ROOT/'scripts/native-seed-history');lock_before=c.digest((ROOT/'scripts/native-seed-lock.json').read_bytes())
    info=assets(work,tag,execution['commit']);q=source/'qualification';payload=work/'assets'/c.ASSET;payload.chmod(0o755)
    c.require(info['native']['sha256']==c.read_json(q/'receipt.json')['qualified_seed_sha256'],
              'rehearsal-subject','actual B differs from its qualification')
    expected=c.read_json(q/'cold/receipt.json')['roots']['root-1']['stages']['B']
    result={}
    if phase=='promotion':
        state=initial_controls(work/'state');initial=lockchain.load(state)
        advance(work,'promote','promote',tag,state,'--qualification',q,'--assets',work/'assets')
        promoted=lockchain.load(state);c.require(promoted.lock['sequence']==initial.lock['sequence']+1 and promoted.lock['seed']['sha256']==info['native']['sha256'],
                                               'rehearsal-promotion','promoted state differs')
        result['cold_receipt_sha256']=cold(work,state,payload,expected)
    elif phase=='rollback':
        state=copy_controls(work/'previous',work/'state');promoted=lockchain.load(state)
        c.require(promoted.lock['seed']['tag']==tag,'rehearsal-rollback','preceding promotion differs')
        advance(work,'rollback','rollback','1',state,'--reason','hosted-rehearsal-rollback')
        rolled=lockchain.load(state);active=lockchain.load((ROOT/'scripts/native-seed-lock.json').parent)
        c.require(rolled.lock['seed']==active.lock['seed'] and rolled.lock['sequence']==promoted.lock['sequence']+1,
                  'rehearsal-rollback','restored identity differs')
        seed=work/'active-seed';shutil.copyfile(source/'active-seed',seed);seed.chmod(0o755)
        result['cold_receipt_sha256']=cold(work,state,seed,expected)
    elif phase=='revocation':
        state=initial_controls(work/'state');advance(work,'revoke-B','revoke',info['native']['sha256'],state,'--reason','hosted-rehearsal-revoke')
        original=inventory(state);advance(work,'refuse-promotion','promote',tag,state,'--qualification',q,'--assets',work/'assets',refusal='seed-revoked')
        c.require(inventory(state)==original,'rehearsal-revoke','refused promotion changed controls')
        rolled=copy_controls(work/'previous',work/'rollback-state');advance(work,'revoke-B-rollback','revoke',info['native']['sha256'],rolled,'--reason','hosted-rehearsal-revoke')
        original=inventory(rolled);advance(work,'refuse-rollback','rollback','2',rolled,'--reason','hosted-rehearsal-refusal',refusal='seed-revoked')
        c.require(inventory(rolled)==original,'rehearsal-revoke','refused rollback changed controls')
        current=initial_controls(work/'revoked-current');seed=lockchain.load(current).lock['seed']['sha256']
        advance(work,'revoke-current','revoke',seed,current,'--reason','hosted-rehearsal-current');launcher_refusal(work,current)
        result.update(promotion_refused=True,rollback_refused=True,launcher_refused=True)
    else:
        root=work.parent/'rehearsal-root';roots.prepare(root,work.parent/'root-cache',profile='hello' if phase=='install' else 'install')
        if phase=='install':
            for name in ('install-native.py','dawn-toolchain.json'):shutil.copyfile(work/'assets'/name,work/name)
            shutil.copyfile(ROOT/'scripts/native-rehearsal-install-probe.py',work/'driver.py')
            argv=['/usr/bin/strace','-f','-ttt','-s','4096','-e','trace=execve,execveat,network','-o',str(work/'syscalls.log'),*roots.sandbox(root,work,['/usr/bin/python3','-B','/work/driver.py',tag],network=True)]
            command(work,'no-java-install',argv,input_bytes=roots.api_token_input())
            trace=(work/'syscalls.log').read_text();actual=c.read_json(work/'install-result.json')
            c.require(not any(Path(p).name in ('java','javac','jar') for p in re.findall(r'execve\("([^"\n]+)"',trace)), 'rehearsal-java','Java executed')
            after=[line for line in trace.splitlines() if re.search(r'(?:connect|sendto|sendmsg)\(',line) and 'AF_INET' in line and
                   (lambda m:bool(m) and float(m[1])>actual['install_completed_at'])(re.search(r'\b([0-9]{10}\.[0-9]+)\s',line))]
            c.require(not after,'rehearsal-network','external network after native installation')
            c.require(actual['native_sha256']==info['native']['sha256'] and actual['commit']==execution['commit'],
                      'rehearsal-install','installed identity differs');result.update(actual)
        else:
            spec=importlib.util.spec_from_file_location('real_jar_upgrade',ROOT/'scripts/native-seed-rehearse.py');module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
            result=module.upgrade_controls(tag,work/'assets',work/'installed-old',root=root)
        result.update(root= c.read_json(root/'rehearsal-root.json'),java_absent=True)
    c.require(lock_before==c.digest((ROOT/'scripts/native-seed-lock.json').read_bytes()) and before==inventory(ROOT/'scripts/native-seed-history'),
              'rehearsal-write','repository controls changed')
    verdict=dict(schema=1,kind='hosted-native-consumer-rehearsal',phase=phase,passed=True,execution=execution,image=o.runner(),
                 runner_boot_sha256=c.digest(Path('/proc/sys/kernel/random/boot_id').read_bytes()),tag=tag,
                 qualification_receipt=meta['receipt'],B=info['native']['sha256'],wall_seconds=time.monotonic()-started,
                 production_authorized=False,result=result)
    c.atomic_json(work/'result.json',verdict)


def fetch_jobs(execution):
    value=fetch.api(f'repos/{execution["repository"]}/actions/runs/{execution["run_id"]}/jobs?filter=latest&per_page=100',
        lambda v:c.require(v['total_count']==len(v['jobs']) and all(j['head_sha']==execution['commit'] and j['run_attempt']==int(execution['run_attempt']) for j in v['jobs']),
                           'rehearsal-registry','job source or enumeration differs'),pin=execution)
    return value['jobs']


def selected_jobs(jobs):
    selected=[]
    for phase in EXERCISES:
        matches=[j for j in jobs if j['name']=='rehearsal consumer '+phase]
        c.require(len(matches)==1,'rehearsal-registry','missing or duplicate consumer');registry.require_terminal(matches[0]);selected.extend(matches)
    return selected


def verify_set(value,jobs):
    actual=selected_jobs(jobs)
    c.require(c.canonical(value['jobs'])==c.canonical(actual),'rehearsal-registry','canonical terminal registry differs')
    c.require(all(j['conclusion']=='success' for j in actual),'rehearsal-registry','consumer failed')


def collect(work):
    tag,execution=route();names=['rehearsal consumer '+p for p in EXERCISES]
    jobs=registry.wait_for_jobs(names,lambda:fetch_jobs(execution),work/'terminal-polls.jsonl')
    rows=[]
    for phase in EXERCISES:
        target=work/phase;fetch.artifact(execution['run_id'],'rehearsal-result-'+phase,target,execution['commit'],expected_names=['result.json'])
        row=c.read_json(target/'result.json');c.require(row['execution']==execution and row['passed'] and row['phase']==phase and row['tag']==tag,
                      'rehearsal-registry','consumer result belongs elsewhere');rows.append(row)
    c.require(len({r['runner_boot_sha256'] for r in rows})==5 and len({r['B'] for r in rows})==1,
              'rehearsal-registry','runners are not independent or B differs')
    value=dict(schema=1,kind='hosted-native-consumer-set',execution=execution,tag=tag,jobs=selected_jobs(jobs),results=rows,production_authorized=False)
    verify_set(value,jobs);c.atomic_json(work/'consumer-set.json',value)


def cleanup(work):
    tag,execution=route();record=dict(tag=tag,execution=execution,commands=[])
    def save():replace_json(work/'cleanup.json',record)
    try:
        # A failed collector must not suppress cleanup. A successful set is
        # replayed with complete raw job objects before releasing the origin.
        sets=work/'set'
        record['collector_status']=os.environ.get('REHEARSAL_COLLECT_RESULT')
        if record['collector_status']=='success':
            fetch.artifact(execution['run_id'],'rehearsal-consumer-set',sets,execution['commit'])
            verify_set(c.read_json(sets/'consumer-set.json'),fetch_jobs(execution));record['canonical_replay']=True
    finally:
        try:
            release=fetch.release_info(tag);c.require(release['prerelease'] and not release['draft'],'rehearsal-cleanup','not an owned prerelease')
            exists=True
        except fetch.NotFound:exists=False
        try:
            ref=fetch.api(f'repos/{execution["repository"]}/git/ref/tags/{tag}',
                          lambda r:c.require(r['ref']=='refs/tags/'+tag and r['object']=={'type':'commit','sha':execution['commit'],'url':r['object']['url']},
                                             'rehearsal-cleanup','tag ownership differs'),pin=execution['commit']);tag_exists=True
        except fetch.NotFound:tag_exists=False
        for name,argv,needed in [('release',['gh','release','delete',tag,'--yes'],exists),('tag',['git','push','origin',':refs/tags/'+tag],tag_exists)]:
            if needed:
                command(work,'delete-'+name,argv);record['commands'].append(argv);save()
        try:fetch.release_info(tag)
        except fetch.NotFound:record['release_absent']=True
        else:raise c.Rejected('rehearsal-cleanup: release remains')
        fetch.acquire('rehearsal-tag-absence:'+tag,lambda:fetch.command(['git','ls-remote','origin','refs/tags/'+tag,'refs/tags/'+tag+'^{}']),
                      lambda raw:c.require(not raw.strip(),'rehearsal-cleanup','remote tag remains'),pin=dict(tag=tag,absent=True))
        record.update(tag_absent=True,cleaned=True);save()


def tools(work):
    route();fetch.isolation_tools(work/'isolation-acquisition.log')
    profile='/usr/share/apparmor/extra-profiles/bwrap-userns-restrict'
    command(work,'allow-bwrap',['sudo','apparmor_parser','-r',profile])
    command(work,'probe-bwrap',['/usr/bin/bwrap','--unshare-all','--die-with-parent','--ro-bind','/','/','/usr/bin/true'])


def audit_credentials(work):
    """Refuse uploading evidence if an active API credential escaped into it."""
    secrets=[v.encode() for k in ('GITHUB_TOKEN','GH_TOKEN') if (v:=os.environ.get(k))]
    if not secrets:
        return
    paths=[]
    for directory,dirs,files in os.walk(work):
        base=Path(directory)
        if base==work:
            dirs[:]=[d for d in dirs if d not in ('shared','previous')]
        if base==work/'toolchain':
            dirs[:]=[d for d in dirs if d!='root']
        paths.extend(base/name for name in files)
    root=work.parent/'rehearsal-root'
    paths.extend(root.glob('*.log'));paths.append(root/'rehearsal-root.json')
    if os.environ.get('NATIVE_FETCH_LOG'):
        paths.append(Path(os.environ['NATIVE_FETCH_LOG']))
    overlap=max(map(len,secrets))-1
    for path in paths:
        if path.is_file() and not path.is_symlink():
            with path.open('rb') as stream:
                tail=b''
                while chunk:=stream.read(1024*1024):
                    data=tail+chunk
                    c.require(not any(secret in data for secret in secrets),'rehearsal-credentials','credential in evidence; upload refused')
                    tail=data[-overlap:] if overlap else b''


def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('command',choices=('inputs','tools','collect','cleanup','audit',*EXERCISES));parser.add_argument('--work',type=Path,required=True);parser.add_argument('--inputs',type=Path);parser.add_argument('--qualification-run',default='')
    args=parser.parse_args();route();args.work.mkdir(parents=True,exist_ok=True)
    if args.command=='inputs':acquire_inputs(args.work,args.qualification_run)
    elif args.command=='tools':tools(args.work)
    elif args.command=='collect':collect(args.work)
    elif args.command=='cleanup':cleanup(args.work)
    elif args.command=='audit':audit_credentials(args.work)
    else:exercise(args.command,args.work,args.inputs)
    print('OK hosted rehearsal '+args.command)
    return 0
