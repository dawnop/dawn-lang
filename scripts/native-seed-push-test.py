#!/usr/bin/env python3
"""Exercise the real pre-initial launcher and dispatch isolation without a build.

The private checkout contains the actual selector, not a production-shaped lock
fixture. Positive locked bootstrap costs are measured on a hosted runner.
"""
from copy import deepcopy
import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

from native_seed import contract as c, lockchain as L

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('push_observer', ROOT / 'scripts/native-seed-push.py')
push = importlib.util.module_from_spec(spec)
spec.loader.exec_module(push)


class PushControls(unittest.TestCase):
    def test_artifact_retains_snapshot_with_a_compact_log_marker(self):
        import contextlib
        import io
        import sys
        snapshot = {'inventory': [{'path': 'fixture-header', 'sha256': 'a' * 64}]}
        def observe(root, record, work):
            record.update(toolchain=snapshot, toolchain_record_sha256=c.digest(c.canonical(snapshot)))
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary) / 'native-push.json'
            stream = io.StringIO()
            with patch.object(push, 'observe', observe), patch.object(push, 'expected_steps', return_value={}), \
                 patch.object(sys, 'argv', ['native-seed-push.py', '--out', str(target)]), \
                 contextlib.redirect_stdout(stream):
                self.assertEqual(push.main(), 0)
            saved = json.loads(target.read_text())
            marker = json.loads(stream.getvalue().removeprefix(push.MARKER))
            self.assertEqual(saved.pop('toolchain'), snapshot)
            self.assertEqual(saved, marker)
            self.assertEqual(marker['toolchain_record_sha256'], c.digest(c.canonical(snapshot)))

    def fixture(self, root):
        (root / 'selfhost/src').mkdir(parents=True)
        (root / 'selfhost/src/main.dawn').write_text('')
        (root / 'bin').mkdir()
        (root / 'scripts/native-seed-lock.json').parent.mkdir()
        for name in ('bin/dawn', 'scripts/seedjar.sh', 'scripts/native-seed-chain.py', 'scripts/fetch_transport_core.py',
                     'scripts/repo_env.py', 'scripts/repo.env'):
            shutil.copy2(ROOT / name, root / name)
        shutil.copytree(ROOT / 'scripts/native_seed', root / 'scripts/native_seed')

    def test_real_missing_lock_is_pending(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            record = {'preparation': {}}
            env = {k: v for k, v in os.environ.items() if not k.startswith('DAWN_')}
            env['GITHUB_EVENT_NAME'] = 'push'
            with patch.dict(os.environ, env, clear=True):
                push.observe(root, record, root)
            self.assertEqual(record['state'], 'pending_initial')
            self.assertFalse(record['eligible'])
            self.assertEqual(record['preparation']['cold_builds'], 0)
            self.assertFalse((root / 'build/dawn-selfhost.jar').exists())
            self.assertFalse((root / '.dawn').exists())

    def test_inherited_jar_cannot_mask_the_probe(self):
        with patch.dict(os.environ, {'DAWN_SEED_CHAIN': 'jar'}, clear=True):
            with self.assertRaises(c.Rejected):
                push.clean_environment()

    def test_partial_control_records_fail(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            (root / 'scripts/native-seed-revoked.txt').write_text('')
            env = {k: v for k, v in os.environ.items() if not k.startswith('DAWN_')}
            env['GITHUB_EVENT_NAME'] = 'push'
            with patch.dict(os.environ, env, clear=True):
                with self.assertRaises(c.Rejected):
                    push.observe(root, {'preparation': {}}, root)

    def test_default_switch_keeps_one_native_call_schedule(self):
        # This is a scheduling fixture, not seed or bootstrap evidence. Both
        # lock defaults drive the same real selector and identical launch calls.
        import subprocess
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            control = (root / 'scripts/native-seed-lock.json').parent
            L.initial(control, ROOT / 'scripts/native-seed-candidate-v0.104.0.json', c.digest(b'scheduling fixture'))
            schedules = []
            actual_invoke = push.invoke
            env = {k: v for k, v in os.environ.items() if not k.startswith('DAWN_')}
            env['GITHUB_EVENT_NAME'] = 'push'
            for default in ('jar', 'native'):
                if default == 'native':
                    L.set_chain(control, 'native', 'schedule-test')
                calls = []
                def launch(repo, environment, *args):
                    if environment.get('DAWN_SEED_CHAIN') != 'native' or environment.get('DAWN_SEED'):
                        return actual_invoke(repo, environment, *args)
                    calls.append((environment['DAWN_SEED_CHAIN'], environment.get('DAWN_NATIVE_PRINT_GENERATION'), args))
                    directory = root / 'build/native-toolchain/generations/fixture'
                    directory.mkdir(parents=True, exist_ok=True)
                    binary = directory / 'B/dawnc'
                    record_path = directory / 'generation.json'
                    if not record_path.exists():
                        binary.parent.mkdir()
                        binary.write_bytes(b'scheduling fixture, not an ELF')
                        c.atomic_json(record_path, dict(stage='B', build_id='b1:' + 'a' * 64,
                            elf_sha256=c.digest(binary.read_bytes()), inputs={'frame': {'selection': 'default'}}))
                        c.atomic_json(directory / 'chain-receipt.json', dict(stages={'A': {}, 'B': {}},
                            lock_sha256=c.digest(c.canonical(L.load(control).lock)), compilation_sha256='b' * 64,
                            compilation={'source_sha256': 'c' * 64}, recipe_identity={},
                            toolchain={k: {} for k in ('recipe','compiler','driver','linker','inventory_sha256','executables')}))
                    selected = dict(executable=str(binary), receipt=str(record_path))
                    output = json.dumps(selected) if environment.get('DAWN_NATIVE_PRINT_GENERATION') else 'dawnc 0.106.0 (native) b1:aaaaaaaaaaaa\n'
                    return subprocess.CompletedProcess([], 0, output, '')
                with patch.dict(os.environ, env, clear=True), patch.object(push, 'invoke', launch):
                    record = {'preparation': {}}
                    push.observe(root, record, root)
                self.assertEqual(record['preparation']['cold_builds'], 1)
                self.assertEqual(record['lock_chain'], default)
                self.assertEqual(record['toolchain_record_sha256'], c.digest(c.canonical(record['toolchain'])))
                schedules.append(calls)
                shutil.rmtree(root / 'build')
            self.assertEqual(schedules[0], schedules[1])
            self.assertEqual(len(schedules[0]), 3)

    def test_push_cannot_request_candidate_calibration(self):
        with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'push'}, clear=True):
            self.assertFalse(push.calibration_requested())

    def test_calibration_requires_explicit_dispatch_input(self):
        with tempfile.TemporaryDirectory() as temporary:
            event = Path(temporary) / 'event.json'
            event.write_text(json.dumps({'inputs': {'native_calibration': 'true'}}))
            with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'workflow_dispatch',
                                        'GITHUB_EVENT_PATH': str(event)}, clear=True):
                self.assertTrue(push.calibration_requested())
            with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'pull_request',
                                        'GITHUB_EVENT_PATH': str(event)}, clear=True):
                self.assertFalse(push.calibration_requested())


if __name__ == '__main__':
    unittest.main(verbosity=2)
