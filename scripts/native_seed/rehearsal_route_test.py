"""Keep rehearsal dispatch separate from production tags and promotion readers."""

import importlib.util
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile
from unittest.mock import patch

from native_seed import contract as c, environment, test_support

ROOT = Path(__file__).resolve().parents[2]
CONDITION = "github.event_name == 'workflow_dispatch' && inputs.operation == 'rehearsal'"
# Exact production job bytes, refreshed for P3-5b's verified acquisition steps.
# Independent goldens also run in shallow hosted checkouts without fetching history.
PRODUCTION_JOBS = {
    'verified': '6232206575bd93e8d60bf8f7a6a70a08cbee77b0c826dd0056b7db2ab50c51af',
    'release-jar': 'bbe095bb7aee437191cc0d564b1861decd34e71d94ba6444006da4a3f40cdff9',
    'native-chain': '80901be52356af011fbb085b852539ef03c76d9c978a12eef548f0648e7f3f86',
    'release': '39eadbbfa38c4f97b159d4f9a7abb21c5b4639faed44b7da50bf00e15ed0aa24',
}


def job(text, name):
    return re.split(r'\n  [a-z][a-z0-9_-]*:\n', text.split('\n  ' + name + ':\n', 1)[1], maxsplit=1)[0]


def workflow_contract(text):
    for name in ('rehearsal-jar', 'rehearsal-native-chain', 'rehearsal'):
        assert '    if: ' + CONDITION in job(text, name), name
    producer = job(text, 'rehearsal')
    assert 'native-rehearsal.sh produce' in producer
    assert 'native-rehearsal.py create-origin' in producer
    assert producer.index('create-origin') < producer.index('native-rehearsal.sh produce')
    assert 'native-rehearsal.sh publish' in producer
    assert 'native-seed-archive.py' not in producer
    assert "inputs.operation != 'rehearsal'" in job(text, 'qualification')


def run():
    text = (ROOT / '.github/workflows/release.yml').read_text()
    workflow_contract(text)
    shell = (ROOT / 'scripts/native-rehearsal.sh').read_text()
    assert '--env rehearsal --expect-tag' in shell and 'release_publish.py --env rehearsal' in shell
    assert 'TAG=$(python3 -B scripts/native-rehearsal.py plan)' in shell
    for name, digest in PRODUCTION_JOBS.items():
        assert hashlib.sha256(job(text, name).encode()).hexdigest() == digest, \
            'production job changed: ' + name
    for changed in (text.replace(CONDITION, "github.event_name == 'push'"),
                    text.replace('native-rehearsal.sh produce', 'native_release.py produce'),
                    text.replace(" && inputs.operation != 'rehearsal'", '')):
        try:
            workflow_contract(changed)
        except AssertionError:
            pass
        else:
            raise AssertionError('workflow control missed a route mutation')
    spec = importlib.util.spec_from_file_location('native_rehearsal_route', ROOT / 'scripts/native-rehearsal.py')
    route = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(route)
    commit = c.git(ROOT, 'rev-parse', 'HEAD').decode().strip()
    with tempfile.TemporaryDirectory(prefix='rehearsal-route-controls-') as directory:
        event = Path(directory) / 'event.json'
        event.write_text(json.dumps({'inputs': {'operation': 'rehearsal'}}))
        env = dict(test_support.hosted_environment(commit), GITHUB_EVENT_NAME='workflow_dispatch',
                   GITHUB_REF_TYPE='branch', GITHUB_EVENT_PATH=str(event))
        with patch.dict(os.environ, env):
            tag, execution = route.identity()
            assert tag == 'rehearsal-p3-123-1'
            for overrides in ({'GITHUB_EVENT_NAME': 'push'}, {'GITHUB_REF_TYPE': 'tag'},
                              {'RUNNER_ENVIRONMENT': 'self-hosted'}):
                try:
                    with patch.dict(os.environ, overrides):
                        route.identity()
                except c.Rejected:
                    pass
                else:
                    raise AssertionError('formal release entered rehearsal: ' + str(overrides))
            event.write_text(json.dumps({'inputs': {'operation': 'qualify-initial'}}))
            try:
                route.identity()
            except c.Rejected:
                pass
            else:
                raise AssertionError('another operation entered rehearsal')
        # Exercise actual production CLIs; rejection must precede any network or write.
        for command in ([os.sys.executable, '-B', 'scripts/advance-native-seed.py', 'promote', tag],
                        ['bash', 'scripts/advance-seed.sh', tag]):
            result = subprocess.run(command, cwd=ROOT, capture_output=True, timeout=30)
            assert result.returncode != 0, command
        for value, mode in ((tag, 'prod'), ('v0.107.0', 'rehearsal')):
            try:
                environment.installer().release_tag(value, mode)
            except ValueError:
                pass
            else:
                raise AssertionError('tag crossed environments')
    print('OK rehearsal route, tag namespaces and production promotion refusals')
