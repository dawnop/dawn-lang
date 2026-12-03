#!/usr/bin/env python3
"""Guard runner isolation, successor collection and unconditional owned cleanup."""
from pathlib import Path
import copy,importlib.util,subprocess,sys,tempfile
from unittest.mock import patch
import yaml
ROOT=Path(__file__).resolve().parents[1]


def refuses(action):
    try:action()
    except (ValueError,AssertionError):return
    raise AssertionError('invalid hosted consumer layout accepted')


def main():
    spec=importlib.util.spec_from_file_location('native_rehearsal_consumer',ROOT/'scripts/native_rehearsal_consumer.py')
    m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
    workflow=yaml.safe_load((ROOT/'.github/workflows/release.yml').read_text())
    m.check_workflow(workflow)
    for name in m.EXERCISES:
        bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-'+name]['if']="github.event_name == 'push'"
        refuses(lambda:m.check_workflow(bad))
        bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-'+name]['permissions']['contents']='write'
        refuses(lambda:m.check_workflow(bad))
        bad=copy.deepcopy(workflow)
        step=next(s for s in bad['jobs']['rehearsal-'+name]['steps'] if s.get('name')=='exercise the real '+name+' protocol once')
        step['env'].pop('GITHUB_TOKEN')
        refuses(lambda:m.check_workflow(bad))
        bad=copy.deepcopy(workflow)
        archive=next(s for s in bad['jobs']['rehearsal-'+name]['steps'] if s.get('id')=='archive')
        archive['run']='tar -czf evidence.tar.gz .'
        refuses(lambda:m.check_workflow(bad))
        bad=copy.deepcopy(workflow)
        upload=next(s for s in bad['jobs']['rehearsal-'+name]['steps'] if s.get('name')=='retain complete consumer evidence including failures')
        upload['if']='always()'
        refuses(lambda:m.check_workflow(bad))
    bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-promotion']['env']={'WORK':'${{ runner.temp }}/work'}
    refuses(lambda:m.check_workflow(bad))
    bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-collect']['needs'].remove('rehearsal-upgrade')
    refuses(lambda:m.check_workflow(bad))
    bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-install']['steps'].append({'run':'python3 -B scripts/native-rehearsal-consumer.py collect'})
    refuses(lambda:m.check_workflow(bad))
    bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-cleanup']['if']=m.CONDITION
    refuses(lambda:m.check_workflow(bad))
    bad=copy.deepcopy(workflow);bad['jobs']['rehearsal-rollback']['needs']=['rehearsal']
    refuses(lambda:m.check_workflow(bad))
    result=subprocess.run([sys.executable,'-B',str(ROOT/'scripts/native-rehearsal-consumer.py'),'--help'],capture_output=True)
    assert result.returncode==0 and b'cleanup' in result.stdout
    probe=subprocess.run([sys.executable,'-B',str(ROOT/'scripts/native-rehearsal-install-probe.py'),'--help'],capture_output=True)
    assert probe.returncode==0
    info=dict(head_sha='a'*40,run_attempt=1)
    request=dict(commit='a'*40,execution=dict(commit='a'*40,run_id='123',run_attempt='1'))
    m.qualification_execution(info,request,'123')
    refuses(lambda:m.qualification_execution(dict(info,head_sha='b'*40),request,'123'))
    refuses(lambda:m.qualification_execution(info,request,'124'))
    refuses(lambda:m.qualification_execution(dict(info,run_attempt=2),request,'123'))
    jobs=[dict(name='rehearsal consumer '+p,status='completed',conclusion='success',steps=[dict(name='Complete job',number=1,status='completed',conclusion='success')]) for p in m.EXERCISES]
    value=dict(jobs=copy.deepcopy(jobs));m.verify_set(value,jobs)
    for field,changed in [('status','in_progress'),('conclusion',None)]:
        bad=copy.deepcopy(jobs);bad[0]['steps'][0][field]=changed
        refuses(lambda:m.verify_set(value,bad))
    bad=copy.deepcopy(jobs);bad[0]['steps'][0]['name']='other'
    refuses(lambda:m.verify_set(value,bad))
    bad=copy.deepcopy(jobs);bad[0]['extra']='must not be omitted'
    refuses(lambda:m.verify_set(value,bad))
    with tempfile.TemporaryDirectory(prefix='hosted-consumer-controls-') as tmp:
        work=Path(tmp)
        m.command(work,'first',[sys.executable,'-c','print(123)'])
        m.command(work,'second',[sys.executable,'-c','import sys; sys.stderr.write("seed-revoked"); sys.exit(1)'],refusal='seed-revoked')
        assert [r['state'] for r in m.c.read_json(work/'calls.json')]==['completed','completed']
        execution=dict(repository='example/repo',commit='a'*40,run_id='1')
        class Missing(m.fetch.NotFound):pass
        with patch.object(m,'route',return_value=('rehearsal-p3-1-1',execution)),patch.object(m.os,'environ',{'REHEARSAL_COLLECT_RESULT':'failure'}),patch.object(m.fetch,'release_info',side_effect=Missing("not found")),patch.object(m.fetch,'api',side_effect=Missing("not found")),patch.object(m.fetch,'command',return_value=b''),patch.object(m.fetch,'artifact') as artifact:
            m.cleanup(work)
            assert m.c.read_json(work/'cleanup.json')['cleaned'] and not artifact.called
    with tempfile.TemporaryDirectory(prefix='hosted-cleanup-failure-') as tmp:
        work=Path(tmp)
        def bad_set(run,name,destination,commit):
            destination.mkdir();m.c.atomic_json(destination/'consumer-set.json',dict(jobs=[]))
        owned=dict(ref='refs/tags/rehearsal-p3-1-1',object=dict(type='commit',sha='a'*40,url='https://example.invalid/object'))
        with patch.object(m,'route',return_value=('rehearsal-p3-1-1',execution)),patch.dict(m.os.environ,{'REHEARSAL_COLLECT_RESULT':'success'}),patch.object(m.fetch,'artifact',side_effect=bad_set),patch.object(m,'fetch_jobs',return_value=jobs),patch.object(m.fetch,'release_info',side_effect=[dict(prerelease=True,draft=False),Missing('gone')]),patch.object(m.fetch,'api',return_value=owned),patch.object(m.fetch,'command',return_value=b''),patch.object(m,'command') as calls:
            refuses(lambda:m.cleanup(work))
            assert [r.args[1] for r in calls.call_args_list]==['delete-release','delete-tag']
            assert calls.call_args_list[1].args[2][-1]==':refs/tags/rehearsal-p3-1-1'
            assert m.c.read_json(work/'cleanup.json')['cleaned']
    print('OK independent hosted consumers, production refusal, exact terminal replay and always cleanup')

if __name__=='__main__':main()
