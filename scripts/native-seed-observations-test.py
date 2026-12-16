#!/usr/bin/env python3
"""Prove the release reader refuses incomplete history before relying on green.

Synthetic Actions responses test accounting, never seed qualification. Each
control changes the input history, so cached verdicts cannot hide a failure.
"""
from copy import deepcopy
import hashlib
from datetime import datetime, timedelta, timezone
import unittest
import sys

from gate_observation_test import fixture, job


def history(days=7, count=10):
    base = fixture([job(1, name='native-seed-push'), job(2, name='tree-policy'),
                    job(3, name='java-target-classpath'), job(4, name='prev-diff-native'),
                    job(5, name='prev-diff-native-2'), job(6, name='other')])
    base.update(branch='main', repo='fixture/repo', since='2026-11-01T00:00:00Z',
                until='2026-12-01T00:00:00Z')
    base['raw_run_pages'][0]['workflow_runs'] = []
    base_template = deepcopy(base['raw_attempts'][0])
    base['raw_attempts'] = []
    for index in range(count):
        entry = deepcopy(base_template)
        rid = index + 1
        offset = timedelta(days=index * days // count)
        def shifted(s):
            return (datetime.fromisoformat(s) + offset).isoformat()
        entry['run'].update(id=rid, head_sha='a' * 40, status='completed')
        for key in ('created_at', 'run_started_at'):
            entry['run'][key] = shifted(entry['run'][key])
        entry['input'] = 'a' * 40
        entry['image_archive_sha256'] = 'b' * 64
        for row in entry['jobs_pages'][0]['jobs']:
            old = str(row['id'])
            row.update(id=rid * 10 + row['id'], run_id=rid)
            entry['image_logs'][str(row['id'])] = entry['image_logs'].pop(old)
            for key in ('created_at', 'started_at', 'completed_at'):
                row[key] = shifted(row[key])
            required = {
                'native-seed-push': ['actual locked native launch and selector controls'],
                'tree-policy': ['native seed light structure and fixture controls'],
                'java-target-classpath': ['bootstrap guards (cache generation, seed verification)',
                    'native seed transition and builder receipt controls',
                    'native seed event base and evidence tier controls'],
                'prev-diff-native': ['the native release artifact'],
                'prev-diff-native-2': ['the native release artifact']}
            template = deepcopy(row['steps'][-1])
            row['steps'] = [row['steps'][0]] + [dict(template, name=name) for name in required.get(row['name'], ['Complete job'])]
            for number, step in enumerate(row['steps'], 1):
                step['number'] = number
                for key in ('started_at', 'completed_at'):
                    step[key] = shifted(step[key])
        native = dict(schema=1, kind='native-push-observation', state='success',
                      source_commit='a' * 40, run_id=str(rid), run_attempt='1',
                      job_steps=entry['steps'], selector_sha256='c' * 64,
                      compilation_sha256='d' * 64, compilation_source_sha256='d' * 64, seed_sha256='e' * 64,
                      recipe_sha256='f' * 64, B_sha256='1' * 64,
                      lock_sha256='2' * 64, lock_state='qualified', selection='default',
                      controls=['invalid-selector-refused', 'native-jar-seed-conflict-refused'],
                      image={'ImageOS': 'ubuntu24', 'ImageVersion': '20261101.360.1'},
                      preparation={'cold_builds': 1, 'stages': ['A', 'B'],
                                   'seed_fetch': 'locked-release', 'pair': 'git',
                                   'cache': 'empty', 'budget_seconds': 700},
                      preparation_seconds=350, calibration=False, eligible=True)
        entry['native_observation'] = native
        base['raw_run_pages'][0]['workflow_runs'].append(deepcopy(entry['run']))
        base['raw_attempts'].append(entry)
    base['raw_run_pages'][0]['total_count'] = count
    return base


class ReaderControls(unittest.TestCase):
    def read(self, raw, **kwargs):
        from native_seed.observation import readiness
        kwargs.setdefault('pair_audit', {'complete': True, 'failures': [], 'unknown': []})
        return readiness(raw, **kwargs)

    def test_positive_and_utc_days(self):
        got = self.read(history())
        self.assertTrue(got['observation_ready'])
        self.assertEqual((got['sample_days'], got['successful_main_pushes']), (7, 10))
        self.assertEqual(got['native_attributed_failures'], 0)

    def test_omitted_failure_is_rejected(self):
        raw = history()
        raw['raw_attempts'].pop()
        with self.assertRaises(ValueError):
            self.read(raw)

    def test_filtered_run_list_is_rejected(self):
        raw = history()
        raw['selected_run_ids'] = [1]
        with self.assertRaises(ValueError):
            self.read(raw)

    def test_rerun_cannot_create_tenth_push(self):
        raw = history(count=9)
        entry = deepcopy(raw['raw_attempts'][-1])
        entry['run']['run_attempt'] = 2
        entry['native_observation']['run_attempt'] = '2'
        raw['raw_run_pages'][0]['workflow_runs'][-1]['run_attempt'] = 2
        raw['raw_attempts'].append(entry)
        got = self.read(raw)
        self.assertEqual(got['successful_main_pushes'], 9)
        self.assertFalse(got['observation_ready'])

    def test_cancelled_is_never_green(self):
        raw = history(count=9)
        entry = raw['raw_attempts'][-1]
        entry['run']['conclusion'] = 'cancelled'
        entry['jobs_pages'][0]['jobs'][0]['conclusion'] = 'cancelled'
        got = self.read(raw)
        self.assertEqual(got['successful_main_pushes'], 8)
        self.assertEqual(got['ledger'][-1]['classification'], 'cancelled')

    def test_unknown_image_is_never_green(self):
        raw = history()
        raw['raw_attempts'][-1]['image_logs'] = {}
        got = self.read(raw)
        self.assertFalse(got['observation_ready'])
        self.assertIsNone(got['native_attributed_failures'])

    def test_shape_change_restarts_even_when_old_shape_returns(self):
        raw = history()
        raw['raw_attempts'][4]['native_observation']['selector_sha256'] = '2' * 64
        got = self.read(raw)
        self.assertLess(got['successful_main_pushes'], 10)
        self.assertFalse(got['observation_ready'])
        self.assertGreater(len(got['windows']), 1)

    def test_each_shape_axis_restarts(self):
        for axis in ('compilation_sha256', 'seed_sha256', 'recipe_sha256', 'lock_sha256',
                     'job_steps', 'preparation'):
            with self.subTest(axis=axis):
                raw = history()
                record = raw['raw_attempts'][-1]['native_observation']
                if axis == 'job_steps':
                    record[axis]['other'] = 'different-run-text'
                    raw['raw_attempts'][-1]['steps'] = deepcopy(record[axis])
                elif axis == 'preparation':
                    record[axis]['cold_builds'] = 2
                else:
                    record[axis] = '9' * 64
                self.assertFalse(self.read(raw)['observation_ready'])

    def test_image_and_environment_changes_preserve_window_and_job_evidence(self):
        for axis in ('image', 'environment', 'both'):
            with self.subTest(axis=axis):
                raw = history()
                entry = raw['raw_attempts'][-1]
                if axis != 'environment':
                    entry['native_observation']['image']['ImageVersion'] = '20261129.29.1'
                    for key, log in entry['image_logs'].items():
                        entry['image_logs'][key] = log.replace('20261101.360.1', '20261129.29.1')
                if axis != 'image':
                    entry['native_observation']['toolchain_sha256'] = '9' * 64
                got = self.read(raw)
                self.assertTrue(got['observation_ready'])
                self.assertEqual(len(got['windows']), 1)
                self.assertEqual(got['successful_main_pushes'], 10)
                retained = got['ledger'][-1]
                if axis != 'image':
                    self.assertEqual(retained['native']['toolchain_sha256'], '9' * 64)
                if axis != 'environment':
                    self.assertTrue(all(row['image']['version'] == '20261129.29.1' for row in retained['jobs']))
                self.assertNotIn('images', retained['shape'])

    def test_recipe_and_lock_changes_start_new_segments_even_on_return(self):
        for axis in ('recipe_sha256', 'lock_sha256'):
            with self.subTest(axis=axis):
                raw = history()
                raw['raw_attempts'][4]['native_observation'][axis] = '9' * 64
                got = self.read(raw)
                self.assertEqual(len(got['windows']), 3)
                self.assertEqual(got['successful_main_pushes'], 5)
                self.assertFalse(got['observation_ready'])

    def test_missing_recipe_or_lock_cannot_continue_window(self):
        for axis in ('recipe_sha256', 'lock_sha256'):
            with self.subTest(axis=axis):
                raw = history()
                del raw['raw_attempts'][-1]['native_observation'][axis]
                self.assertFalse(self.read(raw)['observation_ready'])

    def test_actual_step_set_change_restarts_window(self):
        raw = history()
        step = raw['raw_attempts'][-1]['jobs_pages'][0]['jobs'][-1]['steps'][-1]
        step['name'] = 'changed actual step'
        got = self.read(raw)
        self.assertEqual(len(got['windows']), 2)
        self.assertEqual(got['successful_main_pushes'], 1)

    def test_zero_push_days_do_not_fill_seven(self):
        got = self.read(history(days=2))
        self.assertEqual(got['sample_days'], 2)
        self.assertFalse(got['at_least_7_sample_days'])

    def test_unknown_failure_cannot_sign_zero(self):
        raw = history()
        entry = raw['raw_attempts'][-1]
        entry['run']['conclusion'] = 'failure'
        row = entry['jobs_pages'][0]['jobs'][-1]
        row['conclusion'] = 'failure'
        row['steps'][-1]['conclusion'] = 'failure'
        got = self.read(raw)
        self.assertIsNone(got['native_attributed_failures'])
        self.assertEqual(got['ledger'][-1]['classification'], 'unknown')
        self.assertFalse(got['observation_ready'])

    def test_pending_lock_does_not_open_window(self):
        raw = history()
        for entry in raw['raw_attempts']:
            entry['native_observation'].update(state='pending_initial', eligible=False)
        got = self.read(raw)
        self.assertEqual(got['successful_main_pushes'], 0)
        self.assertIsNone(got['current_window_start'])

    def test_native_failure_survives_shape_reset(self):
        raw = history()
        raw['raw_attempts'][0]['native_observation'].update(state='native_failure', eligible=False)
        raw['raw_attempts'][-1]['native_observation']['selector_sha256'] = '2' * 64
        got = self.read(raw)
        self.assertTrue(got['requires_ruling'])
        self.assertEqual(got['native_attributed_failures'], 1)

    def test_same_recipe_different_B_requires_ruling(self):
        raw = history()
        raw['raw_attempts'][-1]['native_observation']['B_sha256'] = '2' * 64
        self.assertTrue(self.read(raw)['requires_ruling'])

    def test_failed_pair_requires_ruling(self):
        self.assertTrue(self.read(history(), pair_audit={'complete': True, 'failures': [123],
                                                        'unknown': []})['requires_ruling'])

    def test_non_native_failure_is_retained_after_bound_review(self):
        from native_seed.observation import digest
        raw = history(count=11)
        entry = raw['raw_attempts'][-1]
        entry['run']['conclusion'] = 'failure'
        row = entry['jobs_pages'][0]['jobs'][-1]
        row['conclusion'] = 'failure'
        step = row['steps'][-1]
        step['conclusion'] = 'failure'
        entry['failure_logs'] = {str(row['id']): 'GPU context CUresult 46 at the recorded step'}
        snippet = entry['failure_logs'][str(row['id'])]
        step_log_sha = hashlib.sha256(snippet.encode()).hexdigest()
        entry['failure_step_logs'] = {str(row['id']): {str(step['number']): {'text': snippet, 'sha256': step_log_sha}}}
        review = dict(run=11, attempt=1, job=row['id'], step=step['number'],
                      classification='non_native_failure', reason='isolated GPU context failure',
                      evidence='GPU context CUresult 46', step_sha256=digest(step), archive_sha256='b' * 64,
                      step_log_sha256=step_log_sha)
        got = self.read(raw, reviews=[review])
        self.assertEqual(got['ledger'][-1]['classification'], 'non_native_failure')
        self.assertEqual(got['native_attributed_failures'], 0)
        self.assertEqual(got['successful_main_pushes'], 10)
        review['step_log_sha256'] = 'f' * 64
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])
        review['step_log_sha256'] = step_log_sha
        review['archive_sha256'] = 'f' * 64
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_unknown_review_cannot_assert_zero(self):
        with self.assertRaises(ValueError):
            self.read(history(), reviews=[dict(run=1, attempt=1, job=11, step=2,
                classification='unknown', reason='unknown', evidence='unknown')])

    def test_unknown_qualification_audit_cannot_sign_zero(self):
        got = self.read(history(), pair_audit={'complete': False, 'failures': [], 'unknown': ['unknown mode']})
        self.assertIsNone(got['native_attributed_failures'])
        self.assertFalse(got['observation_ready'])

    def test_calibration_cannot_become_a_production_sample(self):
        raw = history()
        raw['raw_attempts'][-1]['native_observation']['calibration'] = True
        self.assertFalse(self.read(raw)['observation_ready'])

    def test_missing_job_or_steps_cannot_be_green(self):
        raw = history()
        entry = raw['raw_attempts'][-1]
        entry['jobs_pages'][0]['jobs'].pop()
        entry['jobs_pages'][0]['total_count'] -= 1
        self.assertFalse(self.read(raw)['observation_ready'])

    def test_actions_log_record_is_bound_and_deduplicated(self):
        import importlib.util
        import io
        import json
        from pathlib import Path
        import zipfile
        spec = importlib.util.spec_from_file_location('native_reader_cli', Path(__file__).resolve().parents[1] / 'scripts/native-seed-observations.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        entry = history(count=1)['raw_attempts'][0]
        marker = 'NATIVE_PUSH_OBSERVATION ' + json.dumps(entry['native_observation'])
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('all.txt', 'Complete job name: native-seed-push\n' + marker + '\n')
            z.writestr('step.txt', marker + '\n')
        got = cli.archive_records(archive.getvalue(), entry['jobs_pages'][0]['jobs'])
        self.assertEqual(got['native_observation'], entry['native_observation'])
        with zipfile.ZipFile(archive, 'a') as z:
            mutant = deepcopy(entry['native_observation'])
            mutant['run_attempt'] = '2'
            z.writestr('wrong.txt', 'NATIVE_PUSH_OBSERVATION ' + json.dumps(mutant) + '\n')
        with self.assertRaises(ValueError):
            cli.archive_records(archive.getvalue(), [])
        with self.assertRaises(ValueError):
            cli.output_path(Path(__file__).resolve().parents[1] / 'forbidden-observation.json')

    def test_skipped_native_guard_cannot_be_green(self):
        raw = history()
        entry = raw['raw_attempts'][-1]
        entry['jobs_pages'][0]['jobs'][2]['steps'][-1]['conclusion'] = 'skipped'
        self.assertFalse(self.read(raw)['observation_ready'])

    def test_fixture_or_override_cannot_become_a_real_lock_sample(self):
        for key, value in (('lock_state', 'candidate'), ('selection', 'override')):
            with self.subTest(key=key):
                raw = history()
                raw['raw_attempts'][-1]['native_observation'][key] = value
                self.assertFalse(self.read(raw)['observation_ready'])

    def test_per_step_archive_retains_failed_step_evidence(self):
        import importlib.util
        import io
        from pathlib import Path
        import zipfile
        spec = importlib.util.spec_from_file_location('native_reader_cli', Path(__file__).resolve().parents[1] / 'scripts/native-seed-observations.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('other/1_setup.txt', 'Complete job name: other\n')
            z.writestr('other/2_failure.txt', 'context probe CUresult 46\n')
        got = cli.archive_records(archive.getvalue(), [{'id': 42, 'name': 'other', 'conclusion': 'failure',
            'steps': [{'number': 2, 'name': 'context probe', 'conclusion': 'failure'}]}])
        self.assertIn('context probe CUresult 46', got['failure_logs']['42'])
        self.assertIn('context probe CUresult 46', got['failure_step_logs']['42']['2']['text'])

    def test_cancelled_run_with_no_jobs_is_retained(self):
        raw = history()
        entry = raw['raw_attempts'][-1]
        entry['run']['conclusion'] = 'cancelled'
        entry['jobs_pages'] = [{'total_count': 0, 'jobs': []}]
        entry.pop('native_observation')
        got = self.read(raw)
        self.assertEqual(got['ledger'][-1]['classification'], 'cancelled')
        self.assertEqual(got['successful_main_pushes'], 9)
        entry['run']['conclusion'] = 'failure'
        got = self.read(raw)
        self.assertEqual(got['ledger'][-1]['classification'], 'unknown')
        self.assertIsNone(got['native_attributed_failures'])

    def test_foreign_event_cannot_pollute_main_push_attribution(self):
        raw = history()
        raw['raw_attempts'][0]['run']['event'] = 'pull_request'
        raw['raw_attempts'][0]['native_observation']['state'] = 'native_failure'
        with self.assertRaises(ValueError):
            self.read(raw)

    def test_reader_output_cannot_modify_a_checkout(self):
        import importlib.util
        import os
        from pathlib import Path
        import shutil
        import subprocess
        import tempfile
        root = Path(__file__).resolve().parents[1]
        spec = importlib.util.spec_from_file_location('native_reader_cli', root / 'scripts/native-seed-observations.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            alias = work / 'alias'
            alias.symlink_to((root / 'scripts/native-seed-observations.py').parent, target_is_directory=True)
            with self.assertRaises(ValueError):
                cli.output_path(alias / 'forbidden-observation.json')
            source = work / 'checkout-marker'
            source.mkdir(); (source / '.git').mkdir()
            original = source / 'input'
            original.write_text('preserve source bytes')
            external = work / 'outside.json'
            os.link(original, external)
            cli.write_output(cli.output_path(external), {'done': True})
            self.assertEqual(original.read_text(), 'preserve source bytes')
            scripts = work / 'reader-copy'
            scripts.mkdir()
            for name in ('native-seed-observations.py', 'gate-observations.py', 'gate_observation_data.py', 'repo_env.py', 'repo.env'):
                shutil.copy2((root / 'scripts/native-seed-observations.py').parent / name, scripts / name)
            shutil.copytree(root / 'scripts/native_seed', scripts / 'native_seed', ignore=shutil.ignore_patterns('__pycache__'))
            env = dict(os.environ)
            env.pop('PYTHONDONTWRITEBYTECODE', None)
            env.pop('PYTHONPYCACHEPREFIX', None)
            result = subprocess.run([sys.executable, str(scripts / 'native-seed-observations.py'), '--help'],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(list(scripts.rglob('__pycache__')), [])

    def test_offset_bounds_cannot_omit_actions_runs(self):
        import importlib.util
        from pathlib import Path
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location('native_reader_cli', Path(__file__).resolve().parents[1] / 'scripts/native-seed-observations.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        queries = []
        def fetch(args):
            queries.append(args[-1])
            return {'total_count': 0, 'workflow_runs': []}
        since = cli.collector.parse_since('2026-11-01T08:00:00+08:00')
        until = cli.collector.parse_since('2026-11-02T08:00:00+08:00')
        with patch.object(cli.collector, 'gh_json', fetch):
            raw = cli.collector.collect('fixture/repo', 'main', 'ci.yml', 0, since, True, until,
                                        steps_at=cli.ActionsOnlySteps(), event='push')
        self.assertIn('created=2026-11-01T00:00:00Z..2026-11-02T00:00:00Z', queries[0])
        self.assertEqual(raw['since'], '2026-11-01T00:00:00+00:00')
        legacy = history()
        legacy['since'] = '2026-11-01T08:00:00+08:00'
        with self.assertRaises(ValueError):
            self.read(legacy)

    def test_no_pair_audit_cannot_authorize_release(self):
        got = self.read(history())
        self.assertFalse(got['production_authorized'])

    def _make_partial_cancelled(self, entry, *, job_index=-1, conclusion='cancelled'):
        entry['run']['conclusion'] = 'cancelled' if conclusion == 'cancelled' else 'failure'
        target = entry['jobs_pages'][0]['jobs'][job_index]
        target['conclusion'] = conclusion
        target['steps'] = []
        return target

    def test_partial_cancelled_unstarted_job_pauses_window(self):
        # R1: a cancelled attempt with an unstarted job pauses without splitting.
        raw = history(count=11)
        self._make_partial_cancelled(raw['raw_attempts'][5])
        got = self.read(raw)
        self.assertEqual(len(got['windows']), 1)
        self.assertEqual(got['successful_main_pushes'], 10)
        self.assertTrue(got['observation_ready'])
        self.assertIn('partial_execution_compatible_with_window', got['ledger'][5]['reasons'])

    def test_partial_execution_with_different_compilation_still_splits(self):
        # C1: differing native identity in a partial run still starts a new segment.
        raw = history(count=11)
        self._make_partial_cancelled(raw['raw_attempts'][5])
        raw['raw_attempts'][5]['native_observation']['compilation_sha256'] = '9' * 64
        got = self.read(raw)
        self.assertGreater(len(got['windows']), 1)
        self.assertLess(got['successful_main_pushes'], 10)
        self.assertFalse(got['observation_ready'])

    def test_partial_execution_with_started_step_change_still_splits(self):
        # C2: a step rename on a started job in a partial run still starts a new segment.
        raw = history(count=11)
        self._make_partial_cancelled(raw['raw_attempts'][5])
        raw['raw_attempts'][5]['jobs_pages'][0]['jobs'][0]['steps'][-1]['name'] += ' changed'
        got = self.read(raw)
        self.assertGreater(len(got['windows']), 1)
        self.assertLess(got['successful_main_pushes'], 10)

    def test_zero_step_failed_job_is_not_wildcarded(self):
        # C3: a 0-step job that concluded failure is not partial cancellation and still splits.
        raw = history(count=11)
        self._make_partial_cancelled(raw['raw_attempts'][5], conclusion='failure')
        got = self.read(raw)
        self.assertGreater(len(got['windows']), 1)
        self.assertLess(got['successful_main_pushes'], 10)

    def test_partial_execution_cannot_open_window(self):
        # C4: a partial attempt before any window cannot open a window segment.
        raw = history(count=11)
        self._make_partial_cancelled(raw['raw_attempts'][0])
        got = self.read(raw)
        self.assertEqual(len(got['windows']), 1)
        self.assertEqual(got['current_window_start'], raw['raw_attempts'][1]['run']['created_at'])
        self.assertEqual(got['successful_main_pushes'], 10)
        self.assertIn('partial_execution_without_window', got['ledger'][0]['reasons'])

    def _combined_failure_fixture(self, *, fail_step_name='Run fail-check', fail_header='fail-check',
                                  error_marker='##[error]Process completed with exit code 1.',
                                  extra_after_error=None, extra_before_error=None,
                                  shift_fail_start=0):
        from native_seed.observation import digest
        raw = history(count=11)
        for idx, item in enumerate(raw['raw_attempts']):
            j = item['jobs_pages'][0]['jobs'][-1]
            b = datetime.fromisoformat(j['started_at'])
            is_last = idx == len(raw['raw_attempts']) - 1
            shift = shift_fail_start if is_last else 0

            def mk(sec, base=b):
                return (base + timedelta(seconds=sec)).strftime('%Y-%m-%dT%H:%M:%SZ')

            j['steps'] = [
                {'number': 1, 'name': 'Set up job', 'conclusion': 'success',
                 'started_at': mk(0), 'completed_at': mk(1)},
                {'number': 2, 'name': 'Run actions/checkout@v4', 'conclusion': 'success',
                 'started_at': mk(1), 'completed_at': mk(5)},
                {'number': 3, 'name': 'Run ./.github/actions/dawn-toolchain', 'conclusion': 'success',
                 'started_at': mk(5), 'completed_at': mk(20)},
                {'number': 4, 'name': fail_step_name, 'conclusion': 'failure' if is_last else 'success',
                 'started_at': mk(20 + shift), 'completed_at': mk(40 + max(0, shift))},
                {'number': 5, 'name': 'Trailing step', 'conclusion': 'skipped' if is_last else 'success',
                 'started_at': None if is_last else mk(40), 'completed_at': None if is_last else mk(41)},
                {'number': 6, 'name': 'Post Run actions/checkout@v4', 'conclusion': 'success',
                 'started_at': mk(41 + max(0, shift)), 'completed_at': mk(42 + max(0, shift))},
                {'number': 7, 'name': 'Complete job', 'conclusion': 'success',
                 'started_at': mk(42 + max(0, shift)), 'completed_at': mk(43 + max(0, shift))},
            ]
            if shift > 0:
                j['completed_at'] = mk(45 + shift)
        entry = raw['raw_attempts'][-1]
        entry['run']['conclusion'] = 'failure'
        row = entry['jobs_pages'][0]['jobs'][-1]
        row['conclusion'] = 'failure'
        base = datetime.fromisoformat(row['started_at'])

        def log_ts(sec):
            return (base + timedelta(seconds=sec)).strftime('%Y-%m-%dT%H:%M:%S.1234567Z')

        lines = [
            f'{log_ts(0)} Complete job name: {row["name"]}',
            f'{log_ts(0)} Image: ubuntu-24.04',
            f'{log_ts(0)} Version: 20261101.360.1',
            f'{log_ts(1)} ##[group]Run actions/checkout@v4',
            f'{log_ts(2)} OK: 115 release protocol assertions',
            f'{log_ts(5)} ##[group]Run ./.github/actions/dawn-toolchain',
            f'{log_ts(6)} ##[start-action display=cache;id=a1]',
            f'{log_ts(7)} ##[group]Run actions/cache@v4',
            f'{log_ts(8)} ##[end-action id=a1]',
        ]
        if extra_before_error:
            lines.append(f'{log_ts(10)} {extra_before_error}')
        seg_start = len(lines)
        lines.extend([
            f'{log_ts(20)} ##[group]Run {fail_header}',
            f'{log_ts(25)} AssertionError: fixture still uses fixed build sleeps',
            f'{log_ts(35)} {error_marker}',
        ])
        if extra_after_error:
            lines.append(f'{log_ts(36)} {extra_after_error}')
        seg_end = len(lines)
        lines.extend([
            f'{log_ts(40)} Post job cleanup.',
            f'{log_ts(41)} post cleanup line',
            f'{log_ts(42)} Cleaning up orphan processes',
        ])
        combined = '\n'.join(lines)
        segment = '\n'.join(lines[seg_start:seg_end])
        step = row['steps'][3]
        entry['failure_logs'] = {str(row['id']): combined}
        entry['failure_step_logs'] = {}
        review = dict(
            run=entry['run']['id'], attempt=1, job=row['id'], step=step['number'],
            classification='non_native_failure', reason='unrelated fixture timing failure',
            evidence='AssertionError: fixture still uses fixed build sleeps',
            step_sha256=digest(step), archive_sha256='b' * 64,
            step_log_sha256=hashlib.sha256(segment.encode()).hexdigest(),
        )
        return raw, review, [seg_start + 1, seg_end]

    def test_combined_job_log_binds_failed_step_segment(self):
        # R2: combined job log derives the failed step segment and binds a review.
        raw, review, expected_lines = self._combined_failure_fixture()
        got = self.read(raw, reviews=[review])
        self.assertEqual(got['ledger'][-1]['classification'], 'non_native_failure')
        self.assertEqual(got['native_attributed_failures'], 0)
        self.assertEqual(got['successful_main_pushes'], 10)
        failed = got['ledger'][-1]['failed_steps'][0]
        self.assertEqual(failed['step_log_source'], 'job-log-segment')
        self.assertEqual(failed['step_log_lines'], expected_lines)

    def test_combined_log_rejects_evidence_from_previous_step(self):
        # C6: evidence copied from an earlier step in the same job is rejected.
        raw, review, _ = self._combined_failure_fixture()
        review['evidence'] = 'OK: 115 release protocol assertions'
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_combined_log_rejects_forged_step_header_after_error(self):
        # C7: an extra top-level ##[group]Run header breaks header-count reconciliation.
        raw, review, _ = self._combined_failure_fixture(extra_after_error='##[group]Run forged')
        ledger = self.read(raw)['ledger'][-1]
        self.assertIsNone(ledger['failed_steps'][0]['step_log_sha256'])
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_combined_log_rejects_unbalanced_action_brackets(self):
        # C8: an unclosed ##[start-action rejects segment derivation.
        raw, review, _ = self._combined_failure_fixture(extra_before_error='##[start-action display=x;id=y]')
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_combined_log_rejects_segment_without_error_line(self):
        # C9: a derived segment without ##[error] cannot bind a review.
        raw, review, _ = self._combined_failure_fixture(error_marker='##[notice]Process completed with exit code 1.')
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_combined_log_rejects_header_timestamp_mismatch(self):
        # C10: a step whose API started_at disagrees with the log header timestamp is rejected.
        raw, review, _ = self._combined_failure_fixture(shift_fail_start=90)
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_combined_log_rejects_unnamed_step_label_mismatch(self):
        # C11: an unnamed step (`Run x`) whose header says `Run y` is rejected.
        raw, review, _ = self._combined_failure_fixture(fail_step_name='Run x', fail_header='y')
        with self.assertRaises(ValueError):
            self.read(raw, reviews=[review])

    def test_combined_archive_layout_keeps_job_log_without_system_txt(self):
        # New archive layout: top-level <N>_<job>.txt + <job>/system.txt.
        import importlib.util
        import io
        from pathlib import Path
        import zipfile
        spec = importlib.util.spec_from_file_location(
            'native_reader_cli', Path(__file__).resolve().parents[1] / 'scripts/native-seed-observations.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        combined = '2026-12-09T19:30:00Z Complete job name: test / other\n2026-12-09T19:31:00Z ##[error]boom\n'
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('1_test _ other.txt', combined)
            z.writestr('test _ other/system.txt', 'Waiting for a runner to pick up this job...\n')
        got = cli.archive_records(archive.getvalue(), [{
            'id': 99, 'name': 'test / other', 'conclusion': 'failure',
            'steps': [{'number': 2, 'name': 'Run check', 'conclusion': 'failure'}],
        }])
        self.assertEqual(got['failure_logs']['99'], combined)
        self.assertNotIn('Waiting for a runner', got['failure_logs']['99'])
        self.assertEqual(got['failure_step_logs'], {})

    def test_unexecuted_cancelled_job_small_negative_skew_does_not_block_zero(self):
        # R4b: a cancelled attempt with a bound failed step and a -1s unexecuted cancelled job signs zero.
        raw, review, _ = self._combined_failure_fixture()
        entry = raw['raw_attempts'][-1]
        entry['run']['conclusion'] = 'cancelled'
        unexec = entry['jobs_pages'][0]['jobs'][-2]
        unexec['conclusion'] = 'cancelled'
        unexec['steps'] = []
        started = datetime.fromisoformat(unexec['started_at'])
        unexec['completed_at'] = (started - timedelta(seconds=1)).isoformat()
        got = self.read(raw, reviews=[review])
        self.assertEqual(got['unresolved_attempts'], [])
        self.assertEqual(got['native_attributed_failures'], 0)
        self.assertEqual(got['successful_main_pushes'], 10)


if __name__ == '__main__':
    unittest.main(verbosity=2)
