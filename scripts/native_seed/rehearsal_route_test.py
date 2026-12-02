"""Keep rehearsal dispatch separate from production tags and promotion readers."""

import importlib.util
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
    original = c.git(ROOT, 'show', '6539ddc0e:.github/workflows/release.yml').decode()
    for name in ('verified', 'release-jar', 'native-chain', 'release'):
        assert job(original, name) == job(text, name), 'production job changed: ' + name
    try:
        workflow_contract(original)
    except (AssertionError, IndexError):
        print('RED baseline: no hosted rehearsal producer route')
    else:
        raise AssertionError('baseline unexpectedly supplies rehearsal')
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
